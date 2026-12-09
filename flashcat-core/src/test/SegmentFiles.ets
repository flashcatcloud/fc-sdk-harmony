import { fileIo as fs } from '@kit.CoreFileKit';
import { FilePersistenceStrategy } from '../main/ets/internal/persistence/FilePersistenceStrategy';

/**
 * The events in the segment files of `dir` — written, not sealed into a batch
 * yet — as text (ASCII events only). Reads the header's published length, as
 * the native recovery does (segment_store.c).
 */
export function segmentText(dir: string): string {
  let names: string[] = [];
  try {
    names = fs.listFileSync(dir).filter((n: string) => n.endsWith('.seg'));
  } catch (_e) {
    return '';
  }
  let text: string = '';
  for (const name of names) {
    const file = fs.openSync(`${dir}/${name}`, fs.OpenMode.READ_ONLY);
    try {
      const header: ArrayBuffer = new ArrayBuffer(64);
      if (fs.readSync(file.fd, header, { offset: 0 }) < 64) {
        continue;
      }
      const payload: ArrayBuffer = new ArrayBuffer(new DataView(header).getUint32(12, true));
      fs.readSync(file.fd, payload, { offset: 64 });
      const bytes: Uint8Array = new Uint8Array(payload);
      for (let i: number = 0; i < bytes.length; i++) {
        text += String.fromCharCode(bytes[i]);
      }
    } finally {
      fs.closeSync(file);
    }
  }
  return text;
}

/** The segment files in `dir`. */
export function segmentFiles(dir: string): string[] {
  try {
    return fs.listFileSync(dir).filter((n: string) => n.endsWith('.seg'));
  } catch (_e) {
    return [];
  }
}

/**
 * Writes the segment a process that died would leave in `dir` (no lock held),
 * in the header layout of segment_store.c: it seals into the batch
 * `batch-<createdMs>-00000001-7.ndjson`. ASCII lines only.
 */
export function writeDeadSegment(dir: string, name: string, createdMs: number, lines: string[]): void {
  const payload: string = lines.map((l: string) => `${l}\n`).join('');
  const capacity: number = Math.max(4096, payload.length);
  const bytes: ArrayBuffer = new ArrayBuffer(64 + capacity);
  const view: DataView = new DataView(bytes);
  view.setUint32(0, 0x31534346, true); // magic
  view.setUint32(4, 1, true);          // version
  view.setUint32(8, capacity, true);
  view.setUint32(12, payload.length, true);
  view.setUint32(16, createdMs % 0x100000000, true);
  view.setUint32(20, Math.floor(createdMs / 0x100000000), true);
  view.setUint32(24, 1, true);         // seq
  view.setUint32(28, 7, true);         // rand
  for (let i: number = 0; i < payload.length; i++) {
    view.setUint8(64 + i, payload.charCodeAt(i));
  }
  const file = fs.openSync(`${dir}/${name}`, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE);
  try {
    fs.writeSync(file.fd, bytes);
  } finally {
    fs.closeSync(file);
  }
}

/**
 * Lets the recoveries `persistence` runs on worker threads finish, and what
 * waits for them (a pre-consent migration) run: what a drain awaits first.
 */
export async function recoveriesDone(persistence: FilePersistenceStrategy): Promise<void> {
  for (let r: Promise<void> | null = persistence.recovery(); r !== null; r = persistence.recovery()) {
    await r;
  }
}

export function delay(ms: number): Promise<void> {
  return new Promise<void>((resolve: () => void) => setTimeout(resolve, ms));
}

/** Waits until `condition` holds, polling; false when it still does not after `timeoutMs`. */
export async function waitFor(condition: () => boolean, timeoutMs: number = 2000): Promise<boolean> {
  const until: number = Date.now() + timeoutMs;
  while (!condition()) {
    if (Date.now() > until) {
      return false;
    }
    await new Promise<void>((resolve: () => void) => setTimeout(resolve, 2));
  }
  return true;
}
