import { http } from '@kit.NetworkKit';
import { zlib } from '@kit.BasicServicesKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { completeLines } from '../persistence/completeLines';

// Bodies below this size are sent uncompressed: the zlib header/dictionary
// overhead outweighs the savings and the extra native call costs more than it saves.
const COMPRESSION_MIN_CHARS: number = 512;
/** The code answered for a batch file that could not be read: no request was made. */
export const UNREADABLE_BATCH: number = -1;

/** A request the SDK makes for itself. Only data: it is copied to the thread that runs it. */
export interface BackgroundRequest {
  url: string;
  /** POST with this body; GET when there is none. */
  body?: string | ArrayBuffer;
  header: Record<string, string>;
  /** POSTs the whole lines of this NDJSON file instead, zlib-compressed (Content-Encoding: deflate). */
  batchFile?: string;
  timeoutMs: number;
  /** Largest response body accepted, in bytes. */
  maxResponseBytes?: number;
}

export interface BackgroundResponse {
  /**
   * The HTTP status, 0 when there was no answer; `error` then says why. For a
   * `batchFile`, UNREADABLE_BATCH too, and 200 without a request when it holds
   * nothing that can be sent.
   */
  code: number;
  body: string;
  header: Record<string, string>;
  /** Size of the body sent, compressed if it was. */
  sentBytes: number;
  error: string;
}

/**
 * zlib-compresses (RFC 1950, the intake's "deflate" encoding) the UTF-8 bytes
 * of a text. Null on any failure: compression is an optimization, never a gate.
 */
async function deflateText(text: string): Promise<ArrayBuffer | null> {
  try {
    const encoded: Uint8Array = new util.TextEncoder().encodeInto(text);
    const sourceLen: number = encoded.byteLength;
    const source: ArrayBuffer = encoded.buffer.slice(encoded.byteOffset, encoded.byteOffset + sourceLen);
    // Upper bound on zlib output: input + 0.1% + header/trailer slack.
    const dest: ArrayBuffer = new ArrayBuffer(sourceLen + (sourceLen >> 10) + 64);
    const info: zlib.ZipOutputInfo = await zlib.createZipSync().compress(dest, source, sourceLen);
    if (info.status !== zlib.ReturnStatus.OK || info.destLen <= 0 || info.destLen > dest.byteLength) {
      return null;
    }
    return dest.slice(0, info.destLen);
  } catch (_e) {
    return null;
  }
}

/** Runs the request on the calling thread. Never rejects. */
export async function performRequest(request: BackgroundRequest): Promise<BackgroundResponse> {
  const answer: BackgroundResponse = { code: 0, body: '', header: {}, sentBytes: 0, error: '' };
  let client: http.HttpRequest | null = null;
  try {
    const header: Record<string, string> = request.header;
    let body: string | ArrayBuffer | undefined = request.body;
    if (request.batchFile !== undefined) {
      let text: string = '';
      try {
        text = completeLines(fs.readTextSync(request.batchFile)).join('\n');
      } catch (_e) {
        answer.code = UNREADABLE_BATCH;
        return answer;
      }
      if (text.length === 0) {
        answer.code = 200;
        return answer;
      }
      body = text;
      const compressed: ArrayBuffer | null = text.length < COMPRESSION_MIN_CHARS ? null : await deflateText(text);
      if (compressed !== null) {
        body = compressed;
        header['Content-Encoding'] = 'deflate';
      }
    }
    if (body !== undefined) {
      answer.sentBytes = typeof body === 'string' ? body.length : body.byteLength;
    }
    const options: http.HttpRequestOptions = {
      method: body === undefined ? http.RequestMethod.GET : http.RequestMethod.POST,
      header: header,
      extraData: body,
      expectDataType: http.HttpDataType.STRING,
      connectTimeout: request.timeoutMs,
      readTimeout: request.timeoutMs
    };
    if (request.maxResponseBytes !== undefined) {
      options.maxLimit = request.maxResponseBytes;
    }
    client = http.createHttp();
    const response: http.HttpResponse = await client.request(request.url, options);
    answer.code = response.responseCode as number;
    answer.body = typeof response.result === 'string' ? response.result as string : '';
    const received: Record<string, Object> | null = response.header as Record<string, Object> | null;
    if (received !== undefined && received !== null) {
      for (const name of Object.keys(received)) {
        const value: Object = received[name];
        if (typeof value === 'string') {
          answer.header[name.toLowerCase()] = value as string;
        }
      }
    }
  } catch (e) {
    answer.code = 0;
    const reason: string = e instanceof Error ? e.message : '';
    answer.error = reason.length > 0 ? reason : 'network error';
  } finally {
    if (client !== null) {
      try {
        client.destroy();
      } catch (_e) {
        // Nothing left to release.
      }
    }
  }
  return answer;
}
