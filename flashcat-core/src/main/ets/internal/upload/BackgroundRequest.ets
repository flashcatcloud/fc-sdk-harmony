import { taskpool } from '@kit.ArkTS';
import { BackgroundRequest, BackgroundResponse, performRequest } from './performRequest';

// A @Concurrent function reaches imports only, not what else its own file declares.
@Concurrent
async function requestTask(request: BackgroundRequest): Promise<BackgroundResponse> {
  return await performRequest(request);
}

/**
 * Runs the request in the task pool. The first request of a process loads the
 * network stack on the thread that makes it (about 30 ms on a phone), and a
 * batch is read, encoded and compressed before it is sent: neither belongs on the
 * app's main thread. Never rejects: a request that could not run has code 0.
 */
export async function requestInBackground(request: BackgroundRequest): Promise<BackgroundResponse> {
  try {
    return await taskpool.execute(requestTask, request) as BackgroundResponse;
  } catch (e) {
    return { code: 0, body: '', header: {}, sentBytes: 0, emptyBatch: false,
      error: e instanceof Error ? e.message : 'task not run' };
  }
}
