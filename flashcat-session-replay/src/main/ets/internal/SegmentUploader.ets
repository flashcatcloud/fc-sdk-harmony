import { http } from '@kit.NetworkKit';
import { util } from '@kit.ArkTS';
import { zlib } from '@kit.BasicServicesKit';
import { FlashcatLog, IntakeTarget, SdkCore, TrackingConsent } from '@flashcatcloud/core';
import { Segment } from './SegmentRecorder';

const REPLAY_PATH = '/api/v2/replay';
// Segments wait here while one is on its way; past this, the oldest is dropped.
const MAX_QUEUED_SEGMENTS = 20;
const MAX_ATTEMPTS = 3;
const RETRY_DELAY_MS = 5000;

/**
 * The multipart body the intake expects: one zlib-compressed `segment` part,
 * and an `event` part listing the segment's metadata.
 */
export function multipartBody(segment: Segment, compressed: Uint8Array, rawSize: number,
  boundary: string): Uint8Array {
  const metadata: Record<string, Object> = {
    'application': segment.application,
    'session': segment.session,
    'view': segment.view,
    'start': segment.start,
    'end': segment.end,
    'records_count': segment.records_count,
    'index_in_view': segment.index_in_view,
    'has_full_snapshot': segment.has_full_snapshot,
    'source': segment.source,
    'raw_segment_size': rawSize,
    'compressed_segment_size': compressed.byteLength
  };
  const encoder: util.TextEncoder = new util.TextEncoder();
  const parts: Uint8Array[] = [
    encoder.encodeInto(`--${boundary}\r\nContent-Disposition: form-data; name="segment"; filename="file0"\r\n` +
      'Content-Type: application/octet-stream\r\n\r\n'),
    compressed,
    encoder.encodeInto(`\r\n--${boundary}\r\nContent-Disposition: form-data; name="event"; filename="blob"\r\n` +
      `Content-Type: application/json; charset=utf-8\r\n\r\n${JSON.stringify([metadata])}\r\n--${boundary}--\r\n`)
  ];
  let length: number = 0;
  parts.forEach((p: Uint8Array) => length += p.byteLength);
  const body: Uint8Array = new Uint8Array(length);
  let offset: number = 0;
  parts.forEach((p: Uint8Array) => {
    body.set(p, offset);
    offset += p.byteLength;
  });
  return body;
}

async function deflate(raw: Uint8Array): Promise<Uint8Array> {
  const zip: zlib.Zip = zlib.createZipSync();
  const dest: ArrayBuffer = new ArrayBuffer(await zip.compressBound(raw.byteLength));
  const source: ArrayBuffer = raw.buffer.slice(raw.byteOffset, raw.byteOffset + raw.byteLength);
  const out: zlib.ZipOutputInfo = await zip.compress(dest, source);
  if (out.status !== zlib.ReturnStatus.OK) {
    throw new Error(`zlib status ${out.status}`);
  }
  return new Uint8Array(dest, 0, out.destLen);
}

/** Sends segments one at a time, in order, retrying a failed one a few times. */
export class SegmentUploader {
  private readonly core: SdkCore;
  private readonly queue: Segment[] = [];
  private sending: boolean = false;

  constructor(core: SdkCore) {
    this.core = core;
  }

  enqueue(segment: Segment): void {
    if (this.core.getTrackingConsent() !== TrackingConsent.GRANTED) {
      return;
    }
    if (this.queue.length >= MAX_QUEUED_SEGMENTS) {
      this.queue.shift();
    }
    this.queue.push(segment);
    this.drain();
  }

  private async drain(): Promise<void> {
    if (this.sending) {
      return;
    }
    this.sending = true;
    try {
      while (this.queue.length > 0) {
        // Taken off before sending, so a full queue dropping its oldest entry
        // never drops the segment on its way.
        const segment: Segment = this.queue.shift() as Segment;
        for (let attempt = 1; attempt <= MAX_ATTEMPTS; attempt++) {
          // Consent may have been withdrawn while the segment waited.
          if (this.core.getTrackingConsent() !== TrackingConsent.GRANTED) {
            break;
          }
          const status: number = await this.send(segment);
          if (status >= 200 && status < 300) {
            break;
          }
          const retryable: boolean = status === 0 || status === 408 || status === 429 || status >= 500;
          FlashcatLog.d(`replay: upload status=${status} attempt=${attempt}`);
          if (!retryable || attempt === MAX_ATTEMPTS) {
            break;
          }
          await new Promise<void>((resolve: () => void) => setTimeout(resolve, RETRY_DELAY_MS * attempt));
        }
      }
    } finally {
      this.sending = false;
    }
  }

  /** The HTTP status, or 0 when the request never got an answer. */
  private async send(segment: Segment): Promise<number> {
    const intake: IntakeTarget = this.core.getIntakeTarget();
    const host: string = intake.host.endsWith('/') ? intake.host.substring(0, intake.host.length - 1) : intake.host;
    const request: http.HttpRequest = http.createHttp();
    try {
      const raw: Uint8Array = new util.TextEncoder().encodeInto(`${JSON.stringify(segment)}\n`);
      const compressed: Uint8Array = await deflate(raw);
      const boundary: string = `flashcat-${util.generateRandomUUID(false)}`;
      const body: Uint8Array = multipartBody(segment, compressed, raw.byteLength, boundary);
      const response: http.HttpResponse = await request.request(`${host}${REPLAY_PATH}`, {
        method: http.RequestMethod.POST,
        header: {
          'Content-Type': `multipart/form-data; boundary=${boundary}`,
          'DD-API-KEY': intake.clientToken,
          'DD-EVP-ORIGIN': 'harmony',
          'DD-EVP-ORIGIN-VERSION': this.core.getContext().sdkVersion
        },
        extraData: body.buffer.slice(body.byteOffset, body.byteOffset + body.byteLength),
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: 30000,
        readTimeout: 30000
      });
      return response.responseCode;
    } catch (e) {
      FlashcatLog.e(`replay: upload failed: ${e instanceof Error ? e.message : 'error'}`);
      return 0;
    } finally {
      request.destroy();
    }
  }
}
