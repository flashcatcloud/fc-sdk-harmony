import wireframeBuilderTests from './WireframeBuilder.test';
import segmentRecorderTests from './SegmentRecorder.test';

export default function testsuite(): void {
  wireframeBuilderTests();
  segmentRecorderTests();
}
