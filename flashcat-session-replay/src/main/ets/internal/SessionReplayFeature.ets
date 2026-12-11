import { UIContext } from '@kit.ArkUI';
import {
  Feature, FeatureEventReceiver, FlashcatLog, SdkCore, SESSION_REPLAY_FEATURE_NAME
} from '@flashcatcloud/core';
import { SessionReplayConfiguration } from '../SessionReplayConfiguration';
import { RumView, Segment, SegmentRecorder } from './SegmentRecorder';
import { SegmentUploader } from './SegmentUploader';
import { uiContextOf, WindowRecorder } from './WindowRecorder';

// A segment is cut at least this often, so a replay is never far behind the session.
const FLUSH_INTERVAL_MS = 5000;

/**
 * Records every window of the app while a sampled RUM session is running.
 * The core tells it about windows (`window_stage_created` / `_destroyed`).
 */
export class SessionReplayFeature implements Feature, FeatureEventReceiver {
  readonly name: string = SESSION_REPLAY_FEATURE_NAME;
  private readonly core: SdkCore;
  private readonly configuration: SessionReplayConfiguration;
  private readonly segments: SegmentRecorder;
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
    const uploader: SegmentUploader = new SegmentUploader(core);
    this.segments = new SegmentRecorder(() => this.currentView(), (segment: Segment) => uploader.enqueue(segment));
  }

  onInitialize(): void {
    this.core.setEventReceiver(this.name, this);
    for (const context of this.core.liveWindowContexts()) {
      this.attach(context);
    }
    this.flushTimer = setInterval(() => this.segments.flush(), FLUSH_INTERVAL_MS);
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
    this.segments.flush();
  }

  onReceive(event: Record<string, Object>): void {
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
      this.segments.flush();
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
    uiContextOf(context).then((ui: UIContext) => {
      // Gone, or destroyed and created again while it was looked up: that later attach owns it.
      if (this.attempts.get(context) !== attempt || this.windows.get(context) !== null) {
        return;
      }
      const recorder: WindowRecorder = new WindowRecorder(ui, this.configuration.textAndInputPrivacy, this.segments);
      this.windows.set(context, recorder);
      recorder.start();
    }).catch((e: Error) => {
      if (this.attempts.get(context) === attempt) {
        this.windows.delete(context);
      }
      FlashcatLog.e(`replay: no window to record: ${e.message}`);
    });
  }

  /** The RUM view being recorded, or null when RUM has none or this session is not recorded. */
  private currentView(): RumView | null {
    const rum: Record<string, Object> | undefined = this.core.getContext().featureContext['rum'];
    if (rum === undefined) {
      return null;
    }
    const applicationId: string = (rum['application.id'] as string) ?? '';
    const sessionId: string = (rum['session.id'] as string) ?? '';
    const viewId: string = (rum['view.id'] as string) ?? '';
    // A session kept only because it errored is not one the app chose to record.
    const sampled: boolean = rum['session.sampled'] === true && rum['session.sampled_for_error'] !== true;
    if (applicationId.length === 0 || sessionId.length === 0 || viewId.length === 0 || !sampled) {
      return null;
    }
    if (sessionId !== this.sampledSessionId) {
      this.sampledSessionId = sessionId;
      this.sessionRecorded = Math.random() * 100 < this.configuration.replaySampleRate;
    }
    return this.sessionRecorded ? { applicationId, sessionId, viewId } : null;
  }
}
