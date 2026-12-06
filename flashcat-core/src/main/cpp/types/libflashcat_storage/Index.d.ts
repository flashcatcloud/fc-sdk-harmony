/**
 * Event storage on memory-mapped segment files (src/main/cpp/segment_store.h).
 * Internal to @flashcatcloud/core.
 */

/** Opens a segment store on dir; null when its background thread cannot be started. Release it with close. */
export const open: (dir: string, capacityBytes: number, maxAgeMs: number) => Object | null;
/** Appends the event's UTF-8 bytes and a newline: 0 ok, 1 too large, 2 no disk space (dropped), 3 invalid. */
export const append: (store: Object, line: string) => number;
/** Seals the segment being written (with expiredOnly, only once it is past its age); false when a batch file could not be written. */
export const seal: (store: Object, expiredOnly: boolean) => boolean;
/** Discards the events not sealed yet. */
export const wipe: (store: Object) => void;
/** Events dropped because no segment could be preallocated. */
export const dropped: (store: Object) => number;
/** Seals the segment being written and releases the store and its locks; the handle is inert afterwards. */
export const close: (store: Object) => void;
/** Seals the segments in dir that no live process holds; returns how many batch files were written. */
export const recover: (dir: string) => number;
