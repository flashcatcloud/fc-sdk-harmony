import { describe, expect, it, Level, Size, TestType } from '@ohos/hypium';
import { UIContext } from '@kit.ArkUI';
import { MOTION_FILTERS, MotionReads, Showing } from '../main/ets/internal/MotionReads';
import { MAX_MOTION_READS, ScreenSink, WindowRecorder } from '../main/ets/internal/WindowRecorder';
import {
  buildScreen, InspectorNode, Screen, SESSION_REPLAY_HIDDEN, TextAndInputPrivacy, Wireframe
} from '../main/ets/internal/WireframeBuilder';

const SHOWN: Showing = { visible: true, opacity: 1, clips: false };

function node(type: string, id: number, y: number, attrs?: Record<string, Object>, children?: InspectorNode[]): InspectorNode {
  return { $type: type, $ID: id, $rect: `[0.00, ${y}.00],[100.00,${y + 20}.00]`, $attrs: attrs, $children: children };
}

function windowOf(children: InspectorNode[]): InspectorNode {
  return { $type: 'root', width: '100.0', height: '1000.0', $resolution: '1.0', $children: children };
}

function draw(root: InspectorNode): Wireframe[] {
  return buildScreen(root, TextAndInputPrivacy.MASK_SENSITIVE_INPUTS).wireframes;
}

function textsOf(wireframes: Wireframe[]): string {
  return wireframes.filter((w: Wireframe) => w.text !== undefined).map((w: Wireframe) => w.text).join(',');
}

/** A window that redraws every 20 ms while `moving`, and the sink its recorder reports to. */
class FakeWindow implements ScreenSink {
  /** One letter per read: F(ull) or M(otion). */
  reads: string = '';
  screens: Screen[] = [];
  recording: boolean = true;
  newView: boolean = false;
  readonly recorder: WindowRecorder;
  private onDraw: () => void = (): void => {};
  private readonly ticker: number;
  moving: boolean = true;

  constructor() {
    const ui: UIContext = {
      getUIObserver: () => ({
        on: (type: string, callback: () => void): void => {
          if (type === 'willDraw') {
            this.onDraw = callback;
          }
        },
        off: (_type: string): void => {}
      }),
      getHostContext: () => undefined,
      getFrameNodeByUniqueId: (_id: number) => ({
        isVisible: (): boolean => true, getOpacity: (): number => 1, isClipToFrame: (): boolean => false,
        getParent: (): null => null
      }),
      getFilteredInspectorTree: (filters: string[]): string => {
        const motion: boolean = filters === MOTION_FILTERS;
        this.reads += motion ? 'M' : 'F';
        const attrs: Record<string, Object> = { 'content': `read ${this.reads.length}` };
        if (!motion) {
          attrs['fontColor'] = '#FF112233';
        }
        return JSON.stringify(windowOf([node('Text', 5, 0, attrs)]));
      }
    } as Object as UIContext;
    this.recorder = new WindowRecorder(ui, TextAndInputPrivacy.MASK_SENSITIVE_INPUTS, this);
    this.recorder.start();
    this.ticker = setInterval(() => {
      if (this.moving) {
        this.onDraw();
      }
    }, 20);
  }

  onScreen(screen: Screen): void {
    this.screens.push(screen);
    this.newView = false;
  }

  onTap(): void {
  }

  isRecording(): boolean {
    return this.recording;
  }

  needsScreen(): boolean {
    return this.newView;
  }

  /** Runs until `count` reads were made. */
  async until(count: number): Promise<void> {
    for (let i = 0; i < 1000 && this.reads.length < count; i++) {
      await wait(10);
    }
  }

  close(): void {
    clearInterval(this.ticker);
    this.recorder.stop();
  }
}

function wait(ms: number): Promise<void> {
  return new Promise<void>((resolve: () => void) => setTimeout(resolve, ms));
}

export default function motionReadsTests(): void {
  describe('MotionReads', (): void => {
    it('drawsAKnownNodeWhereItIsNowAsItLookedBefore', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const reads: MotionReads = new MotionReads(() => SHOWN);
      expect(reads.isReady()).assertFalse();
      reads.remember(windowOf([node('Text', 5, 100,
        { 'content': 'old', 'fontColor': '#FF112233', 'backgroundColor': '#FF445566' } as Record<string, Object>)]));
      expect(reads.isReady()).assertTrue();
      const moved: InspectorNode = windowOf([node('Text', 5, 60, { 'content': 'new' } as Record<string, Object>),
        node('Text', 6, 80, { 'content': 'fresh' } as Record<string, Object>)]);
      reads.complete(moved);
      const drawn: Wireframe[] = draw(moved);
      expect(drawn.map((w: Wireframe) => `${w.type}@${w.y}`).join()).assertEqual('shape@60,text@60,text@80');
      expect(drawn[0].shapeStyle?.backgroundColor).assertEqual('#445566ff');
      expect(drawn[1].textStyle?.color).assertEqual('#112233ff');
      expect(textsOf(drawn)).assertEqual('new,fresh');
      reads.clear();
      expect(reads.isReady()).assertFalse();
    });

    it('leavesOutWhatDoesNotShowNow', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const showing: Map<number, Showing> = new Map<number, Showing>([
        [1, SHOWN], [2, { visible: false, opacity: 1, clips: false }], [3, { visible: true, opacity: 0, clips: false }],
        [4, SHOWN], [6, SHOWN], [7, SHOWN], [8, { visible: true, opacity: 1, clips: true }], [9, SHOWN]
      ]);
      const reads: MotionReads = new MotionReads((id: number) => showing.get(id));
      const text = (id: number, y: number, name: string): InspectorNode =>
        node('Text', id, y, { 'content': name } as Record<string, Object>);
      // Every one of them showed at the last full read.
      reads.remember(windowOf([text(1, 0, 'a'), text(2, 20, 'b'), text(3, 40, 'c'), text(5, 60, 'd')]));
      const moved: InspectorNode = windowOf([text(1, 0, 'shown'), text(2, 20, 'hidden since'), text(3, 40, 'faded out'),
        text(5, 60, 'cannot be told'),
        node('Column', 2, 80, undefined, [text(4, 80, 'inside a hidden one')]),
        node('Row', 6, 100, { 'id': `${SESSION_REPLAY_HIDDEN}-card` } as Record<string, Object>, [text(7, 100, 'marked hidden')]),
        node('Column', 8, 120, undefined, [text(9, 200, 'cut off')]),
        node('Text', -1, 160, { 'content': 'no id' } as Record<string, Object>)]);
      reads.complete(moved);
      const drawn: Wireframe[] = draw(moved);
      expect(textsOf(drawn)).assertEqual('shown');
      expect(drawn.filter((w: Wireframe) => w.type === 'placeholder').map((w: Wireframe) => w.label).join()).assertEqual('Hidden');
    });

    it('recordsNothingTypedAndNoStateItDoesNotKnow', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const reads: MotionReads = new MotionReads(() => SHOWN);
      reads.remember(windowOf([node('TextInput', 5, 0,
        { 'type': 'InputType.Password', 'text': 'secret' } as Record<string, Object>),
        node('Checkbox', 6, 20, { 'select': 'true' } as Record<string, Object>)]));
      const moved: InspectorNode = windowOf([node('TextInput', 5, 0, {}),
        node('TextInput', 7, 40, { 'content': 'typed' } as Record<string, Object>),
        node('Checkbox', 6, 60), node('Checkbox', 8, 80), node('Radio', 9, 100), node('Slider', 10, 120)]);
      reads.complete(moved);
      const drawn: Wireframe[] = draw(moved);
      // The input as it was, one without its text, and the known check box, still checked.
      expect(textsOf(drawn)).assertEqual('***,,\u2713');
      // The controls not read yet are not guessed at.
      expect(drawn.some((w: Wireframe) => w.y >= 80)).assertFalse();
    });

    it('readsAMovingScreenLightlyAndInFullOnceItSettles', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0,
      async (): Promise<void> => {
        const w: FakeWindow = new FakeWindow();
        await w.until(3);
        expect(w.reads).assertEqual('FMM');
        const moving: Wireframe = w.screens[2].wireframes[0];
        expect(moving.text).assertEqual('read 3');
        expect(moving.textStyle?.color).assertEqual('#112233ff');
        w.moving = false;
        await w.until(4);
        expect(w.reads).assertEqual('FMMF');
        // Settled and read: nothing more to read.
        await wait(400);
        expect(w.reads).assertEqual('FMMF');
        w.close();
      });

    it('readsInFullForANewViewAndNowAndThenWhileMoving', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0,
      async (): Promise<void> => {
        const w: FakeWindow = new FakeWindow();
        const looping: FakeWindow = new FakeWindow();
        const paused: FakeWindow = new FakeWindow();
        await w.until(2);
        w.newView = true;
        await w.until(4);
        expect(w.reads).assertEqual('FMFM');
        w.close();
        // Not recorded for a while: what was read before is of no use.
        await paused.until(3);
        paused.recording = false;
        await wait(1300);
        paused.recording = true;
        const before: number = paused.reads.length;
        await paused.until(before + 1);
        expect(paused.reads.substring(before)).assertEqual('F');
        paused.close();
        await looping.until(MAX_MOTION_READS + 3);
        expect(looping.reads).assertEqual(`F${'M'.repeat(MAX_MOTION_READS)}FM`);
        looping.close();
      });
  });
}
