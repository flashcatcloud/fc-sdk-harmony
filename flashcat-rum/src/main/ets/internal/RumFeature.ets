import {
  Flashcat,
  SdkCore,
  Feature,
  FeatureScope,
  FeatureEventReceiver,
  FlashcatContext,
  EventWriter,
  TrackingConsent,
  RUM_FEATURE_NAME,
  CRASH_FEATURE_NAME,
  FlashcatLog
} from '@flashcatcloud/core';
import { errorManager } from '@kit.AbilityKit';
import { process } from '@kit.ArkTS';
import appRecovery from '@ohos.app.ability.appRecovery';
import { RumConfiguration } from '../RumConfiguration';
import { RumErrorSource, RumResourceKind, RumResourceMethod } from '../RumTypes';
import { GlobalRumMonitor } from '../RumMonitor';
import { DefaultRumMonitor } from './monitor/DefaultRumMonitor';
import { RumAutoInstrumentation } from './RumAutoInstrumentation';
import { RumEventAssembler } from './assembly/RumEventAssembler';
import { RumNavigationTracker } from './RumNavigationTracker';
import { RumEventMapperHolder } from './RumEventMapperHolder';
import { LastView, LastViewSnapshot, SessionRecord } from './LastViewSnapshot';
import { AppForegroundHistory } from './AppForegroundHistory';
import { VitalsCollector } from './vitals/VitalsCollector';
import { AppLaunchTracker } from './startup/AppLaunchTracker';
import { ActiveDeviceBeacon, HttpActiveBeaconSender } from './ActiveDeviceBeacon';
import { DetachedDraw } from './scope/RumApplicationScope';
import {
  APPLICATION_LAUNCH_VIEW, APPLICATION_LAUNCH_VIEW_URL, BACKGROUND_VIEW, BACKGROUND_VIEW_URL
} from './scope/RumScope';
import { DrawnConfiguration } from './remoteconfig/RemoteConfigStore';
import { SESSION_INACTIVITY_MS } from './scope/RumSessionScope';
import { FIRST_PARTY_HOST_ATTRIBUTE, TRANSFER_TIMING_ATTRIBUTE } from './scope/RumResourceScope';

// Internal core receiver owning the crash sidecar files. MessageBus contract.
const CRASH_STORAGE_TARGET: string = '__flashcat_crash_storage';
// How far back a last-view snapshot may be trusted to attribute a crash.
// Matches the maximum session lifetime: past it the session is closed on the
// backend and its view document must not be revived.
const LAST_VIEW_MAX_AGE_MS: number = 4 * 60 * 60 * 1000;
// Event fields that belong to the run a replayed crash happened in, not the launch replaying it.
const CRASHED_RUN_FIELDS: string[] = ['version', 'build_version', 'os', 'device', 'usr', 'connectivity'];
// OpenHarmony runtime banners written before the stack when the module's
// sourcemap cannot be loaded, or is not loaded yet (a fault during launch).
// Neither is a frame nor a meaningful error message.
const SOURCEMAP_BANNERS: string[] = ['Cannot get SourceMap info', 'SourceMap is not initialized yet'];
// Cap for a JSON-serialized rejection reason used as message/stack text.
const MAX_REJECTION_REASON_CHARS: number = 500;

/**
 * The RUM feature. Installs the unhandled-exception hook (auto Error capture) and
 * consumes bus events: network requests published by the Trace interceptor (auto
 * Resource capture), crash events (phase 2). Equivalent to Android's RumFeature.
 */
// The two error callbacks of one fault are delivered back to back.
const SAME_FAULT_WINDOW_MS: number = 2000;

/** Hooks an ability's window (frames, launch timing, page views) and lets it
 * go: what `FlashcatRum.startViewTracking` / `stopViewTracking` do, for the
 * windows the core reports. */
export interface WindowTracking {
  track: (context: Object) => void;
  untrack: (context: Object) => void;
  /** Let every window go: RUM stops. */
  untrackAll: () => void;
}

/** The app version and build number a crashed run had, each empty when unknown. */
interface CrashedApp {
  version: string;
  buildVersion: string;
}

export class RumFeature implements Feature, FeatureEventReceiver {
  readonly name: string = RUM_FEATURE_NAME;
  private readonly core: SdkCore;
  private readonly configuration: RumConfiguration;
  private monitor: DefaultRumMonitor | null = null;
  private errorObserverId: number = -1;
  private rejectionObserver: errorManager.UnhandledRejectionObserver | null = null;
  private activeJsCrashPolicy: string | null = null;
  private handlingError: boolean = false;
  // When RUM, without the crash module, last asked the process to exit. The
  // fault's other callback arrives right after; a later fault in a process
  // whose exit failed is a new crash.
  private terminatingAtMs: number = 0;
  // The last view the PREVIOUS process wrote, loaded once at init. Held for the
  // whole run because a hiAppEvent replay can arrive well after startup.
  private previousRunView: Record<string, Object> | null = null;
  // Memory/CPU sampling and frame observation for the open view; foreground only.
  private collector: VitalsCollector | null = null;
  // Times app launches and router page loads; fed the app's lifecycle from here.
  private launch: AppLaunchTracker | null = null;
  private windows: WindowTracking | null = null;
  /** The process that wrote previousRunView, -1 when unknown. */
  private previousRunPid: number = -1;
  /** The session that process was in (null in a file of an earlier version), and when the file was written. */
  private previousRunSession: SessionRecord | null = null;
  private previousRunWrittenAtMs: number = 0;
  private activeBeacon: ActiveDeviceBeacon | null = null;

  constructor(core: SdkCore, configuration: RumConfiguration) {
    this.core = core;
    this.configuration = configuration;
  }

  /** Set by FlashcatRum.enable once the monitor is built (after registration). */
  attachMonitor(monitor: DefaultRumMonitor, collector: VitalsCollector | null = null,
    launch: AppLaunchTracker | null = null, windows: WindowTracking | null = null): void {
    this.monitor = monitor;
    this.collector = collector;
    this.launch = launch;
    this.windows = windows;
    FlashcatLog.d('rum: monitor attached');
    // RUM enabled after the core already learned it is in the foreground: no
    // foreground message is coming. Sampling starts now, and an ability created
    // from here on is opened in front of the user, not launched.
    if (this.core.isAppInForeground()) {
      if (collector !== null) {
        collector.setForeground(true);
      }
      if (launch !== null) {
        launch.onForegroundDetected();
      }
    }
    // RUM enabled after windows came up (after a consent prompt, say): no
    // window_stage_created is coming for them. Their launch is over by now;
    // their frames and pages are not.
    if (windows !== null) {
      for (const context of this.core.liveWindowContexts()) {
        this.trackWindow(context, true);
      }
    }
    // If the crash feature was enabled BEFORE RUM, its startup replay found no
    // RUM receiver and retained the pending incidents — ask it to replay now.
    // Without this, a crash-before-RUM enable order strands every pending
    // incident forever (replay otherwise runs only once, at crash onInitialize).
    try {
      const crash: FeatureScope | null = this.core.getFeature(CRASH_FEATURE_NAME);
      if (crash !== null) {
        const request: Record<string, Object> = {
          'type': 'crash_replay_request',
          'target': CRASH_FEATURE_NAME
        };
        crash.sendEvent(request);
      }
    } catch (e) {
      FlashcatLog.e(`rum.crash: replay request failed: ${RumFeature.errorText(e)}`);
    }
  }

  onInitialize(): void {
    this.core.setEventReceiver(RUM_FEATURE_NAME, this);
    FlashcatLog.d('rum: event receiver registered');

    // Route view snapshots through the core-owned crash storage: feature
    // modules get no HarmonyOS Context of their own, so file access goes over
    // the same synchronous bus the crash sidecars already use.
    LastViewSnapshot.configure(
      (serialized: string): boolean => {
        // A refused consent allows no crash data on disk: the session record names
        // the session as much as a view does.
        if (this.core.getTrackingConsent() === TrackingConsent.NOT_GRANTED) {
          return false;
        }
        const command: Record<string, Object> = {
          'type': 'crash_storage_write_last_view',
          'target': CRASH_STORAGE_TARGET,
          'serialized': serialized,
          'success': false
        };
        this.sendStorageCommand(command);
        return command['success'] === true; // not on disk otherwise: the next write retries at once
      },
      (): string => {
        const command: Record<string, Object> = {
          'type': 'crash_storage_read_last_view',
          'target': CRASH_STORAGE_TARGET
        };
        this.sendStorageCommand(command);
        return RumFeature.asString(command['serialized']);
      },
      (): void => {
        this.sendStorageCommand({
          'type': 'crash_storage_delete_last_view',
          'target': CRASH_STORAGE_TARGET
        });
      });

    // Capture the PREVIOUS process's snapshot now, before this run writes any
    // view of its own. onInitialize runs while the monitor is still null, so
    // nothing can have overwritten the file yet — read a moment later (e.g. at
    // crash-replay time) and it would already describe the CURRENT session,
    // silently attributing the crash to the run that survived it.
    const lastView: LastView | null = LastViewSnapshot.read();
    this.previousRunView = lastView !== null ? lastView.view : null;
    this.previousRunPid = lastView !== null ? lastView.pid : -1;
    this.previousRunSession = lastView !== null ? lastView.session : null;
    this.previousRunWrittenAtMs = lastView !== null ? lastView.writtenAtMs : 0;
    if (lastView !== null) {
      // Consume it: the file describes the run that just ended, and it must not
      // outlive this load. Otherwise a launch that crashes BEFORE writing a view
      // of its own leaves the old file in place, and the launch after that
      // attributes the newer crash to the same long-dead session and re-emits a
      // near-identical crash.count / document_version. Same-launch multi-fault
      // is handled from previousRunView in memory. Mirrors the Android SDK,
      // which deletes lastViewEvent immediately after reading it.
      this.sendStorageCommand({
        'type': 'crash_storage_delete_last_view',
        'target': CRASH_STORAGE_TARGET
      });
      FlashcatLog.d('rum.lastview: loaded and consumed previous-run view snapshot');
    }

    // Pull the JS crash policy in case the crash module was enabled first
    // (its one-shot publishPolicy() push would have found no RUM receiver).
    // Together with the push this makes policy delivery enable-order-proof.
    try {
      const crash: FeatureScope | null = this.core.getFeature(CRASH_FEATURE_NAME);
      if (crash !== null) {
        const request: Record<string, Object> = {
          'type': 'js_crash_policy_request',
          'target': CRASH_FEATURE_NAME
        };
        crash.sendEvent(request);
        const policy: string = RumFeature.asString(request['policy']);
        if (policy.length > 0) {
          this.activeJsCrashPolicy = policy;
          FlashcatLog.d(`rum.error: pulled js crash policy=${policy}`);
        }
      }
    } catch (e) {
      FlashcatLog.e(`rum.error: crash policy pull failed: ${RumFeature.errorText(e)}`);
    }

    // Auto Error capture: turn uncaught ArkTS exceptions into RUM error events.
    // The callback reads `this.monitor` at error-time, by which point it is set.
    // CRITICAL: this runs inside the global exception handler — it must NEVER throw
    // (that would crash the host app), and must guard against re-entrancy (an error
    // raised while reporting an error must not be re-processed into a loop).
    try {
      this.errorObserverId = errorManager.on('error', {
        // Both callbacks run inside the platform's global error handling: whatever
        // the runtime hands over (a non-Error value, a getter that throws), the
        // SDK must not raise a second exception from in here.
        onUnhandledException: (errMsg: string) => {
          try {
            FlashcatLog.d(`rum.error: onUnhandledException len=${errMsg.length}`);
            this.reportObservedError(errMsg, 'unhandled', RumFeature.errorMessageFromText(errMsg),
              RumFeature.errorTypeFromText(errMsg));
          } catch (e) {
            FlashcatLog.e(`rum.error: onUnhandledException handling failed: ${RumFeature.errorText(e)}`);
            // Still let the crash policy act (exit / restart): an uncaught exception
            // must not survive just because its text could not be read.
            this.reportObservedError('', 'unhandled', 'Unknown error', 'Error');
          }
        },
        onException: (errObject: Error) => {
          // Use the labeled three-part text (same shape onUnhandledException
          // receives from the OS) rather than the bare frames-only stack: the
          // crash module fingerprints this text, and mismatched shapes between
          // the two callbacks made the live dedup guard never match — one throw
          // reported twice. The Error object's name/message also survive even
          // when the runtime replaced the stack with the "Cannot get SourceMap
          // info" banner.
          try {
            const text: string = RumFeature.labeledErrorText(errObject);
            FlashcatLog.d(`rum.error: onException len=${text.length}`);
            this.reportObservedError(text, 'exception', RumFeature.messageFromError(errObject),
              RumFeature.errorName(errObject));
          } catch (e) {
            FlashcatLog.e(`rum.error: onException handling failed: ${RumFeature.errorText(e)}`);
          }
        }
      });
      FlashcatLog.d(`rum.error: observer registered id=${this.errorObserverId}`);
    } catch (e) {
      this.errorObserverId = -1;
      FlashcatLog.e(`rum.error: observer registration failed: ${RumFeature.errorText(e)}`);
    }

    // Promise rejections are ordinary RUM errors. They are not terminating
    // ArkTS crashes, so they never enter the pending store or policy path.
    // trackErrors=false suppresses this AUTO capture entirely.
    if (this.configuration.trackErrors) {
      this.registerRejectionObserver();
    }

    // Launch trigger: the anonymous id is already there (created synchronously
    // with the core). A launch that is not in the foreground yet sends on the
    // app_foreground that follows.
    if (this.configuration.trackActiveDevices) {
      this.activeBeacon = new ActiveDeviceBeacon(this.core,
        new HttpActiveBeaconSender(`flashcat-sdk-harmony/${this.core.getContext().sdkVersion}`));
      this.activeBeacon.trigger();
    } else {
      ActiveDeviceBeacon.discardStored(this.core); // it carries the device and user ids
    }
  }

  private registerRejectionObserver(): void {
    try {
      const observer: errorManager.UnhandledRejectionObserver = (reason: Object): void => {
        this.reportUnhandledRejection(reason);
      };
      errorManager.on('unhandledRejection', observer);
      this.rejectionObserver = observer;
      FlashcatLog.d('rum.error: unhandled-rejection observer registered');
    } catch (e) {
      this.rejectionObserver = null;
      FlashcatLog.e(`rum.error: unhandled-rejection registration failed: ${RumFeature.errorText(e)}`);
    }
    // Network auto-instrumentation arrives via the bus (Trace interceptor →
    // onReceive). TODO phase 2: navigation auto-tracking, compile-time AOP.
  }

  /** Hook or let go of one window. A window the system will not give up (it
   * went away, say) costs that window its frames, never RUM's start or another
   * window's hook. */
  private trackWindow(context: Object, track: boolean): void {
    const windows: WindowTracking | null = this.windows;
    if (windows === null) {
      return;
    }
    try {
      if (track) {
        windows.track(context);
      } else {
        windows.untrack(context);
      }
    } catch (e) {
      FlashcatLog.d(`rum: window not ${track ? 'hooked' : 'released'} (${RumFeature.errorText(e)})`);
    }
  }

  onStop(): void {
    this.core.removeEventReceiver(RUM_FEATURE_NAME);
    if (this.windows !== null) {
      // The contexts held for each ability go with RUM: a later enable hooks
      // the windows alive then, from the core.
      try {
        this.windows.untrackAll();
      } catch (e) {
        FlashcatLog.d(`rum: windows not released (${RumFeature.errorText(e)})`);
      }
      this.windows = null;
    }
    if (this.errorObserverId !== -1) {
      try {
        // Callback overload: the promise overload's rejection (invalid id) is
        // not catchable by this try and would surface as an unhandled
        // rejection during teardown.
        errorManager.off('error', this.errorObserverId, (_err) => {
          // best-effort removal
        });
      } catch (_e) {
        // already removed
      }
      this.errorObserverId = -1;
    }
    if (this.rejectionObserver !== null) {
      try {
        errorManager.off('unhandledRejection', this.rejectionObserver);
      } catch (_e) {
        // already removed or unsupported on this platform build
      }
      this.rejectionObserver = null;
    }
    this.activeJsCrashPolicy = null;
    // The core's stop wrote the final view documents (with what was sampled)
    // just before this; nothing samples after it.
    if (this.collector !== null) {
      this.collector.stop();
      this.collector = null;
    }
    if (this.launch !== null) {
      this.launch.stop(); // unhook every frame source
      this.launch = null;
    }
    if (this.activeBeacon !== null) {
      this.activeBeacon.stop();
      this.activeBeacon = null;
    }
    if (this.monitor !== null) {
      this.monitor.stopKeepAlive(); // stop the keep-alive timer so it doesn't leak
      this.monitor.stopRemoteConfig(); // and the configuration refresh with it
      this.monitor.stopWithheld(); // and any withheld release still waiting on its jitter
    }
    RumNavigationTracker.detach(); // remove the router observer
    RumNavigationTracker.configureLaunch(null); // launch timing ends with RUM
    RumAutoInstrumentation.reset(); // make tap/nav trackers inert after stop
    RumEventMapperHolder.reset(); // clear the event mapper
    LastViewSnapshot.reset(); // stop snapshotting through a torn-down core
    // A later SDK's core reports the app state afresh (its startup probe included).
    AppForegroundHistory.reset();
    this.previousRunView = null;
    this.previousRunPid = -1;
    this.previousRunSession = null;
    this.previousRunWrittenAtMs = 0;
    this.monitor = null;
    // Reset the global so post-stop GlobalRumMonitor.get() returns the no-op, not a
    // monitor wired to a torn-down core.
    GlobalRumMonitor.reset();
  }

  /** Bus handler — network request events from the Trace interceptor; crash/freeze
   * events from the Crash feature (hiAppEvent → CrashEventMapper). */
  onReceive(event: Record<string, Object>): void {
    const type: Object | undefined = event['type'];
    // Recorded before anything else reacts to the same message; the launch
    // tracker and the vitals sampler below act on it too.
    if (type === 'app_background') {
      AppForegroundHistory.enteredBackground();
    }
    if (type === 'app_foreground' || type === 'app_foreground_detected') {
      AppForegroundHistory.enteredForeground();
    }
    if (type === 'network_request_started' || type === 'network_request_completed'
      || type === 'network_request_failed') {
      // setTrackNetworkRequests(false) must actually disable resource capture —
      // the option was previously accepted and ignored, violating its contract.
      if (!this.configuration.trackNetworkRequests) {
        return;
      }
      if (type === 'network_request_started') {
        this.onNetworkRequestStarted(event);
      } else if (type === 'network_request_completed') {
        this.onNetworkRequestCompleted(event);
      } else {
        this.onNetworkRequestFailed(event);
      }
    } else if (type === 'session_replay_started') {
      // Reports the current view again, now that its session has a replay: a page that
      // does not change, or a crash on it, would not say so otherwise.
      this.monitor?.keepAlive();
    } else if (type === 'crash_report') {
      this.onCrashReport(event);
    } else if (type === 'crash_mapper_probe') {
      // The crash feature is about to let the process die of a persisted
      // incident and asks whether the app's mapper keeps the error the next
      // launch will replay from it. `event` is that very replay event, so both
      // verdicts are on one and the same event. The answer only matters to a
      // session that holds its events or its replay — counting the crash and releasing
      // the held minute happen in this process — so no other session asks the
      // mapper now: for them it runs once, at the replay, as it always has.
      const m: DefaultRumMonitor | null = this.monitor;
      event['kept'] = m === null || !m.awaitsError() || this.keepsReplayedCrash(event);
    } else if (type === 'js_crash_policy') {
      const policy: string = RumFeature.asString(event['policy']);
      this.activeJsCrashPolicy = policy.length > 0 ? policy : null;
      FlashcatLog.d(`rum.error: crash policy owner enabled policy=${policy}`);
    } else if (type === 'app_foreground') {
      // Back from the background, where an in-process timer may not have run for
      // hours. Whether this is worth a request is the controller's call (the
      // console has to have asked for it, and the values have to be stale).
      const m: DefaultRumMonitor | null = this.monitor;
      if (m !== null) {
        m.refreshRemoteConfig();
      }
      this.setForeground(true);
      if (this.launch !== null) {
        this.launch.onForeground();
      }
      this.triggerActiveBeacon();
    } else if (type === 'app_foreground_detected') {
      // Already in the foreground when the SDK started: no return from the
      // background, so no hot start.
      if (this.launch !== null) {
        this.launch.onForegroundDetected();
      }
      this.setForeground(true);
      this.triggerActiveBeacon();
    } else if (type === 'app_background') {
      this.setForeground(false);
      if (this.launch !== null) {
        this.launch.onBackground();
      }
    } else if (type === 'ability_created') {
      if (this.launch !== null) {
        this.launch.onAbilityCreated();
      }
    } else if (type === 'ability_destroyed') {
      if (this.launch !== null) {
        this.launch.onAbilityDestroyed();
      }
    } else if (type === 'window_stage_created' || type === 'window_stage_destroyed') {
      const context: Object | undefined = event['context'];
      if (context !== undefined) {
        this.trackWindow(context, type === 'window_stage_created');
      }
    } else if (type === 'drain_pending') {
      // The user or the consent is about to change: queued events go out under the current ones.
      const m: DefaultRumMonitor | null = this.monitor;
      if (m !== null) {
        m.drainPending();
      }
    } else if (type === 'consent_granted' || type === 'user_changed') {
      if (type === 'consent_granted') {
        LastViewSnapshot.consentGranted();
      }
      this.triggerActiveBeacon();
    } else if (type === 'keep_alive') {
      // App backgrounded — refresh the active view so its final time_spent is sent
      // before the batch is flushed (published by the core on background, and by
      // every flush, including the one before a crash policy exits the process).
      const m: DefaultRumMonitor | null = this.monitor;
      if (m !== null) {
        m.keepAlive();
        m.releaseScheduledWithheld();
      }
      // The process may be about to go away: the latest view goes on file now,
      // not after the snapshot's write delay.
      LastViewSnapshot.flush();
    } else if (type === 'data_cleared') {
      // The core deleted the snapshot with the batches: the running session goes
      // back on file without its view, so a fault from now on is still its own.
      LastViewSnapshot.cleared();
      if (this.activeBeacon !== null) {
        this.activeBeacon.forget(); // as Android's clearData: today's beacon is sent again
      }
    } else if (type === 'consent_revoked') {
      // The core has wiped its batches; what a session still holds in memory
      // goes the same way.
      const m: DefaultRumMonitor | null = this.monitor;
      if (m !== null) {
        m.forgetWithheld();
      }
      // A view queued for the snapshot is the refused user's data too.
      LastViewSnapshot.discardPending();
      if (this.activeBeacon !== null) {
        this.activeBeacon.forget();
      }
    }
  }

  private triggerActiveBeacon(): void {
    if (this.activeBeacon !== null) {
      this.activeBeacon.trigger();
    }
  }

  private setForeground(foreground: boolean): void {
    if (this.collector !== null) {
      this.collector.setForeground(foreground);
    }
  }

  /**
   * Crash/freeze event published by the Crash feature. Reported as an unhandled
   * `is_crash` error. Native symbolication metadata is carried as internal
   * attributes that RumEventAssembler lifts into backend-consumed error fields.
   */
  private onCrashReport(event: Record<string, Object>): void {
    // A replayed pending incident carries the crashed run's session/view ids.
    // Write the crash directly into THAT session instead of routing it through
    // the live scope tree: the live tree would mint a fresh session at the old
    // crash timestamp — a session that (a) is not the one the user crashed in,
    // (b) usually expires on the very next real event (>15 min since the crash),
    // and (c) never emits a view event, so the backend never materializes a
    // session row for it and the crash becomes unfindable from the session list.
    const originalSessionId: string = RumFeature.asString(event['original_session_id']);
    if (originalSessionId.length > 0 && !RumFeature.isReplayTooOld(event)) {
      event['delivered'] = this.writeCrashToOriginalSession(event, originalSessionId);
      return;
    }
    // No in-process snapshot — this is a fault the SDK could not observe as it
    // happened (native signal, freeze, watcher-only JsError). The file the faulting
    // process left says which session it was in, and the last view it wrote — provided
    // that process is the one that faulted. A launch that died before RUM started wrote
    // nothing, so the file still holds the run before it; its session, user and version
    // are not the crash's.
    if (originalSessionId.length === 0 && !RumFeature.isReplayTooOld(event)) {
      const faultPid: number | undefined = RumFeature.optionalPositiveNumber(event['process_id']);
      if (faultPid !== undefined && faultPid === this.previousRunPid && this.reportInPreviousRun(event)) {
        return;
      }
    }
    const m: DefaultRumMonitor | null = this.monitor;
    if (m === null) {
      FlashcatLog.d('rum.crash: dropped because monitor is null');
      return; // delivered stays unset — a durable incident is retained for retry
    }
    FlashcatLog.d(`rum.crash: reporting crash kind=${RumFeature.asString(event['crash_kind'])}`);
    // Nothing attributes the crash to the run it happened in (a crash before
    // the first view, an unsampled run, an incident too old for its own
    // session). It did not happen in the current session either, so it never
    // goes there: it is reported in a session of its own, drawn the way a new
    // session would be drawn now, and the current session is left as it is.
    // The coin comes from the incident, like the session's ids: a retry after a
    // partial write draws the same way instead of dropping what already landed.
    const roll: number =
      parseInt(RumFeature.derivedUuid(`${RumFeature.incidentIdentity(event)}#draw`).substring(0, 8), 16) /
        0x100000000 * 100;
    const drawn: DetachedDraw | null = m.drawDetachedSession(roll);
    if (drawn === null) {
      // Not drawn, and nothing keeps it on error: sampling drops it, as it
      // drops any session it does not draw. Handled, not retried.
      FlashcatLog.d('rum.crash: not reported — its session was not drawn');
      event['delivered'] = true;
      return;
    }
    const attributes: Record<string, Object> = RumFeature.crashAttributes(event);
    const crashedAtMs: number | undefined = RumFeature.optionalPositiveNumber(event['timestamp_ms']);
    if (crashedAtMs !== undefined) {
      attributes['crash.crashed_at_ms'] = crashedAtMs;
    }
    // alreadyCounted: an incident that HAD an original view reached this path
    // only because it is >23 h old — markCrash already counted it in that view's
    // document, so counting again would double it. A session without a view
    // had no document to count it in. Everything else on this path (freezes,
    // native crashes, watcher-only JsErrors, crashes before the first view)
    // was never counted anywhere — it MUST count here or crash-free rate reads
    // those sessions as clean.
    const alreadyCounted: boolean = RumFeature.asString(event['original_view_id']).length > 0;
    event['delivered'] = this.writeCrashInViewOfItsOwn(event, attributes, alreadyCounted, drawn, m.getAttributes(),
      RumFeature.derivedUuid(`${RumFeature.incidentIdentity(event)}#session`), APPLICATION_LAUNCH_VIEW,
      RumFeature.crashedApp(this.previousRunSessionOf(event), this.previousRunSession, this.previousRunView));
  }

  /**
   * The session on file whose process `event` crashed, empty when it is not known to be that
   * process. A crash that cannot be reported in that session (too old, the session had ended
   * or gone idle) still ran its build: a process runs one build for as long as it lives.
   */
  private previousRunSessionOf(event: Record<string, Object>): string {
    const originalSessionId: string = RumFeature.asString(event['original_session_id']);
    if (originalSessionId.length > 0) {
      return originalSessionId;
    }
    const faultAtMs: number | undefined = RumFeature.optionalPositiveNumber(event['timestamp_ms']);
    const faultPid: number | undefined = RumFeature.optionalPositiveNumber(event['process_id']);
    if (faultAtMs === undefined || faultPid === undefined || faultPid !== this.previousRunPid) {
      return '';
    }
    // A fault before the session can be an earlier process's that had the same id (ids are reused).
    const session: SessionRecord | null = this.previousRunSession;
    if (session !== null) {
      return faultAtMs >= session.startedAtMs ? session.id : '';
    }
    const view: Record<string, Object> = this.previousRunView ?? {};
    const viewStartedAtMs: number | undefined = RumFeature.optionalPositiveNumber(view['date']);
    return viewStartedAtMs !== undefined && faultAtMs >= viewStartedAtMs ?
      RumFeature.asString(RumFeature.recordValue(view['session'])['id']) : '';
  }

  /**
   * A fault of the process that wrote the last-view file, reported in the session that
   * file records. Returns whether the fault was handled (`event.delivered` set); false
   * leaves it to a session of its own.
   *
   * - The fault predates the recorded session: it is an earlier process's that had
   *   the same process id — a session of its own.
   * - The recorded session ended before the fault: the fault happened in no session —
   *   a session of its own.
   * - Not collected (not sampled, or kept on error and thrown away without one): the
   *   fault is dropped, as everything else of that session was, however old the
   *   record. No new draw.
   * - The file is older than a session's inactivity limit (its lifetime, for a
   *   session without a view, which writes the file only when it starts): the
   *   process never noticed the session expire — a session of its own.
   * - Its view, when the fault happened in it: the crash joins that view.
   * - No view of it yet (a fault during launch, right after a renewal, in the
   *   background before any page): the crash is reported in that session, in an
   *   `ApplicationLaunch` view — `Background` when the system says the app was in the
   *   background — drawn as the session was. No new draw.
   *
   * A file of an earlier version records no session: its view is used as before. A fault
   * the system reports without a time cannot be placed in the process's run at all: a
   * session of its own.
   *
   * Once the fault is attributed it is never handed on to a session of its own: a
   * partial write (the error landed, its view did not) would count it twice. Such a
   * fault is not retried either — the system reports it once, and the file it would
   * be retried against is consumed when it is read — so after a partial write the
   * error is visible while the session's crash count misses it.
   */
  private reportInPreviousRun(event: Record<string, Object>): boolean {
    const faultAt: number | undefined = RumFeature.optionalPositiveNumber(event['timestamp_ms']);
    if (faultAt === undefined) {
      // When the fault happened is unknown, so is whether it is this process's: an
      // earlier process with the same id (ids are reused) cannot be told apart.
      FlashcatLog.d('rum.crash: fault time unknown; reporting in a session of its own');
      return false;
    }
    const faultAtMs: number = faultAt;
    const snapshot: Record<string, Object> | null = this.previousRunView;
    const session: SessionRecord | null = this.previousRunSession;
    if (session === null) {
      if (snapshot === null || !RumFeature.lastViewTakes(event, snapshot)) {
        return false;
      }
      // Attributed: whatever the write does, the fault is not reported a second time
      // elsewhere (an error that landed without its view would be counted twice).
      event['delivered'] = this.writeCrashFromLastView(event, snapshot);
      return true;
    }
    if (session.startedAtMs > 0 && faultAtMs < session.startedAtMs) {
      // Older than the session: an earlier process with the same id (ids are reused)
      // faulted, not the one that wrote this file.
      FlashcatLog.d('rum.crash: fault predates the recorded session; reporting in a session of its own');
      return false;
    }
    if (session.endedAtMs > 0 && faultAtMs >= session.endedAtMs) {
      FlashcatLog.d('rum.crash: the recorded session had ended; reporting in a session of its own');
      return false;
    }
    if (!session.sampled) {
      // However long ago it started: such a session writes its record only then.
      FlashcatLog.d(`rum.crash: not reported — its session=${session.id} is not collected`);
      event['delivered'] = true;
      return true;
    }
    const ownView: boolean = snapshot !== null &&
      RumFeature.asString(RumFeature.recordValue(snapshot['session'])['id']) === session.id;
    // A session with a view rewrites the file as that view changes, so a file this old
    // means a session that went idle. A session without a view yet writes its record
    // only when it starts: only its lifetime bounds it.
    const staleAfterMs: number = ownView ? SESSION_INACTIVITY_MS : LAST_VIEW_MAX_AGE_MS;
    if (this.previousRunWrittenAtMs > 0 && faultAtMs - this.previousRunWrittenAtMs >= staleAfterMs) {
      FlashcatLog.d('rum.crash: the recorded session went idle; reporting in a session of its own');
      return false;
    }
    if (snapshot !== null && ownView) {
      if (!RumFeature.lastViewTakes(event, snapshot)) {
        return false;
      }
      event['delivered'] = this.writeCrashFromLastView(event, snapshot);
      return true;
    }
    const m: DefaultRumMonitor | null = this.monitor;
    const drawn: DetachedDraw = {
      draw: new DrawnConfiguration(session.rcVersion, session.sessionSampleRate, session.sessionOnError),
      sampledForError: session.sampledForError
    };
    const viewName: string = event['in_foreground'] === false ? BACKGROUND_VIEW : APPLICATION_LAUNCH_VIEW;
    const attributes: Record<string, Object> = RumFeature.crashAttributes(event);
    event['delivered'] = this.writeCrashInViewOfItsOwn(event, attributes, false, drawn,
      m !== null ? m.getAttributes() : {}, session.id, viewName,
      RumFeature.crashedApp(session.id, session, snapshot));
    return true;
  }

  /**
   * A replayed crash written in one view holding exactly this crash, `viewName`
   * (`ApplicationLaunch`, the convention for events before the first view, or
   * `Background`), of session `sessionId`: either a session of its own, for a
   * crash nothing attributes to the session it happened in, or the recorded
   * session of the faulting process when that session had no view. `drawn` is
   * how that session was drawn: an ordinary session when the rate drew it, one
   * marked as kept on error (`session.sampled_for_error`, rate 0) when only
   * `sessionOnError` kept it.
   *
   * Context: this launch's (OS, user, connectivity, global attributes). Nothing
   * in such an incident says what the crashed run's were. The app version and
   * build are `crashedApp`, those of the run that crashed (see
   * withCrashedAppVersion for what is not known).
   *
   * Timestamps: the real crash time. A session of its own is complete the
   * moment it is written and never receives another event, so a time in the
   * past cannot expire it; the recorded session receives nothing after the
   * crash either. An incident past the intake's 24 h window (see isReplayTooOld)
   * is stamped now and keeps its real time in `crash.crashed_at_ms`.
   *
   * `alreadyCounted`: the crash was counted in a view of its own run when it
   * happened (the incident is here only for its age). The view is still
   * written — the backend builds a session only from view documents — but
   * counts neither the crash nor its error a second time.
   *
   * View and error ids (and a session of its own's id) are derived from the incident, so a retry after
   * a partial write rewrites the same documents and the intake's id dedup
   * absorbs what had already landed. The view goes first: an error without its
   * view is the one partial result that would leave the crash unreachable.
   *
   * Returns whether everything landed (or was dropped on purpose — mapper,
   * consent), so a failed write leaves the incident for the next launch.
   */
  private writeCrashInViewOfItsOwn(event: Record<string, Object>, crashAttributes: Record<string, Object>,
    alreadyCounted: boolean, drawn: DetachedDraw, globalAttributes: Record<string, Object>,
    sessionId: string, viewName: string, crashedApp: CrashedApp): boolean {
    const scope: FeatureScope | null = this.core.getFeature(RUM_FEATURE_NAME);
    if (scope === null) {
      return false;
    }
    const crashedAtMs: number | undefined = RumFeature.optionalPositiveNumber(event['timestamp_ms']);
    const nowMs: number = Date.now();
    const dateMs: number = crashedAtMs !== undefined && !RumFeature.isReplayTooOld(event) ?
      Math.min(crashedAtMs, nowMs) : nowMs;
    const identity: string = RumFeature.incidentIdentity(event);
    const viewId: string = RumFeature.derivedUuid(`${identity}#view`);
    const viewAttributes: Record<string, Object> = {};
    for (const key of Object.keys(globalAttributes)) {
      viewAttributes[key] = globalAttributes[key];
    }
    viewAttributes['view.url'] = viewName === BACKGROUND_VIEW ? BACKGROUND_VIEW_URL : APPLICATION_LAUNCH_VIEW_URL;
    const errorAttributes: Record<string, Object> = {};
    for (const key of Object.keys(viewAttributes)) {
      errorAttributes[key] = viewAttributes[key];
    }
    for (const key of Object.keys(crashAttributes)) {
      errorAttributes[key] = crashAttributes[key];
    }
    // This session's draw, whatever the incident recorded: an incident too old for its own
    // session recorded the draw of that session, not of this one.
    errorAttributes['session.sampled'] = !drawn.sampledForError;
    const counted: number = alreadyCounted ? 0 : 1;
    // A freeze is an error of the view, not one of its crashes: crash counts leave
    // freezes out, which the ANR rate counts.
    const crashCounted: number = RumFeature.isFreeze(event) ? 0 : counted;
    const applicationId: string = this.configuration.applicationId;
    let delivered: boolean = false;
    scope.withWriteContext((context: FlashcatContext, writer: EventWriter) => {
      const errorEvent: Record<string, Object> = RumFeature.withCrashedAppVersion(RumEventAssembler.error(
        context, applicationId, sessionId, viewId, viewName,
        RumFeature.asString(event['message']),
        RumErrorSource.SOURCE as string,
        RumFeature.asString(event['stack']),
        true, 'unhandled', dateMs, errorAttributes), crashedApp);
      RumFeature.recordValue(errorEvent['error'])['id'] = RumFeature.derivedUuid(`${identity}#error`);
      const error: Record<string, Object> | null = RumEventMapperHolder.apply(errorEvent);
      if (error === null) {
        delivered = true; // the app's mapper dropped the crash on purpose — handled
        return;
      }
      // Not through writeMapped: this view is not the current one, and recording
      // it as the last view would attribute this launch's own crash to it.
      const view: Record<string, Object> | null = RumEventMapperHolder.apply(
        RumFeature.withCrashedAppVersion(RumEventAssembler.view(
          context, applicationId, sessionId, viewId, viewName, dateMs, 0,
          0, counted, 0, crashCounted, 1, false, viewAttributes, drawn.draw, drawn.sampledForError), crashedApp));
      // A mapper that drops a view it has never heard of still keeps the crash:
      // losing the crash would be worse than a session without its view.
      if (view !== null && !writer.write(view, false)) {
        return;
      }
      delivered = writer.write(error, true);
    });
    if (!delivered && this.core.getTrackingConsent() === TrackingConsent.NOT_GRANTED) {
      delivered = true;
    }
    FlashcatLog.d(`rum.crash: reported crash in view=${viewName} of session=${sessionId} delivered=${delivered}`);
    return delivered;
  }

  /**
   * What identifies one fault across the launches that try to report it: the
   * persisted incident's id, or, for a fault the system reports, what it says
   * about the fault.
   */
  static incidentIdentity(event: Record<string, Object>): string {
    const incidentId: string = RumFeature.asString(event['incident_id']);
    if (incidentId.length > 0) {
      return `incident:${incidentId}`;
    }
    // Encoded as a JSON array, not joined with a separator: a message or stack
    // may contain any separator, and two faults must not encode alike.
    const parts: Array<string | number> = [
      RumFeature.asString(event['crash_kind']), RumFeature.asString(event['crash_type']),
      RumFeature.optionalPositiveNumber(event['timestamp_ms']) ?? 0,
      RumFeature.optionalPositiveNumber(event['process_id']) ?? 0,
      RumFeature.asString(event['message']), RumFeature.asString(event['stack'])
    ];
    return `fault:${JSON.stringify(parts)}`;
  }

  /** Pure: a UUID-shaped id that is the same for the same `key` (four FNV-1a 32-bit lanes). */
  static derivedUuid(key: string): string {
    let hex: string = '';
    for (let lane: number = 0; lane < 4; lane++) {
      let hash: number = (0x811c9dc5 ^ Math.imul(lane + 1, 0x9e3779b1)) >>> 0;
      for (let i: number = 0; i < key.length; i++) {
        hash = Math.imul(hash ^ key.charCodeAt(i), 0x01000193) >>> 0;
      }
      hex += hash.toString(16).padStart(8, '0');
    }
    // Version 8 (custom) and the RFC 4122 variant, so it parses as a UUID anywhere.
    return `${hex.substring(0, 8)}-${hex.substring(8, 12)}-8${hex.substring(13, 16)}-` +
      `${(8 | (parseInt(hex.charAt(16), 16) & 3)).toString(16)}${hex.substring(17, 20)}-${hex.substring(20, 32)}`;
  }

  /**
   * The intake silently discards events older than 24 h (while returning 2xx),
   * so a replayed crash backdated past that window would be marked delivered,
   * deleted, and lost. Crash Friday night, reopen Monday — the archetypal
   * crash-then-abandon pattern. Such incidents are reported in a session of
   * their own stamped now, with the real crash time as an attribute.
   * 23 h keeps the same safety margin as the batch retention cap.
   */
  private static isReplayTooOld(event: Record<string, Object>): boolean {
    const crashedAtMs: number | undefined = RumFeature.optionalPositiveNumber(event['timestamp_ms']);
    return crashedAtMs !== undefined && (Date.now() - crashedAtMs) > 23 * 60 * 60 * 1000;
  }

  /** Assemble + persist a replayed crash error stamped with the crashed run's
   * session/view, bypassing the live scope tree. Returns whether the event was
   * durably written (or intentionally dropped — mapper / consent), so the crash
   * feature only deletes the pending incident on real delivery. */
  private writeCrashToOriginalSession(event: Record<string, Object>, sessionId: string): boolean {
    const scope: FeatureScope | null = this.core.getFeature(RUM_FEATURE_NAME);
    if (scope === null) {
      FlashcatLog.d('rum.crash: dropped because rum feature scope is null');
      return false;
    }
    let delivered: boolean = false;
    scope.withWriteContext((context: FlashcatContext, writer: EventWriter) => {
      const errorEvent: Record<string, Object> =
        this.assembleReplayedCrash(context, event, sessionId, this.previousRunView, this.previousRunSession);
      const mapped: Record<string, Object> | null = RumEventMapperHolder.apply(errorEvent);
      if (mapped === null) {
        delivered = true; // the app's mapper dropped it on purpose — handled
        return;
      }
      delivered = writer.write(mapped, true);
    });
    // NOT_GRANTED writes return false by design — that is a deliberate drop,
    // not an infra failure; retaining the incident would retry it every launch.
    if (!delivered && this.core.getTrackingConsent() === TrackingConsent.NOT_GRANTED) {
      delivered = true;
    }
    FlashcatLog.d(
      `rum.crash: replayed crash into original session=${sessionId} ` +
      `view=${RumFeature.asString(event['original_view_id']).length > 0 ? RumFeature.asString(event['original_view_id']) : '(none)'} delivered=${delivered}`);
    return delivered;
  }

  /**
   * The error a replayed incident becomes, stamped with the crashed run's
   * session and view. One assembly for the replay and for the crash feature's
   * question at crash time, so the app's mapper judges the same event twice:
   * `crashedRunView` and `crashedRunSession` are the crashed run's last view and
   * session — read back from file at the replay, and still in memory at crash time.
   */
  private assembleReplayedCrash(context: FlashcatContext, event: Record<string, Object>,
    sessionId: string, crashedRunView: Record<string, Object> | null,
    crashedRunSession: SessionRecord | null): Record<string, Object> {
    const viewId: string = RumFeature.asString(event['original_view_id']);
    const viewName: string = RumFeature.asString(event['original_view_name']);
    const dateMs: number = RumFeature.optionalPositiveNumber(event['timestamp_ms']) ?? Date.now();
    const errorEvent: Record<string, Object> = RumEventAssembler.error(
      context, this.configuration.applicationId, sessionId,
      viewId.length > 0 ? viewId : undefined,
      viewId.length > 0 ? viewName : undefined,
      RumFeature.asString(event['message']),
      RumErrorSource.SOURCE as string,
      RumFeature.asString(event['stack']),
      true, 'unhandled', dateMs, RumFeature.crashAttributes(event));
    // That view describes the crash only when it is the view the crash happened in: a crash
    // right after a view change can still find the previous view there, whose attributes
    // are not this view's. Otherwise the replaying launch's context is the best there is —
    // including for an incident left by an older run than the one that view comes from —
    // except the app version and build, which the crash's session names.
    if (crashedRunView !== null && viewId.length > 0 &&
      RumFeature.asString(RumFeature.recordValue(crashedRunView['session'])['id']) === sessionId &&
      RumFeature.asString(RumFeature.recordValue(crashedRunView['view'])['id']) === viewId) {
      return RumFeature.withReplayOf(RumFeature.withCrashedRunContext(errorEvent, crashedRunView), crashedRunView);
    }
    const replayed: Record<string, Object> = RumFeature.withCrashedAppVersion(errorEvent,
      RumFeature.crashedApp(sessionId, crashedRunSession, crashedRunView));
    return RumFeature.withReplayOf(replayed, crashedRunView);
  }

  /** Whether the app's mapper keeps the error `probe` would be replayed as. */
  private keepsReplayedCrash(probe: Record<string, Object>): boolean {
    const errorEvent: Record<string, Object> = this.assembleReplayedCrash(
      this.core.getContext(), probe, RumFeature.asString(probe['original_session_id']),
      LastViewSnapshot.current(), LastViewSnapshot.currentSession());
    return RumEventMapperHolder.apply(errorEvent) !== null;
  }

  /** Deliver a sidecar command to the core's crash storage over the bus. */
  private sendStorageCommand(command: Record<string, Object>): void {
    const scope: FeatureScope | null = this.core.getFeature(RUM_FEATURE_NAME);
    if (scope !== null) {
      scope.sendEvent(command);
    }
  }

  /**
   * Whether `snapshot` is the view `event` happened in: it names a session and view,
   * it is younger than the maximum session lifetime (past it the view is certainly
   * closed on the backend, and re-emitting it would resurrect a document that has
   * long since settled), and it started before the fault (a view started after it is
   * not the one the fault happened in, and its run's user, version and attributes
   * are not the crashed run's either).
   */
  private static lastViewTakes(event: Record<string, Object>, snapshot: Record<string, Object>): boolean {
    const sessionId: string = RumFeature.asString(RumFeature.recordValue(snapshot['session'])['id']);
    const viewId: string = RumFeature.asString(RumFeature.recordValue(snapshot['view'])['id']);
    if (sessionId.length === 0 || viewId.length === 0) {
      return false;
    }
    const viewStartedAtMs: number = RumFeature.optionalPositiveNumber(snapshot['date']) ?? 0;
    if (viewStartedAtMs <= 0 || (Date.now() - viewStartedAtMs) >= LAST_VIEW_MAX_AGE_MS) {
      FlashcatLog.d('rum.crash: last-view snapshot too old; reporting in a session of its own');
      return false;
    }
    const faultAtMs: number | undefined = RumFeature.optionalPositiveNumber(event['timestamp_ms']);
    if (faultAtMs !== undefined && faultAtMs < viewStartedAtMs) {
      FlashcatLog.d('rum.crash: fault predates the last-view snapshot; reporting in a session of its own');
      return false;
    }
    return true;
  }

  /**
   * Replay a crash the SDK never saw in-process against the last persisted
   * ViewEvent: the error is stamped with that view's session/view identity and
   * the REAL fault time, and the view document is re-emitted with its crash
   * count incremented so crash-free rate lands on the session that died.
   *
   * Writing into an already-materialized session is what makes the real
   * timestamp safe here — the live scope tree would instead mint a session at
   * that past instant and expire it on the next event.
   *
   * Call only when lastViewTakes(event, snapshot). Returns whether both writes
   * landed (or the mapper or consent dropped the crash on purpose). The error id
   * is derived from the fault, so writing it again rewrites the same document.
   */
  private writeCrashFromLastView(
    event: Record<string, Object>, snapshot: Record<string, Object>): boolean {
    const scope: FeatureScope | null = this.core.getFeature(RUM_FEATURE_NAME);
    if (scope === null) {
      return false;
    }
    const session: Record<string, Object> = RumFeature.recordValue(snapshot['session']);
    const view: Record<string, Object> = RumFeature.recordValue(snapshot['view']);
    const sessionId: string = RumFeature.asString(session['id']);
    const viewId: string = RumFeature.asString(view['id']);
    const faultAtMs: number | undefined = RumFeature.optionalPositiveNumber(event['timestamp_ms']);
    const viewName: string = RumFeature.asString(view['name']);
    const crashedAtMs: number = faultAtMs ?? Date.now();
    // A view document is written only by a collected session; it says so when the
    // session was kept only because it errored.
    const attributes: Record<string, Object> = RumEventAssembler.withSessionSampled(
      RumFeature.crashAttributes(event), session['sampled_for_error'] !== true);
    const viewUrl: string = RumFeature.asString(view['url']);
    if (viewUrl.length > 0) {
      attributes['view.url'] = viewUrl;
    }
    const applicationId: string = this.configuration.applicationId;
    let delivered: boolean = false;
    scope.withWriteContext((context: FlashcatContext, writer: EventWriter) => {
      const errorEvent: Record<string, Object> = RumFeature.withReplayOf(
        RumFeature.withCrashedRunContext(RumEventAssembler.error(
        context, applicationId, sessionId, viewId, viewName,
        RumFeature.asString(event['message']),
        RumErrorSource.SOURCE as string,
        RumFeature.asString(event['stack']),
        true, 'unhandled', crashedAtMs, attributes), snapshot), snapshot);
      RumFeature.recordValue(errorEvent['error'])['id'] =
        RumFeature.derivedUuid(`${RumFeature.incidentIdentity(event)}#error`);
      const mapped: Record<string, Object> | null = RumEventMapperHolder.apply(errorEvent);
      if (mapped === null) {
        delivered = true; // the app's mapper dropped it on purpose — handled
        return;
      }
      if (!writer.write(mapped, true)) {
        return;
      }
      // Counting happens HERE rather than at crash time: for these faults the
      // process was already gone, so there was no live view scope to bump.
      // Deliberately NOT via writeMapped: the snapshot is already post-mapper,
      // and re-recording would make the crash-marked doc the next snapshot.
      const crashedView: Record<string, Object> = RumFeature.viewEventWithCrash(snapshot, !RumFeature.isFreeze(event));
      // Both writes must land before the incident may be dropped. If only the
      // error persisted, the crash is visible but the session still reads
      // crash-free — retaining the incident lets the next launch retry.
      delivered = writer.write(crashedView, true);
      if (delivered) {
        // Advance the cached snapshot so a SECOND fault replayed in this same
        // launch counts 2 at the next document version, instead of re-emitting
        // count 1 at a version the backend has already settled.
        this.previousRunView = crashedView;
      }
    });
    if (!delivered && this.core.getTrackingConsent() === TrackingConsent.NOT_GRANTED) {
      delivered = true;
    }
    FlashcatLog.d(
      `rum.crash: replayed crash from last-view snapshot session=${sessionId} ` +
      `view=${viewId} crashedAt=${crashedAtMs} delivered=${delivered}`);
    return delivered;
  }

  /**
   * Pure: a copy of `error` (a replayed crash, assembled with the replaying launch's context)
   * restamped with the run that crashed, as recorded in that run's last view document. The two
   * launches can differ in app version, OS version, user and connectivity (an app update or a
   * sign-out in between), and the session's custom attributes exist only on the crashed run's
   * own documents. That document is authoritative: a field it lacks (an event mapper removed
   * it) is not filled from the replaying launch. Keys the crash itself carries in `context`
   * win over the session's attributes. Neither input is modified, so a mapper editing the
   * result cannot reach the snapshot that later view documents are built from.
   */
  static withCrashedRunContext(error: Record<string, Object>,
    snapshot: Record<string, Object>): Record<string, Object> {
    // A deep copy of what is taken from the snapshot: it was serialized as-is for the next
    // launch, and nested values must not be shared with an event the mapper may edit.
    const taken: Record<string, Object> = {};
    for (const key of CRASHED_RUN_FIELDS) {
      const value: Object | undefined = snapshot[key];
      if (value !== undefined) {
        taken[key] = value;
      }
    }
    taken['context'] = RumFeature.recordValue(snapshot['context']);
    let copied: Record<string, Object>;
    try {
      copied = JSON.parse(JSON.stringify(taken)) as Record<string, Object>;
    } catch (e) {
      FlashcatLog.e(`rum.crash: crashed-run context not copyable: ${RumFeature.errorText(e)}`);
      return error;
    }
    const out: Record<string, Object> = {};
    for (const key of Object.keys(error)) {
      if (key !== 'context' && !CRASHED_RUN_FIELDS.includes(key)) {
        out[key] = error[key];
      }
    }
    for (const key of CRASHED_RUN_FIELDS) {
      const value: Object | undefined = copied[key];
      if (value !== undefined) {
        out[key] = value;
      }
    }
    const context: Record<string, Object> = RumFeature.recordValue(copied['context']);
    const crashAttributes: Record<string, Object> = RumFeature.recordValue(error['context']);
    for (const key of Object.keys(crashAttributes)) {
      context[key] = crashAttributes[key];
    }
    out['context'] = context;
    return out;
  }

  /**
   * The app version and build number session `sessionId` ran: those its record names, else those
   * of its view (in the file of an SDK that did not record them with the session). `session`
   * and `view` are the last ones of a run; what belongs to another session names nothing.
   */
  private static crashedApp(sessionId: string, session: SessionRecord | null,
    view: Record<string, Object> | null): CrashedApp {
    const app: CrashedApp = { version: '', buildVersion: '' };
    if (sessionId.length === 0) {
      return app;
    }
    if (session !== null && session.id === sessionId) {
      app.version = session.version ?? '';
      app.buildVersion = session.buildVersion ?? '';
    }
    if (view !== null && RumFeature.asString(RumFeature.recordValue(view['session'])['id']) === sessionId) {
      app.version = app.version.length > 0 ? app.version : RumFeature.asString(view['version']);
      app.buildVersion = app.buildVersion.length > 0 ? app.buildVersion : RumFeature.asString(view['build_version']);
    }
    return app;
  }

  /**
   * A copy of `event` (part of a replayed crash, assembled with the replaying launch's
   * context) with the app version and build number of `app`, the run that crashed. The app may
   * have been updated since the crash, and a crash of the old build must not be reported
   * as one of the new: a build number that was not recorded is left out, not taken from
   * this launch. A version always has to be there, so that one falls back to this launch's.
   */
  private static withCrashedAppVersion(event: Record<string, Object>,
    app: CrashedApp): Record<string, Object> {
    const out: Record<string, Object> = {};
    for (const key of Object.keys(event)) {
      if (key !== 'build_version') {
        out[key] = event[key];
      }
    }
    if (app.version.length > 0) {
      out['version'] = app.version;
    }
    if (app.buildVersion.length > 0) {
      out['build_version'] = app.buildVersion;
    }
    return out;
  }

  /**
   * `error` (a replayed crash), marked as having a replay when `view`, the last view of the
   * run that crashed, says so of the same session. The replaying launch cannot know: it
   * records a session of its own.
   */
  static withReplayOf(error: Record<string, Object>, view: Record<string, Object> | null): Record<string, Object> {
    const recorded: Record<string, Object> = RumFeature.recordValue(view !== null ? view['session'] : undefined);
    const session: Record<string, Object> = RumFeature.recordValue(error['session']);
    if (recorded['has_replay'] === true && recorded['id'] === session['id']) {
      session['has_replay'] = true;
    }
    return error;
  }

  /**
   * Pure: a copy of the snapshot view document marked as crashed — no longer
   * active, next document version. `date` stays the view start so the backend
   * treats it as the same document, not a new one.
   *
   * BOTH error and crash are incremented, matching what the live path does in
   * RumViewScope: a crash is written as an `is_crash` ERROR event, so it counts
   * once as an error and again as a crash. Bumping only crash leaves the view's
   * error.count one short of the errors the session actually holds, and since
   * the intake derives the session total from this counter as a delta, the
   * session under-reports its errors for good. (Note this diverges from the
   * Android SDK's updateViewEvent, which bumps crash alone.)
   *
   * `countsAsCrash` false (a freeze): the error count alone, like any other error
   * of the view — crash counts leave freezes out.
   */
  static viewEventWithCrash(snapshot: Record<string, Object>, countsAsCrash: boolean): Record<string, Object> {
    const updated: Record<string, Object> = {};
    for (const key of Object.keys(snapshot)) {
      updated[key] = snapshot[key];
    }
    const view: Record<string, Object> = {};
    const sourceView: Record<string, Object> = RumFeature.recordValue(snapshot['view']);
    for (const key of Object.keys(sourceView)) {
      view[key] = sourceView[key];
    }
    const crash: Record<string, Object> = RumFeature.recordValue(sourceView['crash']);
    const crashCount: number = RumFeature.optionalPositiveNumber(crash['count']) ?? 0;
    const nextCrash: Record<string, Object> = {};
    nextCrash['count'] = countsAsCrash ? crashCount + 1 : crashCount;
    view['crash'] = nextCrash;
    // The crash is delivered as an is_crash ERROR event, so it counts as an
    // error too — exactly what RumViewScope does on the live path.
    const error: Record<string, Object> = RumFeature.recordValue(sourceView['error']);
    const errorCount: number = RumFeature.optionalPositiveNumber(error['count']) ?? 0;
    const nextError: Record<string, Object> = {};
    nextError['count'] = errorCount + 1;
    view['error'] = nextError;
    view['is_active'] = false;
    updated['view'] = view;

    const dd: Record<string, Object> = {};
    const sourceDd: Record<string, Object> = RumFeature.recordValue(snapshot['_dd']);
    for (const key of Object.keys(sourceDd)) {
      dd[key] = sourceDd[key];
    }
    const documentVersion: number = RumFeature.optionalPositiveNumber(sourceDd['document_version']) ?? 0;
    dd['document_version'] = documentVersion + 1;
    updated['_dd'] = dd;
    return updated;
  }

  private static recordValue(value: Object | undefined): Record<string, Object> {
    if (value !== undefined && typeof value === 'object' && !Array.isArray(value)) {
      return value as Record<string, Object>;
    }
    return {};
  }

  /** Pure: extract native-symbolication metadata from a crash_report bus event. */
  static crashAttributes(event: Record<string, Object>): Record<string, Object> {
    const attributes: Record<string, Object> = {};
    RumFeature.copyNonEmptyString(event, attributes, 'error_type', 'error.type');
    const images: Object | undefined = event['binary_images'];
    if (Array.isArray(images) && images.length > 0) {
      attributes['error.binary_images'] = images;
    }
    const arch: Object | undefined = event['arch'];
    if (typeof arch === 'string' && arch.length > 0) {
      attributes['error.meta.code_type'] = arch;
    }
    const threads: Object | undefined = event['threads'];
    if (Array.isArray(threads) && threads.length > 0) {
      attributes['error.threads'] = threads;
    }
    // Memory at the fault stays a plain attribute, so it lands in the error's
    // context next to the other crash.* details.
    const memory: Record<string, Object> = RumFeature.recordValue(event['memory']);
    for (const key of Object.keys(memory)) {
      if (typeof memory[key] === 'number') {
        attributes[`crash.memory.${key}`] = memory[key];
      }
    }
    RumFeature.copyNonEmptyString(event, attributes, 'fault_address', 'crash.fault_address');
    const kind: Object | undefined = event['crash_kind'];
    // APP_FREEZE is the system watchdog's application-not-responding verdict
    // (delivered on next launch, like Android ANRs) — not a self-sampled hang,
    // so it is categorized as ANR rather than App Hang. The backend groups
    // freezes by this category value, so the two change together.
    if (kind === 'freeze') {
      attributes['error.category'] = 'ANR';
    } else {
      attributes['error.category'] = 'Exception';
    }
    const buildId: Object | undefined = event['build_id'];
    if (typeof buildId === 'string' && buildId.length > 0) {
      attributes['build_id'] = buildId;
    }
    const sourceType: Object | undefined = event['source_type'];
    attributes['error.source_type'] =
      typeof sourceType === 'string' && sourceType.length > 0 ? sourceType : 'harmony';
    RumFeature.copyNonEmptyString(event, attributes, 'incident_id', 'crash.incident_id');
    RumFeature.copyNonEmptyString(event, attributes, 'original_session_id', 'crash.original_session_id');
    RumFeature.copyNonEmptyString(event, attributes, 'original_view_id', 'crash.original_view_id');
    RumFeature.copyNonEmptyString(event, attributes, 'original_view_name', 'crash.original_view_name');
    // Internal attribute: RumEventAssembler lifts it into view.url so the
    // replayed error's view.url matches the crashed view's own view events.
    RumFeature.copyNonEmptyString(event, attributes, 'original_view_url', 'view.url');
    if (event['crash.recovered'] === true) {
      attributes['crash.recovered'] = true;
    }
    RumFeature.copyNonEmptyString(event, attributes, 'freeze.dump_started_at', 'freeze.dump_started_at');
    RumFeature.copyNonEmptyString(event, attributes, 'freeze.reason', 'freeze.reason');
    // A fatal error's state at the fault, as recorded then.
    const inForeground: Object | undefined = event['in_foreground'];
    if (typeof inForeground === 'boolean') {
      attributes['view.in_foreground'] = inForeground;
    }
    const sessionSampled: Object | undefined = event['session_sampled'];
    if (typeof sessionSampled === 'boolean') {
      attributes['session.sampled'] = sessionSampled;
    }
    return attributes;
  }

  private static isFreeze(event: Record<string, Object>): boolean {
    return event['crash_kind'] === 'freeze';
  }

  private onNetworkRequestStarted(event: Record<string, Object>): void {
    const m: DefaultRumMonitor | null = this.monitor;
    if (m === null) {
      return;
    }
    // The trace context injected into this request rides along as internal
    // attributes; RumResourceScope strips them into the event's _dd.
    const attributes: Record<string, Object> = {};
    const traceId: Object | undefined = event['trace_id'];
    const spanId: Object | undefined = event['span_id'];
    if (typeof traceId === 'string') {
      attributes['_dd.trace_id'] = traceId;
    }
    if (typeof spanId === 'string') {
      attributes['_dd.span_id'] = spanId;
    }
    const firstPartyHost: Object | undefined = event['first_party_host'];
    if (typeof firstPartyHost === 'string') {
      attributes[FIRST_PARTY_HOST_ATTRIBUTE] = firstPartyHost;
    }
    m.startResource(
      RumFeature.asString(event['key']),
      RumFeature.toMethod(RumFeature.asString(event['method'])),
      RumFeature.asString(event['url']),
      attributes);
  }

  private onNetworkRequestCompleted(event: Record<string, Object>): void {
    const m: DefaultRumMonitor | null = this.monitor;
    if (m === null) {
      return;
    }
    const mimeType: string = RumFeature.asString(event['mime_type']);
    const kind: RumResourceKind =
      mimeType.length > 0 ? RumFeature.resourceKindFromMimeType(mimeType) : RumResourceKind.NATIVE;
    // The network kit's timing rides along like the trace context does on start;
    // RumResourceScope turns it into the resource's phases.
    const attributes: Record<string, Object> = {};
    const timing: Object | undefined = event['timing'];
    if (typeof timing === 'object' && timing !== null) {
      attributes[TRANSFER_TIMING_ATTRIBUTE] = timing;
    }
    m.stopResource(
      RumFeature.asString(event['key']),
      RumFeature.asNumber(event['status_code']),
      RumFeature.asNumber(event['size']),
      kind,
      attributes);
  }

  private onNetworkRequestFailed(event: Record<string, Object>): void {
    const m: DefaultRumMonitor | null = this.monitor;
    if (m === null) {
      return;
    }
    m.stopResourceWithError(
      RumFeature.asString(event['key']),
      RumFeature.asString(event['message']));
  }

  private reportObservedError(stackText: string, callback: string, message: string, type: string): void {
    if (this.handlingError) {
      FlashcatLog.d('rum.error: skipped re-entrant unhandled error');
      return;
    }
    this.handlingError = true;
    let asyncReportAttempted: boolean = false;
    try {
      // Before anything snapshots the RUM context for this fault: a session with
      // no view yet gets the ApplicationLaunch view, or the fault and its crash
      // incident would name a session that has no view document.
      try {
        const monitor: DefaultRumMonitor | null = this.monitor;
        if (monitor !== null) {
          monitor.openLaunchView();
        }
      } catch (viewError) {
        FlashcatLog.e(`rum.error: launch view failed: ${RumFeature.errorText(viewError)}`);
      }
      // The crash policy is active only after FlashcatCrash.enable publishes an
      // owner. Without the crash module RUM applies the default policy itself
      // (below).
      if (this.activeJsCrashPolicy !== null) {
        const crash: FeatureScope | null = this.core.getFeature(CRASH_FEATURE_NAME);
        if (crash !== null) {
          const control: Record<string, Object> = {
            'type': 'js_crash_callback',
            'target': CRASH_FEATURE_NAME,
            'callback': callback,
            'text': stackText,
            'timestamp_ms': Date.now(),
            // Safe defaults preserve the legacy report if the receiver is absent.
            'report_async': true,
            'should_exit': false
          };
          crash.sendEvent(control);
          if (control['duplicate'] === true) {
            return;
          }
          if (control['suppressed'] === true) {
            // The crash feature asked (see `crash_mapper_probe`) and the app's
            // mapper dropped the crash: it is not counted and not reported, and
            // nothing was persisted for a replay.
            FlashcatLog.d('rum.error: crash dropped by the event mapper; not counted, not reported');
            if (control['should_exit'] === true) {
              this.flushAndTerminate(control['recover'] === true);
            }
            return;
          }
          // The incident was durably persisted: the error event arrives via
          // next-launch replay (bypassing the scope tree), so count the crash on
          // the active view here — this is the only process that can.
          if (control['pending_written'] === true) {
            try {
              const monitor: DefaultRumMonitor | null = this.monitor;
              if (monitor !== null) {
                monitor.markCrash();
              }
            } catch (countError) {
              // Counting must never interfere with policy-driven termination.
              FlashcatLog.e(`rum.error: crash count failed: ${RumFeature.errorText(countError)}`);
            }
          }
          if (control['report_async'] === true) {
            asyncReportAttempted = true;
            try {
              this.reportUnhandledToMonitor(stackText, message, type);
            } catch (reportError) {
              // Reporting failure must never bypass policy-driven termination.
              FlashcatLog.e(
                `rum.error: async crash report failed: ${RumFeature.errorText(reportError)}`);
            }
          }
          if (control['report_crash'] === true) {
            asyncReportAttempted = true;
            try {
              this.reportLiveCrash(stackText, message, type, true);
            } catch (reportError) {
              FlashcatLog.e(`rum.crash: live crash report failed: ${RumFeature.errorText(reportError)}`);
            }
          }
          if (control['should_exit'] === true) {
            this.flushAndTerminate(control['recover'] === true);
          }
          return;
        }
      }

      if (this.core.getFeature(CRASH_FEATURE_NAME) !== null) {
        // The crash module is there but its policy never reached RUM: its
        // policy, not RUM's default, decides about exiting — report only.
        asyncReportAttempted = true;
        this.reportUnhandledToMonitor(stackText, message, type);
        return;
      }
      // No crash module. Keeping the process alive here would change the host's
      // crash behaviour just because RUM is enabled (the observer alone
      // suppresses the platform's exit), so RUM applies the default policy
      // itself: the fault is a crash of the live session, written synchronously,
      // and the process exits as it would without the SDK. (An app that keeps
      // itself alive on purpose enables the crash module with a keep-alive policy.)
      asyncReportAttempted = true;
      const nowMs: number = Date.now();
      if (nowMs - this.terminatingAtMs < SAME_FAULT_WINDOW_MS) {
        return; // the other callback of the fault whose exit is already under way
      }
      this.terminatingAtMs = nowMs;
      try {
        this.reportLiveCrash(stackText, message, type, false);
      } catch (reportError) {
        // Reporting failure must never bypass the exit.
        FlashcatLog.e(`rum.error: crash report failed: ${RumFeature.errorText(reportError)}`);
      }
      this.flushAndTerminate(false);
    } catch (e) {
      FlashcatLog.e(`rum.error: policy path failed: ${RumFeature.errorText(e)}`);
      if (!asyncReportAttempted) {
        try {
          this.reportUnhandledToMonitor(stackText, message, type);
        } catch (fallbackError) {
          FlashcatLog.e(`rum.error: fallback report failed: ${RumFeature.errorText(fallbackError)}`);
        }
      }
    } finally {
      this.handlingError = false;
    }
  }

  private reportUnhandledToMonitor(stackText: string, message: string, type: string): void {
    if (!this.configuration.trackErrors) {
      // trackErrors=false: suppress the non-crash live copy. The crash-flagged
      // paths (markCrash + durable replay, reportLiveCrash) do not come through here.
      FlashcatLog.d('rum.error: non-crash report suppressed (trackErrors=false)');
      return;
    }
    const m: DefaultRumMonitor | null = this.monitor;
    if (m !== null) {
      FlashcatLog.d(`rum.error: report unhandled message="${message}"`);
      // Frames only: the labeled callback text is for fingerprinting; sending
      // it as error.stack made the backend title issues "Error name".
      const attributes: Record<string, Object> = { 'error.type': type };
      m.reportError(message, RumErrorSource.SOURCE, RumFeature.stackFramesOnly(stackText), false, 'unhandled',
        attributes);
      // An uncaught exception may be the last thing this process does: what the
      // session held for it leaves now, not after a jitter it may not live out.
      m.releaseScheduledWithheld();
    } else {
      FlashcatLog.d('rum.error: dropped because monitor is null');
    }
  }

  /**
   * A crash reported by the process it happened in: an is_crash error of the
   * live session, counted in the active view. It is a crash, not an automatic
   * error capture, so trackErrors does not gate it. `keptAlive`: the policy
   * leaves the process running (REPORT_AND_CONTINUE), and the crash says so.
   */
  private reportLiveCrash(stackText: string, message: string, type: string, keptAlive: boolean): void {
    const m: DefaultRumMonitor | null = this.monitor;
    if (m === null) {
      FlashcatLog.d('rum.crash: live crash dropped because monitor is null');
      return;
    }
    FlashcatLog.d(`rum.crash: report live crash message="${message}"`);
    const fault: Record<string, Object> = { 'error_type': type };
    if (this.core.isAppStateKnown()) {
      fault['in_foreground'] = this.core.isAppInForeground();
    }
    const attributes: Record<string, Object> = RumFeature.crashAttributes(fault);
    if (keptAlive) {
      attributes['crash.kept_alive'] = true;
    }
    m.reportError(message, RumErrorSource.SOURCE, RumFeature.stackFramesOnly(stackText), true, 'unhandled',
      attributes);
    // The policy keeps the process alive, but another observer of the same
    // exception may still end it (e.g. a crash reporter exiting from its own
    // onException): what the session held leaves now, not after a jitter.
    m.releaseScheduledWithheld();
  }

  private reportUnhandledRejection(reason: Object): void {
    if (this.handlingError) {
      FlashcatLog.d('rum.error: skipped re-entrant unhandled rejection');
      return;
    }
    this.handlingError = true;
    try {
      const text: string = RumFeature.rejectionErrorText(reason);
      const message: string = reason instanceof Error ?
        RumFeature.messageFromError(reason) : RumFeature.firstLine(text);
      const m: DefaultRumMonitor | null = this.monitor;
      if (m !== null) {
        m.reportError(
          message,
          RumErrorSource.SOURCE,
          text,
          false,
          'unhandled',
          RumFeature.rejectionAttributes(reason));
      } else {
        FlashcatLog.d('rum.error: rejection dropped because monitor is null');
      }
    } catch (e) {
      FlashcatLog.e(`rum.error: rejection report failed: ${RumFeature.errorText(e)}`);
    } finally {
      this.handlingError = false;
    }
  }

  private flushAndTerminate(recover: boolean): void {
    try {
      // This rolls all synchronous writers before termination. The uploader is
      // asynchronous; the durable crash-pending file remains the delivery source.
      Flashcat.flush(this.core.name);
    } catch (e) {
      FlashcatLog.e(`rum.error: pre-exit flush failed: ${RumFeature.errorText(e)}`);
    }
    if (recover) {
      try {
        const saved: boolean = appRecovery.saveAppState();
        FlashcatLog.d(`rum.error: recovery saveAppState result=${saved}`);
      } catch (e) {
        // State restoration is best effort; restart remains the product promise.
        FlashcatLog.e(`rum.error: recovery saveAppState failed: ${RumFeature.errorText(e)}`);
      }
      try {
        FlashcatLog.d('rum.error: requesting app recovery restart');
        appRecovery.restartApp();
        return;
      } catch (e) {
        FlashcatLog.e(`rum.error: recovery restartApp failed: ${RumFeature.errorText(e)}; exiting`);
        // Tell the crash feature the restart did not happen so the pending
        // incident's policy is downgraded — crash.recovered must not lie.
        try {
          const crash: FeatureScope | null = this.core.getFeature(CRASH_FEATURE_NAME);
          if (crash !== null) {
            const notice: Record<string, Object> = {
              'type': 'js_crash_recovery_failed',
              'target': CRASH_FEATURE_NAME
            };
            crash.sendEvent(notice);
          }
        } catch (_notify) {
          // best-effort
        }
      }
    }
    // ProcessManager.exit restores the host's terminating crash semantics without
    // requiring an Ability context or synthesizing a second native abort crash.
    try {
      const manager: process.ProcessManager = new process.ProcessManager();
      manager.exit(1);
    } catch (e) {
      FlashcatLog.e(`rum.error: process exit failed: ${RumFeature.errorText(e)}`);
    }
  }

  /**
   * Classify a resource by its response Content-Type, mirroring the Datadog
   * Android (`RumResourceKind.fromMimeType`) and iOS (`RUMResourceType(response:)`)
   * mapping so HarmonyOS reports the same resource types. Unknown or missing
   * content-type → NATIVE (API/json).
   */
  static resourceKindFromMimeType(mimeType: string): RumResourceKind {
    const slash: number = mimeType.indexOf('/');
    if (slash < 0) {
      return RumResourceKind.NATIVE;
    }
    const baseType: string = mimeType.substring(0, slash).trim().toLowerCase();
    let subtype: string = mimeType.substring(slash + 1).toLowerCase();
    const semi: number = subtype.indexOf(';');
    if (semi >= 0) {
      subtype = subtype.substring(0, semi);
    }
    subtype = subtype.trim();
    if (baseType === 'image') {
      return RumResourceKind.IMAGE;
    }
    if (baseType === 'video' || baseType === 'audio') {
      return RumResourceKind.MEDIA;
    }
    if (baseType === 'font') {
      return RumResourceKind.FONT;
    }
    if (baseType === 'text' && subtype === 'css') {
      return RumResourceKind.CSS;
    }
    if (baseType === 'text' && subtype === 'javascript') {
      return RumResourceKind.JS;
    }
    return RumResourceKind.NATIVE;
  }

  private static asString(value: Object | undefined): string {
    return typeof value === 'string' ? value : '';
  }

  private static asNumber(value: Object | undefined): number {
    return typeof value === 'number' ? value : 0;
  }

  private static toMethod(method: string): RumResourceMethod {
    switch (method.toUpperCase()) {
      case 'POST': return RumResourceMethod.POST;
      case 'PUT': return RumResourceMethod.PUT;
      case 'DELETE': return RumResourceMethod.DELETE;
      case 'HEAD': return RumResourceMethod.HEAD;
      case 'PATCH': return RumResourceMethod.PATCH;
      default: return RumResourceMethod.GET; // incl. unknown verbs — enum has no OPTIONS/TRACE
    }
  }

  static unhandledErrorText(errObject: Error): string {
    if (errObject.stack !== undefined && errObject.stack.length > 0) {
      return errObject.stack;
    }
    const name: string = errObject.name.length > 0 ? errObject.name : 'Error';
    return `${name}: ${errObject.message}`;
  }

  /**
   * Renders an Error object in the labeled three-part shape the OS uses for
   * onUnhandledException text, so both live callbacks produce the same
   * name/message and the crash module's fingerprints (live dedup guard,
   * cross-launch consumed matching) agree across channels.
   */
  static labeledErrorText(errObject: Error): string {
    const rawName: string = RumFeature.errorField(errObject, 'name');
    const name: string = rawName.length > 0 ? rawName : 'Error';
    const stack: string = RumFeature.errorField(errObject, 'stack');
    return `Error name:${name}\nError message:${RumFeature.errorField(errObject, 'message')}\nStacktrace:\n${stack}`;
  }

  /**
   * A field of whatever the runtime handed the error callback — an Error, a
   * thrown string, undefined, an object whose getter throws — read without
   * ever throwing (this runs inside the platform's global error handling).
   */
  private static errorField(value: Object | undefined, key: string): string {
    try {
      if (value === undefined || value === null) {
        return '';
      }
      if (typeof value === 'string') {
        return key === 'message' ? value : '';
      }
      const field: Object | undefined = (value as Record<string, Object>)[key];
      return typeof field === 'string' ? field : '';
    } catch (_e) {
      return '';
    }
  }

  /**
   * Text form of a promise-rejection reason. HarmonyOS Kit APIs routinely reject
   * with a BusinessError-shaped plain object ({ code, message }) rather than an
   * Error instance; interpolating that yields "[object Object]", so unwrap the
   * message/code fields (JSON as a last resort) before falling back.
   */
  static rejectionErrorText(reason: Object): string {
    if (reason instanceof Error) {
      return RumFeature.unhandledErrorText(reason);
    }
    if (typeof reason === 'string') {
      return reason;
    }
    if (reason !== null && reason !== undefined && typeof reason === 'object' && !Array.isArray(reason)) {
      const record: Record<string, Object> = reason as Record<string, Object>;
      const message: Object | undefined = record['message'];
      const code: Object | undefined = record['code'];
      if (typeof message === 'string' && message.length > 0) {
        return typeof code === 'number' || typeof code === 'string' ? `${message} (code ${code})` : message;
      }
    }
    if (reason !== null && reason !== undefined && typeof reason === 'object') {
      try {
        const json: string = JSON.stringify(reason);
        if (json.length > 0 && json !== '{}') {
          return json.length > MAX_REJECTION_REASON_CHARS ?
            json.substring(0, MAX_REJECTION_REASON_CHARS) : json;
        }
      } catch (_e) {
        // cyclic or non-serializable — fall through
      }
      // Empty ({}) or unserializable object: NEVER interpolate — `${reason}`
      // is exactly the "[object Object]" report this function exists to kill.
      return 'Unhandled promise rejection (unserializable object)';
    }
    return `${reason}`; // null/undefined/number/boolean — readable primitives
  }

  /** A rejection with an Error is typed by its name; any other reason has no type, as in the browser SDK. */
  static rejectionAttributes(reason: Object): Record<string, Object> {
    const attributes: Record<string, Object> = {
      'error.category': 'Unhandled Promise Rejection',
      'error.source_type': 'promise'
    };
    if (reason instanceof Error) {
      attributes['error.type'] = RumFeature.errorName(reason);
    }
    return attributes;
  }

  private static firstLine(text: string): string {
    const idx: number = text.indexOf('\n');
    return idx >= 0 ? text.substring(0, idx) : text;
  }

  /** Strips label lines and the sourcemap banner, leaving stack frames. */
  static stackFramesOnly(text: string): string {
    const kept: string[] = [];
    for (const line of text.split('\n')) {
      const trimmed: string = line.trim();
      if (trimmed.startsWith('Error name:') || trimmed.startsWith('Error message:')
        || trimmed === 'Stacktrace:' || RumFeature.isSourceMapBanner(trimmed)) {
        continue;
      }
      kept.push(line);
    }
    while (kept.length > 0 && kept[0].trim().length === 0) {
      kept.shift();
    }
    return kept.join('\n');
  }

  private static isSourceMapBanner(line: string): boolean {
    return SOURCEMAP_BANNERS.some((banner: string): boolean => line.startsWith(banner));
  }

  /** "Name: message" from an Error object, independent of its stack text.
   *  Name alone when the message is empty — no dangling "Error: ". */
  static messageFromError(errObject: Error): string {
    const name: string = RumFeature.errorName(errObject);
    const message: string = RumFeature.errorField(errObject, 'message');
    return message.length > 0 ? `${name}: ${message}` : name;
  }

  /** The exception name (error.type) of whatever the runtime handed the error callback; 'Error' without one. */
  static errorName(errObject: Error): string {
    const name: string = RumFeature.errorField(errObject, 'name');
    return name.length > 0 ? name : 'Error';
  }

  /**
   * Derives error.type from unhandled-exception callback text: the labeled
   * "Error name:" field, else the "Name: message" header when the name reads
   * as an exception name (…Error / …Exception), else 'Error'. The crash
   * module's CrashFingerprint.partsFromText names the replayed crash the same way.
   */
  static errorTypeFromText(text: string): string {
    const lines: string[] = text.split('\n');
    if (lines.length >= 2 && lines[0].startsWith('Error name:') && lines[1].startsWith('Error message:')) {
      const name: string = lines[0].substring('Error name:'.length).trim();
      return name.length > 0 ? name : 'Error';
    }
    const header: string = RumFeature.errorMessageFromText(text);
    const separator: number = header.indexOf(':');
    if (separator > 0) {
      const candidate: string = header.substring(0, separator).trim();
      if (candidate.endsWith('Error') || candidate.endsWith('Exception')) {
        return candidate;
      }
    }
    return 'Error';
  }

  /**
   * Derives error.message from unhandled-exception callback text. ArkTS stacks
   * carry no "Name: message" header line, so a blind first-line pick yields a
   * frame — or the runtime's "Cannot get SourceMap info, dump raw stack:" banner
   * when sourcemap translation failed. Prefer the labeled three-part format
   * ("Error name:<n>\nError message:<m>\n..."), then the first line that is
   * neither the banner nor a stack frame.
   */
  static errorMessageFromText(text: string): string {
    const lines: string[] = text.split('\n');
    if (lines.length >= 2 && lines[0].startsWith('Error name:') && lines[1].startsWith('Error message:')) {
      const name: string = lines[0].substring('Error name:'.length).trim();
      const message: string = lines[1].substring('Error message:'.length).trim();
      const safeName: string = name.length > 0 ? name : 'Error';
      // Name alone when the message is empty (throw of a message-less value) —
      // "Error: " with a dangling colon reads as a broken report in the console.
      return message.length > 0 ? `${safeName}: ${message}` : safeName;
    }
    for (let i: number = 0; i < lines.length; i++) {
      const line: string = lines[i].trim();
      if (line.length === 0 || RumFeature.isSourceMapBanner(line)) {
        continue;
      }
      if (line.startsWith('at ') || line.startsWith('#')) {
        break; // reached stack frames without seeing a header
      }
      return line;
    }
    return 'Uncaught exception';
  }

  private static errorText(value: Object): string {
    return value instanceof Error ? value.message : `${value}`;
  }

  private static optionalPositiveNumber(value: Object | undefined): number | undefined {
    return typeof value === 'number' && value > 0 ? value : undefined;
  }

  private static copyNonEmptyString(source: Record<string, Object>, target: Record<string, Object>,
    sourceKey: string, targetKey: string): void {
    const value: Object | undefined = source[sourceKey];
    if (typeof value === 'string' && value.length > 0) {
      target[targetKey] = value;
    }
  }
}
