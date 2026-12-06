import { fileIo as fs } from '@kit.CoreFileKit';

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
