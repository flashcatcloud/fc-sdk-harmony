import { describe, expect, it, Level, Size, TestType } from '@ohos/hypium';
import { captureDelay, MAX_WAIT_MS, SETTLE_MS } from '../main/ets/internal/WindowRecorder';

const GAP = 100;

export default function captureDelayTests(): void {
  describe('CaptureDelay', (): void => {
    it('waitsForTheScreenToSettleAfterARedraw', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      // Redrawn 40 ms ago, first pending redraw 40 ms ago, last capture long ago.
      expect(captureDelay(10000, 9960, 9960, 0, GAP)).assertEqual(SETTLE_MS - 40);
    });

    it('readsASettledScreenNow', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      expect(captureDelay(10000, 10000 - SETTLE_MS, 9000, 0, GAP)).assertEqual(0);
    });

    it('readsAScreenThatKeepsRedrawingOnceMaxWaitIsReached', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      // Redrawn every frame: the last redraw is always just now.
      expect(captureDelay(10000, 10000, 10000 - MAX_WAIT_MS + 30, 0, GAP)).assertEqual(30);
      expect(captureDelay(10000, 10000, 10000 - MAX_WAIT_MS, 0, GAP)).assertEqual(0);
    });

    it('keepsTheGapAfterTheLastCapture', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      // Settled, but the last capture was 300 ms ago and its cost owes 1000 ms.
      expect(captureDelay(10000, 9000, 9000, 9700, 1000)).assertEqual(700);
    });

    it('doesNotWaitOnAClockSetBack', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      // Every recorded time is in the future of now.
      expect(captureDelay(1000, 50000, 50000, 50000, GAP)).assertEqual(GAP);
      expect(captureDelay(1000, 50000, 50000, 0, GAP)).assertEqual(0);
    });
  });
}
