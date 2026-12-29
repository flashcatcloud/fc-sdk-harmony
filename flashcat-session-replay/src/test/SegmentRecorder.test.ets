import { describe, expect, it, Level, Size, TestType } from '@ohos/hypium';
import { RumView, Segment, SEGMENT_MAX_CHARS, SegmentRecorder } from '../main/ets/internal/SegmentRecorder';
import { Screen, Wireframe } from '../main/ets/internal/WireframeBuilder';

function screenOf(color: string): Screen {
  const box: Wireframe = { id: 2, type: 'shape', x: 0, y: 0, width: 10, height: 10, shapeStyle: { backgroundColor: color } };
  return { width: 360, height: 780, wireframes: [box] };
}

class Harness {
  view: RumView | null = { applicationId: 'app', sessionId: 's1', viewId: 'v1', onError: false };
  time: number = 1000;
  readonly uploaded: Segment[] = [];
  readonly recorded: string[] = [];
  readonly recorder: SegmentRecorder = new SegmentRecorder(() => this.view, (s: Segment) => this.uploaded.push(s),
    (view: RumView) => this.recorded.push(view.sessionId), () => this.time);
}

function types(segment: Segment): string {
  return segment.records.map((r: Record<string, Object>) => {
    const data: Record<string, Object> = r['data'] as Record<string, Object>;
    return r['type'] === 11 ? `11/${data['source']}` : `${r['type']}`;
  }).join(',');
}

export default function segmentRecorderTests(): void {
  describe('SegmentRecorder', (): void => {
    it('startsEveryViewWithAFullSnapshot', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const h: Harness = new Harness();
      h.recorder.onScreen(screenOf('#aa'));
      h.time = 1100;
      h.recorder.onScreen(screenOf('#bb'));
      h.time = 1200;
      h.recorder.onTap(5.4, 6.6);
      h.recorder.flush();
      expect(h.uploaded.length).assertEqual(1);
      const segment: Segment = h.uploaded[0];
      expect(types(segment)).assertEqual('4,6,10,11/0,11/9,11/9');
      expect(segment.start).assertEqual(1000);
      expect(segment.end).assertEqual(1200);
      expect(segment.records_count).assertEqual(6);
      expect(segment.index_in_view).assertEqual(0);
      expect(segment.view['id']).assertEqual('v1');
      expect(segment.source).assertEqual('harmony');
      const tap: Record<string, Object> = segment.records[4]['data'] as Record<string, Object>;
      expect(tap['pointerEventType']).assertEqual('down');
      expect(tap['x']).assertEqual(5);
      expect(tap['y']).assertEqual(7);
    });

    it('saysASessionIsRecordedOnlyOnceAScreenOfItIs', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const h: Harness = new Harness();
      h.recorder.flush();
      expect(h.recorded.length).assertEqual(0);
      h.recorder.onScreen(screenOf('#aa'));
      h.recorder.flush();
      h.view = { applicationId: 'app', sessionId: 's1', viewId: 'v2', onError: false };
      h.recorder.onScreen(screenOf('#bb'));
      expect(h.recorded.join()).assertEqual('s1');
      // Renewed while the app is in the background: nothing of it is recorded until a screen is.
      h.recorder.pause();
      h.view = { applicationId: 'app', sessionId: 's2', viewId: 'v3', onError: false };
      h.recorder.flush();
      h.recorder.onScreen(screenOf('#cc'));
      expect(h.recorded.join()).assertEqual('s1');
      h.recorder.resume();
      h.recorder.onScreen(screenOf('#cc'));
      expect(h.recorded.join()).assertEqual('s1,s2');
    });

    it('nextSegmentReplaysTheCurrentScreen', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const h: Harness = new Harness();
      h.recorder.onScreen(screenOf('#aa'));
      h.recorder.flush();
      // Nothing new since: no upload.
      h.recorder.flush();
      expect(h.uploaded.length).assertEqual(1);
      h.time = 5000;
      h.recorder.onTap(1, 1);
      h.recorder.flush();
      expect(h.uploaded.length).assertEqual(2);
      expect(types(h.uploaded[1])).assertEqual('4,6,10,11/9,11/9');
      expect(h.uploaded[1].index_in_view).assertEqual(1);
    });

    it('cutsTheSegmentWhenTheViewChanges', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const h: Harness = new Harness();
      h.recorder.onScreen(screenOf('#aa'));
      h.view = { applicationId: 'app', sessionId: 's1', viewId: 'v2', onError: false };
      h.recorder.onScreen(screenOf('#aa'));
      h.recorder.flush();
      expect(h.uploaded.length).assertEqual(2);
      expect(h.uploaded[0].view['id']).assertEqual('v1');
      expect(h.uploaded[1].view['id']).assertEqual('v2');
      expect(h.uploaded[1].index_in_view).assertEqual(0);
    });

    it('followsAViewChangeWithoutARedraw', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const h: Harness = new Harness();
      h.recorder.onScreen(screenOf('#aa'));
      h.view = { applicationId: 'app', sessionId: 's1', viewId: 'v2', onError: false };
      // Nothing of the new view is shown before its own first capture: not the old page.
      h.recorder.onTap(1, 1);
      h.recorder.flush();
      expect(h.uploaded.length).assertEqual(1);
      h.time = 1500;
      h.recorder.onScreen(screenOf('#cc'));
      h.recorder.onTap(1, 1);
      h.recorder.flush();
      expect(h.uploaded.length).assertEqual(2);
      expect(types(h.uploaded[1])).assertEqual('4,6,10,11/9,11/9');
      expect(h.uploaded[1].view['id']).assertEqual('v2');
      expect(h.uploaded[1].start).assertEqual(1500);
      const snapshot: Wireframe[] = (h.uploaded[1].records[2]['data'] as Record<string, Object>)['wireframes'] as Wireframe[];
      expect(snapshot[0].shapeStyle?.backgroundColor).assertEqual('#cc');
    });

    it('recordsNothingWithoutARumView', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const h: Harness = new Harness();
      h.view = null;
      h.recorder.onScreen(screenOf('#aa'));
      h.recorder.onTap(1, 1);
      h.recorder.flush();
      expect(h.uploaded.length).assertEqual(0);
    });

    it('handsOverASegmentThatGrowsTooBig', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const h: Harness = new Harness();
      h.recorder.onScreen(screenOf('#aa'));
      // Each screen changes a long text: about 10 KB of mutations per capture.
      const long: string = 'x'.repeat(10 * 1024);
      let captures: number = 0;
      while (h.uploaded.length === 0 && captures < 100) {
        captures++;
        h.time += 100;
        const text: Wireframe = { id: 3, type: 'text', x: 0, y: 0, width: 10, height: 10, text: `${captures}${long}` };
        h.recorder.onScreen({ width: 360, height: 780, wireframes: [text] });
      }
      expect(h.uploaded.length).assertEqual(1);
      const size: number = JSON.stringify(h.uploaded[0].records).length;
      // Handed over before the change that would overflow it, never after.
      expect(size <= SEGMENT_MAX_CHARS && size > SEGMENT_MAX_CHARS - 16 * 1024).assertTrue();
      expect(h.uploaded[0].index_in_view).assertEqual(0);
      // The next segment starts from the screen that did not fit, and plays on its own.
      h.recorder.flush();
      expect(h.uploaded.length).assertEqual(2);
      expect(types(h.uploaded[1])).assertEqual('4,6,10');
      const snapshot: Wireframe[] = (h.uploaded[1].records[2]['data'] as Record<string, Object>)['wireframes'] as Wireframe[];
      expect(snapshot[0].text?.startsWith(`${captures}x`)).assertTrue();
    });

    it('startsANewSegmentWhenTheScreenChangesSize', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const h: Harness = new Harness();
      h.recorder.onScreen(screenOf('#aa'));
      h.time = 1100;
      h.recorder.onScreen(screenOf('#bb'));
      h.time = 1200;
      const rotated: Screen = { width: 780, height: 360, wireframes: screenOf('#bb').wireframes };
      h.recorder.onScreen(rotated);
      h.recorder.flush();
      expect(h.uploaded.length).assertEqual(2);
      expect(types(h.uploaded[0])).assertEqual('4,6,10,11/0');
      const meta: Record<string, Object> = h.uploaded[1].records[0]['data'] as Record<string, Object>;
      expect(meta['width']).assertEqual(780);
      expect(h.uploaded[1].start).assertEqual(1200);
      expect(h.uploaded[1].index_in_view).assertEqual(1);
    });

    it('pausesUntilTheAppShowsSomethingAgain', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const h: Harness = new Harness();
      h.recorder.onScreen(screenOf('#aa'));
      h.recorder.pause();
      expect(h.uploaded.length).assertEqual(1);
      // Ten minutes in the background: no segment spans them.
      h.time = 601000;
      h.recorder.onTap(1, 1);
      // A capture that fires in the background records nothing.
      h.recorder.onScreen(screenOf('#ab'));
      expect(h.recorder.isRecording()).assertFalse();
      h.recorder.flush();
      expect(h.uploaded.length).assertEqual(1);
      h.recorder.resume();
      h.recorder.onScreen(screenOf('#bb'));
      h.recorder.flush();
      expect(h.uploaded.length).assertEqual(2);
      expect(h.uploaded[1].start).assertEqual(601000);
      expect(h.uploaded[1].index_in_view).assertEqual(1);
    });

    it('discardsWhatIsHeldButKeepsCountingTheView', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const h: Harness = new Harness();
      h.recorder.onScreen(screenOf('#aa'));
      h.recorder.onTap(1, 1);
      h.recorder.flush();
      h.recorder.onTap(1, 1);
      h.recorder.discard();
      h.recorder.flush();
      expect(h.uploaded.length).assertEqual(1);
      // The view goes on: its next segment is numbered after the ones already sent.
      h.recorder.onScreen(screenOf('#bb'));
      h.recorder.flush();
      expect(h.uploaded[1].index_in_view).assertEqual(1);
      expect(h.recorder.isRecording()).assertTrue();
      h.view = null;
      expect(h.recorder.isRecording()).assertFalse();
    });

    it('startsFromAScreenThatDoesNotFitRightAfterAFlush', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const h: Harness = new Harness();
      h.recorder.onScreen(screenOf('#aa'));
      h.recorder.flush();
      expect(h.uploaded.length).assertEqual(1);
      // Rotated with nothing new since the flush: the new size still starts a segment.
      h.time = 2000;
      h.recorder.onScreen({ width: 780, height: 360, wireframes: screenOf('#bb').wireframes });
      h.recorder.flush();
      expect(h.uploaded.length).assertEqual(2);
      expect((h.uploaded[1].records[0]['data'] as Record<string, Object>)['width']).assertEqual(780);
      expect(h.uploaded[1].start).assertEqual(2000);
    });

    it('keepsNumberingAViewThatComesBackAfterARefusal', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const h: Harness = new Harness();
      h.recorder.onScreen(screenOf('#aa'));
      h.recorder.flush();
      // Consent refused, then granted again on the same view.
      h.view = null;
      h.recorder.flush();
      h.view = { applicationId: 'app', sessionId: 's1', viewId: 'v1', onError: false };
      h.recorder.onScreen(screenOf('#bb'));
      h.recorder.flush();
      expect(h.uploaded.length).assertEqual(2);
      expect(h.uploaded[1].index_in_view).assertEqual(1);
    });

    it('needsAScreenOnlyForAViewThatHasNone', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const h: Harness = new Harness();
      expect(h.recorder.needsScreen()).assertTrue();
      h.recorder.onScreen(screenOf('#aa'));
      expect(h.recorder.needsScreen()).assertFalse();
      h.recorder.flush();
      expect(h.recorder.needsScreen()).assertFalse();
      // A view that started without a redraw, then the same view in a renewed session.
      h.view = { applicationId: 'app', sessionId: 's1', viewId: 'v2', onError: false };
      h.recorder.flush();
      expect(h.recorder.needsScreen()).assertTrue();
      h.recorder.onScreen(screenOf('#aa'));
      h.view = { applicationId: 'app', sessionId: 's2', viewId: 'v2', onError: false };
      h.recorder.flush();
      expect(h.recorder.needsScreen()).assertTrue();
      h.recorder.onScreen(screenOf('#aa'));
      // Nothing recorded: no capture, until recording is allowed again.
      h.view = null;
      expect(h.recorder.needsScreen()).assertFalse();
      h.recorder.flush();
      h.view = { applicationId: 'app', sessionId: 's2', viewId: 'v2', onError: false };
      h.recorder.flush();
      expect(h.recorder.needsScreen()).assertTrue();
      h.recorder.onScreen(screenOf('#aa'));
      // In the background, and back from it.
      h.recorder.pause();
      expect(h.recorder.needsScreen()).assertFalse();
      h.recorder.resume();
      expect(h.recorder.needsScreen()).assertTrue();
      h.recorder.onScreen(screenOf('#aa'));
      h.recorder.discard();
      expect(h.recorder.needsScreen()).assertTrue();
    });
  });
}