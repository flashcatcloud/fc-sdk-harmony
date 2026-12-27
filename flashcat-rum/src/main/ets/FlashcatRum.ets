import { UIContext } from '@kit.ArkUI';
import { Flashcat, SdkCore, FeatureScope, FlashcatContext, IntakeTarget,
  RUM_FEATURE_NAME, FlashcatLog } from '@flashcatcloud/core';
import { RumConfiguration } from './RumConfiguration';
import { GlobalRumMonitor } from './RumMonitor';
import { RumFeature, WindowTracking } from './internal/RumFeature';
import { DefaultRumMonitor } from './internal/monitor/DefaultRumMonitor';
import { RumAutoInstrumentation } from './internal/RumAutoInstrumentation';
import { RumNavigationTracker, NavContext } from './internal/RumNavigationTracker';
import { RumTapTracker } from './internal/RumTapTracker';
import { RumEventMapperHolder } from './internal/RumEventMapperHolder';
import { RemoteConfigStore, RemoteConfigValues } from './internal/remoteconfig/RemoteConfigStore';
import { RemoteConfigController } from './internal/remoteconfig/RemoteConfigController';
import { HttpRemoteConfigFetcher, buildConfigUrl } from './internal/remoteconfig/RemoteConfigFetcher';
import { ResourceSampler } from './internal/vitals/ResourceSampler';
import { systemResourceReaders } from './internal/vitals/SystemResourceReaders';
import { FrameObserver } from './internal/vitals/FrameObserver';
import { LongTaskObserver } from './internal/vitals/LongTaskObserver';
import { systemFrameSources } from './internal/vitals/SystemFrameSources';
import { VitalsCollectors } from './internal/vitals/VitalsCollector';
import { VitalsUpdateFrequency, vitalsPeriodMs } from './VitalsUpdateFrequency';
import { AppLaunchTracker, AppLaunchSink, StartupType } from './internal/startup/AppLaunchTracker';
import { systemFrameHooks, systemProcessAgeMs, systemElapsedMs } from './internal/startup/SystemLaunchHooks';
import { APP_LAUNCH_TTID, APP_LAUNCH_TTFD } from './internal/assembly/RumEventAssembler';

/**
 * Enables Real User Monitoring. Call after `Flashcat.initialize`.
 *
 * ```ets
 * FlashcatRum.enable(new RumConfigurationBuilder('<applicationId>')
 *   .setSessionSampleRate(100)
 *   .build());
 * ```
 *
 * Mirrors `Rum.enable(rumConfiguration, sdkCore)` on Android.
 */
export class FlashcatRum {
  // The frames of every context passed to startViewTracking; one per enable.
  private static frames: FrameObserver | null = null;
  // The taps in the same contexts; null unless trackUserInteractions is on.
  private static taps: RumTapTracker | null = null;
  // The context first handed over for each ability, by that ability's context.
  // `getUIContext()` returns a new object on every call, and everything that
  // tracks a context tells contexts apart by identity: a second one for the
  // same ability would observe its pages and frames twice.
  private static readonly tracked: Map<Object, NavContext> = new Map<Object, NavContext>();

  static enable(configuration: RumConfiguration, sdkCore?: SdkCore): void {
    // Called from the host's startup path (and possibly before initialize): a
    // failure leaves the app without RUM, never without the app.
    try {
      FlashcatRum.doEnable(configuration, sdkCore);
    } catch (error) {
      FlashcatLog.usage(`FlashcatRum.enable failed: ${error instanceof Error ? error.message : 'error'}`);
    }
  }

  private static doEnable(configuration: RumConfiguration, sdkCore?: SdkCore): void {
    const core: SdkCore = sdkCore ?? Flashcat.getInstance();

    // Idempotency guard (Android parity: "RUM feature is already enabled").
    // registerFeature silently ignores a duplicate, but proceeding here would
    // build a SECOND application scope + keep-alive timer attached to an orphan
    // feature: events split across two sessions, and the orphan's timer is
    // never stopped by onStop — it would keep writing after SDK stop, forever.
    if (core.getFeature(RUM_FEATURE_NAME) !== null) {
      FlashcatLog.e('FlashcatRum.enable ignored: RUM is already enabled for this instance');
      return;
    }

    const feature: RumFeature = new RumFeature(core, configuration);
    core.registerFeature(feature);

    const scope: FeatureScope | null = core.getFeature(RUM_FEATURE_NAME);
    if (scope === null) {
      return; // registration failed
    }
    // Install the event mapper (PII scrubbing / drop) BEFORE attaching the
    // monitor: attachMonitor synchronously triggers the pending-crash replay,
    // and a replayed crash error must pass through the mapper like any event.
    RumEventMapperHolder.configure(configuration.eventMapper);

    // Remote configuration is off unless the app asked for it, and everything
    // about it is best-effort: whatever fails here, RUM still collects with the
    // values this configuration was built with.
    let store: RemoteConfigStore | null = null;
    let controller: RemoteConfigController | null = null;
    // Assigned a few lines below, and only ever read when a response comes
    // back — by which time it is there. The controller has to exist first
    // because the monitor owns it.
    let monitorRef: DefaultRumMonitor | null = null;
    let collectorsRef: VitalsCollectors | null = null;
    if (configuration.remoteConfigurationEnabled) {
      try {
        const intake: IntakeTarget = core.getIntakeTarget();
        const context: FlashcatContext = core.getContext();
        store = new RemoteConfigStore(
          core, RemoteConfigStore.buildStoreKey(context, intake.host, configuration.applicationId));
        controller = new RemoteConfigController(
          store,
          new HttpRemoteConfigFetcher(`flashcat-sdk-harmony/${context.sdkVersion}`),
          buildConfigUrl(intake.host, intake.clientToken, context),
          (activation: string, before: number | null, after: number | null): void => {
            try {
              if (monitorRef !== null) {
                monitorRef.onRemoteConfigurationChanged(activation, before, after);
              }
            } finally {
              // A published frequency applies at once, not at the next session,
              // and not only when the session side took the change cleanly.
              if (collectorsRef !== null) {
                collectorsRef.refreshPeriod();
              }
            }
          }
        );
      } catch (e) {
        // Whatever went wrong here, the app keeps collecting with the values it
        // was initialised with — never a reason to fail enable().
        store = null;
        controller = null;
        FlashcatLog.e(`rum.remoteconfig: not started (${e instanceof Error ? e.message : 'error'}); init values apply`);
      }
    }

    const periodOf: () => number = FlashcatRum.vitalsPeriodOf(configuration, store);
    const apiVersion: number = core.getContext().device.apiVersion;
    const frames: FrameObserver = new FrameObserver(systemFrameSources(apiVersion), periodOf);
    // Long tasks go through the monitor too: the session and view current when the task was seen.
    const longTasks: LongTaskObserver = new LongTaskObserver(configuration.longTaskThresholdMs,
      (durationNs: number): void => {
        if (monitorRef !== null) {
          monitorRef.addLongTask(durationNs);
        }
      });
    const collectors: VitalsCollectors = new VitalsCollectors([
      new ResourceSampler(systemResourceReaders(), periodOf), frames, longTasks]);
    collectorsRef = collectors;
    // What it measures goes through the monitor, so it lands in whatever
    // session and view are current, under their sampling.
    const launchSink: AppLaunchSink = {
      initialDisplay: (type: StartupType, startMs: number, durationNs: number, atMs: number,
        fullyDisplayed: boolean): void => {
        if (monitorRef !== null) {
          monitorRef.reportAppLaunch(APP_LAUNCH_TTID, type, startMs, durationNs, atMs, fullyDisplayed);
        }
      },
      fullDisplay: (type: StartupType, startMs: number, durationNs: number, atMs: number): void => {
        if (monitorRef !== null) {
          monitorRef.reportAppLaunch(APP_LAUNCH_TTFD, type, startMs, durationNs, atMs);
        }
      },
      viewLoaded: (viewKey: string, atMs: number): void => {
        if (monitorRef !== null) {
          monitorRef.addAutoViewLoadingTime(viewKey, atMs);
        }
      }
    };
    const launch: AppLaunchTracker =
      new AppLaunchTracker(launchSink, systemFrameHooks(apiVersion), systemProcessAgeMs, (): number => Date.now(),
        systemElapsedMs);
    const monitor: DefaultRumMonitor =
      new DefaultRumMonitor(core, scope, configuration, store, controller, collectors, launch);
    monitorRef = monitor;
    // Before the monitor is attached: attaching hooks the windows already up,
    // and a hooked window reads the frame observer, the launch timer and the
    // navigation flag.
    FlashcatRum.frames = frames;
    FlashcatRum.taps = configuration.trackUserInteractions
      ? new RumTapTracker((name: string): void => monitor.holdTap(name)) : null;
    RumNavigationTracker.configureLaunch(launch);
    RumAutoInstrumentation.configure(configuration);
    const windows: WindowTracking = {
      track: (context: Object): void => FlashcatRum.startViewTracking(context as NavContext),
      untrack: (context: Object): void => FlashcatRum.stopViewTracking(context as NavContext),
      untrackAll: (): void => {
        FlashcatRum.stopViewTracking();
        FlashcatRum.taps = null; // RUM stopped: a later startViewTracking listens to nothing
      }
    };
    feature.attachMonitor(monitor, collectors, launch, windows);
    GlobalRumMonitor.register(monitor);

    // Started only after the monitor is registered: the response may ask for the
    // session to be restarted, and that goes through the global monitor.
    if (controller !== null) {
      controller.start();
    }
  }

  /** The sampling period of the console's published frequency, when there is
   * one, over the init value; 0 (`NEVER`) also turns frame observation off. */
  private static vitalsPeriodOf(configuration: RumConfiguration, store: RemoteConfigStore | null): () => number {
    return (): number => {
      const stored: RemoteConfigValues | null = store === null ? null : store.read();
      const frequency: VitalsUpdateFrequency =
        stored !== null && stored.vitalsUpdateFrequency !== null
          ? stored.vitalsUpdateFrequency : configuration.vitalsUpdateFrequency;
      return vitalsPeriodMs(frequency);
    };
  }

  /**
   * Record a TAP action on `target`. No-op unless RUM is enabled with
   * `setTrackUserInteractions(true)`, which already records taps on every control
   * with a click handler. Call this from a click handler to choose the action's
   * name or add attributes: it replaces the automatic action of that tap when
   * called within 500 ms of it and before the view, session or user changes. Call it as well for
   * controls that handle `onTouch` themselves, which the SDK does not see.
   */
  static trackTap(target: string, attributes?: Record<string, Object>): void {
    RumAutoInstrumentation.trackTap(target, attributes);
  }

  /**
   * Start automatic View tracking for `router` pages and `Navigation`
   * destinations, scoped to `context` (a UIAbilityContext or a UIContext from
   * UI land). Each page or destination shown then has its view, and its first
   * frame sets `view.loading_time`. View tracking is a no-op unless RUM is enabled
   * with `setTrackNavigation(true)`. Idempotent per ability: every
   * `getUIContext()` of its windows and the ability's own context count as one.
   * One window per ability is tracked: sub-windows of the same ability share its
   * host context and are not observed separately. Taps are the exception: with
   * `setTrackUserInteractions(true)` those in its sub-windows are recorded too.
   *
   * The SDK does this itself for every ability's window: when the window
   * stage is created (before its first frame, so launch timing sees it); for
   * an SDK initialized after the window came up, the window on top at
   * initialization; and it lets the window go when the window stage is
   * destroyed. Calling it as well is harmless: the ability is hooked once.
   * App launch timing (time to initial display, cold / warm / hot) ends at
   * the first frame drawn after the window was hooked; a launch whose first
   * frame was missed (the SDK initialized after it) is not reported. Launch timing does not depend on
   * `VitalsUpdateFrequency`: `NEVER` does not turn it off.
   *
   * A context handed over here is held until `stopViewTracking(context)` or
   * its window stage is destroyed.
   *
   * A `Navigation` showing its own content reports the page it is in. Content
   * switched without navigating (`Tabs`, conditional rendering) is not a view:
   * call startView for it.
   *
   * This is also where views start measuring the frames `context`'s window
   * draws (`view.refresh_rate_*`, `view.slow_frame` / `view.frozen_frame`,
   * `view.slow_frames_rate`, `view.freeze_rate`), whether or not navigation is
   * tracked automatically; `VitalsUpdateFrequency.NEVER` turns it off. On API
   * 22+ every redraw counts; on API 12–21 only frames drawn while a list or
   * other scrollable moves. A host driving its own animation with
   * `displaySync` or `postFrameCallback` makes the system report frames that
   * redrew nothing, which raises the frame rate RUM reports.
   */
  static startViewTracking(context: NavContext): void {
    const key: Object = FlashcatRum.abilityOf(context);
    const tracked: NavContext = FlashcatRum.tracked.get(key) ?? context;
    FlashcatRum.tracked.set(key, tracked);
    RumNavigationTracker.attach(tracked);
    if (FlashcatRum.frames !== null) {
      FlashcatRum.frames.attach(tracked);
    }
    if (FlashcatRum.taps !== null) {
      FlashcatRum.taps.attach(key);
    }
  }

  /**
   * Stop automatic View and tap tracking. With `context`, detaches only that context's
   * ability; without, detaches all. Not needed when an ability goes away: the
   * SDK lets its window go when the window stage is destroyed. A window
   * detached here is hooked again only when a window stage is next created.
   */
  static stopViewTracking(context?: NavContext): void {
    let tracked: NavContext | undefined = undefined;
    if (context !== undefined) {
      const key: Object = FlashcatRum.abilityOf(context);
      tracked = FlashcatRum.tracked.get(key) ?? context;
      FlashcatRum.tracked.delete(key);
      RumNavigationTracker.detachContext(tracked);
      if (FlashcatRum.taps !== null) {
        FlashcatRum.taps.detach(key);
      }
    } else {
      FlashcatRum.tracked.clear();
      RumNavigationTracker.detach();
      if (FlashcatRum.taps !== null) {
        FlashcatRum.taps.detachAll();
      }
    }
    if (FlashcatRum.frames !== null) {
      FlashcatRum.frames.detach(tracked);
    }
  }

  /** The ability a context belongs to: a UIContext's host context, the same
   * object on every call and the ability's own `this.context`. */
  private static abilityOf(context: NavContext): Object {
    if (context instanceof UIContext) {
      const host: Object | undefined = context.getHostContext() as Object | undefined;
      if (host !== undefined) {
        return host;
      }
    }
    return context;
  }
}
