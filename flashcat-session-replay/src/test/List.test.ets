import wireframeBuilderTests from './WireframeBuilder.test';
import segmentRecorderTests from './SegmentRecorder.test';
import replayBatchSenderTests from './ReplayBatchSender.test';

export default function testsuite(): void {
  wireframeBuilderTests();
  segmentRecorderTests();
  replayBatchSenderTests();
}
