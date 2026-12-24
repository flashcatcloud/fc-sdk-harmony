import wireframeBuilderTests from './WireframeBuilder.test';
import segmentRecorderTests from './SegmentRecorder.test';
import replayBatchSenderTests from './ReplayBatchSender.test';
import captureDelayTests from './CaptureDelay.test';
import overlayLayersTests from './OverlayLayers.test';
import windowContentTests from './WindowContent.test';

export default function testsuite(): void {
  wireframeBuilderTests();
  segmentRecorderTests();
  replayBatchSenderTests();
  captureDelayTests();
  overlayLayersTests();
  windowContentTests();
}
