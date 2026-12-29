import { describe, expect, it, Level, Size, TestType } from '@ohos/hypium';
import { http } from '@kit.NetworkKit';
import { taskpool } from '@kit.ArkTS';
import { fileIo as fs } from '@kit.CoreFileKit';
import { requestInBackground } from '../main/ets/internal/upload/BackgroundRequest';
import { BackgroundResponse } from '../main/ets/internal/upload/performRequest';

interface Sent {
  url: string;
  options: http.HttpRequestOptions;
  destroyed: boolean;
}

/** Answers every request with `answer` (a throwing one is a network error) and records it. */
async function answering(answer: () => Object, run: () => Promise<void>): Promise<Sent[]> {
  const sent: Sent[] = [];
  const kit: Record<string, Object> = http as Object as Record<string, Object>;
  const realCreate: Object = kit['createHttp'];
  kit['createHttp'] = (): Object => {
    const entry: Sent = { url: '', options: {}, destroyed: false };
    sent.push(entry);
    return {
      'request': async (url: string, options: http.HttpRequestOptions): Promise<Object> => {
        entry.url = url;
        entry.options = options;
        return answer();
      },
      'destroy': (): void => { entry.destroyed = true; }
    } as Record<string, Object>;
  };
  try {
    await run();
  } finally {
    kit['createHttp'] = realCreate;
  }
  return sent;
}

let files: number = 0;

function fileWith(text: string): string {
  const path: string = `/tmp/flashcat-request-test-${Date.now()}-${files++}.ndjson`;
  const file: fs.File = fs.openSync(path, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE);
  fs.writeSync(file.fd, text);
  fs.closeSync(file);
  return path;
}

export default function backgroundRequestTests(): void {
  describe('BackgroundRequest', (): void => {
    it('postsABatchFileCompressedFromTheTaskPool', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
      const pool: Record<string, number> = taskpool as Object as Record<string, number>;
      const before: number = pool['executed'];
      const text: string = '{"a":"中文"}\n'.repeat(500);
      let response: BackgroundResponse | null = null;
      const sent: Sent[] = await answering(() => ({ 'responseCode': 202, 'result': 'ok', 'header': { 'ETag': '"7"' } }),
        async (): Promise<void> => {
          response = await requestInBackground({ url: 'https://h/p', header: { 'K': 'v' }, batchFile: fileWith(text), timeoutMs: 5 });
        });
      const got: BackgroundResponse = response!;
      expect(pool['executed']).assertEqual(before + 1);
      expect(got.code).assertEqual(202);
      expect(got.body).assertEqual('ok');
      expect(got.header['etag']).assertEqual('"7"');
      expect(sent.length).assertEqual(1);
      expect(sent[0].destroyed).assertTrue();
      expect(sent[0].options.method === http.RequestMethod.POST).assertTrue();
      const header: Record<string, string> = sent[0].options.header as Record<string, string>;
      expect(header['Content-Encoding']).assertEqual('deflate');
      expect(header['K']).assertEqual('v');
      const body: ArrayBuffer = sent[0].options.extraData as ArrayBuffer;
      expect(new Uint8Array(body)[0]).assertEqual(0x78);
      expect(body.byteLength).assertEqual(got.sentBytes);
      expect(got.sentBytes < text.length).assertTrue();
    });

    it('getsWithoutABody', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
      const sent: Sent[] = await answering(() => ({ 'responseCode': 304, 'result': '', 'header': {} }), async (): Promise<void> => {
        const response: BackgroundResponse = await requestInBackground({ url: 'https://h/c', header: {}, timeoutMs: 5, maxResponseBytes: 9 });
        expect(response.code).assertEqual(304);
        expect(response.sentBytes).assertEqual(0);
      });
      expect(sent[0].options.method === http.RequestMethod.GET).assertTrue();
      expect(sent[0].options.maxLimit).assertEqual(9);
      expect((sent[0].options.header as Record<string, string>)['Content-Encoding'] === undefined).assertTrue();
    });

    it('sendsTheWholeLinesOfABatchFileOnly', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
      const answers: BackgroundResponse[] = [];
      const sent: Sent[] = await answering(() => ({ 'responseCode': 202, 'result': '', 'header': {} }), async (): Promise<void> => {
        for (const path of [fileWith('{"a":1}\n{"b":2}\n{"torn'), fileWith('{"torn'), '/tmp/flashcat-no-such-batch']) {
          answers.push(await requestInBackground({ url: 'https://h/p', header: {}, batchFile: path, timeoutMs: 5 }));
        }
      });
      expect(sent.length).assertEqual(1);
      expect(sent[0].options.extraData as string).assertEqual('{"a":1}\n{"b":2}');
      expect(answers[0].code).assertEqual(202);
      expect(answers[1].emptyBatch).assertTrue(); // nothing to send: the batch is dropped
      expect(answers[2].emptyBatch).assertFalse(); // not read this time: tried again
      expect(answers[2].code).assertEqual(0);
    });

    it('answersCodeZeroWhenNothingCameBack', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
      const sent: Sent[] = await answering((): Object => { throw new Error('refused'); }, async (): Promise<void> => {
        const response: BackgroundResponse = await requestInBackground({ url: 'https://h/p', header: {}, body: 'x', timeoutMs: 5 });
        expect(response.code).assertEqual(0);
        expect(response.error).assertEqual('refused');
      });
      expect(sent[0].destroyed).assertTrue();
    });
  });
}
