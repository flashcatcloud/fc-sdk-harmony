import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import storage from 'libflashcat_storage.so';
import { FlashcatLog } from '../FlashcatLog';
import { BatchSize } from '../../config/Batching';

// A batch (and a segment) holds at most this many UTF-8 bytes of event lines.
const MAX_BATCH_BYTES: number = 512 * 1024;
// Fallback for direct construction only; every production caller passes
// Configuration.batchSize. Kept equal to the configured default so an omitted
// argument cannot silently change behaviour.
const DEFAULT_BATCH_AGE_MS: number = BatchSize.MEDIUM;
export const MAX_TOTAL_BYTES: number = 4 * 1024 * 1024;  // disk quota per feature (oldest-evicted)
// File-count quota per feature: a sanity bound only. The byte quota is the one
// that binds — at 200 a device offline for half an hour hit the count with
// <1 MB on disk and started discarding its oldest events.
const MAX_BATCH_COUNT: number = 1000;
// How often a drain looks for orphaned claims and for segments left by a
// process that died (claims are recoverable only after UPLOADING_RECOVERY_AGE_MS
// anyway).
const SWEEP_INTERVAL_MS: number = 60 * 1000;
// Batches older than this are deleted instead of uploaded: the intake discards
// events older than 24 h per-event (isDateOK) while still returning 2xx, so
// uploading them is silent loss plus wasted traffic. Kept below 24 h for margin.
const MAX_BATCH_RETENTION_MS: number = 23 * 60 * 60 * 1000;
// A single event may not exceed one batch — an oversized event would produce an
// undeliverable batch (intake body cap) that then gets DROPped whole.
// Counted with its newline.
export const MAX_EVENT_BYTES: number = MAX_BATCH_BYTES;
const BATCH_PREFIX: string = 'batch-';
const BATCH_SUFFIX: string = '.ndjson';
const UPLOADING_SUFFIX: string = '.uploading';
// A batch being written by a seal, renamed to its final name once complete.
const TMP_SUFFIX: string = '.tmp';
const UPLOADING_RECOVERY_AGE_MS: number = 10 * 60 * 1000;
const PENDING_DIR: string = 'pending';
// The single pre-consent file earlier versions appended to; migrated before the
// pending batches, which are newer.
const LEGACY_PENDING_FILE: string = 'pending.ndjson';
// Created in a directory by the native recovery (FC_RECOVER_LOCK, segment_store.c).
const RECOVER_LOCK_FILE: string = 'recover.lock';
// Without a cap an app that stays PENDING keeps pre-consent data without limit
// (keep-alive alone is ~240 KB/h). Past it the oldest pending batches go.
export const MAX_PENDING_BYTES: number = 4 * 1024 * 1024;
// Runs of the pending directory's recovery that find its lock kept before the
// recovery is given up on, each having waited for it ~200 ms (FC_LOCK_RETRIES,
// napi_init.c). A process frozen while it recovers keeps it for as long as it
// is frozen; uploads and the migration wait for the recovery meanwhile.
const PENDING_RECOVERY_ATTEMPTS: number = 3;

export interface Batch {
  batchId: string;   // the file name
  originalBatchId?: string;
  data: string;      // NDJSON payload (one event per line)
  eventCount: number;
}

/** What libflashcat_storage's append returns (fc_result). */
enum AppendResult {
  OK = 0,
  TOO_LARGE = 1,
  NO_SPACE = 2,
  INVALID = 3
}

export interface UploadPersistence {
  /**
   * The recovery of dead processes' segments a drain has to let finish before
   * it claims anything, or null when there is none. Starts the periodic one
   * when it is due.
   */
  recovery(): Promise<void> | null;
  readNextBatch(): Batch | null;
  deleteBatch(batchId: string): void;
  restoreBatch(batch: Batch): void;
}

/** One run of the native recovery of a directory, on a worker thread (fcRecoverStart). */
class Recovery {
  handle: Object | null = null;
  readonly done: Promise<void>;
  private settle: () => void = () => {};

  constructor() {
    this.done = new Promise<void>((resolve: () => void) => {
      this.settle = resolve;
    });
  }

  finish(): void {
    this.handle = null;
    this.settle();
  }

  /** It seals nothing more once this returns (waits for a segment being sealed at most); done still settles. */
  cancel(): void {
    if (this.handle !== null) {
      storage.fcRecoverCancel(this.handle);
    }
  }
}

/**
 * Disk-backed event batching, per feature.
 *
 * Events are appended to memory-mapped segment files by libflashcat_storage
 * (see segment_store.h): a write is a copy into the page cache, so an event is
 * on its way to disk when write returns, and a process killed right after it
 * loses nothing. A segment holds one batch; it is sealed — written out as a
 * `batch-<createdMs>-<seq>-<rand>.ndjson` file — when full, when older than the
 * batch window, or on demand (rollActive, a force-rolled write). Only sealed
 * batches are visible to the drain. A force-rolled write (an error) does not
 * seal on the caller's thread: it asks the next drain, which the writer
 * triggers right away, to seal the segment first, so a burst of them shares
 * one batch.
 *
 * Segments left by a process that died are sealed by a recovery that runs on
 * a native worker thread, never on the caller's: one starts when an instance
 * is constructed (for the pre-consent directory: when its store is opened or
 * its data is about to migrate), and once a minute from the drain. A drain
 * claims nothing while one is running, and the pre-consent data migrates only
 * after its directory's recovery, so a dead process's events still go first.
 * A segment its process still holds is never touched. Construction does no
 * file-system work on the calling thread.
 *
 * Upload order: the intake keeps the last view update to ARRIVE, so batches
 * must be uploaded in the order their events were written. Segments are sealed
 * in the order they were filled and batch names sort in that order, so a
 * process claims batches by name. That orders the claims of one drainer only:
 * the main process and the upload extension can claim consecutive batches and
 * upload them concurrently, so arrival order across them is not guaranteed.
 *
 * PENDING (pre-consent) events go to a second segment store under `pending/`,
 * migrated into the main one on GRANTED or wiped on NOT_GRANTED. A disk quota
 * evicts the oldest batches. Mirrors Android's FilePersistenceStrategy +
 * consent dirs.
 */
export class FilePersistenceStrategy implements UploadPersistence {
  // The missing native library is reported once per process, not per feature.
  private static nativeLibraryReported: boolean = false;

  /**
   * Whether libflashcat_storage.so was loaded. When the HAP leaves it out (an
   * ABI filter, a packaging rule) the import is undefined and every storage
   * call would throw: callers check this first and start nothing. The first
   * miss is logged whatever the log level, since the SDK then records nothing.
   */
  static nativeLibraryLoaded(): boolean {
    if (storage !== undefined && storage !== null && typeof storage.fcOpen === 'function') {
      return true;
    }
    if (!FilePersistenceStrategy.nativeLibraryReported) {
      FilePersistenceStrategy.nativeLibraryReported = true;
      FlashcatLog.usage('the native storage library libflashcat_storage.so could not be loaded: the SDK records ' +
        'nothing. It ships inside @flashcatcloud/core for arm64-v8a and x86_64; check that the app packages it ' +
        'for the device\'s ABI (the HAP\'s ABI filters in build-profile.json5).');
    }
    return false;
  }

  private readonly rootDir: string;
  private readonly pendingDir: string;
  /** Roll window for the segment being written; see Configuration.batchSize. */
  private readonly batchAgeMs: number;
  // The native segment stores, opened by the first write: the upload extension
  // only drains, and must not hold segments of its own. The pending one is
  // closed once consent is decided, which releases its segment locks.
  private writer: Object | null = null;
  private pendingWriter: Object | null = null;
  // Set by close() (SDK stop): writes are refused from then on, and no store
  // is opened again — a writer the host kept would otherwise hold segments
  // and a background thread that nothing releases.
  private closed: boolean = false;
  // A store could not be opened: not tried again before the next drain or
  // flush, instead of on every event.
  private openFailed: boolean = false;
  // A force-rolled event was written: the next drain seals the segment first.
  private rollDue: boolean = false;
  // Quota accounting without a stat per batch per drain: bytes per batch file
  // (plain or claimed), kept across drains and reconciled with each listing.
  private sizes: Map<string, number> = new Map<string, number>();
  // When the last recovery of rootDir started; 0 until the first drain has
  // restored the claims a killed upload left.
  private sweptMs: number = 0;
  // Recoveries in flight, of rootDir and of pendingDir.
  private recovering: Recovery | null = null;
  private pendingRecovering: Recovery | null = null;
  // A recovery of pendingDir has completed, or was given up on, in this instance.
  private pendingRecovered: boolean = false;
  // Runs of the pending directory's recovery under way so far.
  private pendingAttempts: number = 0;
  // GRANTED, and the pre-consent data waits for its recovery before it
  // migrates: until then events are written after it, to the pending store.
  private migrationDue: boolean = false;
  // Characters written since the quota was last enforced. Writes enforce it
  // once per segment's worth: the drain alone does not while uploads back off
  // or the device is offline, and batches would pile up past the quota.
  private writtenSinceQuota: number = 0;
  private pendingWrittenSinceTrim: number = 0;

  constructor(context: common.Context, featureName: string, batchAgeMs: number = DEFAULT_BATCH_AGE_MS) {
    this.batchAgeMs = batchAgeMs;
    const filesDir: string = context.filesDir;
    this.rootDir = `${filesDir}/flashcat/${featureName}`;
    this.pendingDir = `${this.rootDir}/${PENDING_DIR}`;
    FlashcatLog.d(`persistence[${featureName}]: filesDir=${filesDir} rootDir=${this.rootDir}`);
    // Nothing is read here: construction runs on the host's main thread when a
    // feature is enabled. Segments a killed process left are sealed on a worker
    // thread, starting now, whatever the consent and however soon this process
    // dies after it; the drain waits for that before it claims anything. A
    // recovered segment keeps the name its process gave it, older than any
    // batch of this one, so it still uploads first. Stale claims and the quota
    // bookkeeping are left to the first drain. The stores create their
    // directory when they are opened.
    this.recovering = this.recoverInBackground(this.rootDir, false);
  }

  /**
   * Starts a recovery of the main or the pending directory on a worker thread.
   * When it is done, on this thread: what it sealed is brought within its
   * quota, and pre-consent data waiting for it migrates. Null when it could
   * not be started (then nothing waits for it; the next one is a minute away,
   * or the next migration).
   */
  private recoverInBackground(dir: string, pending: boolean): Recovery | null {
    const recovery: Recovery = new Recovery();
    let handle: Object | null = null;
    try {
      handle = storage.fcRecoverStart(dir, (recovered: number) => {
        recovery.finish();
        try {
          this.recovered(recovery, pending, recovered);
        } catch (e) {
          FlashcatLog.e(`persist: after recovery: ${e instanceof Error ? e.message : 'error'}`);
        }
      });
    } catch (_e) {
      handle = null;
    }
    if (handle === null) {
      FlashcatLog.e(`persist: cannot start the recovery of ${dir}`);
      return null;
    }
    recovery.handle = handle;
    return recovery;
  }

  private recovered(recovery: Recovery, pending: boolean, sealed: number): void {
    if (pending) {
      if (this.pendingRecovering !== recovery) {
        return; // cancelled by a wipe or close
      }
      this.pendingRecovering = null;
      if (sealed < 0 && this.pendingAttempts < PENDING_RECOVERY_ATTEMPTS) {
        // Another recovery of it kept the lock: usually one of this process
        // that is ending (a cancelled one). Look again rather than migrate
        // past segments not sealed yet.
        this.pendingAttempts += 1;
        this.pendingRecovering = this.recoverInBackground(this.pendingDir, true);
        if (this.pendingRecovering !== null) {
          return;
        }
      }
      if (sealed < 0) {
        // Still kept (another process holds it, frozen mid-recovery), or no
        // run could be started: given up on, as a recovery of rootDir is.
        // What it would have sealed stays in the directory, which is then
        // not removed, for the next launch; uploads and the migration go on.
        FlashcatLog.e(`persist: the recovery of ${this.pendingDir} is left for the next launch`);
      }
      this.pendingRecovered = true;
      if (this.migrationDue) {
        this.migratePending();
      } else if (sealed > 0) {
        this.trimPending();
      }
    } else if (this.recovering === recovery) {
      this.recovering = null;
      if (sealed > 0) {
        this.listWithinQuota();
      }
    }
  }

  /** Stops the recoveries in flight: once this returns they seal nothing more. */
  private cancelRecovery(pending: boolean): void {
    const recovery: Recovery | null = pending ? this.pendingRecovering : this.recovering;
    if (pending) {
      this.pendingRecovering = null;
    } else {
      this.recovering = null;
    }
    recovery?.cancel();
  }

  recovery(): Promise<void> | null {
    if (this.recovering === null && !this.closed) {
      const now: number = Date.now();
      if (this.sweptMs === 0) {
        // First drain: the constructor's recovery is done. Claims an upload
        // killed in flight left are restored before anything is claimed.
        this.sweptMs = now;
        this.restoreUploadingBatches();
      } else if (now - this.sweptMs >= SWEEP_INTERVAL_MS) {
        // Then once a minute: segments of a process that died since (a main
        // process, seen from the upload extension), and claims gone stale.
        this.sweptMs = now;
        this.restoreUploadingBatches();
        this.recovering = this.recoverInBackground(this.rootDir, false);
      }
    }
    // Pre-consent data waiting for its recovery to migrate goes before what
    // this process has written since: a drain waits for that one too.
    const pending: Promise<void> | null = this.pendingRecovering !== null ? this.pendingRecovering.done : null;
    if (this.recovering === null) {
      return pending;
    }
    return pending === null ? this.recovering.done : Promise.all([this.recovering.done, pending]).then(() => {});
  }

  // ---- main (granted) writes ----

  /**
   * Append one serialized event (without its newline). True when it is in a
   * segment, which survives the process being killed. When forceRoll, the
   * next drain seals the segment before it reads, so the event is drainable on
   * the next scheduler tick (used for error/crash events). The seal is left to
   * that drain, off this call: the events of a burst share one batch. False
   * after close().
   */
  write(serializedEvent: string, forceRoll: boolean = false): boolean {
    if (this.migrationDue) {
      // After the pre-consent data, which migrates once it is recovered; this
      // event then migrates with it.
      return this.writePending(serializedEvent);
    }
    const writer: Object | null = this.openWriter();
    if (writer === null || !FilePersistenceStrategy.appended(writer, serializedEvent, 'persist.write')) {
      return false;
    }
    if (forceRoll) {
      this.rollDue = true;
    }
    this.writtenSinceQuota += serializedEvent.length + 1;
    if (this.writtenSinceQuota >= MAX_BATCH_BYTES) {
      this.writtenSinceQuota = 0;
      this.listWithinQuota();
    }
    return true;
  }

  /** Seal the segment being written so its events become drainable (background/stop/flush). */
  rollActive(): void {
    this.openFailed = false;
    this.rollDue = false;
    if (this.writer !== null) {
      storage.fcSeal(this.writer, false);
    }
  }

  /**
   * SDK stop: seal what was written and release both native stores — their
   * background threads, spare segments and locks — so that a later instance
   * on the same directory can recover whatever could not be sealed. Writes
   * after this are refused: the stopped SDK opens no store again.
   */
  close(): void {
    this.closed = true;
    this.rollDue = false;
    this.cancelRecovery(false);
    this.cancelRecovery(true);
    if (this.writer !== null) {
      storage.fcClose(this.writer);
      this.writer = null;
    }
    if (this.pendingWriter !== null) {
      storage.fcClose(this.pendingWriter);
      this.pendingWriter = null;
    }
  }

  private openWriter(): Object | null {
    if (this.writer === null) {
      this.writer = this.openStore(this.rootDir);
    }
    return this.writer;
  }

  /** A new store on dir; null after close(), or until the next drain or flush once opening failed. */
  private openStore(dir: string): Object | null {
    if (this.closed || this.openFailed) {
      return null;
    }
    const store: Object | null = storage.fcOpen(dir, MAX_BATCH_BYTES, this.batchAgeMs);
    if (store === null) {
      this.openFailed = true;
      FlashcatLog.e(`persist: cannot open the segment store in ${dir}`);
    }
    return store;
  }

  private static appended(writer: Object, serializedEvent: string, what: string): boolean {
    const result: number = storage.fcAppend(writer, serializedEvent);
    if (result === AppendResult.OK) {
      return true;
    }
    if (result === AppendResult.TOO_LARGE) {
      FlashcatLog.e(`${what}: dropped oversized event (> ${MAX_EVENT_BYTES} bytes)`);
    } else if (result === AppendResult.NO_SPACE) {
      FlashcatLog.e(`${what}: dropped event, no disk space for a segment (${storage.fcDropped(writer)} dropped)`);
    } else {
      FlashcatLog.e(`${what}: dropped event, invalid store handle or event`);
    }
    return false;
  }

  // ---- pending (pre-consent) buffer ----

  writePending(serializedEvent: string): boolean {
    if (this.pendingWriter === null) {
      this.pendingWriter = this.openStore(this.pendingDir);
      if (this.pendingWriter === null) {
        return false;
      }
      // What a process that died before consent was decided left here is
      // sealed and brought within MAX_PENDING_BYTES, off this thread: each
      // launch takes care of the launches before it.
      this.recoverPending();
    }
    if (!FilePersistenceStrategy.appended(this.pendingWriter, serializedEvent, 'persist.writePending')) {
      return false;
    }
    // Once per segment's worth, as write() does for the main quota.
    this.pendingWrittenSinceTrim += serializedEvent.length + 1;
    if (this.pendingWrittenSinceTrim >= MAX_BATCH_BYTES) {
      this.pendingWrittenSinceTrim = 0;
      this.trimPending();
    }
    return true;
  }

  /**
   * GRANTED transition: move the pre-consent events into the main store, after
   * every event written before them and before every event written after.
   * Each pending batch is deleted only once all its events are appended, so a
   * kill or a full disk mid-migration duplicates at most, never loses: what is
   * left is migrated on the next grant.
   *
   * Also runs when a feature is enabled under GRANTED, on the host's main
   * thread, to settle what an earlier launch left before consent was decided.
   * The pending directory exists only while it may hold something — it is
   * removed once everything is migrated — so in the usual case this costs one
   * check that it is not there.
   *
   * The data migrates only once the pending directory's recovery is done, so
   * that a dead process's pre-consent events are in it. Until then this
   * returns at once, and events written meanwhile go to the pending store,
   * after the pre-consent ones; they migrate with them when the recovery
   * completes (on this thread).
   */
  migratePending(): void {
    if (this.pendingRecovering !== null) {
      this.migrationDue = true;
      return;
    }
    if (!this.pendingRecovered) {
      if (this.pendingWriter === null && !FilePersistenceStrategy.exists(this.pendingDir)) {
        return; // nothing was written before consent, or all of it is migrated
      }
      this.recoverPending();
      // Left for the next grant when no recovery could be started.
      this.migrationDue = this.pendingRecovering !== null;
      return;
    }
    this.migrationDue = false;
    if (this.pendingWriter !== null) {
      // Sealed and unlocked: a segment whose seal failed is now recoverable.
      storage.fcClose(this.pendingWriter);
      this.pendingWriter = null;
      // Only this process's own segments can be left (dead ones were recovered
      // already): one whose seal just failed.
      storage.fcRecover(this.pendingDir);
    } else if (!FilePersistenceStrategy.exists(this.pendingDir)) {
      return;
    }
    const names: string[] = this.trimPending();
    if (names.length === 0) {
      this.removePendingDirIfEmpty();
      return;
    }
    const writer: Object | null = this.openWriter();
    if (writer === null) {
      return;
    }
    // Age-filter: the intake 2xx-discards >24 h events. Uploading them is pure waste.
    const cutoffMs: number = Date.now() - MAX_BATCH_RETENTION_MS;
    for (const name of names) {
      const path: string = `${this.pendingDir}/${name}`;
      let migrated: boolean = true;
      try {
        for (const line of FilePersistenceStrategy.completeLines(fs.readTextSync(path))) {
          const dateMs: number = FilePersistenceStrategy.eventDateMs(line);
          // unparseable → keep; a line larger than a batch can never be stored
          if ((dateMs === 0 || dateMs >= cutoffMs) && storage.fcAppend(writer, line) === AppendResult.NO_SPACE) {
            migrated = false;
            break;
          }
        }
        if (migrated) {
          fs.unlinkSync(path);
        }
      } catch (_e) {
        migrated = false; // a batch that cannot be read or deleted is tried again on the next grant
      }
      if (!migrated) {
        FlashcatLog.e(`persist.migratePending: ${name} kept for the next grant`);
        break;
      }
    }
    // Uploadable now, as they were collected long enough ago.
    storage.fcSeal(writer, false);
    this.removePendingDirIfEmpty();
  }

  /** Starts the recovery of the pending directory, unless one is running. */
  private recoverPending(): void {
    if (this.pendingRecovering === null && !this.closed) {
      this.pendingAttempts = 1;
      this.pendingRecovering = this.recoverInBackground(this.pendingDir, true);
    }
  }

  /**
   * Removes the pending directory when nothing but the recovery lock is left in
   * it: no batch kept for the next grant, no segment that could not be sealed.
   * Its absence is what lets the next launch skip migratePending's work.
   *
   * The lock file is deleted first, then the empty directory: no recursive
   * delete is relied on. Deleting the lock is safe here: the upload extension
   * never recovers the pending directory, and no recovery of this process is
   * running — this runs after it completed (or was given up on), with the
   * synchronous one above already done. Another process's, which kept the
   * lock, has nothing to seal in a directory holding nothing else. When the
   * directory cannot be removed (a file appeared in it meanwhile) it stays,
   * without its lock file, which the next recovery creates again; the next
   * grant looks again.
   */
  private removePendingDirIfEmpty(): void {
    try {
      const names: string[] = fs.listFileSync(this.pendingDir);
      if (!names.every((n: string) => n === RECOVER_LOCK_FILE)) {
        return;
      }
      if (names.length > 0) {
        fs.unlinkSync(`${this.pendingDir}/${RECOVER_LOCK_FILE}`);
      }
      fs.rmdirSync(this.pendingDir);
    } catch (_e) {
      // Kept: the next grant looks again.
    }
  }

  /**
   * The pending batches in write order — the legacy file first — after
   * deleting the oldest of them beyond MAX_PENDING_BYTES. Dropping incoming
   * writes instead would keep the stalest data (which the intake discards as
   * >24 h anyway) and lose exactly the events still deliverable on a late grant.
   */
  private trimPending(): string[] {
    let names: string[];
    try {
      names = fs.listFileSync(this.pendingDir).filter((n: string) => n.endsWith(BATCH_SUFFIX)
        && (n === LEGACY_PENDING_FILE || n.startsWith(BATCH_PREFIX)));
    } catch (_e) {
      return [];
    }
    names.sort((a: string, b: string) => a === b ? 0
      : a === LEGACY_PENDING_FILE ? -1 : b === LEGACY_PENDING_FILE ? 1 : (a < b ? -1 : 1));
    const bytes: number[] = names.map((n: string) => FilePersistenceStrategy.sizeOf(`${this.pendingDir}/${n}`));
    let total: number = bytes.reduce((sum: number, b: number) => sum + b, 0);
    let first: number = 0;
    while (total > MAX_PENDING_BYTES && first < names.length) {
      FilePersistenceStrategy.unlinkQuietly(`${this.pendingDir}/${names[first]}`);
      total -= bytes[first];
      first += 1;
    }
    return names.slice(first);
  }

  /** Extract the event's epoch-ms `date` without a full JSON parse; 0 = unknown. */
  private static eventDateMs(line: string): number {
    const marker: string = '"date":';
    const at: number = line.indexOf(marker);
    if (at < 0) {
      return 0;
    }
    let i: number = at + marker.length;
    while (i < line.length && line.charCodeAt(i) === 32) {
      i += 1;
    }
    let value: number = 0;
    let digits: number = 0;
    while (i < line.length) {
      const c: number = line.charCodeAt(i);
      if (c < 48 || c > 57) {
        break;
      }
      value = value * 10 + (c - 48);
      digits += 1;
      i += 1;
    }
    return digits > 0 ? value : 0;
  }

  /** NOT_GRANTED transition: discard the pre-consent events. */
  wipePending(): void {
    // A recovery still running would seal what is deleted below into batches.
    this.cancelRecovery(true);
    this.migrationDue = false;
    if (this.pendingWriter !== null) {
      storage.fcWipe(this.pendingWriter);
      storage.fcClose(this.pendingWriter);
      this.pendingWriter = null;
    }
    // Segments no live process holds go too — deleted unread: sealing them
    // first would need disk space, and on a full disk they would survive.
    storage.fcDiscard(this.pendingDir);
    this.deleteAll(this.pendingDir, (n: string) => n.endsWith(BATCH_SUFFIX) || n.endsWith(TMP_SUFFIX));
  }

  /**
   * NOT_GRANTED transition: discard EVERYTHING — the pre-consent events and
   * the already-collected ones. The schedulers stop on revocation and even the
   * 23 h age-out runs only from a drain, so without this the refused user's
   * data sat on disk indefinitely.
   */
  wipeAll(): void {
    this.wipePending();
    this.cancelRecovery(false);
    this.rollDue = false;
    if (this.writer !== null) {
      // Released, not kept open: the next write opens a new store.
      storage.fcWipe(this.writer);
      storage.fcClose(this.writer);
      this.writer = null;
    }
    // Segments a killed process left go too, unread (see wipePending).
    storage.fcDiscard(this.rootDir);
    this.sizes.clear(); // every batch goes: nothing left to account for
    this.deleteAll(this.rootDir, (n: string) => n.startsWith(BATCH_PREFIX)
      && (n.endsWith(BATCH_SUFFIX) || n.endsWith(UPLOADING_SUFFIX) || n.endsWith(TMP_SUFFIX)));
  }

  private deleteAll(dir: string, matches: (name: string) => boolean): void {
    try {
      for (const name of fs.listFileSync(dir).filter(matches)) {
        FilePersistenceStrategy.unlinkQuietly(`${dir}/${name}`);
      }
    } catch (_e) {
      // best-effort
    }
  }

  // ---- drain ----

  /**
   * Oldest sealed batch ready to upload. Seals the segment being written first
   * when a force-rolled event is in it, or when it is past its window.
   */
  readNextBatch(): Batch | null {
    // Nothing is claimed while a recovery runs (the drain awaits recovery()
    // first): recovered segments keep the names their process gave them, so
    // they are claimed before this process's batches even when those were
    // sealed first.
    if (this.recovery() !== null) {
      return null;
    }
    const now: number = Date.now();
    this.openFailed = false;
    if (this.writer !== null) {
      storage.fcSeal(this.writer, !this.rollDue);
    }
    this.rollDue = false;
    const listed: string[] | null = this.listWithinQuota();
    if (listed === null) {
      return null;
    }
    const names: string[] = listed.filter((n: string) => n.endsWith(BATCH_SUFFIX) && this.sizes.has(n)).sort();
    for (const originalName of names) {
      // Age out batches the intake would silently discard per-event anyway.
      const createdMs: number = FilePersistenceStrategy.batchCreatedMs(originalName);
      if (createdMs > 0 && (now - createdMs) > MAX_BATCH_RETENTION_MS) {
        this.deleteBatch(originalName);
        continue;
      }
      // The claim carries its own timestamp so stale-claim recovery is keyed on
      // when the upload STARTED, not when the batch was created — otherwise a
      // live upload of an old batch gets stolen by the other process.
      const name: string = FilePersistenceStrategy.claimedName(originalName, now);
      try {
        fs.renameSync(`${this.rootDir}/${originalName}`, `${this.rootDir}/${name}`);
      } catch (_claimErr) {
        continue; // lost the claim race — try the next candidate, don't abort the drain
      }
      const path: string = `${this.rootDir}/${name}`;
      try {
        const data: string = fs.readTextSync(path);
        const lines: string[] = FilePersistenceStrategy.completeLines(data);
        if (lines.length === 0) {
          this.deleteBatch(name);
          continue;
        }
        return { batchId: name, originalBatchId: originalName, data: lines.join('\n'), eventCount: lines.length };
      } catch (_e) {
        this.restoreBatch({ batchId: name, originalBatchId: originalName, data: '', eventCount: 0 });
        continue;
      }
    }
    return null; // idle — silent to avoid per-tick spam
  }

  /** The batch files after evicting the oldest beyond the quota; null when the directory cannot be listed. */
  private listWithinQuota(): string[] | null {
    const listed: string[] | null = this.listBatchFiles();
    if (listed !== null) {
      this.reconcileSizes(listed);
      this.enforceQuota();
    }
    return listed;
  }

  /**
   * Splits batch data into complete NDJSON lines, dropping a torn trailing
   * fragment. Sealed segments never hold one; a batch written by an earlier
   * version (appended without a commit marker) can, and shipping it would make
   * the intake reject the whole request and DROP up to 512 KB of good events.
   */
  static completeLines(data: string): string[] {
    const lines: string[] = data.split('\n').filter((l: string) => l.length > 0);
    if (lines.length === 0) {
      return lines;
    }
    if (!data.endsWith('\n')) {
      const last: string = lines[lines.length - 1];
      let torn: boolean = true;
      try {
        JSON.parse(last);
        torn = false;
      } catch (_e) {
        torn = true;
      }
      if (torn) {
        lines.pop();
      }
    }
    return lines;
  }

  deleteBatch(batchId: string): void {
    // A claimed batch is accounted under its original name.
    this.sizes.delete(batchId);
    this.sizes.delete(FilePersistenceStrategy.originalName(batchId));
    FilePersistenceStrategy.unlinkQuietly(`${this.rootDir}/${batchId}`);
  }

  restoreBatch(batch: Batch): void {
    const originalName: string = batch.originalBatchId ?? FilePersistenceStrategy.originalName(batch.batchId);
    if (originalName === batch.batchId) {
      return;
    }
    try {
      fs.renameSync(`${this.rootDir}/${batch.batchId}`, `${this.rootDir}/${this.restoreTargetName(originalName)}`);
    } catch (_e) {
      // Already gone or restored.
    }
  }

  /**
   * Restore destination that never clobbers an existing file: if the original
   * path was recreated in the meantime (a segment sealed twice, see
   * segment_store.c), restore under a fresh unique name instead of renaming
   * over live data.
   */
  private restoreTargetName(originalName: string): string {
    if (!FilePersistenceStrategy.exists(`${this.rootDir}/${originalName}`)) {
      return originalName;
    }
    const stem: string = originalName.slice(0, originalName.length - BATCH_SUFFIX.length);
    return `${stem}-r${Date.now()}${BATCH_SUFFIX}`;
  }

  // ---- helpers ----

  /** Batch files on disk, plain and claimed; null when the directory cannot be listed. */
  private listBatchFiles(): string[] | null {
    try {
      return fs.listFileSync(this.rootDir).filter((n: string) => n.startsWith(BATCH_PREFIX)
        && (n.endsWith(BATCH_SUFFIX) || n.endsWith(UPLOADING_SUFFIX)));
    } catch (_e) {
      return null;
    }
  }

  private restoreUploadingBatches(): void {
    try {
      const names: string[] = fs.listFileSync(this.rootDir)
        .filter((n: string) => n.startsWith(BATCH_PREFIX) && n.endsWith(UPLOADING_SUFFIX))
        .sort();
      const nowMs: number = Date.now();
      for (const name of names) {
        if (!FilePersistenceStrategy.shouldRestoreClaimedBatch(name, nowMs)) {
          continue;
        }
        const originalName: string = FilePersistenceStrategy.originalName(name);
        try {
          fs.renameSync(`${this.rootDir}/${name}`, `${this.rootDir}/${this.restoreTargetName(originalName)}`);
        } catch (_e) {
          // best-effort recovery
        }
      }
    } catch (_e) {
      // best-effort recovery
    }
  }

  /**
   * A claimed batch is restorable once its CLAIM is stale. The claim timestamp
   * is embedded in the claimed name (`….ndjson.<claimedAtMs>.uploading`); for
   * legacy claims without one (`….ndjson.uploading`), fall back to the batch
   * creation timestamp. Keying recovery on creation time let a live upload of
   * an old batch be stolen by the other process and double-ingested.
   */
  static shouldRestoreClaimedBatch(batchId: string, nowMs: number): boolean {
    if (!batchId.startsWith(BATCH_PREFIX) || !batchId.endsWith(UPLOADING_SUFFIX)) {
      return false;
    }
    const claimedAtMs: number = FilePersistenceStrategy.claimTimestampMs(batchId);
    if (claimedAtMs > 0) {
      return (nowMs - claimedAtMs) >= UPLOADING_RECOVERY_AGE_MS;
    }
    const startedAtMs: number = FilePersistenceStrategy.batchCreatedMs(batchId);
    return startedAtMs > 0 && (nowMs - startedAtMs) >= UPLOADING_RECOVERY_AGE_MS;
  }

  /** Claim timestamp from `….ndjson.<claimedAtMs>.uploading`, or 0 for legacy names. */
  private static claimTimestampMs(batchId: string): number {
    if (!batchId.endsWith(UPLOADING_SUFFIX)) {
      return 0;
    }
    const withoutSuffix: string = batchId.slice(0, batchId.length - UPLOADING_SUFFIX.length);
    if (withoutSuffix.endsWith(BATCH_SUFFIX)) {
      return 0; // legacy claim: no timestamp segment
    }
    const dot: number = withoutSuffix.lastIndexOf('.');
    if (dot <= 0 || !withoutSuffix.substring(0, dot).endsWith(BATCH_SUFFIX)) {
      return 0;
    }
    const ts: number = Number(withoutSuffix.substring(dot + 1));
    return Number.isFinite(ts) && ts > 0 ? ts : 0;
  }

  /** Batch creation timestamp parsed from `batch-<createdMs>-…`. */
  private static batchCreatedMs(batchId: string): number {
    if (!batchId.startsWith(BATCH_PREFIX)) {
      return 0;
    }
    const start: number = BATCH_PREFIX.length;
    const end: number = batchId.indexOf('-', start);
    if (end <= start) {
      return 0;
    }
    const ts: number = Number(batchId.slice(start, end));
    return Number.isFinite(ts) && ts > 0 ? ts : 0;
  }

  private static claimedName(batchId: string, claimedAtMs: number): string {
    return batchId.endsWith(UPLOADING_SUFFIX)
      ? batchId
      : `${batchId}.${claimedAtMs}${UPLOADING_SUFFIX}`;
  }

  private static originalName(batchId: string): string {
    let name: string = batchId;
    if (name.endsWith(UPLOADING_SUFFIX)) {
      name = name.slice(0, name.length - UPLOADING_SUFFIX.length);
    }
    if (!name.endsWith(BATCH_SUFFIX)) {
      // strip the claim timestamp segment (".<claimedAtMs>")
      const dot: number = name.lastIndexOf('.');
      if (dot > 0 && name.substring(0, dot).endsWith(BATCH_SUFFIX)) {
        name = name.substring(0, dot);
      }
    }
    return name;
  }

  /**
   * Evict oldest batches when over the file-count or total-byte quota. Claimed
   * (.uploading) files count toward the byte total — otherwise orphaned claims
   * would sit outside every quota — but are never eviction victims themselves
   * (they may be mid-upload; stale ones are first restored to plain batches by
   * restoreUploadingBatches and evicted on a later pass). Segments are not
   * counted: a writer's are sealed by its background thread (they count once
   * sealed, at the next pass), and a dead process's are sealed by the next
   * launch's recovery, which then runs this pass.
   */
  private enforceQuota(): void {
    let total: number = 0;
    const batches: string[] = [];
    this.sizes.forEach((bytes: number, name: string) => {
      total += bytes;
      if (name.endsWith(BATCH_SUFFIX)) {
        batches.push(name);
      }
    });
    if (batches.length <= MAX_BATCH_COUNT && total <= MAX_TOTAL_BYTES) {
      return;
    }
    batches.sort(); // names start with the creation time: oldest first
    let i: number = 0;
    while (i < batches.length && ((batches.length - i) > MAX_BATCH_COUNT || total > MAX_TOTAL_BYTES)) {
      total -= this.sizes.get(batches[i]) ?? 0;
      this.deleteBatch(batches[i]);
      i += 1;
    }
  }

  /**
   * Rebuild the per-batch byte map from a directory listing: sizes already
   * known are kept, only names not seen before are stat'ed. A claim keeps the
   * size its batch had under the original name.
   */
  private reconcileSizes(names: string[]): void {
    const next: Map<string, number> = new Map<string, number>();
    for (const n of names) {
      const known: number | undefined = this.sizes.get(n) ??
        (n.endsWith(UPLOADING_SUFFIX) ? this.sizes.get(FilePersistenceStrategy.originalName(n)) : undefined);
      next.set(n, known !== undefined ? known : FilePersistenceStrategy.sizeOf(`${this.rootDir}/${n}`));
    }
    this.sizes = next;
  }

  private static exists(path: string): boolean {
    try {
      return fs.accessSync(path);
    } catch (_e) {
      return false; // accessSync throws instead of returning false for a missing path on some versions
    }
  }

  private static unlinkQuietly(path: string): void {
    try {
      fs.unlinkSync(path);
    } catch (_e) {
      // Already gone.
    }
  }

  private static sizeOf(path: string): number {
    try {
      return fs.statSync(path).size;
    } catch (_e) {
      return 0;
    }
  }
}
