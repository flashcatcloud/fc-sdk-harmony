import { BackgroundResponse, FlashcatContext, FlashcatLog, requestInBackground } from '@flashcatcloud/core';
import { MAX_CONFIG_BYTES } from './RemoteConfigStore';

const CONFIG_PATH: string = '/api/v2/rum/config';
const TIMEOUT_MS: number = 10000;
const HEADER_IF_NONE_MATCH: string = 'If-None-Match';

/** One answer from the configuration endpoint. */
export interface RemoteConfigResponse {
  code: number;
  body: string;
  /** The validator to store beside the values and echo back next time. */
  etag: string | null;
}

/**
 * How the controller asks. A seam, not an abstraction for its own sake: it is
 * what lets the retry / staleness / parsing rules be tested without a network,
 * which is the half of this feature that must not be got wrong.
 */
export interface RemoteConfigFetcher {
  fetch(url: string, ifNoneMatch: string | null): Promise<RemoteConfigResponse>;
}

/** Real fetcher, on the same path the intake uploads take. */
export class HttpRemoteConfigFetcher implements RemoteConfigFetcher {
  private readonly userAgent: string;

  constructor(userAgent: string) {
    this.userAgent = userAgent;
  }

  async fetch(url: string, ifNoneMatch: string | null): Promise<RemoteConfigResponse> {
    const header: Record<string, string> = { 'User-Agent': this.userAgent };
    if (ifNoneMatch !== null) {
      header[HEADER_IF_NONE_MATCH] = ifNoneMatch;
    }
    const response: BackgroundResponse = await requestInBackground({
      url: url,
      header: header,
      timeoutMs: TIMEOUT_MS,
      maxResponseBytes: MAX_CONFIG_BYTES
    });
    if (response.code === 0) {
      throw new Error(response.error);
    }
    FlashcatLog.d(`rum.remoteconfig: GET ${CONFIG_PATH} -> ${response.code}`);
    const etag: string | undefined = response.header['etag'];
    return { code: response.code, body: response.body, etag: etag !== undefined && etag.length > 0 ? etag : null };
  }
}

/**
 * Where to ask. A custom endpoint means the app was pointed at the customer's
 * own host for the RUM intake, and the configuration lives beside it there —
 * exactly the layout the private-deployment nginx template serves.
 *
 * The SDK version rides along purely as information: it keys nothing on this
 * side (see the store key), and the server may one day target a configuration
 * at a range of them.
 */
export function buildConfigUrl(host: string, clientToken: string, context: FlashcatContext): string {
  const base: string = host.endsWith('/') ? host.substring(0, host.length - 1) : host;
  let query: string = `?client_token=${encodeURIComponent(clientToken)}&sdk=harmony`;
  query += appendParam('env', context.env);
  query += appendParam('app_version', context.version);
  query += appendParam('sdk_version', context.sdkVersion);
  return `${base}${CONFIG_PATH}${query}`;
}

function appendParam(key: string, value: string): string {
  return value.length === 0 ? '' : `&${key}=${encodeURIComponent(value)}`;
}
