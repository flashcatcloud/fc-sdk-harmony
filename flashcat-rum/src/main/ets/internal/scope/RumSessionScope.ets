import { FeatureScope, FlashcatContext, EventWriter, SdkCore, FlashcatLog } from '@flashcatcloud/core';
import { util } from '@kit.ArkTS';
import { RumScope, RumRawEvent, APPLICATION_LAUNCH_VIEW, APPLICATION_LAUNCH_VIEW_URL } from './RumScope';
import { RumViewScope } from './RumViewScope';
import { RumEventAssembler, LaunchView, APP_LAUNCH_TTID, APP_LAUNCH_TTFD } from '../assembly/RumEventAssembler';
import { StartupType } from '../startup/AppLaunchTracker';
import { writeMapped } from '../RumEventMapperHolder';
import { DrawnConfiguration } from '../remoteconfig/RemoteConfigStore';
import { WithholdingFeatureScope } from './WithheldEvents';
import { ReplayOnError, ReplayOnErrorScope } from './ReplayOnError';
import { VitalsCollector } from '../vitals/VitalsCollector';
import { LastViewSnapshot } from '../LastViewSnapshot';

export const SESSION_INACTIVITY_MS: number = 15 * 60 * 1000; // 15 min
const SESSION_MAX_DURATION_MS: number = 4 * 60 * 60 * 1000; // 4 h
// Closed views kept alive until their in-flight resources settle. Bounded so a
// leak of never-settling requests can't pin unbounded view scopes.
const MAX_DRAINING_VIEWS: number = 3;

/**
 * One user session. Owns the current view scope, applies the sampling decision,
 * and expires on inactivity / max-duration. Equivalent to Android's RumSessionScope.
 */
export class RumSessionScope implements RumScope {
  private readonly featureScope: FeatureScope;
  private readonly core: SdkCore;
  private readonly applicationId: string;
  private readonly sessionId: string;
  // Collected: drawn by the rate, forced, or kept on error (see sampledOnError).
  private readonly sampled: boolean;
  // Missed by the rate and kept only if it errors (`sessionOnError`): its scopes
  // run as usual, but write through `withheld` until it reports an error.
  private readonly sampledOnError: boolean;
  private readonly withheld: WithholdingFeatureScope | null;
  // The settings this session was drawn under, carried onto its view documents.
  private readonly draw: DrawnConfiguration;
  private readonly startedAtMs: number;
  private lastActivityMs: number;
  private lastKeepAliveMs: number = 0;
  private activeView: RumViewScope | null = null;
  // Last view this session started, so the parent can restart it in the
  // replacement session after expiry (Android/iOS parity). Without this, a
  // session renewed after the 15-min inactivity gap has no view at all: actions
  // and resources are silently dropped, errors go out viewless, and the backend
  // — which materializes session rows exclusively from view events — never
  // creates the session, so its duration reads as 0/missing.
  private lastViewKey: string | null = null;
  private lastViewName: string = '';
  private lastViewAttributes: Record<string, Object> = {};
  // Most recently closed view (regardless of pending resources): a crash landing
  // in the gap between stopView and the next startView is counted on it, so the
  // crash still reaches session_crash_count (derived from view docs only).
  private lastStoppedView: RumViewScope | null = null;
  // Closed/superseded views still owning in-flight resources — late responses
  // are routed here so the slow and failing requests (exactly the ones that
  // outlive a navigation) are not systematically lost.
  private readonly drainingViews: RumViewScope[] = [];
  private readonly collector: VitalsCollector | null;
  // Android parity: one cold / warm time to initial display per session, one
  // time to full display per session. A hot start is reported every time.
  // The cold or warm launch whose time to initial display this session
  // reported: the only one whose time to full display it takes.
  private reportedLaunch: string | null = null;
  private launchFullDisplayReported: boolean = false;

  constructor(
    featureScope: FeatureScope,
    core: SdkCore,
    applicationId: string,
    sampleRate: number,
    startedAtMs: number,
    forced: boolean = false,
    draw: DrawnConfiguration = new DrawnConfiguration(0, sampleRate),
    collector: VitalsCollector | null = null
  ) {
    this.collector = collector;
    this.core = core;
    this.applicationId = applicationId;
    this.sessionId = util.generateRandomUUID(true);
    this.startedAtMs = startedAtMs;
    this.lastActivityMs = startedAtMs;
    // A forced session skips the draw entirely: the app has said this visitor
    // must be collected, and a coin flip could still say no.
    const drawn: boolean = forced || RumSessionScope.decideSampling(sampleRate);
    // Only the sessions the rate missed, so a session is never counted by both.
    this.sampledOnError = !drawn && draw.sessionOnError;
    this.sampled = drawn || this.sampledOnError;
    this.withheld = this.sampledOnError ? new WithholdingFeatureScope(featureScope, core, this.sessionId) : null;
    this.featureScope = this.withheld ??
      (draw.sessionReplayOnError ? new ReplayOnErrorScope(featureScope, core, this.sessionId) : featureScope);
    this.draw = draw;
    const update: Record<string, Object> = {};
    // Session Replay files its segments under the application too.
    update['application.id'] = applicationId;
    update['session.id'] = this.sessionId;
    // An on-error session counts as sampled here: a crash in it is still
    // reported into it (with the last view it wrote), even if nothing it held
    // made it out before the process died.
    update['session.sampled'] = this.sampled;
    // Kept only because it errored, not drawn: what a crash of this session records
    // as `session.sampled` false.
    update['session.sampled_for_error'] = this.sampledOnError;
    // For Session Replay: hold the replay of this session until it errors, see ReplayOnError.
    update['session.replay_on_error'] = draw.sessionReplayOnError;
    this.core.updateFeatureContext('rum', update);
    // The same for a fault the next launch reports (native crash, freeze): it is this
    // session's from now on, with this draw, even before the session has a view.
    const context: FlashcatContext = core.getContext();
    LastViewSnapshot.startSession({
      id: this.sessionId,
      sampled: this.sampled,
      sampledForError: this.sampledOnError,
      rcVersion: draw.version,
      sessionSampleRate: draw.sessionSampleRate,
      sessionOnError: draw.sessionOnError,
      startedAtMs: startedAtMs,
      endedAtMs: 0,
      // '' when the system did not give one: not known, as the next launch reads it back.
      version: context.version !== '' ? context.version : undefined,
      buildVersion: context.buildVersion !== '' ? context.buildVersion : undefined
    });
  }

  handleEvent(event: RumRawEvent): RumScope | null {
    if (event.kind === 'openLaunchView') {
      this.openLaunchView(event);
      return this;
    }
    if (event.kind === 'markCrash' && this.withheld === null) {
      // The error itself is written by the next launch, when the replay held here is gone.
      ReplayOnError.release(this.core, this.sessionId);
    }
    if (this.isExpired(event.timestampMs)) {
      // A crash counts in this session only if it had a view to count it on; a
      // session that never had one gave the crash up already (openLaunchView).
      const crashIsOurs: boolean = event.kind === 'markCrash' &&
        (this.activeView !== null || this.lastStoppedView !== null);
      // Close the open view before discarding the session, so its final state is
      // sent. Close it at the last observed-alive time, NOT at the detecting
      // event's time: after a background gap the detecting event can be hours
      // later, and stamping it would credit the whole idle gap to the view
      // (a 5-min visit reads as 4 h of time_spent).
      if (this.activeView !== null) {
        const closeAtMs: number = this.lastAliveMs();
        // A crash that itself detects the expiry belongs to THIS session (the
        // incident snapshot already carries this session/view id): count it in
        // the final document, not in a phantom replacement session.
        if (event.kind === 'markCrash') {
          this.activeView.countCrash();
        }
        this.activeView.forceStop(closeAtMs);
        this.retireView(this.activeView); // keep in-flight resources drainable
        this.activeView = null;
      } else if (event.kind === 'markCrash' && this.lastStoppedView !== null) {
        // Crash in a view gap AND past expiry (backgrounded crash after a
        // page-hide stopView is the common path): count it on the last closed
        // view so it still reaches session_crash_count.
        this.lastStoppedView.handleEvent(event);
      }
      // Ended first: a session thrown away below is then never read as running.
      LastViewSnapshot.endSession(this.sessionId, this.expiredAtMs(event.timestampMs));
      if (this.withheld !== null) {
        if (crashIsOurs) {
          this.withheld.releaseForCrash();
        } else {
          this.withheld.settle();
        }
      }
      // Un-publish the session identity so a crash in the gap before the next
      // session isn't attributed to this dead one (the context is merge-only).
      const cleared: Record<string, Object> = {};
      cleared['session.id'] = '';
      this.core.updateFeatureContext('rum', cleared);
      return null; // parent starts a fresh session and replays the event
    }

    // Keep-alive only refreshes the active view's time_spent; it must NOT count as
    // activity (else inactivity expiry never fires) and must not start a view.
    if (event.kind === 'keepAlive') {
      this.lastKeepAliveMs = event.timestampMs;
      if (this.sampled && this.activeView !== null) {
        this.activeView.handleEvent(event);
      }
      return this;
    }

    // Monotonic: a backdated event (e.g. a timed action stamped at its START
    // time) must never move last-activity backwards — that would make the very
    // next event read as a >15-min gap and force-expire a healthy session.
    if (event.kind === 'addLongTask') {
      // The app at work, not the user: it shows the session alive, like a keep-alive, and must not
      // keep an idle one from expiring.
      this.lastKeepAliveMs = Math.max(this.lastKeepAliveMs, event.timestampMs);
    } else {
      this.lastActivityMs = Math.max(this.lastActivityMs, event.timestampMs);
    }

    if (event.kind === 'startView') {
      // View BOOKKEEPING runs regardless of sampling: an unsampled session must
      // still remember its last view, or one unsampled session in the middle of
      // a chain permanently breaks view restoration for every (sampled) session
      // after it — errors go out viewless and the backend never materializes
      // those sessions. The sampling gate applies to WRITES, not bookkeeping.
      this.lastViewKey = event.key ?? '';
      this.lastViewName = event.name ?? '';
      this.lastViewAttributes = event.attributes;
      if (!this.sampled) {
        return this;
      }
      // A new view supersedes the current one — stop the old view first.
      if (this.activeView !== null) {
        this.activeView.forceStop(event.timestampMs);
        this.retireView(this.activeView);
      }
      const viewId: string = util.generateRandomUUID(true);
      this.activeView = new RumViewScope(
        this.featureScope, this.core, this.applicationId, this.sessionId,
        event.key ?? '', event.name ?? '', viewId, event.timestampMs, event.attributes, this.draw,
        this.sampledOnError, this.collector);
      return this;
    }

    if (!this.sampled) {
      return this; // session dropped — track lifecycle but emit nothing
    }
    if (event.kind === 'appLaunch') {
      this.writeAppLaunch(event);
      return this;
    }

    // Late resource completions may belong to an already-closed view held in
    // the draining set — route by ownership, not blindly to the active view.
    if (event.kind === 'stopResource' || event.kind === 'stopResourceWithError') {
      const resourceKey: string = event.key ?? '';
      if (this.activeView !== null && this.activeView.hasPendingResource(resourceKey)) {
        this.activeView.handleEvent(event);
      } else {
        this.dispatchToDrainingViews(event, resourceKey);
      }
      return this;
    }

    // An action, a request, an error or a feature operation step in a session
    // that has never had a view (the app's first page was on screen before RUM
    // was enabled, say) opens the
    // ApplicationLaunch view, as on Android and iOS. Without it the action and
    // the request were dropped, and the error went out in a session the backend
    // never builds. Nothing opens between two views (lastStoppedView set), nor
    // in a launch the system reported in the background (Android drops those
    // too). A state not known yet is not the background: a late-enabled SDK
    // learns its foreground asynchronously, after the app's first calls.
    const knownInBackground: boolean = this.core.isAppStateKnown() && !this.core.isAppInForeground();
    if (this.activeView === null && this.lastStoppedView === null && !knownInBackground &&
      (event.kind === 'addAction' || event.kind === 'startResource' || event.kind === 'addError' ||
        event.kind === 'operationStep')) {
      // Not before the session: a timed action is stamped at its start, which can
      // precede the session its stop minted.
      this.startLaunchView(Math.max(event.timestampMs, this.startedAtMs), event.globalAttributes ?? {});
    }

    if (this.activeView !== null) {
      const result: RumScope | null = this.activeView.handleEvent(event);
      if (result === null) {
        this.retireView(this.activeView);
        this.activeView = null;
      }
    } else if (event.kind === 'markCrash') {
      // Crash in the gap between stopView and the next startView: count it on
      // the most recently closed view (an extra document version with frozen
      // time_spent) — otherwise the crash reaches the error list but never
      // session_crash_count, which the backend derives from view docs only.
      if (this.lastStoppedView !== null) {
        this.lastStoppedView.handleEvent(event);
      } else {
        FlashcatLog.d('rum.session: markCrash with no view — crash not counted in any view document');
      }
    } else if (event.kind === 'addError' && event.isCrash === true && this.lastStoppedView !== null) {
      // A crash the process survives, in the gap between stopView and the next
      // startView (e.g. a timer throwing while backgrounded): like markCrash,
      // it belongs to the most recently closed view, or it never reaches
      // session_crash_count.
      this.lastStoppedView.handleEvent(event);
    } else if (event.kind === 'addError') {
      this.writeViewlessError(event); // between two views, or before any view in the background
    } else if (event.kind === 'addViewLoadingTime' && event.loadingTimeAuto !== true) {
      FlashcatLog.usage('addViewLoadingTime ignored: no view is open');
    } else if (event.kind === 'addViewAttributes' || event.kind === 'removeViewAttributes') {
      FlashcatLog.usage(`${event.kind} ignored: no view is open`);
    } else if (event.kind === 'addTiming') {
      FlashcatLog.usage('addTiming ignored: no view is open');
    } else if (event.kind === 'addAction' || event.kind === 'startResource' || event.kind === 'operationStep') {
      // Surfaced so integrators can see why their data is missing — previously
      // these were dropped with no trace at any log level.
      FlashcatLog.d(`rum.session: dropped viewless ${event.kind} — no active view (between views or in the background)`);
    }
    if (event.kind === 'markCrash' && this.withheld !== null) {
      // The process is about to exit: what was held — the document counting this
      // crash included — has to reach storage now, not after a jitter.
      this.withheld.releaseForCrash();
    }
    return this;
  }

  /**
   * A JS fault is about to be handled in a session that has never had a view:
   * open the ApplicationLaunch view, the view that holds what a session records
   * before its first one. Opened here, before the crash feature snapshots the
   * RUM context for its incident, so the incident names this view; the crash
   * is then counted on it, and the replayed error joins it. Without it the
   * session would have no view document, and the backend builds a session only
   * from view documents: the crash would belong to a session that never exists.
   *
   * A session that had a view and is between two keeps counting on the last
   * one (see markCrash). A session that expired without ever having a view is
   * no longer where the fault happens: its identity is withdrawn now, before
   * the snapshot, so the crash is reported as one with no session of its own,
   * and what the session held is discarded when the fault's own events expire
   * it. Not a view of the app's: it is not remembered as the view to
   * restore, so a later session never restarts it (the last-view snapshot does
   * record it — it is where the session's crash happened), and the app's first
   * view replaces it like any view replaces the one before.
   */
  private openLaunchView(event: RumRawEvent): void {
    if (this.activeView !== null || this.lastStoppedView !== null) {
      return;
    }
    if (this.isExpired(event.timestampMs)) {
      const cleared: Record<string, Object> = {};
      cleared['session.id'] = '';
      this.core.updateFeatureContext('rum', cleared);
      LastViewSnapshot.endSession(this.sessionId, this.expiredAtMs(event.timestampMs));
      return;
    }
    if (!this.sampled) {
      return;
    }
    this.startLaunchView(event.timestampMs, event.attributes);
  }

  private startLaunchView(atMs: number, attributes: Record<string, Object>): void {
    const viewAttributes: Record<string, Object> = {};
    for (const k of Object.keys(attributes)) {
      viewAttributes[k] = attributes[k];
    }
    viewAttributes['view.url'] = APPLICATION_LAUNCH_VIEW_URL;
    this.activeView = new RumViewScope(
      this.featureScope, this.core, this.applicationId, this.sessionId,
      APPLICATION_LAUNCH_VIEW, APPLICATION_LAUNCH_VIEW, util.generateRandomUUID(true), atMs,
      viewAttributes, this.draw, this.sampledOnError, this.collector);
  }

  /** Keep a closed view alive (bounded) while it still owns in-flight resources,
   *  and remember it as the most recently closed view for crash counting. */
  private retireView(view: RumViewScope): void {
    this.lastStoppedView = view;
    if (!view.hasPendingResources()) {
      return;
    }
    this.drainingViews.push(view);
    while (this.drainingViews.length > MAX_DRAINING_VIEWS) {
      this.drainingViews.shift();
    }
  }

  private dispatchToDrainingViews(event: RumRawEvent, resourceKey: string): void {
    for (let i: number = 0; i < this.drainingViews.length; i++) {
      const view: RumViewScope = this.drainingViews[i];
      if (view.hasPendingResource(resourceKey)) {
        view.handleEvent(event);
        if (!view.hasPendingResources()) {
          this.drainingViews.splice(i, 1); // fully drained — release the scope
        }
        return;
      }
    }
    FlashcatLog.d('rum.session: dropped resource completion for unknown key');
  }

  /**
   * Explicit end (RumMonitor.stopSession, e.g. logout, or a remote configuration
   * that decides the running session): close the active view and un-publish the
   * session identity. A live session closes at the caller's timestamp. One that
   * has already expired closes at its last observed-alive time, as the next event
   * would have closed it: expiry is only noticed by that event, nothing arrives
   * while the app is in the background, and a configuration response landing on
   * the return to foreground would otherwise credit the whole idle gap to the view.
   */
  end(nowMs: number): void {
    if (this.activeView !== null) {
      this.activeView.forceStop(this.isExpired(nowMs) ? this.lastAliveMs() : nowMs);
      this.retireView(this.activeView); // keep in-flight resources drainable
      this.activeView = null;
    }
    // Ended first: a session thrown away below is then never read as running.
    LastViewSnapshot.endSession(this.sessionId, this.isExpired(nowMs) ? this.expiredAtMs(nowMs) : nowMs);
    if (this.withheld !== null) {
      this.withheld.settle();
    }
    const cleared: Record<string, Object> = {};
    cleared['session.id'] = '';
    this.core.updateFeatureContext('rum', cleared);
  }

  /** RumMonitor.setForcedSession on a session kept only on error: release it now. */
  releaseWithheld(): void {
    if (this.withheld !== null) {
      this.withheld.releaseForced();
    }
  }

  /** SDK stop: drop what is held and any release still waiting on its jitter. */
  stopWithheld(): void {
    if (this.withheld !== null) {
      this.withheld.stop();
    }
  }

  /** The app may be going away: a release already earned must not wait out its jitter. */
  releaseScheduledWithheld(): void {
    if (this.withheld !== null) {
      this.withheld.releaseIfScheduled();
    }
  }

  /** Tracking consent was refused: what is held is forgotten, as the core forgets its batches. */
  forgetWithheld(): void {
    if (this.withheld !== null) {
      this.withheld.forget();
    }
  }

  /** True when a view of this (possibly ended) session still owns `key`. */
  ownsResource(key: string): boolean {
    if (this.activeView !== null && this.activeView.hasPendingResource(key)) {
      return true;
    }
    for (const view of this.drainingViews) {
      if (view.hasPendingResource(key)) {
        return true;
      }
    }
    return false;
  }

  /** Settle a late resource completion WITHOUT activity/expiry side effects —
   * used by the parent to drain an already-ended session's in-flight requests. */
  settleResource(event: RumRawEvent): void {
    const key: string = event.key ?? '';
    if (this.activeView !== null && this.activeView.hasPendingResource(key)) {
      this.activeView.handleEvent(event);
      return;
    }
    this.dispatchToDrainingViews(event, key);
  }

  hasUnsettledResources(): boolean {
    if (this.activeView !== null && this.activeView.hasPendingResources()) {
      return true;
    }
    return this.drainingViews.length > 0;
  }

  getSessionId(): string {
    return this.sessionId;
  }

  getLastViewKey(): string | null {
    return this.lastViewKey;
  }

  getLastViewName(): string {
    return this.lastViewName;
  }

  getLastViewAttributes(): Record<string, Object> {
    return this.lastViewAttributes;
  }

  /** The rate this session was actually drawn with — the console's, the init
   * value, or whatever the application's hook returned. */
  getDrawnRate(): number {
    return this.draw.sessionSampleRate;
  }

  isSampled(): boolean {
    return this.sampled;
  }

  isSampledOnError(): boolean {
    return this.sampledOnError;
  }

  /** Kept on error and not released yet: the backend has no session under this id so far. */
  isWithholding(): boolean {
    return this.withheld !== null && this.withheld.isWithholding();
  }

  /** Whether an error decides what is kept of this session: its events, or its replay. */
  awaitsError(): boolean {
    return this.isWithholding() || (this.sampled && this.draw.sessionReplayOnError);
  }

  /** Whether the settings this session was drawn under are exactly these. */
  wasDrawnWith(sessionSampleRate: number, sessionOnError: boolean): boolean {
    return this.draw.sessionSampleRate === sessionSampleRate && this.draw.sessionOnError === sessionOnError;
  }

  private writeAppLaunch(raw: RumRawEvent): void {
    if (raw.launchMetric === APP_LAUNCH_TTID) {
      if (raw.startupType !== StartupType.HOT) {
        if (this.reportedLaunch !== null) {
          return;
        }
        this.reportedLaunch = RumSessionScope.launchOf(raw);
      }
      this.writeLaunchVital(raw, APP_LAUNCH_TTID);
      // Fully displayed before its first frame: the same value, as on Android,
      // and only along with a time to initial display this session reports.
      if (raw.launchFullyDisplayed === true && !this.launchFullDisplayReported) {
        this.launchFullDisplayReported = true;
        this.writeLaunchVital(raw, APP_LAUNCH_TTFD);
      }
      return;
    }
    // A full display completes the launch whose initial display this session
    // reported. Another launch's - a later one whose initial display was
    // dropped as the session's second, or one reported in an earlier session -
    // would sit beside an initial display it does not belong to, of another
    // startup type and possibly longer than its own full display.
    if (this.launchFullDisplayReported || this.reportedLaunch !== RumSessionScope.launchOf(raw)) {
      FlashcatLog.d('rum.launch: time to full display not reported: its launch is not the one this session reported');
      return;
    }
    this.launchFullDisplayReported = true;
    this.writeLaunchVital(raw, APP_LAUNCH_TTFD);
  }

  /** Which launch a launch vital measures: its startup type and start. */
  private static launchOf(raw: RumRawEvent): string {
    return `${raw.startupType ?? ''}@${raw.launchStartMs ?? raw.timestampMs}`;
  }

  private writeLaunchVital(raw: RumRawEvent, metric: string): void {
    const open: RumViewScope | null = this.activeView;
    let view: LaunchView | null = null;
    if (open !== null) {
      view = { id: open.getViewId(), name: open.getViewName(), url: open.resolvedViewUrl() };
    }
    this.featureScope.withWriteContext((context: FlashcatContext, writer: EventWriter) => {
      const event: Record<string, Object> = RumEventAssembler.appLaunch(
        context, this.applicationId, this.sessionId, view, metric, raw.startupType ?? '', raw.launchStartMs ?? raw.timestampMs, raw.launchDurationNs ?? 0,
        raw.attributes, this.draw, this.sampledOnError);
      writeMapped(writer, event, false);
    });
  }

  private writeViewlessError(raw: RumRawEvent): void {
    this.featureScope.withWriteContext((context: FlashcatContext, writer: EventWriter) => {
      const event: Record<string, Object> = RumEventAssembler.error(
        context, this.applicationId, this.sessionId, undefined, undefined,
        raw.errorMessage ?? '', raw.errorSource ?? 'source', raw.errorStack,
        raw.isCrash ?? false, raw.errorHandling ?? 'handled', raw.timestampMs,
        raw.isCrash === true ? RumEventAssembler.withSessionSampled(raw.attributes, !this.sampledOnError) :
          raw.attributes);
      writeMapped(writer, event, true);
    });
  }

  private lastAliveMs(): number {
    return Math.max(this.lastActivityMs, this.lastKeepAliveMs);
  }

  /** When an expired session stopped being the one events go to: its inactivity or lifetime limit. */
  private expiredAtMs(nowMs: number): number {
    return Math.min(nowMs, this.lastActivityMs + SESSION_INACTIVITY_MS, this.startedAtMs + SESSION_MAX_DURATION_MS);
  }

  private isExpired(nowMs: number): boolean {
    return (nowMs - this.lastActivityMs) >= SESSION_INACTIVITY_MS
      || (nowMs - this.startedAtMs) >= SESSION_MAX_DURATION_MS;
  }

  /** `roll` is uniform in [0, 100): random for a live session, fixed for one whose draw must repeat. */
  static decideSampling(sampleRate: number, roll: number = Math.random() * 100): boolean {
    // Per-session coin flip (sampleRate is 0..100). Independent per session.
    if (sampleRate >= 100) {
      return true;
    }
    if (sampleRate <= 0) {
      return false;
    }
    return roll < sampleRate;
  }
}
