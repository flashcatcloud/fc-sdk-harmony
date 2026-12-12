import { diffWireframes, Screen, Wireframe, WireframeMutations } from './WireframeBuilder';
import { ScreenSink } from './WindowRecorder';

// Record types and incremental sources of the Session Replay mobile format.
const META = 4;
const FOCUS = 6;
const FULL_SNAPSHOT = 10;
const INCREMENTAL_SNAPSHOT = 11;
const SOURCE_MUTATION = 0;
const SOURCE_POINTER_INTERACTION = 9;
// A segment is handed over once its records reach this many characters, well
// inside what storage takes for one event (MAX_EVENT_BYTES, in UTF-8 bytes,
// where a character can take three).
export const SEGMENT_MAX_CHARS = 128 * 1024;

/** The RUM session and view the screen belongs to right now, or null when RUM records nothing. */
export interface RumView {
  applicationId: string
  sessionId: string
  viewId: string
}

/** One uploadable segment: its records and what they belong to. */
export interface Segment {
  application: Record<string, string>
  session: Record<string, string>
  view: Record<string, string>
  start: number
  end: number
  records_count: number
  index_in_view: number
  has_full_snapshot: boolean
  source: string
  records: Record<string, Object>[]
}

/**
 * Turns screens and taps into Session Replay records, one segment at a time.
 * Every segment starts with a full snapshot, so each plays on its own; the
 * changes after it are recorded as mutations.
 */
export class SegmentRecorder implements ScreenSink {
  private readonly currentView: () => RumView | null;
  private readonly upload: (segment: Segment) => void;
  private readonly now: () => number;
  private view: RumView | null = null;
  private screen: Screen | null = null;
  private records: Record<string, Object>[] = [];
  private indexInView: number = 0;
  // Characters of the records so far, as JSON.
  private size: number = 0;
  // Whether the segment holds anything not uploaded yet (beyond the snapshot it starts with).
  private pending: boolean = false;

  constructor(currentView: () => RumView | null, upload: (segment: Segment) => void, now: () => number = Date.now) {
    this.currentView = currentView;
    this.upload = upload;
    this.now = now;
  }

  onScreen(screen: Screen): void {
    if (!this.followView()) {
      return;
    }
    const timestamp: number = this.now();
    if (this.screen === null) {
      this.startSegment(screen, timestamp);
      this.pending = true;
      return;
    }
    if (screen.width !== this.screen.width || screen.height !== this.screen.height) {
      // Rotated or resized: the size is only said at the start of a segment.
      this.ship();
      this.startSegment(screen, timestamp);
      this.pending = true;
      return;
    }
    const mutations: WireframeMutations | undefined = diffWireframes(this.screen.wireframes, screen.wireframes);
    this.screen = screen;
    if (mutations === undefined) {
      return;
    }
    const data: Record<string, Object> = {
      'source': SOURCE_MUTATION,
      'adds': mutations.adds,
      'removes': mutations.removes,
      'updates': mutations.updates
    };
    this.push(INCREMENTAL_SNAPSHOT, timestamp, data);
    if (this.size >= SEGMENT_MAX_CHARS) {
      this.ship();
    }
  }

  onTap(x: number, y: number): void {
    if (!this.followView() || this.screen === null) {
      return;
    }
    const timestamp: number = this.now();
    for (const pointerEventType of ['down', 'up']) {
      const data: Record<string, Object> = {
        'source': SOURCE_POINTER_INTERACTION,
        'pointerEventType': pointerEventType,
        'pointerType': 'touch',
        'pointerId': 0,
        'x': Math.round(x),
        'y': Math.round(y)
      };
      this.push(INCREMENTAL_SNAPSHOT, timestamp, data);
    }
  }

  /**
   * Hands the segment to the uploader if it holds anything new, then starts the
   * next one from the screen as it is now.
   */
  flush(): void {
    // A view that changed without a redraw still gets its own segment, from the screen as it is.
    this.followView();
    this.ship();
  }

  /**
   * Follows RUM to its current view: closes the segment of a view that ended,
   * and starts the new view's first segment from the screen already on display.
   * False when RUM records nothing right now.
   */
  private followView(): boolean {
    const view: RumView | null = this.currentView();
    if (this.view !== null && (view === null || view.viewId !== this.view.viewId ||
      view.sessionId !== this.view.sessionId)) {
      this.ship();
      const screen: Screen | null = this.screen;
      this.reset();
      if (view !== null && screen !== null) {
        this.view = view;
        this.startSegment(screen, this.now());
        this.pending = true;
      }
    }
    if (view === null) {
      return false;
    }
    this.view = view;
    return true;
  }

  /** Hands the segment over if it holds anything new, then starts the next one from the current screen. */
  private ship(): void {
    if (!this.pending || this.view === null || this.screen === null) {
      return;
    }
    const records: Record<string, Object>[] = this.records;
    const first: Record<string, Object> = records[0];
    const last: Record<string, Object> = records[records.length - 1];
    this.upload({
      application: { 'id': this.view.applicationId },
      session: { 'id': this.view.sessionId },
      view: { 'id': this.view.viewId },
      start: first['timestamp'] as number,
      end: last['timestamp'] as number,
      records_count: records.length,
      index_in_view: this.indexInView,
      has_full_snapshot: true,
      source: 'harmony',
      records: records
    });
    this.indexInView++;
    this.startSegment(this.screen, this.now());
  }

  private reset(): void {
    this.view = null;
    this.screen = null;
    this.records = [];
    this.size = 0;
    this.indexInView = 0;
    this.pending = false;
  }

  private startSegment(screen: Screen, timestamp: number): void {
    this.screen = screen;
    this.records = [];
    this.size = 0;
    this.pending = false;
    this.push(META, timestamp, { 'width': screen.width, 'height': screen.height, 'href': '' });
    this.push(FOCUS, timestamp, { 'has_focus': true });
    this.push(FULL_SNAPSHOT, timestamp, { 'wireframes': screen.wireframes as Wireframe[] });
    this.pending = false;
  }

  private push(type: number, timestamp: number, data: Record<string, Object>): void {
    const record: Record<string, Object> = { 'type': type, 'timestamp': timestamp, 'data': data };
    this.records.push(record);
    this.size += JSON.stringify(record).length + 1;
    this.pending = true;
  }

}
