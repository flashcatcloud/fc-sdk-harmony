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
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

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
    printf("%d passed, %d failed (native)\n", passed, failures);
    return failures == 0 ? 0 : 1;
}
