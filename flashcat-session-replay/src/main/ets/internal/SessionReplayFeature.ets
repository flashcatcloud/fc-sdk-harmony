import { UIContext } from '@kit.ArkUI';
import {
  EventWriter, Feature, FeatureEventReceiver, FeatureScope, FlashcatContext, FlashcatLog, RUM_FEATURE_NAME, SdkCore,
  SESSION_REPLAY_FEATURE_NAME, TrackingConsent
} from '@flashcatcloud/core';
import { SessionReplayConfiguration } from '../SessionReplayConfiguration';
import { HeldReplay } from './HeldReplay';
import { RumView, Segment, SegmentRecorder } from './SegmentRecorder';
import { ReplayBatchSender } from './ReplayBatchSender';
import { uiContextOnceLoaded, WindowRecorder } from './WindowRecorder';

// A segment is cut at least this often, so a replay is never far behind the session.
const FLUSH_INTERVAL_MS = 5000;

/**
 * Whether a session is recorded, drawn from its id: the same answer in every
 * process the session lives through, so a relaunch inside a session does not
 * leave holes in its replay. Independent of RUM's own draw.
 */
export function isSessionRecorded(sessionId: string, sampleRate: number): boolean {
  if (sampleRate >= 100) {
    return true;
  }
  if (sampleRate <= 0) {
    return false;
  }
  const hex: string = sessionId.replace(/-/g, '');
  const n: number = parseInt(hex.substring(hex.length - 8), 16);
  return !isNaN(n) && n / 0xffffffff * 100 < sampleRate;
}

/**
 * Records every window of the app while a sampled RUM session is running.
 * The core tells it about windows (`window_stage_created` / `_destroyed`).
 */
export class SessionReplayFeature implements Feature, FeatureEventReceiver {
  readonly name: string = SESSION_REPLAY_FEATURE_NAME;
  readonly sendBatch: (events: string[]) => Promise<number>;
  private readonly core: SdkCore;
  // Between app_background and app_foreground: a new window does not resume recording then.
  private inBackground: boolean = false;
  private readonly configuration: SessionReplayConfiguration;
  private readonly segments: SegmentRecorder;
  private readonly held: HeldReplay = new HeldReplay();
  private readonly windows: Map<Object, WindowRecorder | null> = new Map<Object, WindowRecorder | null>();
  // The replay draw of each RUM session, made once per session.
  private sampledSessionId: string = '';
  private sessionRecorded: boolean = false;
  private flushTimer: number = -1;
  private attachAttempts: number = 0;
  private readonly attempts: Map<Object, number> = new Map<Object, number>();

  constructor(core: SdkCore, configuration: SessionReplayConfiguration) {
    this.core = core;
    this.configuration = configuration;
    const sender: ReplayBatchSender = new ReplayBatchSender(core);
    this.sendBatch = (events: string[]): Promise<number> => sender.send(events);
    this.segments = new SegmentRecorder(() => this.currentView(),
      (segment: Segment, onError: boolean) => this.keep(segment, onError),
      (view: RumView) => this.onSessionRecorded(view));
  }

  /** The first screen of a session is recorded: from now on RUM says its events have a replay. */
  private onSessionRecorded(view: RumView): void {
    this.held.clear(); // of an earlier session, which ended without an error
    if (view.onError) {
      this.core.updateFeatureContext(this.name, { 'error_session_id': view.sessionId });
      if (!this.isReleased(view.sessionId)) {
        return; // no replay to speak of until the session errors
      }
    }
    this.core.updateFeatureContext(this.name, { 'recorded_session_id': view.sessionId });
    // The current view was reported before that.
    this.core.getFeature(RUM_FEATURE_NAME)?.sendEvent({ 'type': 'session_replay_started' });
  }

  /** Stores a segment, or holds it while its session has not reported the error it is recorded for. */
  private keep(segment: Segment, onError: boolean): void {
    if (onError && !this.isReleased(segment.session['id'])) {
      this.held.hold(segment);
    } else {
      this.write(segment, true);
    }
  }

  private isReleased(sessionId: string): boolean {
    return this.rumContext()?.['session.replay_released'] === sessionId;
  }

  /**
   * RUM: the session reported its error (see ReplayOnError in the RUM module,
   * which marks the session released once this returns).
   */
  private release(sessionId: string): void {
    this.segments.flush(); // up to the error: held with the rest
    const held: Segment[] = this.held.take(sessionId);
    if (held.length === 0) {
      return;
    }
    // On disk now, uploaded at the usual pace: an outage that hits every client at once must not
    // have them all send a minute of replay at that instant.
    held.forEach((segment: Segment) => this.write(segment, false));
    this.core.updateFeatureContext(this.name, { 'recorded_session_id': sessionId });
  }

  private rumContext(): Record<string, Object> | undefined {
    return this.core.getContext().featureContext[RUM_FEATURE_NAME];
  }

  /**
   * Stores a segment: the core uploads it from disk, so it survives the app
   * being killed or offline, and follows tracking consent like any event.
   */
  private write(segment: Segment, uploadNow: boolean): void {
    const scope: FeatureScope | null = this.core.getFeature(this.name);
    if (scope === null) {
      return;
    }
    scope.withWriteContext((_context: FlashcatContext, writer: EventWriter) => {
      if (!writer.write(segment as Object as Record<string, Object>, uploadNow)) {
        FlashcatLog.d(`replay: segment not stored (${segment.records_count} records)`);
      }
    });
  }

  onInitialize(): void {
    this.core.setEventReceiver(this.name, this);
    for (const context of this.core.liveWindowContexts()) {
      this.attach(context);
    }
    this.flushTimer = setInterval(() => {
      try {
        this.segments.flush();
        // Reading the screen blocks the main thread: a window that did not redraw is read again
        // only for a view that has no screen yet.
        if (this.segments.needsScreen()) {
          this.windows.forEach((recorder: WindowRecorder | null) => recorder?.refresh());
        }
      } catch (e) {
        FlashcatLog.e(`replay: flush failed: ${e instanceof Error ? e.message : 'error'}`);
      }
    }, FLUSH_INTERVAL_MS);
    FlashcatLog.d(`replay: enabled (sampleRate=${this.configuration.replaySampleRate})`);
  }

  onStop(): void {
    this.core.removeEventReceiver(this.name);
    if (this.flushTimer !== -1) {
      clearInterval(this.flushTimer);
      this.flushTimer = -1;
    }
    this.windows.forEach((recorder: WindowRecorder | null) => recorder?.stop());
    this.windows.clear();
    // The last segment was stored on sdk_stopping: storage is closed by now.
  }

  onReceive(event: Record<string, Object>): void {
    const type: Object | undefined = event['type'];
    if (type === 'app_foreground') {
      this.inBackground = false;
      this.segments.resume();
      return;
    }
    if (type === 'app_background' || type === 'sdk_stopping') {
      this.inBackground = true;
      // Nothing is recorded until the app is back: no segment spans the time away.
      // The process may be frozen or killed, or storage closed, from here on: store what is
      // recorded. The next segment starts when the app shows something again.
      this.segments.pause();
      return;
    }
    if (type === 'flush') {
      // Flashcat.flush(), also on the way down after a crash.
      this.segments.flush();
      return;
    }
    if (type === 'session_replay_release') {
      this.release(event['session_id'] as string);
      return;
    }
    if (type === 'consent_revoked' || type === 'data_cleared') {
      this.segments.discard();
      this.held.clear();
      return;
    }
    const context: Object | undefined = event['context'];
    if (context === undefined) {
      return;
    }
    if (event['type'] === 'window_stage_created') {
      this.attach(context);
    } else if (event['type'] === 'window_stage_destroyed') {
      this.windows.get(context)?.stop();
      this.windows.delete(context);
      this.attempts.delete(context);
      if (Array.from(this.windows.values()).every((recorder: WindowRecorder | null) => recorder === null)) {
        // No window left to read: the next segment starts with the next window's own screen.
        this.segments.pause();
      } else {
        this.segments.flush();
        // The screen may be the closed window's, and one that was only covered need not redraw.
        this.windows.forEach((recorder: WindowRecorder | null) => recorder?.refresh());
      }
    }
  }

  private attach(context: Object): void {
    if (this.windows.has(context)) {
      return;
    }
    // Claimed now, so a second notice while the window is looked up attaches nothing.
    this.windows.set(context, null);
    const attempt: number = ++this.attachAttempts;
    this.attempts.set(context, attempt);
    // Not once it is gone, or destroyed and created again: that later attach owns it.
    const wanted = (): boolean => this.attempts.get(context) === attempt && this.windows.get(context) === null;
    uiContextOnceLoaded(context, wanted).then((ui: UIContext | null) => {
      if (ui === null || !wanted()) {
        return;
      }
      const recorder: WindowRecorder = new WindowRecorder(ui, this.configuration.textAndInputPrivacy, this.segments);
      this.windows.set(context, recorder);
      if (!this.inBackground) {
        this.segments.resume();
      }
      try {
        recorder.start();
      } catch (e) {
        // Release whatever observers it did register before failing.
        recorder.stop();
        throw e instanceof Error ? e : new Error('window not observed');
      }
    }).catch((e: Error) => {
      if (this.attempts.get(context) === attempt) {
        this.windows.delete(context);
      }
      FlashcatLog.e(`replay: no window to record: ${e.message}`);
    });
  }

  /** The RUM view being recorded, or null when RUM has none or this session is not recorded. */
  private currentView(): RumView | null {
    if (this.core.getTrackingConsent() === TrackingConsent.NOT_GRANTED) {
      return null;
    }
    const rum: Record<string, Object> | undefined = this.rumContext();
    if (rum === undefined) {
      return null;
    }
    const applicationId: string = (rum['application.id'] as string) ?? '';
    const sessionId: string = (rum['session.id'] as string) ?? '';
    const viewId: string = (rum['view.id'] as string) ?? '';
    if (applicationId.length === 0 || sessionId.length === 0 || viewId.length === 0 || rum['session.sampled'] !== true) {
      return null;
    }
    if (sessionId !== this.sampledSessionId) {
      this.sampledSessionId = sessionId;
      this.sessionRecorded = isSessionRecorded(sessionId, this.configuration.replaySampleRate);
    }
    // A session kept only because it errored is not one the app chose to record.
    if (this.sessionRecorded && rum['session.sampled_for_error'] !== true) {
      return { applicationId, sessionId, viewId, onError: false };
    }
    return rum['session.replay_on_error'] === true ? { applicationId, sessionId, viewId, onError: true } : null;
  }
}
