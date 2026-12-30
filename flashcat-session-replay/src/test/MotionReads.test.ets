import { describe, expect, it, Level, Size, TestType } from '@ohos/hypium';
import { UIContext } from '@kit.ArkUI';
import { MOTION_FILTERS, MotionReads, Showing } from '../main/ets/internal/MotionReads';
import { ScreenSink, WindowRecorder } from '../main/ets/internal/WindowRecorder';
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

  constructor(maxMotionReads?: number) {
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
    this.recorder = new WindowRecorder(ui, TextAndInputPrivacy.MASK_SENSITIVE_INPUTS, this, maxMotionReads);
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

    it('showsNoLabelOrStateOfAnotherItemsRecycledNode', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      // The attributes only a full read gives, and the one text a motion read does.
      const controls = (full: boolean): InspectorNode[] => {
        const of = (attrs: Record<string, Object>): Record<string, Object> => full ? attrs : {};
        return [
          node('Button', 11, 0, of({ 'label': 'Buy', 'backgroundColor': '#FF445566' })),
          node('Select', 12, 20, of({ 'value': 'Option' })),
          node('Search', 13, 40, of({ 'value': 'Query' })),
          node('TextInput', 14, 60, of({ 'text': 'Typed' })),
          node('TextArea', 15, 80, of({ 'placeholder': 'Hint' })),
          node('Checkbox', 16, 100, of({ 'select': 'true' })),
          node('Radio', 17, 120, of({ 'checked': 'true' })),
          node('Toggle', 18, 140, of({ 'type': 'ToggleType.Switch', 'isOn': 'true' })),
          node('Slider', 19, 160, of({ 'constructor': '{"value":"50"}' })),
          node('Progress', 20, 180, of({ 'type': 'ProgressType.Linear', 'value': '50' })),
          node('Text', 21, 200, { 'content': full ? 'Row 1' : 'Row 9' })
        ];
      };
      // As apps nest them, with every node where it was: another item may have taken its exact place.
      const windowWith = (container: string, full: boolean): InspectorNode => {
        const list: InspectorNode = node(container, 1, 0, {}, [node('ListItem', 2, 0, {}, [node('Row', 3, 0, {}, controls(full))])]);
        list.$rect = '[0.00, 0.00],[100.00,900.00]';
        return windowOf([list]);
      };
      const drawnIn = (container: string): Wireframe[] => {
        const reads: MotionReads = new MotionReads(() => SHOWN);
        reads.remember(windowWith(container, true));
        const moved: InspectorNode = windowWith(container, false);
        reads.complete(moved);
        return draw(moved);
      };
      ['List', 'Grid', 'WaterFlow', 'Swiper'].forEach((container: string) => {
        const drawn: Wireframe[] = drawnIn(container);
        expect(textsOf(drawn).split(',').filter((t: string) => t.length > 0).join()).assertEqual('Row 9');
        // The button's box is all that is left of the controls.
        expect(drawn.filter((w: Wireframe) => w.type === 'shape').map((w: Wireframe) => w.y).join()).assertEqual('0');
      });
      // A container that keeps its nodes.
      const kept: Wireframe[] = drawnIn('Scroll');
      expect(textsOf(kept)).assertEqual('Buy,Option,Query,Typed,Hint,\u2713,\u2713,Row 9');
      expect([140, 160, 180].every((y: number) => kept.some((w: Wireframe) => w.y >= y && w.y < y + 20))).assertTrue();
    });

    it('asksForWhatHidingNeeds', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      // Without `id`, what the app marks hidden would be recorded as soon as it scrolls in.
      expect([...MOTION_FILTERS].sort().join()).assertEqual('content,id,src');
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

    it('readsAViewsFirstScreenInFull', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
      const w: FakeWindow = new FakeWindow();
      await w.until(2);
      w.newView = true;
      await w.until(3);
      expect(w.reads).assertEqual('FMF');
      w.close();
    });

    it('readsInFullAfterNothingWasRecorded', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
      const w: FakeWindow = new FakeWindow();
      await w.until(1);
      w.recording = false;
      await wait(1300);
      w.recording = true;
      await w.until(2);
      expect(w.reads).assertEqual('FF');
      w.close();
    });

    it('readsAScreenThatNeverSettlesInFullNowAndThen', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0,
      async (): Promise<void> => {
        const w: FakeWindow = new FakeWindow(2);
        await w.until(4);
        expect(w.reads).assertEqual('FMMF');
        w.close();
      });
  });
}
