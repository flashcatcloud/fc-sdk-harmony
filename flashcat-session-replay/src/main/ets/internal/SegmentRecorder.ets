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
  /** Its session is recorded only for the error it may report, not drawn by the replay sample rate. */
  onError: boolean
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
  private readonly upload: (segment: Segment, onError: boolean) => void;
  private readonly now: () => number;
  private view: RumView | null = null;
  private screen: Screen | null = null;
  private records: Record<string, Object>[] = [];
  private indexInView: number = 0;
  // Characters of the records so far, as JSON.
  private size: number = 0;
  // Whether the segment holds anything not uploaded yet (beyond the snapshot it starts with).
  private pending: boolean = false;
  // Between pause() and resume(): the app is in the background or has no window.
  private paused: boolean = false;
  private readonly onSessionRecorded: (view: RumView) => void;
  // The last session a screen was recorded in.
  private recordedSessionId: string = '';

  /** `onSessionRecorded` is called once per session, when its first screen is recorded. */
  constructor(currentView: () => RumView | null, upload: (segment: Segment, onError: boolean) => void,
    onSessionRecorded: (view: RumView) => void, now: () => number = Date.now) {
    this.currentView = currentView;
    this.upload = upload;
    this.onSessionRecorded = onSessionRecorded;
    this.now = now;
  }

  onScreen(screen: Screen): void {
    if (this.paused || !this.followView()) {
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
      this.ship(screen);
      this.pending = true;
      return;
    }
    const mutations: WireframeMutations | undefined = diffWireframes(this.screen.wireframes, screen.wireframes);
    if (mutations === undefined) {
      this.screen = screen;
      return;
    }
    const record: Record<string, Object> = this.recordOf(INCREMENTAL_SNAPSHOT, timestamp, {
      'source': SOURCE_MUTATION,
      'adds': mutations.adds,
      'removes': mutations.removes,
      'updates': mutations.updates
    });
    const size: number = JSON.stringify(record).length + 1;
    if (this.size + size > SEGMENT_MAX_CHARS) {
      // Full: the next segment starts from this screen, which already holds the change.
      this.ship(screen);
      this.pending = true;
      return;
    }
    this.screen = screen;
    this.add(record, size);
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
    this.followView();
    this.ship(this.screen);
  }

  /**
   * Hands the segment over and records nothing more until the next capture
   * (the app went to the background or the SDK stops): the next segment starts
   * when the app shows something again, not now.
   */
  pause(): void {
    this.followView();
    this.ship(null);
    this.screen = null;
    this.paused = true;
  }

  /** The app shows something again: the next capture starts a segment. */
  resume(): void {
    this.paused = false;
  }

  /**
   * Forgets what is held and not handed over yet (consent revoked, data cleared).
   * The view goes on, and so does its segment numbering; its session is announced
   * again with its next screen.
   */
  discard(): void {
    this.recordedSessionId = '';
    this.screen = null;
    this.records = [];
    this.size = 0;
    this.pending = false;
  }

  /** Whether anything captured now would be recorded: not paused, RUM keeps the session and has a view. */
  isRecording(): boolean {
    return !this.paused && this.currentView() !== null;
  }

  /**
   * Whether the current view has no screen yet although it would be recorded: a view that started without a
   * redraw, the app back from the background, recording allowed again. Only a capture gives it one.
   */
  needsScreen(): boolean {
    if (this.paused) {
      return false;
    }
    const view: RumView | null = this.currentView();
    return view !== null && (this.screen === null || this.view === null ||
      view.viewId !== this.view.viewId || view.sessionId !== this.view.sessionId);
  }

  /**
   * Follows RUM to its current view: closes the segment of a view that ended.
   * The new view's first segment starts with its own first capture, not with
   * what the previous page showed. False when RUM records nothing right now.
   */
  private followView(): boolean {
    const view: RumView | null = this.currentView();
    if (view === null) {
      // Nothing recorded for now (consent refused, RUM between views): hand over what is held.
      // The view is remembered, so if the same view comes back its numbering goes on.
      this.ship(null);
      this.screen = null;
      return false;
    }
    if (this.view !== null && (view.viewId !== this.view.viewId || view.sessionId !== this.view.sessionId)) {
      this.ship(null);
      this.reset();
    }
    this.view = view;
    return true;
  }

  /** Hands the segment over if it holds anything new, then starts the next one from `next`, if any. */
  private ship(next: Screen | null): void {
    if (!this.pending || this.view === null || this.screen === null) {
      // Nothing new to hand over, but a screen that could not be added as a change still starts the next segment.
      if (next !== null && next !== this.screen && this.view !== null) {
        this.startSegment(next, this.now());
      }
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
    }, this.view.onError);
    this.indexInView++;
    if (next !== null) {
      this.startSegment(next, this.now());
    } else {
      this.records = [];
      this.size = 0;
      this.pending = false;
    }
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
    if (this.view !== null && this.view.sessionId !== this.recordedSessionId) {
      this.recordedSessionId = this.view.sessionId;
      this.onSessionRecorded(this.view);
    }
    this.screen = screen;
    this.records = [];
    this.size = 0;
    this.pending = false;
    this.push(META, timestamp, { 'width': screen.width, 'height': screen.height, 'href': '' });
    this.push(FOCUS, timestamp, { 'has_focus': true });
    this.push(FULL_SNAPSHOT, timestamp, { 'wireframes': screen.wireframes as Wireframe[] });
    this.pending = false;
  }

  private recordOf(type: number, timestamp: number, data: Record<string, Object>): Record<string, Object> {
    return { 'type': type, 'timestamp': timestamp, 'data': data };
  }

  private push(type: number, timestamp: number, data: Record<string, Object>): void {
    const record: Record<string, Object> = this.recordOf(type, timestamp, data);
    this.add(record, JSON.stringify(record).length + 1);
  }

  private add(record: Record<string, Object>, size: number): void {
    this.records.push(record);
    this.size += size;
    this.pending = true;
  }

}
