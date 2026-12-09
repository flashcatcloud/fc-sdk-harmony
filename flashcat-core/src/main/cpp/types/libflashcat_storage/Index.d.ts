/**
 * Event storage on memory-mapped segment files (src/main/cpp/segment_store.h).
 * Internal to @flashcatcloud/core.
 */

/** Opens a segment store on dir; null on bad arguments (a capacity, age or dir out of range) or when its background thread cannot be started. Release it with close. */
export const fcOpen: (dir: string, capacityBytes: number, maxAgeMs: number) => Object | null;
/** Appends the event's UTF-8 bytes and a newline: 0 ok, 1 too large, 2 no disk space (dropped), 3 invalid. */
export const fcAppend: (store: Object, line: string) => number;
/** Seals the segment being written (with expiredOnly, only once it is past its age); false when a batch file could not be written. */
export const fcSeal: (store: Object, expiredOnly: boolean) => boolean;
/** Discards the events not sealed yet. */
export const fcWipe: (store: Object) => void;
/** Events dropped because no segment could be preallocated. */
export const fcDropped: (store: Object) => number;
/** Seals the segment being written and releases the store and its locks; the handle is inert afterwards. */
export const fcClose: (store: Object) => void;
/** Seals the segments in dir that no live process holds; returns how many batch files were written. */
export const fcRecover: (dir: string) => number;
/** Deletes the segments in dir that no live process holds, without sealing them; returns how many were deleted. */
export const fcDiscard: (dir: string) => number;
/**
 * Runs fcRecover(dir) on a worker thread, then calls onDone(recovered) on the calling thread (-1: another
 * recovery kept the lock, nothing was recovered). A handle for
 * fcRecoverCancel, or null when the run could not be started (onDone is then never called).
 */
export const fcRecoverStart: (dir: string, onDone: (recovered: number) => void) => Object | null;
/** From now on the run started with fcRecoverStart seals nothing more; waits only for a segment being sealed. */
export const fcRecoverCancel: (recovery: Object) => void;
