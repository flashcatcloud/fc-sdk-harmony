import {
  EventWriter, FeatureScope, FlashcatContext, SdkCore, RUM_FEATURE_NAME, SESSION_REPLAY_FEATURE_NAME
} from '@flashcatcloud/core';

/** Whether `event` is an error of the session `sessionId`. */
export function isErrorOf(event: Record<string, Object>, sessionId: string): boolean {
  if (event['type'] !== 'error') {
    return false;
  }
  const session: Object | undefined = event['session'];
  return typeof session === 'object' && session !== null
    && (session as Record<string, Object>)['id'] === sessionId;
}

/**
 * RUM's half of `sessionReplayOnError`: Session Replay holds the last minute of
 * a session in memory and RUM, which knows when the session errors, tells it to
 * keep it.
 */
export class ReplayOnError {
  /** Whether Session Replay holds, or kept, the replay of this session for an error. */
  static isHeld(context: FlashcatContext, sessionId: string): boolean {
    return context.featureContext[SESSION_REPLAY_FEATURE_NAME]?.['error_session_id'] === sessionId;
  }

  /** `event` leaves together with the replay held so far: says so, as events after the release do. */
  static mark(event: Record<string, Object>): void {
    const session: Object | undefined = event['session'];
    if (typeof session !== 'object' || session === null) {
      return;
    }
    (session as Record<string, Object>)['has_replay'] = true;
    if (event['type'] === 'view') {
      (session as Record<string, Object>)['sampled_for_error_replay'] = true;
    }
  }

  /** Another session runs: a request of this one failed late, when its replay is no longer held. */
  static isSuperseded(rum: Record<string, Object> | undefined, sessionId: string): boolean {
    const current: string = (rum?.['session.id'] as string) ?? '';
    return current.length > 0 && current !== sessionId;
  }

  /** The session is kept: so is its replay, from the minute held on. */
  static release(core: SdkCore, sessionId: string): void {
    const rum: Record<string, Object> | undefined = core.getContext().featureContext[RUM_FEATURE_NAME];
    if (rum === undefined || rum['session.replay_on_error'] !== true || rum['session.replay_released'] === sessionId) {
      return;
    }
    if (ReplayOnError.isSuperseded(rum, sessionId)) {
      return;
    }
    // Told first: what is recorded up to now joins what is held. A replay that starts later reads the context.
    core.getFeature(SESSION_REPLAY_FEATURE_NAME)?.sendEvent({
      'type': 'session_replay_release',
      'session_id': sessionId
    });
    core.updateFeatureContext(RUM_FEATURE_NAME, { 'session.replay_released': sessionId });
  }
}

/**
 * The write path of a session drawn by its rate: every event is written as it
 * comes, and the first error stored keeps the session's replay. An error the
 * event mapper dropped never gets here.
 */
export class ReplayOnErrorScope implements FeatureScope {
  private readonly delegate: FeatureScope;
  private readonly core: SdkCore;
  private readonly sessionId: string;

  constructor(delegate: FeatureScope, core: SdkCore, sessionId: string) {
    this.delegate = delegate;
    this.core = core;
    this.sessionId = sessionId;
  }

  withWriteContext(callback: (context: FlashcatContext, writer: EventWriter) => void): void {
    this.delegate.withWriteContext((context: FlashcatContext, writer: EventWriter) => {
      callback(context, new ReplayOnErrorWriter(this.core, this.sessionId, context, writer));
    });
  }

  sendEvent(event: Record<string, Object>): void {
    this.delegate.sendEvent(event);
  }
}

class ReplayOnErrorWriter implements EventWriter {
  private readonly core: SdkCore;
  private readonly sessionId: string;
  private readonly context: FlashcatContext;
  private readonly writer: EventWriter;

  constructor(core: SdkCore, sessionId: string, context: FlashcatContext, writer: EventWriter) {
    this.core = core;
    this.sessionId = sessionId;
    this.context = context;
    this.writer = writer;
  }

  write(event: Record<string, Object>, forceFlush?: boolean): boolean {
    if (!isErrorOf(event, this.sessionId)) {
      return this.writer.write(event, forceFlush);
    }
    if (ReplayOnError.isHeld(this.context, this.sessionId) &&
      !ReplayOnError.isSuperseded(this.context.featureContext[RUM_FEATURE_NAME], this.sessionId)) {
      ReplayOnError.mark(event);
    }
    const written: boolean = this.writer.write(event, forceFlush);
    if (written) {
      ReplayOnError.release(this.core, this.sessionId);
    }
    return written;
  }
}
