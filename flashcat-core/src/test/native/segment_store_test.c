/*
 * Tests of segment_store.c on the host. Built and run by
 * scripts/unit-node/run.mjs: cc segment_store.c segment_store_test.c.
 *
 * Usage: segment_store_test <scratch dir> [<dir on a small file system>]
 * The disk-full test needs the second argument and is skipped without it.
 */
#define _GNU_SOURCE
#include "../../main/cpp/segment_store.h"

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

/* segment_store.c built with FC_TEST_HOOKS: added to the wall clock it reads. */
extern int64_t fc_test_wall_clock_shift_ms;
/* ...and makes every seal take this long. */
extern volatile int fc_test_seal_delay_ms;
/* ...and keeps the background thread from sealing. */
extern volatile int fc_test_hold_seals;
/* ...and stops the wall clock at this time when not 0. */
extern volatile uint64_t fc_test_wall_clock_fixed_ms;
/* ...and makes every write of a batch file write nothing. */
extern volatile int fc_test_write_returns_zero;

static int failures = 0;
static int passed = 0;
static const char *scratch;
static int dir_seq = 0;

#define CHECK(cond, ...)                                                    \
    do {                                                                    \
        if (!(cond)) {                                                      \
            fprintf(stderr, "    %s:%d: %s: ", __FILE__, __LINE__, #cond); \
            fprintf(stderr, __VA_ARGS__);                                   \
            fprintf(stderr, "\n");                                          \
            return 1;                                                       \
        }                                                                   \
    } while (0)

static void new_dir(char *out, size_t size, const char *base) {
    snprintf(out, size, "%s/t%d-%d", base, (int)getpid(), dir_seq++);
}

static int ends_with(const char *s, const char *suffix) {
    size_t n = strlen(s);
    size_t m = strlen(suffix);
    return n >= m && strcmp(s + n - m, suffix) == 0;
}

static int compare_names(const void *a, const void *b) { return strcmp(*(char *const *)a, *(char *const *)b); }

/* Files in dir ending with suffix, sorted by name. */
static int list(const char *dir, const char *suffix, char ***out) {
    DIR *d = opendir(dir);
    int n = 0;
    char **names = NULL;
    if (d != NULL) {
        struct dirent *e;
        while ((e = readdir(d)) != NULL) {
            if (ends_with(e->d_name, suffix)) {
                names = realloc(names, sizeof(char *) * (size_t)(n + 1));
                names[n++] = strdup(e->d_name);
            }
        }
        closedir(d);
    }
    qsort(names, (size_t)n, sizeof(char *), compare_names);
    *out = names;
    return n;
}

static void free_list(char **names, int n) {
    for (int i = 0; i < n; i++) {
        free(names[i]);
    }
    free(names);
}

static int count(const char *dir, const char *suffix) {
    char **names;
    int n = list(dir, suffix, &names);
    free_list(names, n);
    return n;
}

/*
 * Reads every batch file in name order, the order the uploader reads them in.
 * Each line must be "e<i>-<padding>"; returns how many lines were read and
 * sets *in_order when they are e0, e1, e2, ... and every line is complete.
 */
static long drain(const char *dir, int *in_order) {
    char **names;
    int n = list(dir, ".ndjson", &names);
    long expected = 0;
    *in_order = 1;
    for (int i = 0; i < n; i++) {
        char path[1024];
        snprintf(path, sizeof(path), "%s/%s", dir, names[i]);
        FILE *f = fopen(path, "r");
        if (f == NULL) {
            *in_order = 0;
            continue;
        }
        char *line = NULL;
        size_t cap = 0;
        ssize_t len;
        while ((len = getline(&line, &cap, f)) > 0) {
            long index = -1;
            if (line[len - 1] != '\n' || sscanf(line, "e%ld-", &index) != 1 || index != expected) {
                *in_order = 0;
            }
            expected++;
        }
        free(line);
        fclose(f);
    }
    free_list(names, n);
    return expected;
}

static size_t event(char *buf, size_t size, long i, size_t pad) {
    int n = snprintf(buf, size, "e%ld-", i);
    for (size_t k = 0; k < pad && (size_t)n + 1 < size; k++) {
        buf[n++] = (char)('a' + (i + (long)k) % 26);
    }
    buf[n] = '\0';
    return (size_t)n;
}

static int append_events(fc_store *store, long from, long to, size_t pad) {
    char buf[4096];
    for (long i = from; i < to; i++) {
        size_t n = event(buf, sizeof(buf), i, pad);
        if (fc_append(store, buf, n) != FC_OK) {
            return 0;
        }
    }
    return 1;
}

static void sleep_ms(long ms) {
    struct timespec ts = {ms / 1000, (ms % 1000) * 1000000L};
    nanosleep(&ts, NULL);
}

static void fill(const char *path);

static long elapsed_ms(const struct timespec *since) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (now.tv_sec - since->tv_sec) * 1000L + (now.tv_nsec - since->tv_nsec) / 1000000L;
}

#define SLOW_SEAL_MS 200

/*
 * Writes a segment file as a process that died would leave it (no lock held):
 * the header layout of segment_store.c, then events e<from>..e<to - 1>.
 */
static int dead_segment(const char *dir, const char *name, uint32_t version, uint64_t created_ms, uint32_t seq,
                        long from, long to) {
    struct {
        uint32_t magic, version, capacity, len;
        uint64_t created_ms;
        uint32_t seq, rand;
        uint8_t reserved[32];
    } h = {0x31534346u, version, 4096, 0, created_ms, seq, 7, {0}};
    char payload[4096];
    for (long i = from; i < to; i++) {
        h.len += (uint32_t)event(payload + h.len, sizeof(payload) - h.len, i, 10);
        payload[h.len++] = '\n';
    }
    char path[1024];
    snprintf(path, sizeof(path), "%s/%s", dir, name);
    int fd = open(path, O_CREAT | O_RDWR | O_TRUNC, 0600);
    int ok = fd >= 0 && pwrite(fd, &h, sizeof(h), 0) == (ssize_t)sizeof(h) &&
             pwrite(fd, payload, h.len, sizeof(h)) == (ssize_t)h.len && ftruncate(fd, sizeof(h) + h.capacity) == 0;
    close(fd);
    return ok;
}

static int exists(const char *dir, const char *name) {
    char path[1024];
    snprintf(path, sizeof(path), "%s/%s", dir, name);
    return access(path, F_OK) == 0;
}

/* ---- tests ---- */

static int test_sealed_batches_hold_every_event_in_write_order(void) {
    char dir[512];
    new_dir(dir, sizeof(dir), scratch);
    fc_store *store = fc_open(dir, 4096, 60000);
    CHECK(store != NULL, "open");
    CHECK(append_events(store, 0, 2000, 100), "append");
    CHECK(fc_seal(store, 0) == 0, "seal");
    int ordered;
    long lines = drain(dir, &ordered);
    CHECK(lines == 2000, "lines=%ld", lines);
    CHECK(ordered, "batches out of write order");
    CHECK(count(dir, ".ndjson") > 30, "a 4 KB segment holds ~35 events: %d batches", count(dir, ".ndjson"));
    fc_close(store, 1);
    CHECK(count(dir, ".seg") == 0, "close leaves no segment behind");
    return 0;
}

static int test_an_event_larger_than_a_segment_is_refused(void) {
    char dir[512];
    new_dir(dir, sizeof(dir), scratch);
    fc_store *store = fc_open(dir, 1024, 60000);
    char big[2048];
    memset(big, 'x', sizeof(big));
    CHECK(fc_append(store, big, 1024) == FC_TOO_LARGE, "a line and its newline must fit");
    CHECK(fc_append(store, big, 1023) == FC_OK, "exactly full");
    CHECK(fc_append(store, "y", 1) == FC_OK, "rolls");
    fc_close(store, 1);
    return 0;
}

static int test_a_segment_past_its_age_is_sealed(void) {
    char dir[512];
    new_dir(dir, sizeof(dir), scratch);
    fc_store *store = fc_open(dir, 65536, 20);
    CHECK(fc_append(store, "e0-", 3) == FC_OK, "append");
    CHECK(fc_seal(store, 1) == 0 && count(dir, ".ndjson") == 0, "not expired yet");
    sleep_ms(40);
    CHECK(fc_seal(store, 1) == 0, "seal");
    CHECK(count(dir, ".ndjson") == 1, "expired segment sealed");
    CHECK(fc_append(store, "e1-", 3) == FC_OK, "append");
    sleep_ms(40);
    CHECK(fc_append(store, "e2-", 3) == FC_OK, "append rolls the expired segment");
    CHECK(fc_seal(store, 0) == 0, "seal");
    int ordered;
    CHECK(drain(dir, &ordered) == 3 && ordered, "three events in order");
    CHECK(count(dir, ".ndjson") == 3, "one batch per window");
    fc_close(store, 1);
    return 0;
}

static int test_a_live_writers_segment_is_not_recovered(void) {
    char dir[512];
    new_dir(dir, sizeof(dir), scratch);
    fc_store *store = fc_open(dir, 65536, 60000);
    CHECK(append_events(store, 0, 10, 10), "append");
    /* Another process (or this one) recovering the directory must leave it alone. */
    CHECK(fc_recover(dir) == 0, "a locked segment was sealed");
    CHECK(count(dir, ".ndjson") == 0, "batch written from a live segment");
    CHECK(append_events(store, 10, 20, 10), "append after the recovery attempt");
    CHECK(fc_seal(store, 0) == 0, "seal");
    int ordered;
    CHECK(drain(dir, &ordered) == 20 && ordered, "every event once, in order");
    fc_close(store, 1);
    return 0;
}

static int test_closing_without_a_seal_leaves_the_segment_for_recovery(void) {
    char dir[512];
    new_dir(dir, sizeof(dir), scratch);
    fc_store *store = fc_open(dir, 65536, 60000);
    CHECK(append_events(store, 0, 10, 10), "append");
    fc_close(store, 0);
    CHECK(count(dir, ".ndjson") == 0, "closing without a seal wrote a batch");
    CHECK(fc_recover(dir) == 1, "the closed store's segment is unlocked and recovered");
    int ordered;
    CHECK(drain(dir, &ordered) == 10 && ordered, "every event once, in order");
    return 0;
}

static int test_wipe_discards_the_current_and_queued_segments(void) {
    char dir[512];
    new_dir(dir, sizeof(dir), scratch);
    fc_store *store = fc_open(dir, 2048, 60000);
    CHECK(append_events(store, 0, 200, 100), "append");
    fc_wipe(store);
    CHECK(fc_seal(store, 0) == 0, "seal");
    /* Segments the background thread sealed before the wipe may be on disk; nothing after it. */
    char **names;
    int before = list(dir, ".ndjson", &names);
    for (int i = 0; i < before; i++) {
        char path[1024];
        snprintf(path, sizeof(path), "%s/%s", dir, names[i]);
        unlink(path);
    }
    free_list(names, before);
    CHECK(append_events(store, 0, 3, 10), "append after the wipe");
    CHECK(fc_seal(store, 0) == 0, "seal");
    int ordered;
    CHECK(drain(dir, &ordered) == 3 && ordered, "only what was written after the wipe");
    fc_close(store, 1);
    return 0;
}

/*
 * The child appends events and publishes how many were appended in shared
 * memory; the parent SIGKILLs it at a random moment (or the child kills
 * itself once done). Everything appended must be recovered, in order, with no
 * partial line — including the segments still waiting to be sealed.
 */
static int kill_run(long total, long kill_after_us, long *appended_out, long *recovered_out, int *ordered_out) {
    char dir[512];
    new_dir(dir, sizeof(dir), scratch);
    volatile long *appended = mmap(NULL, sizeof(long), PROT_READ | PROT_WRITE, MAP_SHARED | MAP_ANON, -1, 0);
    *appended = 0;
    pid_t pid = fork();
    if (pid == 0) {
        fc_store *store = fc_open(dir, 32768, 60000);
        char buf[4096];
        for (long i = 0; i < total; i++) {
            size_t n = event(buf, sizeof(buf), i, 200);
            if (fc_append(store, buf, n) != FC_OK) {
                _exit(3);
            }
            *appended = i + 1;
        }
        raise(SIGKILL);
        _exit(4);
    }
    if (kill_after_us > 0) {
        usleep((useconds_t)kill_after_us);
        kill(pid, SIGKILL);
    }
    int status = 0;
    waitpid(pid, &status, 0);
    *appended_out = *appended;
    munmap((void *)appended, sizeof(long));
    if (!WIFSIGNALED(status) || WTERMSIG(status) != SIGKILL) {
        return 0;
    }
    fc_recover(dir);
    *recovered_out = drain(dir, ordered_out);
    return count(dir, ".seg") == 0 ? 1 : 0;
}

static int test_a_killed_writer_loses_no_event(void) {
    for (int run = 0; run < 5; run++) {
        long appended = 0;
        long recovered = -1;
        int ordered = 0;
        CHECK(kill_run(3000, 0, &appended, &recovered, &ordered), "run %d: child not killed, or segments left", run);
        CHECK(appended == 3000, "run %d: appended %ld", run, appended);
        CHECK(recovered == appended, "run %d: appended %ld, recovered %ld", run, appended, recovered);
        CHECK(ordered, "run %d: recovered out of order or with a partial line", run);
    }
    return 0;
}

static int test_a_writer_killed_mid_append_leaves_no_partial_event(void) {
    srand((unsigned)time(NULL));
    for (int run = 0; run < 10; run++) {
        long appended = 0;
        long recovered = -1;
        int ordered = 0;
        long after = 2000 + rand() % 20000;
        CHECK(kill_run(200000, after, &appended, &recovered, &ordered), "run %d: child not killed", run);
        /* The event being copied at the kill may or may not have been published. */
        CHECK(recovered == appended || recovered == appended + 1, "run %d: appended %ld, recovered %ld", run,
              appended, recovered);
        CHECK(ordered, "run %d: recovered out of order or with a partial line", run);
    }
    return 0;
}

static int test_recovery_is_idempotent_and_drops_garbage(void) {
    char dir[512];
    new_dir(dir, sizeof(dir), scratch);
    long appended = 0;
    long recovered = 0;
    int ordered = 0;
    /* A segment left by a dead process... */
    pid_t pid = fork();
    if (pid == 0) {
        fc_store *store = fc_open(dir, 65536, 60000);
        append_events(store, 0, 50, 10);
        raise(SIGKILL);
        _exit(4);
    }
    int status;
    waitpid(pid, &status, 0);
    /* ...and a file whose creator died before writing the header. */
    char garbage[1024];
    snprintf(garbage, sizeof(garbage), "%s/seg-dead.seg", dir);
    close(open(garbage, O_CREAT | O_WRONLY, 0600));
    CHECK(fc_recover(dir) == 1, "one segment recovered");
    CHECK(fc_recover(dir) == 0, "nothing left to recover");
    CHECK(count(dir, ".seg") == 0, "segments left");
    recovered = drain(dir, &ordered);
    (void)appended;
    CHECK(recovered == 50 && ordered, "recovered %ld", recovered);
    return 0;
}

/*
 * A full disk: nothing may crash (a mapped page without a disk block raises
 * SIGBUS), events are dropped and counted, and appends resume once space is
 * back. Runs in a child so that a SIGBUS fails the test instead of the runner.
 */
static int test_a_full_disk_drops_events_without_crashing(const char *small_fs) {
    if (small_fs == NULL) {
        printf("  skip a_full_disk_drops_events_without_crashing (no small file system given)\n");
        return 2;
    }
    char dir[512];
    new_dir(dir, sizeof(dir), small_fs);
    mkdir(dir, 0700);
    char filler[1024];
    snprintf(filler, sizeof(filler), "%s/filler", dir);
    pid_t pid = fork();
    if (pid == 0) {
        /* Fill the file system, leaving less than a segment. */
        fill(filler);
        fc_store *store = fc_open(dir, 1 << 20, 60000);
        char buf[4096];
        long ok = 0;
        long dropped_results = 0;
        for (long i = 0; i < 2000; i++) {
            size_t n = event(buf, sizeof(buf), i, 1000);
            fc_result r = fc_append(store, buf, n);
            if (r == FC_OK) {
                ok++;
            } else if (r == FC_NO_SPACE) {
                dropped_results++;
            }
        }
        if (ok != 0 || dropped_results != 2000 || fc_dropped(store) != 2000) {
            fprintf(stderr, "    full disk: ok=%ld dropped=%ld counted=%llu\n", ok, dropped_results,
                    (unsigned long long)fc_dropped(store));
            _exit(5);
        }
        /* Space comes back: appends resume after the retry delay. */
        unlink(filler);
        sleep_ms(1100);
        if (fc_append(store, "e0-", 3) != FC_OK) {
            _exit(6);
        }
        fc_seal(store, 0);
        fc_close(store, 1);
        _exit(0);
    }
    int status = 0;
    waitpid(pid, &status, 0);
    unlink(filler);
    CHECK(!WIFSIGNALED(status), "killed by signal %d", WTERMSIG(status));
    CHECK(WIFEXITED(status) && WEXITSTATUS(status) == 0, "exit %d", WEXITSTATUS(status));
    int ordered;
    CHECK(drain(dir, &ordered) == 1 && ordered, "the event written after space came back");
    return 0;
}

/* Fills the file system holding `path` to the last byte. */
static void fill(const char *path) {
    int fd = open(path, O_CREAT | O_WRONLY | O_TRUNC, 0600);
    static char block[65536];
    size_t sizes[] = {sizeof(block), 4096, 1};
    for (int i = 0; i < 3; i++) {
        while (write(fd, block, sizes[i]) > 0) {
        }
    }
    close(fd);
}

/*
 * A seal that fails on a full disk must not let a newer segment be sealed
 * first: the newer batch would be uploaded before the older one.
 */
static int test_a_failed_seal_keeps_the_write_order(const char *small_fs) {
    if (small_fs == NULL) {
        printf("  skip a_failed_seal_keeps_the_write_order (no small file system given)\n");
        return 2;
    }
    char dir[512];
    new_dir(dir, sizeof(dir), small_fs);
    char filler[1024];
    snprintf(filler, sizeof(filler), "%s-filler", dir);
    fc_store *store = fc_open(dir, 8192, 60000);
    CHECK(append_events(store, 0, 30, 100), "append");
    sleep_ms(50); /* the spare is preallocated */
    fill(filler);
    CHECK(fc_seal(store, 0) != 0, "a seal on a full disk fails");
    CHECK(append_events(store, 30, 60, 100), "appends go on into the preallocated spare");
    CHECK(fc_seal(store, 0) != 0, "still full");
    CHECK(count(dir, ".ndjson") == 0, "nothing sealed out of order");
    unlink(filler);
    CHECK(fc_seal(store, 0) == 0, "space is back");
    int ordered;
    long lines = drain(dir, &ordered);
    CHECK(lines == 60 && ordered, "lines=%ld ordered=%d", lines, ordered);
    fc_close(store, 1);
    return 0;
}

/*
 * Segments left by dead processes are sealed oldest first, whatever order the
 * directory lists them in, and none after one that cannot be sealed: a newer
 * batch must never be there before an older one.
 */
static int test_recovery_seals_the_oldest_first_and_stops_at_a_failure(void) {
    char dir[512];
    new_dir(dir, sizeof(dir), scratch);
    mkdir(dir, 0700);
    /* Names sort, and are created, newest first. */
    const char *names[] = {"seg-a.seg", "seg-b.seg", "seg-c.seg", "seg-d.seg", "seg-e.seg"};
    for (int i = 0; i < 5; i++) {
        long first = (4 - i) * 10;
        CHECK(dead_segment(dir, names[i], 1, 1000 + (uint64_t)(4 - i), 1, first, first + 10), "segment %d", i);
    }
    /* The oldest one cannot be sealed: a directory stands where its batch goes. */
    char blocker[1024];
    snprintf(blocker, sizeof(blocker), "%s/batch-1000-00000001-7.ndjson.tmp", dir);
    CHECK(mkdir(blocker, 0700) == 0, "blocker");
    CHECK(fc_recover(dir) == 0, "a newer segment was sealed before the oldest");
    CHECK(count(dir, ".seg") == 5 && count(dir, ".ndjson") == 0, "segments=%d batches=%d", count(dir, ".seg"),
          count(dir, ".ndjson"));
    rmdir(blocker);
    CHECK(fc_recover(dir) == 5, "every segment sealed once the oldest can be");
    int ordered;
    long lines = drain(dir, &ordered);
    CHECK(lines == 50 && ordered, "lines=%ld ordered=%d", lines, ordered);
    return 0;
}

static int test_recovery_leaves_a_segment_of_another_version(void) {
    char dir[512];
    new_dir(dir, sizeof(dir), scratch);
    mkdir(dir, 0700);
    CHECK(dead_segment(dir, "seg-v2.seg", 2, 1000, 1, 0, 10), "segment");
    CHECK(fc_recover(dir) == 0, "sealed a segment of another format version");
    CHECK(exists(dir, "seg-v2.seg") && count(dir, ".ndjson") == 0, "segment changed");
    return 0;
}

/*
 * A segment's age and the delay after a failed preallocation are measured on
 * a clock the user cannot set: moving the wall clock forward must not age a
 * segment, and moving it back must not hold writes back.
 */
static int test_a_wall_clock_change_does_not_age_a_segment(void) {
    char dir[512];
    new_dir(dir, sizeof(dir), scratch);
    fc_store *store = fc_open(dir, 65536, 60000);
    CHECK(append_events(store, 0, 5, 10), "append");
    fc_test_wall_clock_shift_ms = 2 * 3600 * 1000;
    int forward = fc_seal(store, 1) == 0 && count(dir, ".ndjson") == 0;
    fc_test_wall_clock_shift_ms = -2 * 3600 * 1000;
    int back = append_events(store, 5, 10, 10) && fc_seal(store, 1) == 0 && count(dir, ".ndjson") == 0;
    fc_test_wall_clock_shift_ms = 0;
    CHECK(forward, "the wall clock moved forward and sealed a fresh segment");
    CHECK(back, "the wall clock moved back and sealed a fresh segment");
    CHECK(fc_seal(store, 0) == 0, "seal");
    int ordered;
    CHECK(drain(dir, &ordered) == 10 && ordered && count(dir, ".ndjson") == 1, "one batch of 10");
    fc_close(store, 1);
    return 0;
}

static int test_a_wall_clock_set_back_does_not_hold_writes_after_a_full_disk(const char *small_fs) {
    if (small_fs == NULL) {
        printf("  skip a_wall_clock_set_back_does_not_hold_writes_after_a_full_disk (no small file system given)\n");
        return 2;
    }
    char dir[512];
    new_dir(dir, sizeof(dir), small_fs);
    mkdir(dir, 0700);
    char filler[1024];
    snprintf(filler, sizeof(filler), "%s/filler", dir);
    pid_t pid = fork();
    if (pid == 0) {
        fill(filler);
        fc_store *store = fc_open(dir, 1 << 20, 60000);
        if (fc_append(store, "e0-", 3) != FC_NO_SPACE) {
            _exit(5);
        }
        fc_test_wall_clock_shift_ms = -3600 * 1000;
        unlink(filler);
        sleep_ms(1100);
        if (fc_append(store, "e0-", 3) != FC_OK) {
            _exit(6);
        }
        fc_close(store, 1);
        _exit(0);
    }
    int status = 0;
    waitpid(pid, &status, 0);
    unlink(filler);
    CHECK(WIFEXITED(status) && WEXITSTATUS(status) == 0, "exit %d signal %d", WEXITSTATUS(status),
          WIFSIGNALED(status) ? WTERMSIG(status) : 0);
    int ordered;
    CHECK(drain(dir, &ordered) == 1 && ordered, "the event written once space was back");
    return 0;
}

/*
 * Discarding (consent revoked, data cleared) must not depend on sealing:
 * on a full disk a seal fails, and the segment would be uploaded later.
 * A live writer's segments are not touched.
 */
static int test_discard_deletes_dead_segments_on_a_full_disk(const char *small_fs) {
    if (small_fs == NULL) {
        printf("  skip discard_deletes_dead_segments_on_a_full_disk (no small file system given)\n");
        return 2;
    }
    char dir[512];
    new_dir(dir, sizeof(dir), small_fs);
    mkdir(dir, 0700);
    char filler[1024];
    snprintf(filler, sizeof(filler), "%s-filler", dir);
    CHECK(dead_segment(dir, "seg-dead1.seg", 1, 1000, 1, 0, 10), "segment");
    CHECK(dead_segment(dir, "seg-dead2.seg", 1, 2000, 1, 10, 20), "segment");
    fc_store *store = fc_open(dir, 8192, 60000);
    CHECK(append_events(store, 0, 10, 10), "append");
    sleep_ms(50); /* the spare is preallocated */
    fill(filler);
    int discarded = fc_discard_unowned(dir);
    int dead_left = exists(dir, "seg-dead1.seg") + exists(dir, "seg-dead2.seg");
    int live_left = count(dir, ".seg");
    unlink(filler);
    CHECK(discarded == 2 && dead_left == 0, "discarded=%d, %d dead segments left", discarded, dead_left);
    CHECK(live_left == 2, "the live writer's segment and spare: %d segments", live_left);
    CHECK(fc_seal(store, 0) == 0, "seal");
    int ordered;
    CHECK(drain(dir, &ordered) == 10 && ordered, "the live writer's events are intact");
    fc_close(store, 1);
    return 0;
}

static int test_a_size_that_would_overflow_is_too_large(void) {
    char dir[512];
    new_dir(dir, sizeof(dir), scratch);
    fc_store *store = fc_open(dir, 1024, 60000);
    CHECK(fc_append(store, "e0-", 3) == FC_OK, "append");
    fc_result r = FC_OK;
    CHECK(fc_reserve(store, (size_t)-1, &r) == NULL && r == FC_TOO_LARGE, "n + 1 wrapped around");
    CHECK(fc_reserve(store, (size_t)-2, &r) == NULL && r == FC_TOO_LARGE, "len + n + 1 wrapped around");
    fc_close(store, 1);
    return 0;
}

/*
 * Appends events with seals slowed down until the `segments`th segment is begun;
 * returns the longest single append in *longest_ms.
 */
static int fill_with_slow_seals(fc_store *store, int segments, long *longest_ms) {
    char buf[4096];
    *longest_ms = 0;
    fc_test_seal_delay_ms = SLOW_SEAL_MS;
    /* A 4 KB segment holds 13 of these events (304 or 305 bytes with the newline). */
    for (long i = 0; i < 13L * (segments - 1) + 1; i++) {
        size_t n = event(buf, sizeof(buf), i, 300);
        struct timespec start;
        clock_gettime(CLOCK_MONOTONIC, &start);
        if (fc_append(store, buf, n) != FC_OK) {
            fc_test_seal_delay_ms = 0;
            return 0;
        }
        long took = elapsed_ms(&start);
        *longest_ms = took > *longest_ms ? took : *longest_ms;
    }
    return 1;
}

/*
 * The background thread prepares a writer's next segment between two seals,
 * not after the whole queue: on a slow disk, a writer waits for one seal at
 * most.
 */
static int test_a_writer_waits_for_one_seal_at_most(void) {
    char dir[512];
    new_dir(dir, sizeof(dir), scratch);
    fc_store *store = fc_open(dir, 4096, 60000);
    long longest = 0;
    int ok = fill_with_slow_seals(store, 6, &longest);
    fc_test_seal_delay_ms = 0;
    CHECK(ok, "append");
    CHECK(longest < SLOW_SEAL_MS * 3 / 2, "an append waited %ld ms, a seal takes %d", longest, SLOW_SEAL_MS);
    CHECK(fc_seal(store, 0) == 0, "seal");
    int ordered;
    CHECK(drain(dir, &ordered) == 13 * 5 + 1 && ordered, "every event, in order");
    fc_close(store, 1);
    return 0;
}

/*
 * Closing without a seal (a handle collected by the garbage collector) writes
 * nothing: it does not wait for the queued segments to be sealed, and leaves
 * them for fc_recover, which seals them in order.
 */
static int test_closing_without_a_seal_does_not_seal_the_queue(void) {
    char dir[512];
    new_dir(dir, sizeof(dir), scratch);
    fc_store *store = fc_open(dir, 4096, 60000);
    fc_test_hold_seals = 1;
    int ok = append_events(store, 0, 13 * 4 + 1, 300); /* four segments queued, a fifth begun */
    fc_test_seal_delay_ms = SLOW_SEAL_MS;
    fc_test_hold_seals = 0;
    struct timespec start;
    clock_gettime(CLOCK_MONOTONIC, &start);
    fc_close(store, 0);
    long took = elapsed_ms(&start);
    fc_test_seal_delay_ms = 0;
    CHECK(ok, "append");
    CHECK(took < SLOW_SEAL_MS, "close took %ld ms, a seal takes %d", took, SLOW_SEAL_MS);
    CHECK(count(dir, ".seg") == 5 && count(dir, ".ndjson") == 0, "segments=%d batches=%d", count(dir, ".seg"),
          count(dir, ".ndjson"));
    CHECK(fc_recover(dir) == 5, "the queued segments and the current one are recovered");
    int ordered;
    long lines = drain(dir, &ordered);
    CHECK(lines == 13 * 4 + 1 && ordered, "lines=%ld ordered=%d", lines, ordered);
    return 0;
}

/*
 * Batch names come from one sequence for the whole process: a store opened
 * right after another one closed, in the same millisecond, still names its
 * batches after the other's.
 */
static int test_batches_of_stores_opened_one_after_another_keep_the_write_order(void) {
    char dir[512];
    new_dir(dir, sizeof(dir), scratch);
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    fc_test_wall_clock_fixed_ms = (uint64_t)ts.tv_sec * 1000u + (uint64_t)ts.tv_nsec / 1000000u;
    int ok = 1;
    for (long run = 0; run < 20 && ok; run++) {
        fc_store *store = fc_open(dir, 4096, 60000);
        ok = store != NULL && append_events(store, run * 3, run * 3 + 3, 10);
        if (store != NULL) {
            fc_close(store, 1);
        }
    }
    fc_test_wall_clock_fixed_ms = 0;
    CHECK(ok, "append");
    int ordered;
    long lines = drain(dir, &ordered);
    CHECK(lines == 60 && ordered, "lines=%ld ordered=%d", lines, ordered);
    return 0;
}

/*
 * On a full disk the segment being written is filled rather than rolled for
 * its age: rolling it would leave the next event without a segment, while
 * the one it leaves is nearly empty.
 */
static int test_a_full_disk_fills_the_segment_instead_of_rolling_it_by_age(const char *small_fs) {
    if (small_fs == NULL) {
        printf("  skip a_full_disk_fills_the_segment_instead_of_rolling_it_by_age (no small file system given)\n");
        return 2;
    }
    char dir[512];
    new_dir(dir, sizeof(dir), small_fs);
    mkdir(dir, 0700);
    char filler[1024];
    snprintf(filler, sizeof(filler), "%s/filler", dir);
    pid_t pid = fork();
    if (pid == 0) {
        fc_store *store = fc_open(dir, 512 * 1024, 5);
        if (fc_append(store, "e0-", 3) != FC_OK) {
            _exit(5);
        }
        sleep_ms(50); /* the spare is preallocated */
        fill(filler);
        char buf[4096];
        long ok = 1;
        for (long i = 1; i <= 300; i++) {
            size_t n = event(buf, sizeof(buf), i, 1000);
            ok += fc_append(store, buf, n) == FC_OK;
            sleep_ms(1);
        }
        if (ok != 301) {
            fprintf(stderr, "    stored %ld of 301 events, %llu dropped\n", ok,
                    (unsigned long long)fc_dropped(store));
            _exit(6);
        }
        unlink(filler);
        if (fc_seal(store, 0) != 0) {
            _exit(7);
        }
        fc_close(store, 1);
        _exit(0);
    }
    int status = 0;
    waitpid(pid, &status, 0);
    unlink(filler);
    CHECK(WIFEXITED(status) && WEXITSTATUS(status) == 0, "exit %d signal %d", WEXITSTATUS(status),
          WIFSIGNALED(status) ? WTERMSIG(status) : 0);
    int ordered;
    long lines = drain(dir, &ordered);
    CHECK(lines == 301 && ordered, "lines=%ld ordered=%d", lines, ordered);
    return 0;
}

/*
 * Dead segments whose names sort newest first, created_ms 1000 + (count - 1 - i)
 * for the i-th name: segment i holds events e<10 * (count - 1 - i)>... .
 */
static int dead_segments_newest_first(const char *dir, int n) {
    mkdir(dir, 0700);
    for (int i = 0; i < n; i++) {
        char name[64];
        snprintf(name, sizeof(name), "seg-%02d.seg", i);
        long first = (long)(n - 1 - i) * 10;
        if (!dead_segment(dir, name, 1, 1000 + (uint64_t)(n - 1 - i), 1, first, first + 10)) {
            return 0;
        }
    }
    return 1;
}

/*
 * Recovery holds one segment open at a time: with few file descriptors left
 * it still seals every segment, oldest first, instead of the ones it could
 * open.
 */
static int test_recovery_needs_few_file_descriptors(void) {
    char dir[512];
    new_dir(dir, sizeof(dir), scratch);
    CHECK(dead_segments_newest_first(dir, 20), "segments");
    pid_t pid = fork();
    if (pid == 0) {
        for (int fd = 3; fd < 1024; fd++) {
            close(fd);
        }
        struct rlimit limit;
        getrlimit(RLIMIT_NOFILE, &limit);
        limit.rlim_cur = 3 + 4;
        if (setrlimit(RLIMIT_NOFILE, &limit) != 0) {
            _exit(5);
        }
        int recovered = fc_recover(dir);
        if (recovered != 20) {
            fprintf(stderr, "    recovered %d of 20\n", recovered);
            _exit(6);
        }
        _exit(0);
    }
    int status = 0;
    waitpid(pid, &status, 0);
    CHECK(WIFEXITED(status) && WEXITSTATUS(status) == 0, "exit %d", WEXITSTATUS(status));
    int ordered;
    long lines = drain(dir, &ordered);
    CHECK(lines == 200 && ordered, "lines=%ld ordered=%d", lines, ordered);
    return 0;
}

/*
 * A segment that cannot be opened stops the recovery: a newer one sealed
 * before it would upload first. Its age cannot be read either, so nothing is
 * sealed until it can be opened.
 */
static int test_recovery_stops_at_a_segment_it_cannot_open(void) {
    if (geteuid() == 0) {
        printf("  skip recovery_stops_at_a_segment_it_cannot_open (root opens any file)\n");
        return 2;
    }
    char dir[512];
    new_dir(dir, sizeof(dir), scratch);
    CHECK(dead_segments_newest_first(dir, 3), "segments");
    char middle[1024];
    snprintf(middle, sizeof(middle), "%s/seg-01.seg", dir);
    CHECK(chmod(middle, 0) == 0, "chmod");
    int first = fc_recover(dir);
    int segments = count(dir, ".seg");
    chmod(middle, 0600);
    CHECK(first == 0 && segments == 3, "recovered %d, %d segments left", first, segments);
    CHECK(fc_recover(dir) == 3, "every segment once it can be opened");
    int ordered;
    long lines = drain(dir, &ordered);
    CHECK(lines == 30 && ordered, "lines=%ld ordered=%d", lines, ordered);
    return 0;
}

/*
 * Two processes recovering one directory at once (the app and the upload
 * extension): the second leaves the segments to the first, so the batches
 * appear oldest first. Here the second one's seals are fast and the first
 * one's slow: were they to run side by side, the second would seal a newer
 * segment first.
 */
static int test_two_recoveries_run_one_after_the_other(void) {
    char dir[512];
    new_dir(dir, sizeof(dir), scratch);
    CHECK(dead_segments_newest_first(dir, 3), "segments");
    const char *batches[] = {"batch-1000-00000001-7.ndjson", "batch-1001-00000001-7.ndjson",
                             "batch-1002-00000001-7.ndjson"};
    pid_t slow = fork();
    if (slow == 0) {
        fc_test_seal_delay_ms = 150;
        _exit(fc_recover(dir) >= 0 ? 0 : 1);
    }
    sleep_ms(50);
    pid_t fast = fork();
    if (fast == 0) {
        fc_test_seal_delay_ms = 10;
        _exit(fc_recover(dir) >= 0 ? 0 : 1);
    }
    int out_of_order = 0;
    int running = 2;
    while (running > 0) {
        for (int k = 1; k < 3; k++) {
            for (int j = 0; j < k; j++) {
                out_of_order |= exists(dir, batches[k]) && !exists(dir, batches[j]);
            }
        }
        while (running > 0 && waitpid(-1, NULL, WNOHANG) > 0) {
            running--;
        }
        sleep_ms(2);
    }
    CHECK(!out_of_order, "a newer batch was there before an older one");
    int ordered;
    long lines = drain(dir, &ordered);
    CHECK(lines == 30 && ordered, "lines=%ld ordered=%d", lines, ordered);
    return 0;
}

/*
 * A recovery never waits for the recovery lock: its holder may be a process
 * the system has frozen, and the caller the main thread. While the lock is
 * held, a recovery returns at once and seals nothing; once it is released, the
 * next one seals every segment, oldest first. The recovery runs in a child
 * under an alarm, so that one that waits fails the test instead of hanging it.
 */
static int test_a_held_recovery_lock_is_not_waited_for(void) {
    char dir[512];
    new_dir(dir, sizeof(dir), scratch);
    CHECK(dead_segments_newest_first(dir, 3), "segments");
    char lock_path[1024];
    snprintf(lock_path, sizeof(lock_path), "%s/recover.lock", dir);
    int holder = open(lock_path, O_RDWR | O_CREAT | O_CLOEXEC, 0600);
    CHECK(holder >= 0 && flock(holder, LOCK_EX | LOCK_NB) == 0, "lock the recovery");
    struct timespec start;
    clock_gettime(CLOCK_MONOTONIC, &start);
    pid_t pid = fork();
    if (pid == 0) {
        alarm(2);
        _exit(fc_recover(dir));
    }
    int status = 0;
    waitpid(pid, &status, 0);
    long took = elapsed_ms(&start);
    int segments = count(dir, ".seg");
    close(holder); /* releases the lock */
    CHECK(WIFEXITED(status), "the recovery waited for the lock (signal %d)", WIFSIGNALED(status) ? WTERMSIG(status) : 0);
    CHECK(WEXITSTATUS(status) == 0 && segments == 3, "recovered %d, %d segments left", WEXITSTATUS(status), segments);
    CHECK(took < 1000, "took %ld ms", took);
    CHECK(fc_recover(dir) == 3, "every segment once the lock is free");
    int ordered;
    long lines = drain(dir, &ordered);
    CHECK(lines == 30 && ordered, "lines=%ld ordered=%d", lines, ordered);
    return 0;
}

/* A batch file whose write makes no progress fails the seal instead of looping forever. */
static int test_a_write_that_makes_no_progress_fails_the_seal(void) {
    char dir[512];
    new_dir(dir, sizeof(dir), scratch);
    pid_t pid = fork();
    if (pid == 0) {
        alarm(5);
        fc_store *store = fc_open(dir, 4096, 60000);
        if (!append_events(store, 0, 5, 10)) {
            _exit(5);
        }
        fc_test_write_returns_zero = 1;
        int failed = fc_seal(store, 0) != 0;
        fc_test_write_returns_zero = 0;
        if (!failed || fc_seal(store, 0) != 0) {
            _exit(6);
        }
        fc_close(store, 1);
        _exit(0);
    }
    int status = 0;
    waitpid(pid, &status, 0);
    CHECK(WIFEXITED(status) && WEXITSTATUS(status) == 0, "exit %d signal %d", WEXITSTATUS(status),
          WIFSIGNALED(status) ? WTERMSIG(status) : 0);
    int ordered;
    CHECK(drain(dir, &ordered) == 5 && ordered && count(dir, ".tmp") == 0, "every event once, in order");
    return 0;
}

typedef struct {
    const char *dir;
    fc_cancel *cancel;
    int recovered;
} cancellable_run;

static void *run_cancellable(void *arg) {
    cancellable_run *run = arg;
    run->recovered = fc_recover_cancellable(run->dir, run->cancel);
    return NULL;
}

/*
 * A recovery running on another thread is stopped by fc_cancel_set: once it
 * returns no batch file is written any more (it waits for the one segment
 * being sealed at that moment), and what was not sealed stays for the next
 * recovery, which seals it in order. Cancelled before it starts, it seals
 * nothing.
 */
static int test_a_cancelled_recovery_seals_nothing_more(void) {
    char dir[512];
    new_dir(dir, sizeof(dir), scratch);
    CHECK(dead_segments_newest_first(dir, 5), "segments");
    fc_cancel cancel;
    fc_cancel_init(&cancel);
    fc_cancel_set(&cancel);
    CHECK(fc_recover_cancellable(dir, &cancel) == 0 && count(dir, ".seg") == 5, "cancelled before it started");
    fc_cancel_destroy(&cancel);

    fc_cancel_init(&cancel);
    cancellable_run run = {dir, &cancel, -1};
    pthread_t thread;
    fc_test_seal_delay_ms = SLOW_SEAL_MS;
    CHECK(pthread_create(&thread, NULL, run_cancellable, &run) == 0, "thread");
    usleep((useconds_t)SLOW_SEAL_MS * 1500u); /* the second seal is under way */
    fc_cancel_set(&cancel);
    int batches = count(dir, ".ndjson");
    pthread_join(thread, NULL);
    fc_test_seal_delay_ms = 0;
    fc_cancel_destroy(&cancel);
    CHECK(batches == 2 && run.recovered == 2, "batches at cancel=%d recovered=%d", batches, run.recovered);
    CHECK(count(dir, ".ndjson") == 2 && count(dir, ".seg") == 3, "batches=%d segments=%d", count(dir, ".ndjson"),
          count(dir, ".seg"));
    CHECK(fc_recover(dir) == 3, "the rest is recovered later");
    int ordered;
    long lines = drain(dir, &ordered);
    CHECK(lines == 50 && ordered, "lines=%ld ordered=%d", lines, ordered);
    return 0;
}

#define RUN(test, ...)                                 \
    do {                                               \
        int r_ = test(__VA_ARGS__);                     \
        if (r_ == 2) {                                  \
        } else if (r_ == 0) {                           \
            passed++;                                  \
            printf("  ok   %s\n", &(#test)[5]);          \
        } else {                                       \
            failures++;                                \
            printf("  FAIL %s\n", &(#test)[5]);          \
        }                                              \
    } while (0)

int main(int argc, char **argv) {
    if (argc < 2) {
        fprintf(stderr, "usage: %s <scratch dir> [<dir on a small file system>]\n", argv[0]);
        return 2;
    }
    scratch = argv[1];
    signal(SIGXFSZ, SIG_IGN);
    printf("segment_store (native)\n");
    RUN(test_sealed_batches_hold_every_event_in_write_order);
    RUN(test_an_event_larger_than_a_segment_is_refused);
    RUN(test_a_segment_past_its_age_is_sealed);
    RUN(test_a_live_writers_segment_is_not_recovered);
    RUN(test_closing_without_a_seal_leaves_the_segment_for_recovery);
    RUN(test_wipe_discards_the_current_and_queued_segments);
    RUN(test_a_killed_writer_loses_no_event);
    RUN(test_a_writer_killed_mid_append_leaves_no_partial_event);
    RUN(test_recovery_is_idempotent_and_drops_garbage);
    RUN(test_a_full_disk_drops_events_without_crashing, argc > 2 ? argv[2] : NULL);
    RUN(test_a_failed_seal_keeps_the_write_order, argc > 2 ? argv[2] : NULL);
    RUN(test_recovery_seals_the_oldest_first_and_stops_at_a_failure);
    RUN(test_recovery_leaves_a_segment_of_another_version);
    RUN(test_a_wall_clock_change_does_not_age_a_segment);
    RUN(test_a_wall_clock_set_back_does_not_hold_writes_after_a_full_disk, argc > 2 ? argv[2] : NULL);
    RUN(test_discard_deletes_dead_segments_on_a_full_disk, argc > 2 ? argv[2] : NULL);
    RUN(test_a_size_that_would_overflow_is_too_large);
    RUN(test_a_writer_waits_for_one_seal_at_most);
    RUN(test_closing_without_a_seal_does_not_seal_the_queue);
    RUN(test_batches_of_stores_opened_one_after_another_keep_the_write_order);
    RUN(test_a_full_disk_fills_the_segment_instead_of_rolling_it_by_age, argc > 2 ? argv[2] : NULL);
    RUN(test_recovery_needs_few_file_descriptors);
    RUN(test_recovery_stops_at_a_segment_it_cannot_open);
    RUN(test_two_recoveries_run_one_after_the_other);
    RUN(test_a_held_recovery_lock_is_not_waited_for);
    RUN(test_a_write_that_makes_no_progress_fails_the_seal);
    RUN(test_a_cancelled_recovery_seals_nothing_more);
    printf("%d passed, %d failed (native)\n", passed, failures);
    return failures == 0 ? 0 : 1;
}
