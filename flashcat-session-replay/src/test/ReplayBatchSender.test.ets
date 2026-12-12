import { describe, expect, it, Level, Size, TestType } from '@ohos/hypium';
import { EncodedSegment, encodeSegments, multipartBody } from '../main/ets/internal/ReplayBatchSender';
import { isSessionRecorded } from '../main/ets/internal/SessionReplayFeature';

function segmentLine(start: number): string {
  return JSON.stringify({
    application: { 'id': 'app' }, session: { 'id': 's1' }, view: { 'id': 'v1' }, start: start, end: start + 5,
    records_count: 1, index_in_view: 0, has_full_snapshot: true, source: 'harmony',
    records: [{ 'type': 4, 'timestamp': start, 'data': { 'width': 360, 'height': 780, 'href': '' } }]
  });
}

/** The body as one character per byte: enough to find the ASCII framing around the binary parts. */
function latin1(bytes: Uint8Array): string {
  let out: string = '';
  bytes.forEach((b: number) => out += String.fromCharCode(b));
  return out;
}

export default function replayBatchSenderTests(): void {
  describe('ReplayBatchSender', (): void => {
    it('encodesEveryWholeSegmentOfABatch', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
      const torn: string = segmentLine(3000).substring(0, 40);
      const segments: EncodedSegment[] = await encodeSegments([segmentLine(1000), torn, '{"other":1}', segmentLine(2000)]);
      expect(segments.length).assertEqual(2);
      expect(segments[0].metadata['start']).assertEqual(1000);
      expect(segments[1].metadata['start']).assertEqual(2000);
      expect(segments[0].metadata['raw_segment_size']).assertEqual(segmentLine(1000).length + 1);
      expect(segments[0].metadata['compressed_segment_size']).assertEqual(segments[0].compressed.byteLength);
      // zlib (RFC 1950) header: what the intake's reader expects.
      expect(segments[0].compressed[0]).assertEqual(0x78);
      expect(segments[0].metadata['records'] === undefined).assertTrue();
    });

    it('sendsOneSegmentPartPerSegmentAndTheirMetadataAsAnArray', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0,
      async (): Promise<void> => {
        const segments: EncodedSegment[] = await encodeSegments([segmentLine(1000), segmentLine(2000)]);
        const body: string = latin1(multipartBody(segments, 'B'));
        expect(body.split('name="segment"').length - 1).assertEqual(2);
        expect(body.indexOf('filename="file0"') < body.indexOf('filename="file1"')).assertTrue();
        const metadata: Record<string, Object>[] =
          JSON.parse(body.substring(body.indexOf('[{'), body.lastIndexOf('}]') + 2)) as Record<string, Object>[];
        expect(metadata.length).assertEqual(2);
        expect(metadata[1]['start']).assertEqual(2000);
        expect(body.endsWith('--B--\r\n')).assertTrue();
      });

    it('drawsTheSameAnswerForASessionEveryTime', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      expect(isSessionRecorded('0aa1b2c3-0000-4000-8000-000000000000', 100)).assertTrue();
      expect(isSessionRecorded('0aa1b2c3-0000-4000-8000-ffffffffffff', 0)).assertFalse();
      // Last 8 hex digits: 0x00000000 is always in, 0xffffffff never (below 100).
      expect(isSessionRecorded('0aa1b2c3-0000-4000-8000-000000000000', 1)).assertTrue();
      expect(isSessionRecorded('0aa1b2c3-0000-4000-8000-0000ffffffff', 99)).assertFalse();
      let recorded: number = 0;
      for (let i = 0; i < 1000; i++) {
        const id: string = `00000000-0000-4000-8000-0000${(i * 4294967).toString(16).padStart(8, '0')}`;
        if (isSessionRecorded(id, 30)) {
          recorded++;
        }
      }
      expect(recorded >= 290 && recorded <= 310).assertTrue();
    });
  });
}
