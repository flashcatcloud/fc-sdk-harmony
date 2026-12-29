import { Segment } from './SegmentRecorder';

/** How much of a session is held before its error, as RUM holds events for `sessionOnError`. */
export const HELD_DURATION_MS = 60 * 1000;
// Characters of the segments held, as JSON: at most two bytes each in memory, three in storage.
export const HELD_MAX_CHARS = 1024 * 1024;

interface HeldSegment {
  start: number
  line: string
}

/** The last minute of the replay of one session, in memory until the session errors. */
export class HeldReplay {
  private sessionId: string = '';
  private segments: HeldSegment[] = [];
  private size: number = 0;

  hold(segment: Segment): void {
    if (segment.session['id'] !== this.sessionId) {
      this.clear();
      this.sessionId = segment.session['id'];
    }
    // As text: smaller than the records, and what storage takes in the end.
    const line: string = JSON.stringify(segment);
    this.segments.push({ start: segment.start, line: line });
    this.size += line.length;
    // A segment shows the screen until the next one starts: the one on screen when the minute
    // began stays, and so does the newest, however long the screen has not changed.
    const from: number = segment.end - HELD_DURATION_MS;
    while (this.segments.length > 1 && (this.segments[1].start <= from || this.size > HELD_MAX_CHARS)) {
      this.size -= this.segments[0].line.length;
      this.segments.shift();
    }
  }

  /** Hands over what is held of `sessionId`, oldest first, and holds nothing more. */
  take(sessionId: string): Segment[] {
    if (this.sessionId !== sessionId) {
      return [];
    }
    const held: Segment[] = this.segments.map((s: HeldSegment) => JSON.parse(s.line) as Segment);
    this.clear();
    return held;
  }

  clear(): void {
    this.sessionId = '';
    this.segments = [];
    this.size = 0;
  }
}
