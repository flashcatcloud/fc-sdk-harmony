/* See segment_store.h for the design. */
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include "segment_store.h"

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#define FC_MAGIC 0x31534346u /* "FCS1" */
#define FC_VERSION 1u
#define FC_PATH_MAX 512
/* Segments filled and waiting for the background thread to seal them. */
#define FC_QUEUE_MAX 8
/* After a failed preallocation, how long appends drop without trying again. */
#define FC_RETRY_MS 1000u
#define FC_SEGMENT_SUFFIX ".seg"
/* Held by fc_recover for its whole run, so that two processes never seal the orphans of a directory concurrently. */
#define FC_RECOVER_LOCK "recover.lock"

typedef struct {
    uint32_t magic;
    uint32_t version;
    uint32_t capacity;   /* payload bytes after the header */
    uint32_t len;        /* payload bytes published; stored after the bytes are copied */
    uint64_t created_ms; /* first event; names the batch file */
    uint32_t seq;
    uint32_t rand;
    uint8_t reserved[FC_HEADER_BYTES - 32];
} fc_header;

_Static_assert(sizeof(fc_header) == FC_HEADER_BYTES, "segment header size");

typedef struct {
    int fd;
    uint8_t *map;
    size_t map_bytes;
    char path[FC_PATH_MAX];
} fc_segment;

struct fc_store {
    char dir[FC_PATH_MAX];
    uint32_t capacity;
    uint64_t max_age_ms;
    /* Owned by the calling thread. */
    fc_segment *active;
    uint64_t active_opened_ms; /* monotonic_ms(); the age of the active segment counts from here */
    uint64_t rng;
    uint64_t retry_after_ms; /* monotonic_ms() */
    uint64_t dropped;
    /* Shared with the background thread, under mu. */
    pthread_mutex_t mu;
    pthread_cond_t cv;
    fc_segment *spare;
    int preparing;
    int prepare_failed;
    fc_segment *queue[FC_QUEUE_MAX];
    int qhead;
    int qlen;
    int seal_failed; /* the oldest queued segment could not be sealed: wait for the next request */
    int stopping;
    uint64_t worker_rng;
    /* Held while segments are sealed, so they are sealed one at a time, in queue order. */
    pthread_mutex_t seal_mu;
    pthread_t thread;
};

static fc_header *header_of(const fc_segment *seg) { return (fc_header *)seg->map; }

#ifdef FC_TEST_HOOKS
/* Moves the wall clock, as a user or a time sync can: the tests check that only batch names follow it. */
int64_t fc_test_wall_clock_shift_ms;
/* Makes every seal take this long, as on a slow disk. */
volatile int fc_test_seal_delay_ms;
/* Keeps the background thread from sealing, so that segments pile up in the queue. */
volatile int fc_test_hold_seals;
/* When not 0, the wall clock stands still at this time. */
volatile uint64_t fc_test_wall_clock_fixed_ms;
/* Makes every write of a batch file write nothing, as write(2) may. */
volatile int fc_test_write_returns_zero;
#define SEALS_HELD() (fc_test_hold_seals != 0)
#else
#define SEALS_HELD() 0
#endif

/* Wall-clock time: names batch files only, the uploader orders them by it. */
static uint64_t now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    uint64_t ms = (uint64_t)ts.tv_sec * 1000u + (uint64_t)ts.tv_nsec / 1000000u;
#ifdef FC_TEST_HOOKS
    ms = fc_test_wall_clock_fixed_ms != 0 ? fc_test_wall_clock_fixed_ms : ms + (uint64_t)fc_test_wall_clock_shift_ms;
#endif
    return ms;
}

/*
 * The (created_ms, seq) of the next batch, shared by every store of the
 * process: names never go back in time, even when the clock does, and a store
 * opened after another one closed in the same millisecond still names its
 * batches after the other's.
 */
static pthread_mutex_t name_mu = PTHREAD_MUTEX_INITIALIZER;
static uint64_t name_last_ms;
static uint32_t name_seq;

static void next_batch_name(uint64_t *created_ms, uint32_t *seq) {
    uint64_t wall = now_ms();
    pthread_mutex_lock(&name_mu);
    if (wall > name_last_ms) {
        name_last_ms = wall;
        name_seq = 0;
    }
    *created_ms = name_last_ms;
    *seq = ++name_seq;
    pthread_mutex_unlock(&name_mu);
}

/* Time for delays and ages: never jumps when the wall clock is changed. */
static uint64_t monotonic_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000u + (uint64_t)ts.tv_nsec / 1000000u;
}

static uint64_t rng_seed(const void *salt) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    uint64_t s = ((uint64_t)ts.tv_sec * 1000000000u + (uint64_t)ts.tv_nsec) ^ ((uint64_t)getpid() << 32) ^
                 (uint64_t)(uintptr_t)salt;
    return s != 0 ? s : 0x9E3779B97F4A7C15u;
}

static uint64_t rng_next(uint64_t *s) {
    uint64_t x = *s;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    *s = x;
    return x;
}

/* Creates `dir` and its missing parents. */
static void make_dirs(const char *dir) {
    char path[FC_PATH_MAX];
    size_t n = strlen(dir);
    if (n == 0 || n >= sizeof(path)) {
        return;
    }
    memcpy(path, dir, n + 1);
    for (size_t i = 1; i < n; i++) {
        if (path[i] == '/') {
            path[i] = '\0';
            mkdir(path, 0700);
            path[i] = '/';
        }
    }
    mkdir(path, 0700);
}

/* Reserves disk blocks for the first `bytes` of the file. 0 or an errno. */
static int preallocate(int fd, off_t bytes) {
#ifdef __APPLE__
    fstore_t request = {F_ALLOCATEALL, F_PEOFPOSMODE, 0, bytes, 0};
    if (fcntl(fd, F_PREALLOCATE, &request) == -1) {
        return errno;
    }
    return ftruncate(fd, bytes) == 0 ? 0 : errno;
#else
    int err;
    do {
        err = posix_fallocate(fd, 0, bytes);
    } while (err == EINTR);
    if (err != EOPNOTSUPP && err != ENOSYS) {
        return err;
    }
    /* A file system without fallocate: writing zeros allocates the blocks too. */
    static const char zeros[16384];
    for (off_t off = 0; off < bytes;) {
        size_t want = (size_t)(bytes - off) < sizeof(zeros) ? (size_t)(bytes - off) : sizeof(zeros);
        ssize_t w = pwrite(fd, zeros, want, off);
        if (w < 0) {
            if (errno == EINTR) {
                continue;
            }
            return errno;
        }
        if (w == 0) {
            return ENOSPC; /* no progress: looping would never end */
        }
        off += w;
    }
    return 0;
#endif
}

static void segment_free(fc_segment *seg) {
    if (seg->map != NULL) {
        munmap(seg->map, seg->map_bytes);
    }
    close(seg->fd); /* releases the lock */
    free(seg);
}

/* Deletes the segment: its events are sealed or discarded. */
static void segment_discard(fc_segment *seg) {
    unlink(seg->path); /* while still locked: no other process may pick it up in between */
    segment_free(seg);
}

/*
 * A new, empty, preallocated, mapped and locked segment, or NULL with *err
 * set. Background thread only.
 */
static fc_segment *segment_create(fc_store *store, int *err) {
    fc_segment *seg = calloc(1, sizeof(fc_segment));
    if (seg == NULL) {
        *err = ENOMEM;
        return NULL;
    }
    *err = EEXIST;
    for (int attempt = 0; attempt < 4; attempt++) {
        snprintf(seg->path, sizeof(seg->path), "%s/seg-%016llx" FC_SEGMENT_SUFFIX, store->dir,
                 (unsigned long long)rng_next(&store->worker_rng));
        int fd = open(seg->path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0600);
        if (fd < 0) {
            *err = errno;
            if (errno == ENOENT) {
                make_dirs(store->dir); /* removed underneath us */
            }
            continue;
        }
        /*
         * Between open and flock another process's fc_recover may lock the
         * still empty file and delete it: then either the lock is taken or the
         * file has no name any more. Both mean: try another one. (A file system
         * without flock fails it otherwise: the segment is still written and
         * sealed, only fc_recover cannot tell that it is in use and skips it.)
         */
        struct stat st;
        int locked = flock(fd, LOCK_EX | LOCK_NB) == 0 || errno != EWOULDBLOCK;
        if (!locked || fstat(fd, &st) != 0 || st.st_nlink == 0) {
            close(fd);
            *err = EAGAIN;
            continue;
        }
        size_t bytes = FC_HEADER_BYTES + (size_t)store->capacity;
        int prealloc = preallocate(fd, (off_t)bytes);
        if (prealloc != 0) {
            unlink(seg->path);
            close(fd);
            free(seg);
            *err = prealloc;
            return NULL;
        }
        void *map = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
        if (map == MAP_FAILED) {
            *err = errno;
            unlink(seg->path);
            close(fd);
            free(seg);
            return NULL;
        }
        seg->fd = fd;
        seg->map = map;
        seg->map_bytes = bytes;
        fc_header *h = header_of(seg);
        h->version = FC_VERSION;
        h->capacity = store->capacity;
        h->len = 0;
        __atomic_store_n(&h->magic, FC_MAGIC, __ATOMIC_RELEASE);
        *err = 0;
        return seg;
    }
    free(seg);
    return NULL;
}

/* Writes all of buf at the file's current position. 0 or an errno. */
static int write_all(int fd, const uint8_t *buf, size_t len) {
    while (len > 0) {
#ifdef FC_TEST_HOOKS
        ssize_t w = fc_test_write_returns_zero ? 0 : write(fd, buf, len);
#else
        ssize_t w = write(fd, buf, len);
#endif
        if (w < 0) {
            if (errno == EINTR) {
                continue;
            }
            return errno;
        }
        if (w == 0) {
            return EIO; /* no progress: looping would never end */
        }
        buf += w;
        len -= (size_t)w;
    }
    return 0;
}

/*
 * Writes the segment's lines as a batch file, under a temporary name first so
 * that no reader sees a partial batch. Its name is the segment's, so sealing
 * a segment twice (a kill between the rename and the unlink) rewrites the same
 * batch instead of adding one. 0 or an errno.
 */
static int write_batch(const char *dir, const fc_header *h, const uint8_t *payload, uint32_t len) {
    /* Published bytes always end with '\n'; this only guards a damaged header. */
    while (len > 0 && payload[len - 1] != '\n') {
        len--;
    }
    if (len == 0) {
        return 0;
    }
    char name[FC_PATH_MAX];
    char tmp[FC_PATH_MAX + 8];
    snprintf(name, sizeof(name), "%s/batch-%llu-%08u-%u.ndjson", dir, (unsigned long long)h->created_ms, h->seq,
             h->rand);
    snprintf(tmp, sizeof(tmp), "%s.tmp", name);
    int fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
    if (fd < 0 && errno == ENOENT) {
        make_dirs(dir);
        fd = open(tmp, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
    }
    if (fd < 0) {
        return errno;
    }
    int err = write_all(fd, payload, len);
    if (close(fd) != 0 && err == 0) {
        err = errno;
    }
    if (err == 0 && rename(tmp, name) != 0) {
        err = errno;
    }
    if (err != 0) {
        unlink(tmp);
    }
    return err;
}

/*
 * Writes the segment's batch file and deletes the segment. 0, or an errno and
 * the segment is left as it was.
 */
static int seal_segment(const char *dir, fc_segment *seg) {
#ifdef FC_TEST_HOOKS
    if (fc_test_seal_delay_ms > 0) {
        usleep((useconds_t)fc_test_seal_delay_ms * 1000u);
    }
#endif
    const fc_header *h = header_of(seg);
    uint32_t len = __atomic_load_n(&h->len, __ATOMIC_ACQUIRE);
    int err = write_batch(dir, h, seg->map + FC_HEADER_BYTES, len);
    if (err == 0) {
        segment_discard(seg);
    }
    return err;
}

/*
 * Seals the oldest queued segment. A segment that cannot be sealed (a full
 * disk) stays at the head of the queue, still locked, and the ones behind it
 * wait: sealing a newer one first would upload newer events before older
 * ones. The next seal request tries again. 1 when a segment was sealed; 0
 * when the queue is empty or *err says why the seal failed.
 */
static int seal_one_queued(fc_store *store, int *err) {
    *err = 0;
    pthread_mutex_lock(&store->seal_mu);
    pthread_mutex_lock(&store->mu);
    if (store->qlen == 0) {
        store->seal_failed = 0;
        pthread_mutex_unlock(&store->mu);
        pthread_mutex_unlock(&store->seal_mu);
        return 0;
    }
    fc_segment *seg = store->queue[store->qhead];
    pthread_mutex_unlock(&store->mu);
    *err = seal_segment(store->dir, seg);
    pthread_mutex_lock(&store->mu);
    if (*err != 0) {
        store->seal_failed = 1;
    } else {
        store->qhead = (store->qhead + 1) % FC_QUEUE_MAX;
        store->qlen--;
    }
    pthread_mutex_unlock(&store->mu);
    pthread_mutex_unlock(&store->seal_mu);
    return *err == 0;
}

/* Seals the queued segments, oldest first, up to one that fails. 0 or its errno. */
static int seal_queued(fc_store *store) {
    int err = 0;
    while (seal_one_queued(store, &err)) {
    }
    return err;
}

static void *worker_main(void *arg) {
    fc_store *store = arg;
    pthread_mutex_lock(&store->mu);
    for (;;) {
        /* Queued segments are not sealed on the way out: they are left, unlocked, for fc_recover. */
        if (store->stopping) {
            break;
        }
        /* A spare first: a writer may be waiting for it, a seal waits for nobody. */
        if (!store->stopping && store->preparing && store->spare == NULL) {
            pthread_mutex_unlock(&store->mu);
            int err = 0;
            fc_segment *seg = segment_create(store, &err);
            pthread_mutex_lock(&store->mu);
            store->spare = seg;
            store->prepare_failed = seg == NULL;
            store->preparing = 0;
            pthread_cond_broadcast(&store->cv);
            continue;
        }
        /* One at a time: a writer that needs a spare in between gets it before the next seal. */
        if (store->qlen > 0 && !store->seal_failed && !SEALS_HELD()) {
            pthread_mutex_unlock(&store->mu);
            int err = 0;
            seal_one_queued(store, &err);
            pthread_mutex_lock(&store->mu);
            continue;
        }
        pthread_cond_wait(&store->cv, &store->mu);
    }
    pthread_mutex_unlock(&store->mu);
    return NULL;
}

/*
 * Hands a filled segment to the background thread, which also retries a seal
 * that failed. 0 when the queue is full and cannot be sealed (a full disk):
 * the segment stays with the caller.
 */
static int enqueue(fc_store *store, fc_segment *seg) {
    pthread_mutex_lock(&store->mu);
    if (store->qlen == FC_QUEUE_MAX) {
        /* The background thread is far behind, or sealing fails: seal on this thread rather than wait. */
        pthread_mutex_unlock(&store->mu);
        seal_queued(store);
        pthread_mutex_lock(&store->mu);
        if (store->qlen == FC_QUEUE_MAX) {
            pthread_mutex_unlock(&store->mu);
            return 0;
        }
    }
    store->queue[(store->qhead + store->qlen) % FC_QUEUE_MAX] = seg;
    store->qlen++;
    store->seal_failed = 0;
    pthread_cond_broadcast(&store->cv);
    pthread_mutex_unlock(&store->mu);
    return 1;
}

/*
 * The preallocated spare, or NULL when none can be made. Waits only while the
 * background thread is still preparing it; after a failure, appends drop for
 * FC_RETRY_MS before the next attempt.
 */
static fc_segment *take_spare(fc_store *store, uint64_t now) {
    pthread_mutex_lock(&store->mu);
    if (store->spare == NULL && store->prepare_failed) {
        if (now < store->retry_after_ms) {
            pthread_mutex_unlock(&store->mu);
            return NULL;
        }
        store->prepare_failed = 0;
        store->preparing = 1;
        pthread_cond_broadcast(&store->cv);
    }
    while (store->spare == NULL && !store->prepare_failed) {
        if (!store->preparing) {
            store->preparing = 1;
            pthread_cond_broadcast(&store->cv);
        }
        pthread_cond_wait(&store->cv, &store->mu);
    }
    fc_segment *seg = store->spare;
    store->spare = NULL;
    if (seg != NULL) {
        store->preparing = 1; /* the next one, now, off this thread */
        pthread_cond_broadcast(&store->cv);
    } else {
        store->retry_after_ms = now + FC_RETRY_MS;
    }
    pthread_mutex_unlock(&store->mu);
    return seg;
}

static int active_expired(const fc_store *store, uint64_t now) {
    return now - store->active_opened_ms > store->max_age_ms;
}

/*
 * Whether a spare is ready now. Rolling the current segment for its age only
 * then costs no wait, and never leaves the next event without a segment: on a
 * full disk the current one is filled instead. After a failed preparation,
 * asks for another one (at most every FC_RETRY_MS) and says no this time.
 */
static int spare_ready(fc_store *store, uint64_t now) {
    pthread_mutex_lock(&store->mu);
    int ready = store->spare != NULL;
    if (!ready && store->prepare_failed && now >= store->retry_after_ms) {
        store->prepare_failed = 0;
        store->preparing = 1;
        store->retry_after_ms = now + FC_RETRY_MS;
        pthread_cond_broadcast(&store->cv);
    }
    pthread_mutex_unlock(&store->mu);
    return ready;
}

/* Whether the current segment is to be rolled for its age. */
static int roll_for_age(fc_store *store, uint64_t now) {
    return active_expired(store, now) && spare_ready(store, now);
}

fc_store *fc_open(const char *dir, uint32_t capacity, uint64_t max_age_ms) {
    if (strlen(dir) + 64 >= FC_PATH_MAX || capacity < 2) {
        return NULL;
    }
    fc_store *store = calloc(1, sizeof(fc_store));
    if (store == NULL) {
        return NULL;
    }
    snprintf(store->dir, sizeof(store->dir), "%s", dir);
    store->capacity = capacity;
    store->max_age_ms = max_age_ms;
    store->rng = rng_seed(store);
    store->worker_rng = rng_seed(&store->worker_rng) ^ 0xD1B54A32D192ED03u;
    store->preparing = 1;
    make_dirs(dir);
    pthread_mutex_init(&store->mu, NULL);
    pthread_mutex_init(&store->seal_mu, NULL);
    pthread_cond_init(&store->cv, NULL);
    if (pthread_create(&store->thread, NULL, worker_main, store) != 0) {
        pthread_cond_destroy(&store->cv);
        pthread_mutex_destroy(&store->seal_mu);
        pthread_mutex_destroy(&store->mu);
        free(store);
        return NULL;
    }
    return store;
}

char *fc_reserve(fc_store *store, size_t n, fc_result *result) {
    if (n >= store->capacity) {
        *result = FC_TOO_LARGE;
        return NULL;
    }
    uint64_t now = monotonic_ms();
    if (store->active != NULL) {
        const fc_header *h = header_of(store->active);
        int full = n >= (size_t)(store->capacity - h->len);
        if (full || roll_for_age(store, now)) {
            if (enqueue(store, store->active)) {
                store->active = NULL;
            } else if (full) {
                __atomic_add_fetch(&store->dropped, 1, __ATOMIC_RELAXED);
                *result = FC_NO_SPACE;
                return NULL;
            }
        }
    }
    if (store->active == NULL) {
        fc_segment *seg = take_spare(store, now);
        if (seg == NULL) {
            __atomic_add_fetch(&store->dropped, 1, __ATOMIC_RELAXED);
            *result = FC_NO_SPACE;
            return NULL;
        }
        fc_header *h = header_of(seg);
        next_batch_name(&h->created_ms, &h->seq);
        h->rand = (uint32_t)(rng_next(&store->rng) % 1000000u);
        store->active = seg;
        store->active_opened_ms = now;
    }
    *result = FC_OK;
    return (char *)store->active->map + FC_HEADER_BYTES + header_of(store->active)->len;
}

void fc_commit(fc_store *store, size_t n) {
    fc_header *h = header_of(store->active);
    uint32_t len = h->len;
    store->active->map[FC_HEADER_BYTES + len + n] = '\n';
    __atomic_store_n(&h->len, len + (uint32_t)n + 1u, __ATOMIC_RELEASE);
}

fc_result fc_append(fc_store *store, const char *data, size_t n) {
    fc_result result;
    char *dst = fc_reserve(store, n, &result);
    if (dst == NULL) {
        return result;
    }
    memcpy(dst, data, n);
    fc_commit(store, n);
    return FC_OK;
}

int fc_seal(fc_store *store, int expired_only) {
    if (store->active != NULL && (!expired_only || roll_for_age(store, monotonic_ms()))) {
        if (enqueue(store, store->active)) {
            store->active = NULL;
        }
    } else if (expired_only) {
        pthread_mutex_lock(&store->mu);
        int retry = store->seal_failed;
        pthread_mutex_unlock(&store->mu);
        if (!retry) {
            return 0;
        }
    }
    int err = seal_queued(store);
    return err != 0 ? err : (store->active != NULL && !expired_only ? ENOSPC : 0);
}

void fc_wipe(fc_store *store) {
    pthread_mutex_lock(&store->seal_mu); /* a seal in progress finishes first */
    pthread_mutex_lock(&store->mu);
    while (store->qlen > 0) {
        segment_discard(store->queue[store->qhead]);
        store->qhead = (store->qhead + 1) % FC_QUEUE_MAX;
        store->qlen--;
    }
    store->seal_failed = 0; /* nothing left to retry */
    pthread_mutex_unlock(&store->mu);
    if (store->active != NULL) {
        segment_discard(store->active);
        store->active = NULL;
    }
    pthread_mutex_unlock(&store->seal_mu);
}

uint64_t fc_dropped(const fc_store *store) { return __atomic_load_n(&store->dropped, __ATOMIC_RELAXED); }

void fc_close(fc_store *store, int seal) {
    if (seal) {
        fc_seal(store, 0);
    }
    pthread_mutex_lock(&store->mu);
    store->stopping = 1;
    pthread_cond_broadcast(&store->cv);
    pthread_mutex_unlock(&store->mu);
    pthread_join(store->thread, NULL);
    if (store->spare != NULL) {
        segment_discard(store->spare);
    }
    /* What could not be sealed is unlocked and left on disk for fc_recover. */
    for (; store->qlen > 0; store->qlen--) {
        segment_free(store->queue[store->qhead]);
        store->qhead = (store->qhead + 1) % FC_QUEUE_MAX;
    }
    if (store->active != NULL) {
        segment_free(store->active);
    }
    pthread_cond_destroy(&store->cv);
    pthread_mutex_destroy(&store->seal_mu);
    pthread_mutex_destroy(&store->mu);
    free(store);
}

/*
 * Locks a segment of `dir` that no process owns: the segment, or NULL when it
 * is held by a live process, already gone, or its path does not fit.
 */
static fc_segment *lock_unowned(const char *dir, const char *name) {
    fc_segment *seg = calloc(1, sizeof(fc_segment));
    if (seg == NULL) {
        return NULL;
    }
    int n = snprintf(seg->path, sizeof(seg->path), "%s/%s", dir, name);
    seg->fd = n < 0 || (size_t)n >= sizeof(seg->path) ? -1 : open(seg->path, O_RDWR | O_CLOEXEC);
    if (seg->fd < 0) {
        free(seg);
        return NULL;
    }
    struct stat st;
    if (flock(seg->fd, LOCK_EX | LOCK_NB) != 0 || fstat(seg->fd, &st) != 0 || st.st_nlink == 0) {
        segment_free(seg); /* owned by a live process, or already sealed by another one */
        return NULL;
    }
    return seg;
}

/*
 * The names of the segment files in `dir`; *count of them. NULL when there are
 * none, or when they cannot all be listed: recovering some of them could seal
 * a newer one before an older one that was left out.
 */
static char **list_segments(const char *dir, size_t *count) {
    *count = 0;
    DIR *d = opendir(dir);
    if (d == NULL) {
        return NULL;
    }
    size_t suffix = strlen(FC_SEGMENT_SUFFIX);
    char **names = NULL;
    size_t n_names = 0;
    size_t cap = 0;
    int failed = 0;
    struct dirent *entry;
    while (!failed && (entry = readdir(d)) != NULL) {
        size_t n = strlen(entry->d_name);
        if (n <= suffix || strcmp(entry->d_name + n - suffix, FC_SEGMENT_SUFFIX) != 0) {
            continue;
        }
        if (n_names == cap) {
            size_t next = cap == 0 ? 8 : cap * 2;
            char **grown = realloc(names, next * sizeof(char *));
            if (grown == NULL) {
                failed = 1;
                break;
            }
            names = grown;
            cap = next;
        }
        names[n_names] = strdup(entry->d_name);
        failed = names[n_names] == NULL;
        n_names += !failed;
    }
    closedir(d);
    if (failed) {
        for (size_t i = 0; i < n_names; i++) {
            free(names[i]);
        }
        free(names);
        return NULL;
    }
    *count = n_names;
    return names;
}

static void free_names(char **names, size_t count) {
    for (size_t i = 0; i < count; i++) {
        free(names[i]);
    }
    free(names);
}

/* A segment to recover, and where its events go in the write order. */
typedef struct {
    const char *name;
    uint64_t created_ms;
    uint32_t seq;
} fc_orphan;

static int compare_orphans(const void *a, const void *b) {
    const fc_orphan *x = a;
    const fc_orphan *y = b;
    if (x->created_ms != y->created_ms) {
        return x->created_ms < y->created_ms ? -1 : 1;
    }
    if (x->seq != y->seq) {
        return x->seq < y->seq ? -1 : 1;
    }
    return strcmp(x->name, y->name);
}

/*
 * Where the segment goes in the write order, from its header read without a
 * lock (it is read again once locked). One whose header cannot be read sorts
 * first, and is looked at then.
 */
static void orphan_order(const char *dir, fc_orphan *orphan) {
    orphan->created_ms = 0;
    orphan->seq = 0;
    char path[FC_PATH_MAX];
    int n = snprintf(path, sizeof(path), "%s/%s", dir, orphan->name);
    int fd = n < 0 || (size_t)n >= sizeof(path) ? -1 : open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        return;
    }
    fc_header h;
    if (pread(fd, &h, sizeof(h), 0) == (ssize_t)sizeof(h) && h.magic == FC_MAGIC) {
        orphan->created_ms = h.created_ms;
        orphan->seq = h.seq;
    }
    close(fd);
}

typedef enum {
    RECOVER_SEALED,
    RECOVER_SKIPPED, /* held by a live process, gone, empty or damaged (deleted), or of another format version */
    RECOVER_STOP     /* cannot be read or sealed now: left on disk, and the newer ones wait for it */
} fc_recover_result;

static fc_recover_result recover_one(const char *dir, const char *name) {
    char path[FC_PATH_MAX];
    int n = snprintf(path, sizeof(path), "%s/%s", dir, name);
    if (n < 0 || (size_t)n >= sizeof(path)) {
        return RECOVER_SKIPPED; /* not a segment this library could have written */
    }
    int fd = open(path, O_RDWR | O_CLOEXEC);
    if (fd < 0) {
        return errno == ENOENT ? RECOVER_SKIPPED : RECOVER_STOP;
    }
    /*
     * Not locked: held by a live process. (A file system without flock fails
     * it otherwise, and its segments cannot be told from live ones.)
     */
    if (flock(fd, LOCK_EX | LOCK_NB) != 0) {
        close(fd);
        return RECOVER_SKIPPED;
    }
    fc_segment *seg = calloc(1, sizeof(fc_segment));
    if (seg == NULL) {
        close(fd);
        return RECOVER_STOP;
    }
    seg->fd = fd;
    memcpy(seg->path, path, (size_t)n + 1);
    struct stat st;
    if (fstat(fd, &st) != 0) {
        segment_free(seg);
        return RECOVER_STOP;
    }
    if (st.st_nlink == 0) {
        segment_free(seg); /* sealed by another process in the meantime */
        return RECOVER_SKIPPED;
    }
    fc_header h;
    int valid = st.st_size >= (off_t)FC_HEADER_BYTES;
    if (valid && pread(fd, &h, sizeof(h), 0) != (ssize_t)sizeof(h)) {
        segment_free(seg); /* a read that failed says nothing about the segment */
        return RECOVER_STOP;
    }
    valid = valid && h.magic == FC_MAGIC;
    if (valid && h.version != FC_VERSION) {
        segment_free(seg); /* written by another version of this library: not ours to read or delete */
        return RECOVER_SKIPPED;
    }
    valid = valid && h.len <= h.capacity && (off_t)FC_HEADER_BYTES + (off_t)h.len <= st.st_size;
    if (!valid || h.len == 0) {
        segment_discard(seg); /* empty, or its creator died before the header was written */
        return RECOVER_SKIPPED;
    }
    seg->map_bytes = FC_HEADER_BYTES + (size_t)h.len;
    void *map = mmap(NULL, seg->map_bytes, PROT_READ, MAP_SHARED, fd, 0);
    if (map == MAP_FAILED) {
        segment_free(seg);
        return RECOVER_STOP;
    }
    seg->map = map;
    if (seal_segment(dir, seg) != 0) {
        segment_free(seg);
        return RECOVER_STOP;
    }
    return RECOVER_SEALED;
}

void fc_cancel_init(fc_cancel *cancel) {
    pthread_mutex_init(&cancel->mu, NULL);
    cancel->cancelled = 0;
}

void fc_cancel_destroy(fc_cancel *cancel) { pthread_mutex_destroy(&cancel->mu); }

void fc_cancel_set(fc_cancel *cancel) {
    /* Set before the mutex is waited for: the recovery, which takes it again
     * right after each segment, sees it then and stops (a mutex is not fair,
     * so waiting first could wait for the whole recovery). */
    __atomic_store_n(&cancel->cancelled, 1, __ATOMIC_SEQ_CST);
    pthread_mutex_lock(&cancel->mu); /* a segment being sealed is finished */
    pthread_mutex_unlock(&cancel->mu);
}

/* Whether the recovery may go on; if so, holds cancel->mu until recovery_step_done. */
static int recovery_step_begin(fc_cancel *cancel) {
    if (cancel == NULL) {
        return 1;
    }
    pthread_mutex_lock(&cancel->mu);
    if (__atomic_load_n(&cancel->cancelled, __ATOMIC_SEQ_CST)) {
        pthread_mutex_unlock(&cancel->mu);
        return 0;
    }
    return 1;
}

static void recovery_step_done(fc_cancel *cancel) {
    if (cancel != NULL) {
        pthread_mutex_unlock(&cancel->mu);
    }
}

static int recovery_cancelled(fc_cancel *cancel) {
    if (!recovery_step_begin(cancel)) {
        return 1;
    }
    recovery_step_done(cancel);
    return 0;
}

int fc_recover(const char *dir) {
    int recovered = fc_recover_cancellable(dir, NULL);
    return recovered > 0 ? recovered : 0;
}

int fc_recover_cancellable(const char *dir, fc_cancel *cancel) {
    if (strlen(dir) + 64 >= FC_PATH_MAX || recovery_cancelled(cancel)) {
        return 0;
    }
    /*
     * One recovery per directory at a time, across processes: two of them
     * sealing one orphan each could make a newer batch visible before an
     * older one. No directory (or no lock) means nothing is recovered now.
     * The lock is never waited for: the caller may be the main thread, and
     * the holder may be a process the system has frozen. A recovery that
     * finds the lock taken recovers nothing this time; the orphans stay on
     * disk for the next call.
     */
    char lock_path[FC_PATH_MAX];
    snprintf(lock_path, sizeof(lock_path), "%s/" FC_RECOVER_LOCK, dir);
    int lock_fd = open(lock_path, O_RDWR | O_CREAT | O_CLOEXEC, 0600);
    if (lock_fd < 0) {
        return 0;
    }
    int locked = flock(lock_fd, LOCK_EX | LOCK_NB) == 0;
    while (!locked && errno == EINTR) {
        locked = flock(lock_fd, LOCK_EX | LOCK_NB) == 0;
    }
    if (!locked) {
        close(lock_fd);
        return -1;
    }
    int recovered = 0;
    size_t count = 0;
    char **names = list_segments(dir, &count);
    fc_orphan *orphans = count > 0 ? calloc(count, sizeof(fc_orphan)) : NULL;
    if (orphans != NULL) {
        for (size_t i = 0; i < count; i++) {
            orphans[i].name = names[i];
            orphan_order(dir, &orphans[i]);
        }
        qsort(orphans, count, sizeof(fc_orphan), compare_orphans);
        /*
         * Oldest first, one at a time (a segment open at a time, whatever their
         * number), and none after one that cannot be sealed: like seal_queued,
         * so that a newer batch is never there before an older one.
         */
        for (size_t i = 0; i < count; i++) {
            /* Checked under cancel->mu, held while the segment is sealed: once
             * fc_cancel_set returns, no batch file is written any more. */
            if (!recovery_step_begin(cancel)) {
                break;
            }
            fc_recover_result r = recover_one(dir, orphans[i].name);
            recovery_step_done(cancel);
            if (r == RECOVER_STOP) {
                break;
            }
            recovered += r == RECOVER_SEALED;
        }
        free(orphans);
    }
    free_names(names, count);
    close(lock_fd); /* releases the lock */
    return recovered;
}

int fc_discard_unowned(const char *dir) {
    size_t count = 0;
    char **names = list_segments(dir, &count);
    int discarded = 0;
    for (size_t i = 0; i < count; i++) {
        fc_segment *seg = lock_unowned(dir, names[i]);
        if (seg != NULL) {
            segment_discard(seg);
            discarded++;
        }
    }
    free_names(names, count);
    return discarded;
}
