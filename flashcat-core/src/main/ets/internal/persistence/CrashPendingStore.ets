import { common } from '@kit.AbilityKit';
import { buffer, util } from '@kit.ArkTS';
import { fileIo as fs } from '@kit.CoreFileKit';
import { FeatureEventReceiver } from '../../api/feature/Feature';
import { FlashcatLog } from '../FlashcatLog';

export const CRASH_STORAGE_TARGET: string = '__flashcat_crash_storage';

const INCIDENT_PREFIX: string = 'incident-';
const INCIDENT_SUFFIX: string = '.json';
const CONSUMED_FILE: string = 'consumed.json';
const LOOP_FILE: string = 'loop.json';
// Snapshot of the most recently written ViewEvent. Faults the SDK cannot
// observe in-process (native crashes, freezes) carry no RUM identity of their
// own, so on the next launch this is the only record of which session/view the
// app was in when it died. Mirrors the Android SDK's `lastViewEvent`.
//
// Kept in two files written in turn (see writeLastView), so that a kill in the
// middle of a write leaves the other one whole.
const LAST_VIEW_SLOTS: string[] = ['last-view-0.dat', 'last-view-1.dat'];
// The single file earlier versions replaced on every write. Deleted once read,
// so while it exists it is the newest snapshot.
const LEGACY_LAST_VIEW_FILE: string = 'last-view.json';
const TMP_SUFFIX: string = '.tmp';
// A ViewEvent is re-emitted on every action/error/resource, so this file is
// rewritten far more often than the other sidecars. Cap it so a pathological
// context payload cannot bloat the crash dir.
const MAX_LAST_VIEW_BYTES: number = 256 * 1024;
// Cap on pending incident files. Unreplayed incidents accumulate when the RUM
// feature is never enabled (or delivery keeps failing) — without a cap the dir
// grows by one file per crash forever. Oldest are evicted first (name sort =
// UUID order, but eviction only triggers in pathological no-replay setups).
const MAX_PENDING_INCIDENTS: number = 32;

/**
 * Core-owned synchronous crash storage. Feature modules intentionally do not
 * receive a HarmonyOS Context, so the crash feature reaches this store through
 * the existing synchronous MessageBus. Files live outside upload batches.
 */
export class CrashPendingStore implements FeatureEventReceiver {
  private readonly rootDir: string;
  // Kept open, -1 until written: opening, closing and
  // renaming a file cost far more than the write itself.
  private slotFds: number[] = [-1, -1];
  // The sequence number of the newest whole slot; -1 until the slots are read.
  private lastViewSeq: number = -1;

  constructor(context: common.Context, sweepOrphans: boolean = true) {
    this.rootDir = `${context.filesDir}/flashcat/crash-pending`;
    // Only the MAIN process sweeps: the extension process shares this dir, and
    // its sweep could unlink a tmp file the main process is writing at crash
    // time (the "no write in flight" invariant is process-local).
    if (sweepOrphans) {
      this.sweepTmpOrphans();
    }
  }

  /**
   * Delete `*.tmp` files left by a kill between the atomic write's tmp-write
   * and rename — the crash path runs writes precisely while the process is
   * being torn down, incident tmp names carry a UUID, and every reader filters
   * on `.json`, so without this sweep each such kill leaks a file forever.
   * At construction time no write of ours is in flight, so any tmp is orphaned.
   */
  private sweepTmpOrphans(): void {
    try {
      const names: string[] = fs.listFileSync(this.rootDir)
        .filter((name: string): boolean => name.endsWith(TMP_SUFFIX));
      for (const name of names) {
        try {
          fs.unlinkSync(`${this.rootDir}/${name}`);
        } catch (_e) {
          // best-effort
        }
      }
    } catch (_e) {
      // directory may not exist yet
    }
  }

  onReceive(event: Record<string, Object>): void {
    const type: string = CrashPendingStore.stringValue(event['type']);
    if (type === 'crash_storage_write') {
      const incidentId: string = CrashPendingStore.safeId(
        CrashPendingStore.stringValue(event['incident_id']));
      const serialized: string = CrashPendingStore.stringValue(event['serialized']);
      event['success'] = this.writeIncident(incidentId, serialized);
      if (event['success'] === true) {
        // The name is this store's to choose; the writer gets it back so it can
        // delete exactly what it wrote.
        event['file_name'] = `${INCIDENT_PREFIX}${incidentId}${INCIDENT_SUFFIX}`;
      }
    } else if (type === 'crash_storage_list') {
      event['files'] = this.readIncidents();
    } else if (type === 'crash_storage_delete') {
      this.deleteIncident(CrashPendingStore.stringValue(event['file_name']));
    } else if (type === 'crash_storage_read_consumed') {
      event['serialized'] = this.readConsumed();
    } else if (type === 'crash_storage_write_consumed') {
      event['success'] = this.writeFile(
        `${this.rootDir}/${CONSUMED_FILE}`,
        CrashPendingStore.stringValue(event['serialized']));
    } else if (type === 'crash_storage_read_loop') {
      event['serialized'] = this.readSidecar(LOOP_FILE);
    } else if (type === 'crash_storage_write_loop') {
      event['success'] = this.writeFile(
        `${this.rootDir}/${LOOP_FILE}`,
        CrashPendingStore.stringValue(event['serialized']));
    } else if (type === 'crash_storage_write_last_view') {
      event['success'] = this.writeLastView(
        CrashPendingStore.stringValue(event['serialized']));
    } else if (type === 'crash_storage_read_last_view') {
      event['serialized'] = this.readLastView();
    } else if (type === 'crash_storage_delete_last_view') {
      this.deleteLastView();
    } else if (type === 'crash_storage_wipe') {
      // Consent refused, or the host cleared all data.
      this.deleteLastView();
      this.deleteAllIncidents();
    }
  }

  /**
   * Drop every pending incident. An incident carries the crashed run's stack,
   * message and session/view ids — the same crash data NOT_GRANTED forbids on
   * disk — and one written before the revocation would otherwise wait for a
   * replay on some later launch to remove it. The consumed and loop sidecars
   * stay: they hold only fingerprint hashes and timestamps, which keep dedup
   * and the crash-loop guard working.
   */
  private deleteAllIncidents(): void {
    try {
      const names: string[] = fs.listFileSync(this.rootDir)
        .filter((name: string): boolean =>
          name.startsWith(INCIDENT_PREFIX) && name.endsWith(INCIDENT_SUFFIX));
      for (const name of names) {
        this.deleteIncident(name);
      }
    } catch (_error) {
      // Never written, or the dir is unavailable.
    }
  }

  /**
   * Drop the view snapshot. Called when consent is revoked: the snapshot is a
   * whole ViewEvent, so it carries the user's id/name/email and any custom
   * context. The NOT_GRANTED path wipes collected batches precisely so a
   * refused user's data does not sit on disk — this file has to go with them.
   */
  private deleteLastView(): void {
    for (const name of LAST_VIEW_SLOTS) {
      try {
        // Emptied, not unlinked: another instance of the SDK may have it open, and
        // would go on writing to a file no launch can find.
        fs.truncateSync(`${this.rootDir}/${name}`, 0);
      } catch (_error) {
        // Never written.
      }
    }
    this.deleteLegacyLastView();
  }

  private deleteLegacyLastView(): void {
    try {
      fs.unlinkSync(`${this.rootDir}/${LEGACY_LAST_VIEW_FILE}`);
    } catch (_error) {
      // Never written, or already gone.
    }
  }

  /** The SDK stops: releases the open files. A later write opens them again. */
  close(): void {
    this.closeSlot(0);
    this.closeSlot(1);
  }

  private closeSlot(slot: number): void {
    const fd: number = this.slotFds[slot];
    this.slotFds[slot] = -1;
    if (fd !== -1) {
      try {
        fs.closeSync(fd);
      } catch (_error) {
        // Nothing left to release.
      }
    }
  }

  /**
   * Persist the latest ViewEvent and the session record, over the older of the
   * two slots. A slot holds `<seq>\n<serialized>\n<seq>\n`, then whatever a
   * longer snapshot left behind: a write cut short by a kill does not reach
   * the second number, and the next launch reads the other slot. The bytes
   * belong to the page cache once written, so a kill right after loses
   * nothing. No fsync: the file is lost to a power cut only, not to a crash of
   * the app. `serialized` is JSON on one line.
   */
  private writeLastView(serialized: string): boolean {
    if (serialized.length === 0 || serialized.length > MAX_LAST_VIEW_BYTES) {
      return false;
    }
    if (this.lastViewSeq === -1) {
      this.readSlots();
    }
    const seq: number = this.lastViewSeq + 1;
    const slot: number = seq % LAST_VIEW_SLOTS.length;
    try {
      if (this.slotFds[slot] === -1) {
        this.ensureDir();
        this.slotFds[slot] = fs.openSync(`${this.rootDir}/${LAST_VIEW_SLOTS[slot]}`,
          fs.OpenMode.WRITE_ONLY | fs.OpenMode.CREATE).fd;
      }
      const text: string = `${seq}\n${serialized}\n${seq}\n`;
      const written: number = fs.writeSync(this.slotFds[slot], text, { offset: 0 });
      if (written !== buffer.byteLength(text, 'utf-8')) {
        throw new Error(`only ${written} bytes written`); // a full disk
      }
    } catch (error) {
      FlashcatLog.e(`crash.storage: last-view write failed: ${CrashPendingStore.errorText(error)}`);
      this.closeSlot(slot);
      return false;
    }
    this.lastViewSeq = seq;
    return true;
  }

  /** The newest snapshot, '' when there is none. */
  private readLastView(): string {
    const legacy: string = this.readSidecar(LEGACY_LAST_VIEW_FILE);
    if (legacy.length > 0) {
      this.deleteLegacyLastView();
      return legacy;
    }
    return this.readSlots();
  }

  /** The newest whole slot's snapshot, '' when there is none. The next write goes over the other slot. */
  private readSlots(): string {
    let newest: string = '';
    let newestSeq: number = 0;
    for (const name of LAST_VIEW_SLOTS) {
      const lines: string[] = this.readSlot(name).split('\n', 3);
      const seq: number = Number.parseInt(lines[0]);
      if (lines.length === 3 && seq > newestSeq && lines[2] === lines[0]) {
        newest = lines[1];
        newestSeq = seq;
      }
    }
    this.lastViewSeq = newestSeq;
    return newest;
  }

  /** Read as bytes: what a longer snapshot left behind can start in the middle of a character. */
  private readSlot(fileName: string): string {
    let fd: number = -1;
    try {
      const path: string = `${this.rootDir}/${fileName}`;
      const bytes: ArrayBuffer = new ArrayBuffer(fs.statSync(path).size);
      fd = fs.openSync(path, fs.OpenMode.READ_ONLY).fd;
      const length: number = fs.readSync(fd, bytes);
      return util.TextDecoder.create('utf-8').decodeToString(new Uint8Array(bytes, 0, length));
    } catch (_error) {
      return '';
    } finally {
      if (fd !== -1) {
        fs.closeSync(fd);
      }
    }
  }

  private writeIncident(incidentId: string, serialized: string): boolean {
    if (incidentId.length === 0 || serialized.length === 0) {
      return false;
    }
    this.ensureDir();
    this.enforceIncidentQuota();
    return this.writeFile(
      `${this.rootDir}/${INCIDENT_PREFIX}${incidentId}${INCIDENT_SUFFIX}`,
      serialized);
  }

  /** Evict oldest incident files so the dir stays bounded when replay never runs. */
  private enforceIncidentQuota(): void {
    try {
      const names: string[] = fs.listFileSync(this.rootDir)
        .filter((name: string): boolean =>
          name.startsWith(INCIDENT_PREFIX) && name.endsWith(INCIDENT_SUFFIX))
        .sort();
      for (let i: number = 0; i <= names.length - MAX_PENDING_INCIDENTS; i++) {
        try {
          fs.unlinkSync(`${this.rootDir}/${names[i]}`);
        } catch (_e) {
          // best-effort
        }
      }
    } catch (_e) {
      // best-effort
    }
  }

  private readIncidents(): Array<Record<string, Object>> {
    const records: Array<Record<string, Object>> = [];
    try {
      const names: string[] = fs.listFileSync(this.rootDir)
        .filter((name: string): boolean =>
          name.startsWith(INCIDENT_PREFIX) && name.endsWith(INCIDENT_SUFFIX))
        .sort();
      for (let i: number = 0; i < names.length; i++) {
        const name: string = names[i];
        let serialized: string = '';
        try {
          serialized = fs.readTextSync(`${this.rootDir}/${name}`);
        } catch (_error) {
          serialized = '';
        }
        records.push({ 'file_name': name, 'serialized': serialized });
      }
    } catch (_error) {
      return records;
    }
    return records;
  }

  private deleteIncident(fileName: string): void {
    if (!fileName.startsWith(INCIDENT_PREFIX) || !fileName.endsWith(INCIDENT_SUFFIX)) {
      return;
    }
    // Validate the id segment too — prefix/suffix checks alone let a crafted
    // "incident-../../x.json" escape rootDir.
    const id: string = fileName.substring(
      INCIDENT_PREFIX.length, fileName.length - INCIDENT_SUFFIX.length);
    if (id.length === 0 || CrashPendingStore.safeId(id).length === 0) {
      return;
    }
    try {
      fs.unlinkSync(`${this.rootDir}/${fileName}`);
    } catch (_error) {
      // Already deleted or unavailable.
    }
  }

  private readConsumed(): string {
    return this.readSidecar(CONSUMED_FILE);
  }

  private readSidecar(fileName: string): string {
    try {
      return fs.readTextSync(`${this.rootDir}/${fileName}`);
    } catch (_error) {
      return '';
    }
  }

  /**
   * Atomic write: temp file + fsync + rename. TRUNC-in-place emptied the target
   * before the new content landed, so a kill mid-write reset the file — for
   * loop.json that resets the crash-loop guard exactly when it's needed (the
   * write happens on the crash path right before process exit), letting a
   * boot-crash restart loop run unbounded.
   */
  private writeFile(path: string, content: string): boolean {
    this.ensureDir();
    const tmpPath: string = `${path}.tmp`;
    try {
      const mode: number = fs.OpenMode.WRITE_ONLY | fs.OpenMode.CREATE |
        fs.OpenMode.TRUNC | fs.OpenMode.SYNC;
      const file: fs.File = fs.openSync(tmpPath, mode);
      try {
        fs.writeSync(file.fd, content);
        fs.fsyncSync(file.fd);
      } finally {
        fs.closeSync(file);
      }
      fs.renameSync(tmpPath, path);
      return true;
    } catch (error) {
      FlashcatLog.e(`crash.storage: synchronous write failed: ${CrashPendingStore.errorText(error)}`);
      try {
        fs.unlinkSync(tmpPath);
      } catch (_cleanup) {
        // best-effort temp cleanup
      }
      return false;
    }
  }

  private ensureDir(): void {
    let exists: boolean = false;
    try {
      exists = fs.accessSync(this.rootDir);
    } catch (_error) {
      exists = false;
    }
    if (exists) {
      return;
    }
    try {
      fs.mkdirSync(this.rootDir, true);
    } catch (_error) {
      // A concurrent initializer may have created it; writes report real failures.
    }
  }

  private static safeId(value: string): string {
    for (let i: number = 0; i < value.length; i++) {
      const code: number = value.charCodeAt(i);
      const valid: boolean = (code >= 48 && code <= 57) ||
        (code >= 65 && code <= 90) || (code >= 97 && code <= 122) || code === 45;
      if (!valid) {
        return '';
      }
    }
    return value;
  }

  private static stringValue(value: Object | undefined): string {
    return typeof value === 'string' ? value : '';
  }

  private static errorText(value: Object): string {
    return value instanceof Error ? value.message : `${value}`;
  }
}
