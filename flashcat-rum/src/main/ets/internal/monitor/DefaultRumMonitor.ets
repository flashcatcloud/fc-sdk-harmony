import { SdkCore, FeatureScope, FlashcatLog } from '@flashcatcloud/core';
import { util } from '@kit.ArkTS';
import { RumMonitor } from '../../RumMonitor';
import { RumConfiguration } from '../../RumConfiguration';
import {
  FeatureOperationFailureReason, RumActionType, RumErrorSource, RumResourceKind, RumResourceMethod
} from '../../RumTypes';
import { RumApplicationScope, DetachedDraw } from '../scope/RumApplicationScope';
import { RumViewScope } from '../scope/RumViewScope';
import { RumRawEvent } from '../scope/RumScope';
import { RemoteConfigStore, RemoteConfigValues } from '../remoteconfig/RemoteConfigStore';
import { RemoteConfigController } from '../remoteconfig/RemoteConfigController';
import { RumEventMapperHolder } from '../RumEventMapperHolder';
import { VitalsCollector } from '../vitals/VitalsCollector';
import { AppLaunchTracker, StartupType } from '../startup/AppLaunchTracker';

const MS_TO_NS: number = 1e6;
// Periodically re-emit the active view so its time_spent (and the session
// duration the backend derives from it) stays current even without user
// interaction. 5 min matches Android's keep-alive; end-of-session accuracy
// does not depend on this cadence because expiry close, stop() and flush()
// all emit a final keep-alive at the precise last-activity timestamp.
const KEEP_ALIVE_MS: number = 5 * 60 * 1000;
// Timed actions: cap duration and prune abandoned entries. A startAction whose
// stopAction never comes (user navigated away mid-gesture) must not leak, and a
// later same-key stopAction must not report an hours-long loading_time.
const ACTION_MAX_DURATION_MS: number = 10 * 60 * 1000;
const MAX_ACTIVE_ACTIONS: number = 128;
// Event processing runs on the caller's thread — the UI thread for most hosts.
// Within one turn of the event loop the SDK spends at most this much of it;
// events past the budget are queued and processed in slices of the same size,
// each on a later turn, so a burst of calls never holds the thread for long.
const TURN_BUDGET_MS: number = 4;
// Bounds the memory a host calling faster than the slices drain can pin: at
// the bound, a slice runs on the caller's turn before the event is queued.
const MAX_QUEUED_EVENTS: number = 5000;
// How long an automatic tap waits for the app to report the same tap itself: long
// enough for a control's onChange, which runs after its click (for tabs once they
// have slid over, some 350 ms), and short because a process killed meanwhile loses
// the tap.
const HELD_TAP_MS: number = 500;

class ActiveActionRecord {
  readonly startMs: number;
  readonly attributes?: Record<string, Object>;

  constructor(startMs: number, attributes?: Record<string, Object>) {
    this.startMs = startMs;
    this.attributes = attributes;
  }
}

/**
 * Default RumMonitor. Translates the public API into RumRawEvents fed to the
 * application scope, which assembles + writes View / Action / Error / Resource
 * events. Equivalent to Android's DatadogRumMonitor.
 *
 * Emits ActionEvents (instantaneous via addAction; timed via start/stopAction)
 * and drives a keep-alive timer that refreshes the active view's time_spent.
 */
export class DefaultRumMonitor implements RumMonitor {
  private readonly applicationScope: RumApplicationScope;
  private readonly globalAttributes: Map<string, Object> = new Map<string, Object>();
  // The global attributes as a record, until they change: what every event starts
  // from. Never edited once built — events built from it are processed later.
  private globalsRecord: Record<string, Object> | null = null;
  private readonly activeActions: Map<string, ActiveActionRecord> = new Map<string, ActiveActionRecord>();
  private keepAliveTimerId: number = -1;
  // Events over the turn budget, in call order; `queueHead` is the next one.
  private queue: RumRawEvent[] = [];
  private queueHead: number = 0;
  // SDK time spent on the current turn; reset by the timer that ends the turn.
  private turnSpentMs: number = 0;
  private turnTimerId: number = -1;
  private draining: boolean = false;
  // After stop nothing drains the queue any more: events are processed on the caller's turn, as before.
  private stopped: boolean = false;
  // An automatic tap, built when it happened and not processed yet (see holdTap).
  private heldTap: RumRawEvent | null = null;
  private heldTapTimerId: number = -1;
  // Null unless the app opted into remote configuration.
  private readonly remoteConfig: RemoteConfigStore | null;
  private readonly controller: RemoteConfigController | null;
  // Null when launch timing is not wired (tests, or enable failed to build it).
  private readonly launch: AppLaunchTracker | null;

  constructor(
    core: SdkCore,
    featureScope: FeatureScope,
    configuration: RumConfiguration,
    remoteConfig: RemoteConfigStore | null = null,
    controller: RemoteConfigController | null = null,
    collector: VitalsCollector | null = null,
    launch: AppLaunchTracker | null = null
  ) {
    this.launch = launch;
    this.remoteConfig = remoteConfig;
    this.controller = controller;
    this.applicationScope = new RumApplicationScope(
      featureScope, core, configuration.applicationId, configuration.sessionSampleRate,
      remoteConfig, configuration.beforeSampling,
      controller === null ? null : (): void => controller.onSessionStarted(),
      configuration.sessionOnError, collector, configuration.sessionReplayOnError);
    this.startKeepAlive();
  }

  /** Refresh the console's configuration if it is stale and the console allows
   * it — the core tells us the app came back to the foreground. */
  refreshRemoteConfig(): void {
    if (this.controller !== null) {
      this.controller.refreshIfStale();
    }
  }

  /**
   * SDK stop. A release that earned its place was already written by the
   * flush that precedes stop; one still waiting here (the flush is skipped
   * under a refused consent) must not fire through a stopped core.
   */
  stopWithheld(): void {
    this.drainPending();
    this.applicationScope.stopWithheld();
  }

  /** Stop keeping the console's configuration fresh (SDK stop). */
  stopRemoteConfig(): void {
    if (this.controller !== null) {
      this.controller.stop();
    }
  }

  /**
   * A configuration reached storage. Handed to the scope, which is the only
   * part that knows whether the session running right now is being collected,
   * whether the application forced it, and what its hook says.
   */
  onRemoteConfigurationChanged(activation: string, before: number | null, after: number | null): void {
    this.drainPending();
    this.applicationScope.onConfigurationChanged(activation, before, after, Date.now());
  }

  setForcedSession(): void {
    if (DefaultRumMonitor.calledFromMapper('setForcedSession')) {
      return;
    }
    try {
      this.drainPending();
      this.applicationScope.forceSession(Date.now());
    } catch (error) {
      DefaultRumMonitor.logFailure('setForcedSession', error);
    }
  }

  getRemoteConfig(): Record<string, Object> | null {
    if (this.remoteConfig === null) {
      return null;
    }
    const stored: RemoteConfigValues | null = this.remoteConfig.read();
    if (stored === null || stored.custom === null) {
      return null;
    }
    // Handed to the host application decoded: every other platform hands back a
    // dictionary, and leaving one of them to parse a string would make the same
    // console value cost more on HarmonyOS than anywhere else.
    return RemoteConfigStore.decodeCustom(stored.custom);
  }

  startView(key: string, name: string, attributes?: Record<string, Object>): void {
    this.dispatch('startView', () => {
      const e: RumRawEvent = this.raw('startView', attributes);
      e.key = key;
      e.name = name;
      return e;
    });
    if (this.launch !== null && !RumEventMapperHolder.isApplying()) {
      try {
        this.launch.onViewStarted();
      } catch (error) {
        DefaultRumMonitor.logFailure('startView', error);
      }
    }
  }

  addViewLoadingTime(overwrite: boolean): void {
    this.dispatch('addViewLoadingTime', () => {
      const e: RumRawEvent = this.raw('addViewLoadingTime');
      e.overwrite = overwrite === true;
      return e;
    });
  }

  addViewAttributes(attributes: Record<string, Object>): void {
    this.dispatch('addViewAttributes', () => {
      // Copied now: the host may change its record after the call. Only these
      // attributes, not the global ones: those reach each event on their own.
      const copy: Record<string, Object> = {};
      if (attributes !== undefined && attributes !== null) {
        for (const k of Object.keys(attributes)) {
          copy[k] = attributes[k];
        }
      }
      return { kind: 'addViewAttributes', attributes: copy, timestampMs: Date.now() } as RumRawEvent;
    });
  }

  removeViewAttributes(keys: Array<string>): void {
    this.dispatch('removeViewAttributes', () => {
      // Untyped callers can pass null or a non-array.
      const copy: string[] = Array.isArray(keys) ? keys.filter((k: string) => typeof k === 'string') : [];
      const e: RumRawEvent = { kind: 'removeViewAttributes', attributes: {}, timestampMs: Date.now() };
      e.attributeKeys = copy;
      return e;
    });
  }

  addTiming(name: string): void {
    // A name that is not a string would end up as a key of the view's timings.
    if (typeof name !== 'string') {
      FlashcatLog.usage('addTiming ignored: the name must be a string');
      return;
    }
    if (name.trim().length === 0) {
      FlashcatLog.usage('addTiming ignored: the name is empty');
      return;
    }
    this.dispatch('addTiming', () => {
      const e: RumRawEvent = this.raw('addTiming');
      e.name = name;
      return e;
    });
  }

  /** Internal: the router page `key` drew its first frame at `atMs`. */
  addAutoViewLoadingTime(key: string, atMs: number): void {
    this.dispatch('addViewLoadingTime', () => {
      const e: RumRawEvent = this.raw('addViewLoadingTime');
      e.key = key;
      e.loadingTimeAuto = true;
      e.timestampMs = atMs;
      return e;
    });
  }

  reportAppFullyDisplayed(): void {
    if (DefaultRumMonitor.calledFromMapper('reportAppFullyDisplayed')) {
      return;
    }
    if (this.launch === null) {
      FlashcatLog.usage('reportAppFullyDisplayed ignored: app launches are not measured');
      return;
    }
    try {
      this.launch.onFullyDisplayed();
    } catch (error) {
      DefaultRumMonitor.logFailure('reportAppFullyDisplayed', error);
    }
  }

  /** Internal: a launch vital measured by the app launch tracker. */
  reportAppLaunch(metric: string, type: StartupType, startMs: number, durationNs: number, atMs: number,
    fullyDisplayed: boolean = false): void {
    this.dispatch('appLaunch', () => {
      const e: RumRawEvent = this.raw('appLaunch');
      e.timestampMs = atMs;
      e.launchMetric = metric;
      e.startupType = type as string;
      e.launchStartMs = startMs;
      e.launchDurationNs = durationNs;
      e.launchFullyDisplayed = fullyDisplayed;
      return e;
    });
  }

  /** Internal: a main-thread task that took `durationNs`, longer than the long task threshold. */
  addLongTask(durationNs: number): void {
    this.dispatch('addLongTask', () => {
      const e: RumRawEvent = this.raw('addLongTask');
      e.longTaskDurationNs = durationNs;
      return e;
    });
  }

  stopView(key: string, attributes?: Record<string, Object>): void {
    this.dispatch('stopView', () => {
      const e: RumRawEvent = this.raw('stopView', attributes);
      e.key = key;
      return e;
    });
  }

  /** Instantaneous action — emits an ActionEvent with loading_time 0. */
  addAction(type: RumActionType, name: string, attributes?: Record<string, Object>): void {
    this.emitAction(type, name, 0, attributes);
  }

  /**
   * Internal: a tap the SDK saw, just before the app's click handler runs. It is
   * held for a moment: a tap action the app reports meanwhile is this same tap,
   * under the name the app chose, and replaces it. What the tap must come before
   * sends it first: a change of view, session, user or consent, and what may be
   * the last thing the process does (an error, a flush).
   */
  holdTap(name: string): void {
    try {
      this.releaseHeldTap();
      this.heldTap = this.actionEvent(RumActionType.TAP, name, 0);
      this.heldTapTimerId = setTimeout(() => this.releaseHeldTap(), HELD_TAP_MS);
    } catch (error) {
      DefaultRumMonitor.logFailure('holdTap', error);
    }
  }

  private releaseHeldTap(): void {
    const tap: RumRawEvent | null = this.takeHeldTap();
    if (tap !== null) {
      this.submit(tap);
    }
  }

  private takeHeldTap(): RumRawEvent | null {
    const tap: RumRawEvent | null = this.heldTap;
    if (tap !== null) {
      this.heldTap = null;
      clearTimeout(this.heldTapTimerId);
      this.heldTapTimerId = -1;
    }
    return tap;
  }

  /** Begin a timed action; stopAction emits the ActionEvent with the measured duration. */
  startAction(type: RumActionType, name: string, attributes?: Record<string, Object>): void {
    if (DefaultRumMonitor.calledFromMapper('startAction')) {
      return;
    }
    try {
      if (type === RumActionType.TAP) {
        this.takeHeldTap(); // the same tap: stopAction reports it
      }
      if (this.activeActions.size >= MAX_ACTIVE_ACTIONS) {
        // Evict the oldest abandoned entry (Map preserves insertion order).
        const oldest: IterableIterator<string> = this.activeActions.keys();
        const first: IteratorResult<string> = oldest.next();
        if (!first.done) {
          this.activeActions.delete(first.value);
        }
      }
      this.activeActions.set(
        DefaultRumMonitor.actionKey(type, name), new ActiveActionRecord(Date.now(), attributes));
    } catch (error) {
      DefaultRumMonitor.logFailure('startAction', error);
    }
  }

  stopAction(type: RumActionType, name: string, attributes?: Record<string, Object>): void {
    if (DefaultRumMonitor.calledFromMapper('stopAction')) {
      return;
    }
    try {
      this.stopActionUnguarded(type, name, attributes);
    } catch (error) {
      DefaultRumMonitor.logFailure('stopAction', error);
    }
  }

  private stopActionUnguarded(type: RumActionType, name: string, attributes?: Record<string, Object>): void {
    const k: string = DefaultRumMonitor.actionKey(type, name);
    const record: ActiveActionRecord | undefined = this.activeActions.get(k);
    let durationNs: number = 0;
    let dateMs: number | undefined = undefined;
    let merged: Record<string, Object> | undefined = attributes;
    if (record !== undefined) {
      // Cap the measured duration: a stale entry from an abandoned gesture must
      // not surface as an hours-long action.
      const elapsedMs: number = Math.min(
        Math.max(0, Date.now() - record.startMs), ACTION_MAX_DURATION_MS);
      durationNs = elapsedMs * MS_TO_NS;
      dateMs = record.startMs; // the action happened when it STARTED
      merged = DefaultRumMonitor.mergeAttributes(record.attributes, attributes);
      this.activeActions.delete(k);
    }
    this.emitAction(type, name, durationNs, merged, dateMs);
  }

  private static mergeAttributes(
    base?: Record<string, Object>, extra?: Record<string, Object>
  ): Record<string, Object> | undefined {
    if (base === undefined) {
      return extra;
    }
    const merged: Record<string, Object> = {};
    for (const k of Object.keys(base)) {
      merged[k] = base[k];
    }
    if (extra !== undefined) {
      for (const k of Object.keys(extra)) {
        merged[k] = extra[k];
      }
    }
    return merged;
  }

  private emitAction(type: RumActionType, name: string, durationNs: number,
    attributes?: Record<string, Object>, dateMs?: number): void {
    this.dispatch('addAction', () => {
      const e: RumRawEvent = this.actionEvent(type, name, durationNs, attributes, dateMs);
      if (type === RumActionType.TAP) {
        this.takeHeldTap(); // the same tap, seen by the SDK
      }
      return e;
    });
  }

  private actionEvent(type: RumActionType, name: string, durationNs: number,
    attributes?: Record<string, Object>, dateMs?: number): RumRawEvent {
    const e: RumRawEvent = this.raw('addAction', attributes);
    if (dateMs !== undefined) {
      e.timestampMs = dateMs;
    }
    e.name = name;
    e.actionType = type as string;
    e.actionId = util.generateRandomUUID(true);
    e.actionDurationNs = durationNs;
    return e;
  }

  private static actionKey(type: RumActionType, name: string): string {
    return `${type as string}/${name}`;
  }

  /** Re-emit the active view (keep its time_spent / the session duration current). */
  keepAlive(): void {
    this.dispatch('keepAlive', () => ({ kind: 'keepAlive', attributes: {}, timestampMs: Date.now() } as RumRawEvent),
      true);
  }

  /**
   * The app is being flushed — backgrounded, about to exit, or asked to by the
   * host. A session that already reported its error releases what it held now
   * instead of after its jitter: the process may not live that long.
   */
  releaseScheduledWithheld(): void {
    this.drainPending();
    this.applicationScope.releaseScheduledWithheld();
  }

  /**
   * Tracking consent was refused. The core wipes what it had collected; a
   * session holding its events in memory must forget them the same way, or a
   * consent granted again later would release what the refusal was meant to end.
   */
  forgetWithheld(): void {
    this.drainPending();
    this.applicationScope.forgetWithheld();
  }

  /**
   * Internal: a terminating crash was persisted for next-launch replay. Bump the
   * active view's error/crash counts now (only the crashing process can), so the
   * final view document feeds session_crash_count → crash-free rate. The error
   * event itself is written by the replay.
   */
  markCrash(): void {
    this.dispatch('markCrash', () => ({ kind: 'markCrash', attributes: {}, timestampMs: Date.now() } as RumRawEvent),
      true);
  }

  /**
   * Internal: a JS fault is about to be handled. A session that has never had a
   * view opens the ApplicationLaunch view, so the fault — and the crash incident
   * persisted for it — belongs to a view of the session it happened in.
   */
  openLaunchView(): void {
    // Immediate: the crash incident is persisted right after, and must see every view called before it.
    this.dispatch('openLaunchView', () => this.raw('openLaunchView'), true);
  }

  private startKeepAlive(): void {
    this.keepAliveTimerId = setInterval(() => {
      this.keepAlive();
    }, KEEP_ALIVE_MS);
  }

  /** Stop the keep-alive timer. Called on SDK stop so the timer doesn't leak. */
  stopKeepAlive(): void {
    this.drainPending();
    this.stopped = true;
    if (this.turnTimerId !== -1) {
      clearTimeout(this.turnTimerId);
      this.turnTimerId = -1;
    }
    if (this.keepAliveTimerId !== -1) {
      clearInterval(this.keepAliveTimerId);
      this.keepAliveTimerId = -1;
    }
  }

  startResource(key: string, method: RumResourceMethod, url: string, attributes?: Record<string, Object>): void {
    this.dispatch('startResource', () => {
      const e: RumRawEvent = this.raw('startResource', attributes);
      e.key = key;
      e.method = method as string;
      e.url = url;
      return e;
    });
  }

  stopResource(key: string, statusCode: number, size: number, kind: RumResourceKind,
    attributes?: Record<string, Object>): void {
    this.dispatch('stopResource', () => {
      const e: RumRawEvent = this.raw('stopResource', attributes);
      e.key = key;
      e.statusCode = statusCode;
      e.sizeBytes = size;
      e.resourceKind = kind as string;
      return e;
    });
  }

  stopResourceWithError(key: string, message: string, statusCode?: number,
    attributes?: Record<string, Object>): void {
    this.dispatch('stopResourceWithError', () => {
      const e: RumRawEvent = this.raw('stopResourceWithError', attributes);
      e.key = key;
      e.errorMessage = message;
      e.statusCode = statusCode;
      return e;
    });
  }

  addError(message: string, source: RumErrorSource, stack?: string, attributes?: Record<string, Object>): void {
    if (DefaultRumMonitor.calledFromMapper('addError')) {
      return;
    }
    try {
      this.reportError(message, source, stack, false, 'handled', attributes);
    } catch (error) {
      DefaultRumMonitor.logFailure('addError', error);
    }
  }

  /**
   * Internal: used by the unhandled-exception hook and crash delivery to flag
   * errors as unhandled. Unlike the public API this lets a failure propagate:
   * crash replay reads a throw as "not delivered" and keeps the incident for
   * the next launch instead of deleting it. Every internal caller contains it.
   */
  reportError(message: string, source: RumErrorSource, stack: string | undefined,
    isCrash: boolean, handling: string, attributes?: Record<string, Object>): void {
    this.drainPending();
    const e: RumRawEvent = this.raw('addError', attributes);
    e.errorMessage = message;
    e.errorSource = source as string;
    e.errorStack = stack;
    e.isCrash = isCrash;
    e.errorHandling = handling;
    this.applicationScope.handleEvent(e);
  }

  /**
   * The draw of a session of its own for an event that belongs to no session
   * of this launch (see RumApplicationScope.drawDetachedSession). Like
   * reportError, a failure propagates to the internal caller.
   */
  drawDetachedSession(roll: number): DetachedDraw | null {
    this.drainPending();
    return this.applicationScope.drawDetachedSession(roll);
  }

  startFeatureOperation(name: string, operationKey?: string, attributes?: Record<string, Object>): void {
    this.operationStep('startFeatureOperation', name, operationKey, 'start', undefined, attributes);
  }

  succeedFeatureOperation(name: string, operationKey?: string, attributes?: Record<string, Object>): void {
    this.operationStep('succeedFeatureOperation', name, operationKey, 'end', undefined, attributes);
  }

  failFeatureOperation(name: string, operationKey: string | undefined, failureReason: FeatureOperationFailureReason,
    attributes?: Record<string, Object>): void {
    this.operationStep('failFeatureOperation', name, operationKey, 'end',
      DefaultRumMonitor.failureReasonOf(failureReason), attributes);
  }

  /**
   * One step of a feature operation, as Android reports it: a blank name, or a
   * key given but blank, is refused with a warning and nothing is sent. Open
   * operations are not tracked: the backend pairs the steps by name and key.
   */
  private operationStep(what: string, name: string, operationKey: string | undefined, stepType: string,
    failureReason: string | undefined, attributes?: Record<string, Object>): void {
    // Untyped callers can pass anything; null stands for "no key" as undefined does.
    const key: string | undefined = operationKey === null ? undefined : operationKey;
    if (typeof name !== 'string' || name.trim().length === 0) {
      FlashcatLog.usage(`${what} ignored: feature operation name cannot be an empty or blank string ` +
        `but was "${name}". Vital event won't be sent.`);
      return;
    }
    if (key !== undefined && (typeof key !== 'string' || key.trim().length === 0)) {
      FlashcatLog.usage(`${what} ignored: feature operation key cannot be an empty or blank string ` +
        `but was "${key}". Vital event won't be sent.`);
      return;
    }
    this.dispatch('operationStep', () => {
      const e: RumRawEvent = this.raw('operationStep', attributes);
      e.name = name;
      e.operationKey = key;
      e.operationStepType = stepType;
      e.operationFailureReason = failureReason;
      return e;
    });
  }

  /** The schema's value for `reason`; one an untyped caller made up reads as `other`. */
  private static failureReasonOf(reason: FeatureOperationFailureReason): string {
    const value: string = reason as string;
    return value === FeatureOperationFailureReason.ERROR || value === FeatureOperationFailureReason.ABANDONED ?
      value : FeatureOperationFailureReason.OTHER;
  }

  addAttribute(key: string, value: Object): void {
    // Every later event copies these keys into a record: one that cannot be a
    // property name would fail each of them, not just this call.
    if (typeof key !== 'string') {
      FlashcatLog.usage('GlobalRumMonitor.addAttribute ignored: the key must be a string');
      return;
    }
    this.globalAttributes.set(key, value);
    this.globalsRecord = null;
  }

  removeAttribute(key: string): void {
    this.globalAttributes.delete(key);
    this.globalsRecord = null;
  }

  getAttributes(): Record<string, Object> {
    const snapshot: Record<string, Object> = {};
    this.globalAttributes.forEach((v: Object, k: string) => {
      snapshot[k] = v;
    });
    return snapshot;
  }

  clearAttributes(): void {
    this.globalAttributes.clear();
    this.globalsRecord = null;
  }

  /** Whether an error decides what is kept of the running session: its events, or its replay. */
  awaitsError(): boolean {
    try {
      this.drainQueue();
      return this.applicationScope.awaitsError();
    } catch (error) {
      DefaultRumMonitor.logFailure('awaitsError', error);
      return false;
    }
  }

  getCurrentSessionId(callback: (sessionId: string | undefined) => void): void {
    // A session kept only on error has nothing on the backend until it is
    // released: an id handed out before then could never be looked up.
    let sessionId: string | undefined = undefined;
    try {
      this.drainQueue();
      sessionId = this.applicationScope.isWithholding() ? undefined : this.applicationScope.getCurrentSessionId();
    } catch (error) {
      DefaultRumMonitor.logFailure('getCurrentSessionId', error);
    }
    // The host's own callback runs outside the guard: its exceptions are its own.
    callback(sessionId);
  }

  stopSession(): void {
    if (DefaultRumMonitor.calledFromMapper('stopSession')) {
      return;
    }
    try {
      this.drainPending();
      this.applicationScope.stopCurrentSession(Date.now());
    } catch (error) {
      DefaultRumMonitor.logFailure('stopSession', error);
    }
  }

  /**
   * Every event is built and enters the scope tree here, on the host's call
   * stack or a timer's: a failure inside the SDK — building from the host's
   * attributes included — drops the event and is logged, never thrown into the
   * host (where an uncaught exception would crash the app).
   */
  private dispatch(kind: string, build: () => RumRawEvent, immediate: boolean = false): void {
    if (DefaultRumMonitor.calledFromMapper(kind)) {
      return;
    }
    let event: RumRawEvent;
    try {
      // Built now, whenever it is processed: the timestamp and the attributes
      // (copied, global ones included) are those of the call.
      event = build();
    } catch (error) {
      DefaultRumMonitor.logFailure(kind, error);
      return;
    }
    if (immediate) {
      // The process may be about to exit or go to the background: everything
      // called before this event is processed first, then the event itself.
      this.drainPending();
      this.process(event);
      return;
    }
    if (kind === 'startView' || kind === 'stopView') {
      this.releaseHeldTap();
    }
    this.submit(event);
  }

  /** Process the event now if the turn's budget allows, or queue it. */
  private submit(event: RumRawEvent): void {
    if (this.stopped || (this.queueHead === this.queue.length && this.turnSpentMs < TURN_BUDGET_MS)) {
      const startMs: number = Date.now();
      this.process(event);
      this.turnSpentMs += Date.now() - startMs;
      if (this.turnSpentMs > 0) {
        // Nothing to reset otherwise: the queue is empty and the budget untouched.
        this.scheduleTurnEnd();
      }
      return;
    }
    if (this.queue.length - this.queueHead >= MAX_QUEUED_EVENTS) {
      this.drainSlice();
    }
    this.queue.push(event);
    this.scheduleTurnEnd();
  }

  private process(event: RumRawEvent): void {
    try {
      this.applicationScope.handleEvent(event);
    } catch (error) {
      DefaultRumMonitor.logFailure(event.kind, error);
    }
  }

  /** End the turn on the next one: its budget resets and a slice of the queue is processed. */
  private scheduleTurnEnd(): void {
    if (this.turnTimerId !== -1) {
      return;
    }
    this.turnTimerId = setTimeout(() => {
      this.turnTimerId = -1;
      this.turnSpentMs = 0;
      this.drainSlice();
    }, 0);
  }

  /** Process queued events for at most one turn budget; a later turn takes the rest. */
  private drainSlice(): void {
    this.drain(TURN_BUDGET_MS);
    if (this.queueHead < this.queue.length) {
      this.scheduleTurnEnd();
    }
  }

  /**
   * Process every queued event now, the held tap included, on the caller's turn. Called before
   * anything that reads or changes the scope tree outside the queue — a crash,
   * a flush, a new session — so it sees every event called before it.
   */
  drainPending(): void {
    this.releaseHeldTap();
    this.drainQueue();
  }

  /** The queue alone. Enough for a question about the session: asked in a click
   * handler, it must not send the tap before the app has named it. */
  private drainQueue(): void {
    this.drain(Number.POSITIVE_INFINITY);
  }

  private drain(budgetMs: number): void {
    if (this.draining || this.queueHead === this.queue.length) {
      return;
    }
    this.draining = true;
    const startMs: number = Date.now();
    try {
      RumViewScope.deferActionViewWrites(true);
      // abs: a wall clock set back ends the slice instead of running the whole queue.
      while (this.queueHead < this.queue.length && Math.abs(Date.now() - startMs) < budgetMs) {
        this.process(this.takeQueued());
      }
    } finally {
      this.draining = false;
      RumViewScope.deferActionViewWrites(false);
    }
    this.turnSpentMs += Date.now() - startMs;
  }

  private takeQueued(): RumRawEvent {
    const event: RumRawEvent = this.queue[this.queueHead];
    this.queueHead += 1;
    if (this.queueHead === this.queue.length) {
      this.queue = [];
      this.queueHead = 0;
    }
    return event;
  }

  /**
   * The event mapper is running and the host called in from it. Acting on the
   * call would change what the event being mapped describes — a view's error
   * count, a session ending under it — and every event it caused would be
   * mapped in turn. The call is ignored as a whole instead.
   */
  private static calledFromMapper(what: string): boolean {
    if (!RumEventMapperHolder.isApplying()) {
      return false;
    }
    FlashcatLog.usage(`GlobalRumMonitor.${what} ignored: called from inside the event mapper`);
    return true;
  }

  private static logFailure(what: string, error: Object): void {
    FlashcatLog.e(`rum.monitor: ${what} failed: ${error instanceof Error ? error.message : 'error'}`);
  }

  /**
   * The event's attributes: the global ones, then the call's. With none from the
   * call they are the global record itself, which no scope edits.
   */
  private raw(kind: string, attributes?: Record<string, Object>): RumRawEvent {
    let globals: Record<string, Object> | null = this.globalsRecord;
    if (globals === null) {
      const built: Record<string, Object> = {};
      this.globalAttributes.forEach((v: Object, k: string) => {
        built[k] = v;
      });
      this.globalsRecord = built;
      globals = built;
    }
    let attrs: Record<string, Object> = globals;
    // Untyped callers can pass null where attributes are optional.
    if (attributes !== undefined && attributes !== null) {
      const keys: string[] = Object.keys(attributes);
      if (keys.length > 0) {
        attrs = {};
        for (const k of Object.keys(globals)) {
          attrs[k] = globals[k];
        }
        for (const k of keys) {
          attrs[k] = attributes[k];
        }
      }
    }
    return { kind, attributes: attrs, globalAttributes: globals, timestampMs: Date.now() };
  }
}
