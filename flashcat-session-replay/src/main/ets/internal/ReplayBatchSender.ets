import { taskpool, util } from '@kit.ArkTS';
import { BackgroundResponse, FlashcatLog, IntakeTarget, requestInBackground, SdkCore } from '@flashcatcloud/core';
import { encodeBatch } from './ReplayEncoding';

const REPLAY_PATH = '/api/v2/replay';
const TIMEOUT_MS = 30000;

// Reading, parsing and compressing a batch takes too long for the app's main thread.
// A @Concurrent function reaches imports only, not what else its own file declares.
@Concurrent
async function encodeTask(path: string, boundary: string): Promise<ArrayBuffer | null> {
  return await encodeBatch(path, boundary);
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
  async send(path: string): Promise<number> {
    const boundary: string = `flashcat-${util.generateRandomUUID(false)}`;
    const body: ArrayBuffer | null = await taskpool.execute(encodeTask, path, boundary) as ArrayBuffer | null;
    if (body === null) {
      return 200; // Nothing in it can be played: done with it.
    }
    const intake: IntakeTarget = this.core.getIntakeTarget();
    const host: string = intake.host.endsWith('/') ? intake.host.substring(0, intake.host.length - 1) : intake.host;
    const response: BackgroundResponse = await requestInBackground({
      url: `${host}${REPLAY_PATH}`,
      header: {
        'Content-Type': `multipart/form-data; boundary=${boundary}`,
        'DD-API-KEY': intake.clientToken,
        'DD-EVP-ORIGIN': 'harmony',
        'DD-EVP-ORIGIN-VERSION': this.core.getContext().sdkVersion
      },
      body: body,
      timeoutMs: TIMEOUT_MS
    });
    if (response.code === 0) {
      FlashcatLog.e(`replay: upload failed: ${response.error}`);
    } else {
      FlashcatLog.d(`replay: upload (${response.sentBytes} bytes) -> ${response.code}`);
    }
    return response.code;
  }
}
