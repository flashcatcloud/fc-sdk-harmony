/*
 * Event storage on memory-mapped segment files.
 *
 * An event is appended by copying its bytes into a MAP_SHARED mapping of a
 * segment file. The copied bytes belong to the page cache from then on, so a
 * process that is killed right after an append loses nothing; only a kernel
 * crash or power loss can (there is no fsync).
 *
 * A segment is a fixed-size file: a 64-byte header, then newline-terminated
 * event lines. The header's `len` is published after the copy, so a copy cut
 * short by a kill is never part of the segment. Segments are preallocated
 * (posix_fallocate) by a background thread before they are mapped: a page of
 * a mapping without a disk block behind it raises SIGBUS when the disk is
 * full, a preallocated one cannot. When no segment can be preallocated, an
 * append drops its event and counts it.
 *
 * A segment is sealed when it is full, older than the batch window, or on
 * request: its lines are written to `batch-<createdMs>-<seq>-<rand>.ndjson`
 * (to a temporary name first, then renamed) and the segment file is deleted.
 * Those batch files are what the uploader reads. Seals complete in the order
 * the segments were filled, and a segment is not sealed before an older one
 * that failed to, so batch names sort in write order. Names are taken from
 * one sequence for every store of the process: they never go back in time,
 * even when the clock does, nor between a store closed and the next one
 * opened. Between processes they follow the wall clock only.
 *
 * A process holds an exclusive flock on every segment it owns. A segment that
 * can be locked has no live owner (its process died, or its seal failed) and
 * is sealed by fc_recover, from any process.
 */
#ifndef FLASHCAT_SEGMENT_STORE_H
#define FLASHCAT_SEGMENT_STORE_H

#include <pthread.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define FC_HEADER_BYTES 64u

typedef enum {
    FC_OK = 0,
    FC_TOO_LARGE = 1, /* the event alone does not fit in a segment */
    FC_NO_SPACE = 2,  /* no segment could be preallocated: the event was dropped */
    FC_INVALID = 3   /* binding only: not a store handle, or the event is not a string */
} fc_result;

typedef struct fc_store fc_store;

/*
 * Opens a writer on `dir` (created when missing). `capacity` is the payload
 * size of a segment in bytes, `max_age_ms` the age after which the segment
 * being written is sealed. Starts the background thread, which preallocates
 * the first segment. NULL when the thread cannot be started.
 */
fc_store *fc_open(const char *dir, uint32_t capacity, uint64_t max_age_ms);

/*
 * Room for an event of `n` bytes: a pointer to at least n + 1 writable bytes
 * in the current segment. Seals the current segment first when the event
 * does not fit in it, or when the segment is past its age and the next one
 * is ready (on a full disk a segment is filled rather than rolled by age). The bytes count only
 * after fc_commit. On failure *result says why and NULL is returned.
 */
char *fc_reserve(fc_store *store, size_t n, fc_result *result);

/* Ends the event reserved with fc_reserve: writes '\n' after its n bytes and publishes them. */
void fc_commit(fc_store *store, size_t n);

/* fc_reserve + copy + fc_commit. */
fc_result fc_append(fc_store *store, const char *data, size_t n);

/*
 * Seals the current segment, and every segment waiting to be sealed before
 * it, on the calling thread: their batch files exist when this returns. With
 * `expired_only`, only a current segment past its age is sealed, and only
 * when the next one is ready (otherwise only a seal that failed earlier is
 * retried). Returns 0, or the errno of a
 * seal that failed: that segment and the ones after it stay queued, in order,
 * for the next request.
 */
int fc_seal(fc_store *store, int expired_only);

/* Discards the current segment and those waiting to be sealed; no batch file is written for them. */
void fc_wipe(fc_store *store);

/* Events dropped because no segment could be preallocated. */
uint64_t fc_dropped(const fc_store *store);

/*
 * Stops the background thread, unlocks the segments and frees the store. With
 * `seal`, the current segment is sealed first (fc_seal). Without, nothing is
 * written: at most a seal already in progress is waited for. What is not
 * sealed stays on disk, unlocked, for fc_recover.
 */
void fc_close(fc_store *store, int seal);

/*
 * Seals the segments in `dir` that no process owns (see above), oldest first,
 * one at a time; after one that cannot be opened, read or sealed the newer
 * ones are left for the next call. Holds a lock on `dir`/recover.lock
 * meanwhile, so that recoveries in two processes run one after the other;
 * never waits for it: while another process holds it, returns 0 at once and
 * leaves every orphan for a later call.
 * Returns the number of batch files written. Never touches a segment a live
 * process holds, nor one written by another format version.
 */
int fc_recover(const char *dir);

/*
 * Lets a thread stop a recovery running on another one (fc_recover_cancellable).
 * Initialize with fc_cancel_init, release with fc_cancel_destroy.
 */
typedef struct {
    pthread_mutex_t mu; /* held by the recovery while it seals a segment */
    int cancelled;      /* atomic */
} fc_cancel;

void fc_cancel_init(fc_cancel *cancel);
void fc_cancel_destroy(fc_cancel *cancel);

/*
 * Stops the recovery: once this returns, it seals nothing more. Waits for the
 * one segment it may be sealing at that moment, nothing else.
 */
void fc_cancel_set(fc_cancel *cancel);

/*
 * fc_recover, which seals nothing more once `cancel` is set (it may be NULL):
 * what it has not sealed by then stays on disk. Returns -1 instead of 0 when
 * another recovery holds the lock.
 */
int fc_recover_cancellable(const char *dir, fc_cancel *cancel);

/*
 * Deletes the segments in `dir` that no process owns, without reading them:
 * writes nothing, so it works on a full disk. Returns how many were deleted.
 */
int fc_discard_unowned(const char *dir);

#ifdef __cplusplus
}
#endif

#endif
