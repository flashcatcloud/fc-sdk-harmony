import { http } from '@kit.NetworkKit';
import { util } from '@kit.ArkTS';
import { zlib } from '@kit.BasicServicesKit';
import { FlashcatLog, IntakeTarget, SdkCore } from '@flashcatcloud/core';
import { Segment } from './SegmentRecorder';

const REPLAY_PATH = '/api/v2/replay';

/** One segment ready to send: its compressed records and its metadata. */
export interface EncodedSegment {
  compressed: Uint8Array
  metadata: Record<string, Object>
}

/** A segment's metadata: what the intake files it under, and its sizes. */
export function metadataOf(segment: Segment, rawSize: number, compressedSize: number): Record<string, Object> {
  return {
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
    'compressed_segment_size': compressedSize
  };
}

/**
 * The multipart body the intake expects for a batch: one zlib-compressed
 * `segment` part per segment, then one `event` part holding their metadata as
 * a JSON array, in the same order.
 */
export function multipartBody(segments: EncodedSegment[], boundary: string): Uint8Array {
  const encoder: util.TextEncoder = new util.TextEncoder();
  const parts: Uint8Array[] = [];
  segments.forEach((segment: EncodedSegment, i: number) => {
    parts.push(encoder.encodeInto(`--${boundary}\r\nContent-Disposition: form-data; name="segment"; filename="file${i}"\r\n` +
      'Content-Type: application/octet-stream\r\n\r\n'));
    parts.push(segment.compressed);
    parts.push(encoder.encodeInto('\r\n'));
  });
  const metadata: Record<string, Object>[] = segments.map((segment: EncodedSegment) => segment.metadata);
  parts.push(encoder.encodeInto(`--${boundary}\r\nContent-Disposition: form-data; name="event"; filename="blob"\r\n` +
    `Content-Type: application/json; charset=utf-8\r\n\r\n${JSON.stringify(metadata)}\r\n--${boundary}--\r\n`));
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
  const source: ArrayBuffer = raw.buffer.slice(raw.byteOffset, raw.byteOffset + raw.byteLength);
  // Upper bound on zlib output: input + 0.1% + header/trailer slack.
  const dest: ArrayBuffer = new ArrayBuffer(raw.byteLength + (raw.byteLength >> 10) + 64);
  const out: zlib.ZipOutputInfo = await zlib.createZipSync().compress(dest, source, raw.byteLength);
  if (out.status !== zlib.ReturnStatus.OK) {
    throw new Error(`zlib status ${out.status}`);
  }
  return new Uint8Array(dest, 0, out.destLen);
}

/** The segments of a stored batch, compressed; lines that are not a whole segment are left out. */
export async function encodeSegments(lines: string[]): Promise<EncodedSegment[]> {
  const encoder: util.TextEncoder = new util.TextEncoder();
  const segments: EncodedSegment[] = [];
  for (const line of lines) {
    let segment: Segment;
    try {
      segment = JSON.parse(line) as Segment;
    } catch (_e) {
      continue; // Torn by a process that died while writing it: nothing to play.
    }
    if (segment.session === undefined || !Array.isArray(segment.records)) {
      continue;
    }
    const raw: Uint8Array = encoder.encodeInto(`${line}\n`);
    const compressed: Uint8Array = await deflate(raw);
    segments.push({ compressed, metadata: metadataOf(segment, raw.byteLength, compressed.byteLength) });
  }
  return segments;
}

/**
 * Sends a stored batch of segments (one JSON line each, as the recorder wrote
 * them) in one request. The core keeps the batch on disk until the intake has
 * taken it, retries it with backoff, and drops it when the intake refuses it.
 */
export class ReplayBatchSender {
  private readonly core: SdkCore;

  constructor(core: SdkCore) {
    this.core = core;
  }

  /** The HTTP status, or 0 when the request got no answer. */
  async send(lines: string[]): Promise<number> {
    const segments: EncodedSegment[] = await encodeSegments(lines);
    if (segments.length === 0) {
      return 200; // Nothing in it can be played: done with it.
    }
    const intake: IntakeTarget = this.core.getIntakeTarget();
    const host: string = intake.host.endsWith('/') ? intake.host.substring(0, intake.host.length - 1) : intake.host;
    const boundary: string = `flashcat-${util.generateRandomUUID(false)}`;
    const body: Uint8Array = multipartBody(segments, boundary);
    const request: http.HttpRequest = http.createHttp();
    try {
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
      FlashcatLog.d(`replay: upload ${segments.length} segment(s) -> ${response.responseCode}`);
      return response.responseCode;
    } catch (e) {
      FlashcatLog.e(`replay: upload failed: ${e instanceof Error ? e.message : 'error'}`);
      return 0;
    } finally {
      request.destroy();
    }
  }
}
