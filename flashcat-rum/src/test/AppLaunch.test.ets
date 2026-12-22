import { describe, expect, it, Level, Size, TestType } from '@ohos/hypium';
import {
  FlashcatContext, FeatureScope, EventWriter, SdkCore, TrackingConsent,
  Feature, FeatureEventReceiver, UserInfo, IntakeTarget
} from '@flashcatcloud/core';
import { common } from '@kit.AbilityKit';
import { window, UIContext, uiObserver } from '@kit.ArkUI';
import { process } from '@kit.ArkTS';
import { systemDateTime } from '@kit.BasicServicesKit';
import {
  AppLaunchTracker, AppLaunchSink, StartupType, FrameHookFactory
} from '../main/ets/internal/startup/AppLaunchTracker';
import { systemFrameHooks, systemProcessAgeMs, systemElapsedMs } from '../main/ets/internal/startup/SystemLaunchHooks';
import { RumFeature, WindowTracking } from '../main/ets/internal/RumFeature';
import { RumNavigationTracker } from '../main/ets/internal/RumNavigationTracker';
import { RumAutoInstrumentation } from '../main/ets/internal/RumAutoInstrumentation';
import { FlashcatRum } from '../main/ets/FlashcatRum';
import { DefaultRumMonitor } from '../main/ets/internal/monitor/DefaultRumMonitor';
import { RumConfiguration, RumConfigurationBuilder } from '../main/ets/RumConfiguration';
import { APP_LAUNCH_TTID, APP_LAUNCH_TTFD } from '../main/ets/internal/assembly/RumEventAssembler';

const MS_NS: number = 1e6;

function testContext(): FlashcatContext {
  return {
    env: 'prod',
    variant: '',
    service: 'svc',
    version: '1.0.0',
    bundleId: 'com.example.demo',
    source: 'harmony',
    sdkVersion: '0.7.5',
    device: {
      brand: 'HUAWEI', model: 'Pura', osName: 'HarmonyOS', osVersion: 'NEXT',
      apiVersion: 22, deviceType: 'phone'
    },
    user: {},
    anonymousId: 'anon-device-1',
    network: { status: 'connected', interfaces: ['wifi'] },
    featureContext: {}
  };
}

class CapturingScope implements FeatureScope {
  readonly written: Array<Record<string, Object>> = [];

  withWriteContext(callback: (context: FlashcatContext, writer: EventWriter) => void): void {
    const sink: Array<Record<string, Object>> = this.written;
    const writer: EventWriter = {
      write: (event: Record<string, Object>, _forceFlush?: boolean): boolean => {
        sink.push(event);
        return true;
      }
    };
    callback(testContext(), writer);
  }

  sendEvent(_event: Record<string, Object>): void {}

  vitals(): Array<Record<string, Object>> {
    return this.written.filter((e: Record<string, Object>) => e['type'] === 'vital');
  }
}

class FakeCore implements SdkCore {
  readonly name: string = 'test';

  registerFeature(_feature: Feature): void {}
  getFeature(_featureName: string): FeatureScope | null {
    return null;
  }
  setEventReceiver(_featureName: string, _receiver: FeatureEventReceiver): void {}
  removeEventReceiver(_featureName: string): void {}
  updateFeatureContext(_featureName: string, _update: Record<string, Object>): void {}
  getContext(): FlashcatContext {
    return testContext();
  }
  getTrackingConsent(): TrackingConsent {
    return TrackingConsent.GRANTED;
  }
  isActive(): boolean {
    return true;
  }
  foreground: boolean = false;

  isAppInForeground(): boolean {
    return this.foreground;
  }
  isAppStateKnown(): boolean {
    return true;
  }

  windows: Array<Object> = [];

  liveWindowContexts(): Array<Object> {
    return this.windows;
  }
  setUserInfo(_user: UserInfo): void {}
  clearUserInfo(): void {}
  getIntakeTarget(): IntakeTarget {
    return { host: 'https://intake.example.com', clientToken: 'ct-123' };
  }
  readSetting(_key: string): string | null {
    return null;
  }
  writeSetting(_key: string, _value: string | null): void {}
}

/** An ability whose main window refuses to be listened to, and has no UIContext, until loadContent(). */
class LatePage {
  readonly ability: Object;
  private readonly before: number;
  private loaded: boolean = false;

  constructor() {
    (fakes()['resetFakes'] as () => void)();
    const main: Record<string, Object> = fakeWindow();
    const getUIContext: () => Object = main['getUIContext'] as () => Object;
    main['failWith'] = 1300002;
    main['getUIContext'] = (): Object => {
      if (!this.loaded) {
        throw new Error('Uicontent is nullptr');
      }
      return getUIContext();
    };
    this.ability = { 'windowStage': { 'getMainWindowSync': (): Object => main } as Record<string, Object> } as Record<string, Object>;
    this.before = LatePage.listeners().length;
  }

  /** `failWith`: the error listening to frames still ends in, 0 for none. */
  loadContent(failWith: number = 0): void {
    this.loaded = true;
    fakeWindow()['failWith'] = failWith;
  }

  /** Listeners waiting for a page. */
  waiting(): number {
    return LatePage.listeners().length - this.before;
  }

  pageEvent(state: uiObserver.RouterPageState = uiObserver.RouterPageState.ABOUT_TO_APPEAR, index: number = 1): void {
    this.send({ 'state': state, 'index': index } as Record<string, Object>);
  }

  send(info: Object | null): void {
    LatePage.listeners().slice(this.before).forEach((c: (info: Object | null) => void) => c(info));
  }

  private static listeners(): Array<(info: Object | null) => void> {
    return (uiObserver as Object as Record<string, Object>)['routerPageUpdate'] as Array<(info: Object | null) => void>;
  }
}

class Measured {
  readonly metric: string;
  readonly type: StartupType;
  readonly startMs: number;
  readonly durationMs: number;

  constructor(metric: string, type: StartupType, startMs: number, durationNs: number) {
    this.metric = metric;
    this.type = type;
    this.startMs = startMs;
    this.durationMs = durationNs / MS_NS;
  }

  toString(): string {
    return `${this.metric}:${this.type}@${this.startMs}+${this.durationMs}`;
  }
}

/** A launch tracker on a clock, a process age and frame hooks the test drives. */
class Bench {
  // The elapsed (monotonic) clock; the wall clock reads it plus `wallSkewMs`.
  nowMs: number = 100_000;
  wallSkewMs: number = 0;
  ageMs: number | null = 300;
  hookable: boolean = true;
  hooksMade: number = 0;
  unhooked: number = 0;
  readonly measured: Measured[] = [];
  readonly loaded: string[] = [];
  private readonly frames: Map<Object, (firstDrawFrame: boolean | null) => void> =
    new Map<Object, (firstDrawFrame: boolean | null) => void>();
  private readonly draws: Map<Object, (atElapsedMs: number) => void> = new Map<Object, (atElapsedMs: number) => void>();
  readonly tracker: AppLaunchTracker;

  constructor() {
    const sink: AppLaunchSink = {
      initialDisplay: (type: StartupType, startMs: number, durationNs: number, _atMs: number,
        fullyDisplayed: boolean): void => {
        this.measured.push(new Measured('ttid', type, startMs, durationNs));
        if (fullyDisplayed) {
          this.measured.push(new Measured('ttfd(=ttid)', type, startMs, durationNs));
        }
      },
      fullDisplay: (type: StartupType, startMs: number, durationNs: number, _atMs: number): void => {
        this.measured.push(new Measured('ttfd', type, startMs, durationNs));
      },
      viewLoaded: (viewKey: string, atMs: number): void => {
        this.loaded.push(`${viewKey}@${atMs}`);
      }
    };
    const hooks: FrameHookFactory =
      (context: Object, onFrame: (firstDrawFrame: boolean | null) => void, onDraw: (atElapsedMs: number) => void):
        (() => void) | null => {
        this.hooksMade += 1;
        if (!this.hookable) {
          return null;
        }
        this.frames.set(context, onFrame);
        this.draws.set(context, onDraw);
        return (): void => {
          this.unhooked += 1;
          this.frames.delete(context);
          this.draws.delete(context);
        };
      };
    this.tracker = new AppLaunchTracker(sink, hooks, (): number | null => this.ageMs,
      (): number => this.nowMs + this.wallSkewMs, (): number => this.nowMs);
  }

  /** How many contexts are hooked right now. */
  live(): number {
    return this.frames.size;
  }

  /** The frame callback a context is hooked with now, to call it later as a stale one. */
  callbackOf(context: string): (firstDrawFrame: boolean | null) => void {
    return this.frames.get(context) as (firstDrawFrame: boolean | null) => void;
  }

  /** A frame drawn `afterMs` from now, on every hooked context. */
  frame(afterMs: number, firstDrawFrame: boolean | null): void {
    this.nowMs += afterMs;
    this.frames.forEach((onFrame: (firstDrawFrame: boolean | null) => void) => onFrame(firstDrawFrame));
  }

  /** A frame drawn `afterMs` from now, on the window of `context` only. */
  frameOn(context: string, afterMs: number, firstDrawFrame: boolean | null): void {
    this.nowMs += afterMs;
    const onFrame: ((firstDrawFrame: boolean | null) => void) | undefined = this.frames.get(context);
    if (onFrame !== undefined) {
      onFrame(firstDrawFrame);
    }
  }

  /** A draw the frame source does not report as a frame, `afterMs` from now, on the window of `context` only. */
  drawOn(context: string, afterMs: number): void {
    this.nowMs += afterMs;
    const onDraw: ((atElapsedMs: number) => void) | undefined = this.draws.get(context);
    if (onDraw !== undefined) {
      onDraw(this.nowMs);
    }
  }

  /** A draw made at `atElapsedMs` and passed on now, on the window of `context` only. */
  drawMadeAt(context: string, atElapsedMs: number): void {
    const onDraw: ((atElapsedMs: number) => void) | undefined = this.draws.get(context);
    if (onDraw !== undefined) {
      onDraw(atElapsedMs);
    }
  }

  /** Cold launch measured: the process is `ageMs` old at ability creation. */
  coldLaunched(): void {
    this.tracker.onAbilityCreated();
    this.tracker.attachContext('page-1');
    this.frame(200, true);
  }

  report(): string {
    return this.measured.map((m: Measured) => m.toString()).join(' ');
  }
}

/** The arkui shim's window module, and the window it hands out. */
function fakes(): Record<string, Object> {
  return window as Object as Record<string, Object>;
}

function fakeWindow(): Record<string, Object> {
  return fakes()['fake'] as Record<string, Object>;
}

function callbacksOf(recorder: Record<string, Object>, type: string): Array<Object> {
  const callbacks: Record<string, Array<Object>> = recorder['callbacks'] as Record<string, Array<Object>>;
  return callbacks[type] ?? [];
}

function settle(): Promise<void> {
  return new Promise<void>((resolve: () => void) => setTimeout(resolve, 0));
}

/** Past the time a draw waits for its frame's metrics. */
function pastDrawWait(): Promise<void> {
  return new Promise<void>((resolve: () => void) => setTimeout(resolve, 150));
}

function raw(core: SdkCore, configuration: RumConfiguration, scope: CapturingScope): DefaultRumMonitor {
  const monitor: DefaultRumMonitor = new DefaultRumMonitor(core, scope, configuration);
  monitor.stopKeepAlive();
  return monitor;
}

export default function appLaunchTests(): void {
  describe('rum-app-launch', (): void => {
    it('aColdStartRunsFromProcessStartToTheFirstFrame', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const b: Bench = new Bench();
      b.ageMs = 300;
      b.coldLaunched();
      // Started 300 ms before the ability was created, ended at the frame 200 ms after it.
      expect(b.report()).assertEqual('ttid:cold_start@99700+500');
    });

    it('aWallClockSetBackDoesNotShortenALaunch', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const b: Bench = new Bench();
      b.ageMs = 300;
      b.tracker.onAbilityCreated();
      b.tracker.attachContext('page-1');
      b.wallSkewMs = -5_000; // the user (or the network time) sets the clock back
      b.frame(200, true);
      b.frame(100, null);
      b.tracker.onFullyDisplayed();
      // Dated by the wall clock at the launch's start; measured on the elapsed clock.
      expect(b.report()).assertEqual('ttid:cold_start@99700+500 ttfd:cold_start@99700+600');

      b.tracker.onBackground();
      b.tracker.onForeground();
      b.wallSkewMs = -6_000;
      b.frame(150, null);
      expect(b.measured[2].toString()).assertEqual('ttid:hot_start@95300+150');
    });

    it('aWallClockSetForwardDoesNotLengthenALaunch', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const b: Bench = new Bench();
      b.ageMs = 300;
      b.tracker.onAbilityCreated();
      b.tracker.attachContext('page-1');
      b.wallSkewMs = 120_000; // past the 60 s cap if the wall clock measured it
      b.frame(200, true);
      expect(b.report()).assertEqual('ttid:cold_start@99700+500');
    });

    it('anElapsedClockThatRunsBackwardsReportsNothing', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const b: Bench = new Bench();
      b.ageMs = 300;
      b.tracker.onAbilityCreated();
      b.tracker.attachContext('page-1');
      b.frame(-1_000, true);
      b.tracker.onFullyDisplayed();
      expect(b.report()).assertEqual('');
      // Negative control: the same launch on a clock that runs forwards is measured.
      const ok: Bench = new Bench();
      ok.ageMs = 300;
      ok.tracker.onAbilityCreated();
      ok.tracker.attachContext('page-1');
      ok.frame(1_000, true);
      expect(ok.report()).assertEqual('ttid:cold_start@99700+1300');
    });

    it('aFullDisplayMeasuredShorterThanTheInitialDisplayIsNotReported', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const b: Bench = new Bench();
      b.ageMs = 300;
      b.coldLaunched(); // ttid 500 ms
      b.nowMs -= 400; // a clock that should only move forwards moved back
      b.tracker.onFullyDisplayed();
      expect(b.report()).assertEqual('ttid:cold_start@99700+500');
      // Negative control: measured at or after the first frame, it is reported.
      const ok: Bench = new Bench();
      ok.ageMs = 300;
      ok.coldLaunched();
      ok.tracker.onFullyDisplayed();
      expect(ok.report()).assertEqual('ttid:cold_start@99700+500 ttfd:cold_start@99700+500');
    });

    it('tenSecondsOfProcessAgeIsStillCold', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const b: Bench = new Bench();
      b.ageMs = 10_000;
      b.coldLaunched();
      expect(b.report()).assertEqual('ttid:cold_start@90000+10200');
    });

    it('anOlderProcessLaunchesWarmFromTheAbilityCreation', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const b: Bench = new Bench();
      b.ageMs = 10_001;
      b.coldLaunched();
      expect(b.report()).assertEqual('ttid:warm_start@100000+200');
    });

    it('anAbilityRecreatedInALiveProcessIsWarm', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const b: Bench = new Bench();
      b.coldLaunched();
      b.tracker.onBackground();
      b.tracker.onAbilityDestroyed();
      b.nowMs = 200_000;
      b.tracker.onAbilityCreated();
      b.tracker.onForeground();
      b.tracker.attachContext('page-2');
      b.frame(150, true);
      expect(b.report()).assertEqual('ttid:cold_start@99700+500 ttid:warm_start@200000+150');
    });

    it('aWarmLaunchWhoseWindowReportsNoFrameEndsAtItsFirstDraw', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      // A window re-created in a cached process reports no frame metrics, only draws.
      const b: Bench = new Bench();
      b.coldLaunched();
      b.tracker.onBackground();
      b.tracker.onAbilityDestroyed();
      b.nowMs = 200_000;
      b.tracker.onForeground();
      b.tracker.onAbilityCreated();
      b.tracker.attachContext('page-2');
      b.drawOn('page-2', 150);
      b.frameOn('page-2', 10, true); // a frame report after all: the launch is over
      expect(b.report()).assertEqual('ttid:cold_start@99700+500 ttid:warm_start@200000+150');
    });

    it('aDrawEndsNoColdLaunchNoHotStartAndNoWarmLaunchOfAnotherWindow',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
        const b: Bench = new Bench();
        b.ageMs = 300;
        b.tracker.onAbilityCreated();
        b.tracker.attachContext('page-1');
        // Cold: the frame source's answer whether the frame is the window's first decides.
        b.drawOn('page-1', 100);
        b.frameOn('page-1', 100, true);
        expect(b.report()).assertEqual('ttid:cold_start@99700+500');

        // Hot: ends at a frame, not at a draw.
        b.tracker.onBackground();
        b.nowMs = 200_000;
        b.tracker.onForeground();
        b.drawOn('page-1', 30);
        b.frameOn('page-1', 20, false);
        expect(b.report()).assertEqual('ttid:cold_start@99700+500 ttid:hot_start@200000+50');

        // Warm: a draw of a window from before the launch is not its first.
        b.tracker.onBackground();
        b.tracker.onAbilityDestroyed();
        b.nowMs = 300_000;
        b.tracker.onForeground();
        b.tracker.onAbilityCreated();
        b.drawOn('page-1', 40);
        b.tracker.attachContext('page-2');
        b.drawOn('page-2', 60);
        expect(b.report()).assertEqual(
          'ttid:cold_start@99700+500 ttid:hot_start@200000+50 ttid:warm_start@300000+100');
      });

    it('aWarmLaunchWithAViewBeforeTheHookIsNotEndedByADraw', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const b: Bench = new Bench();
      b.coldLaunched();
      b.tracker.onBackground();
      b.tracker.onAbilityDestroyed();
      b.nowMs = 200_000;
      b.tracker.onForeground();
      b.tracker.onAbilityCreated();
      b.tracker.onViewStarted(); // its page started before its window was hooked
      b.tracker.attachContext('page-2');
      b.drawOn('page-2', 150);
      expect(b.report()).assertEqual('ttid:cold_start@99700+500');
    });

    it('aWarmLaunchIsNotAlsoAHotStartWhicheverComesFirst', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const b: Bench = new Bench();
      b.coldLaunched();
      b.tracker.onBackground();
      b.tracker.onAbilityDestroyed();
      b.nowMs = 200_000;
      b.tracker.onForeground(); // the foreground is announced before the ability
      b.tracker.onAbilityCreated();
      b.tracker.attachContext('page-2');
      b.frameOn('page-2', 150, true);
      b.tracker.onBackground();
      b.tracker.onAbilityDestroyed();
      b.nowMs = 300_000;
      b.tracker.onAbilityCreated(); // and the other way round
      b.tracker.onForeground();
      b.tracker.attachContext('page-3');
      b.frameOn('page-3', 120, true);
      expect(b.report()).assertEqual(
        'ttid:cold_start@99700+500 ttid:warm_start@200000+150 ttid:warm_start@300000+120');
    });

    it('anAbilityCreatedInFrontOfTheUserIsNoLaunch', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      // The SDK started inside a running ability: it never saw that ability's
      // creation, so the next one is not the first of an empty app.
      const returned: Bench = new Bench();
      returned.tracker.onForeground();
      returned.tracker.onViewStarted(); // the running ability is showing a page
      returned.tracker.onAbilityCreated();
      returned.tracker.attachContext('page-2');
      returned.frame(200, true);
      expect(returned.report()).assertEqual('');

      const probed: Bench = new Bench();
      probed.tracker.onForegroundDetected();
      probed.tracker.onAbilityCreated();
      probed.tracker.attachContext('page-2');
      probed.frame(200, true);
      expect(probed.report()).assertEqual('');
    });

    it('theForegroundAnnouncedBeforeTheLaunchedAbilityIsThatLaunchs', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      // The order the system uses: applicationStateChange's foreground first,
      // then onAbilityCreate — for a cold start and for a warm one alike.
      const b: Bench = new Bench();
      b.tracker.onForeground();
      b.tracker.onAbilityCreated();
      b.tracker.attachContext('page-1');
      b.frame(200, true);
      b.tracker.onBackground();
      b.tracker.onAbilityDestroyed();
      b.tracker.detachContext('page-1'); // stopViewTracking as the ability goes: no frame hook left
      b.nowMs = 200_000;
      b.tracker.onForeground();
      b.tracker.onAbilityCreated();
      b.tracker.attachContext('page-2');
      b.frame(150, true);
      expect(b.report()).assertEqual('ttid:cold_start@99700+500 ttid:warm_start@200000+150');
    });

    it('aReturnToLiveAbilitiesAwaitsNoAbility', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      // An app that never hands over a context: its hot return measures nothing,
      // and must not leave the next ability it creates taken for a launch.
      const b: Bench = new Bench();
      b.tracker.onForeground();
      b.tracker.onAbilityCreated();
      b.tracker.onBackground();
      b.tracker.onForeground(); // a return: the ability is alive
      b.tracker.onAbilityDestroyed();
      b.tracker.onForeground(); // the same news again, no ability alive now
      b.nowMs = 200_000;
      b.tracker.onAbilityCreated(); // opened in front of the user, not launched
      b.tracker.attachContext('page-2');
      b.frame(100, true);
      expect(b.report()).assertEqual('');
    });

    it('aWindowFromBeforeTheLaunchNeitherEndsNorCancelsIt', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const b: Bench = new Bench();
      b.coldLaunched(); // page-1 stays hooked: the host never called stopViewTracking
      b.tracker.onBackground();
      b.tracker.onAbilityDestroyed();
      b.nowMs = 200_000;
      b.tracker.onAbilityCreated();
      b.frameOn('page-1', 10, false); // must not cancel the warm launch
      b.frameOn('page-1', 10, true); // nor end it
      b.tracker.attachContext('page-2');
      b.frameOn('page-2', 130, true);
      expect(b.report()).assertEqual('ttid:cold_start@99700+500 ttid:warm_start@200000+150');
    });

    it('aSecondAbilityBesideALiveOneIsNoLaunch', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const b: Bench = new Bench();
      b.coldLaunched();
      b.tracker.onAbilityCreated();
      b.tracker.attachContext('page-2'); // the second ability's own window
      b.frameOn('page-2', 100, true);
      expect(b.report()).assertEqual('ttid:cold_start@99700+500');
    });

    it('aReturnToTheForegroundIsAHotStartEndingAtTheNextFrame', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const b: Bench = new Bench();
      b.coldLaunched();
      b.tracker.onBackground();
      b.nowMs = 500_000;
      b.tracker.onForeground();
      b.frame(80, false); // not the window's first frame: a hot start does not need one
      b.frame(16, false);
      b.tracker.onBackground();
      b.nowMs = 900_000;
      b.tracker.onForeground();
      b.frame(40, false);
      expect(b.report()).assertEqual(
        'ttid:cold_start@99700+500 ttid:hot_start@500000+80 ttid:hot_start@900000+40');
    });

    it('theFirstForegroundOfALaunchIsNotAHotStart', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const b: Bench = new Bench();
      b.tracker.onAbilityCreated();
      b.tracker.attachContext('page-1');
      b.tracker.onForeground();
      b.frame(200, true);
      b.tracker.onForeground();
      b.frame(16, false);
      expect(b.report()).assertEqual('ttid:cold_start@99700+500');

      // An SDK started after the ability, before the app reached the
      // foreground: that foreground is the launch's, not a return.
      const late: Bench = new Bench();
      late.tracker.attachContext('page-1');
      late.tracker.onForeground();
      late.frame(16, false);
      expect(late.report()).assertEqual('');
    });

    it('noHotStartWithoutAFrameHook', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const b: Bench = new Bench();
      b.hookable = false;
      b.coldLaunched();
      b.tracker.onBackground();
      b.tracker.onForeground();
      b.hookable = true;
      b.tracker.attachContext('late');
      b.frame(30, false);
      expect(b.report()).assertEqual('');
    });

    it('anSdkStartedAfterTheAbilityReportsNoLaunch', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const b: Bench = new Bench();
      b.tracker.attachContext('page-1'); // no ability creation was ever seen
      b.frame(200, true);
      expect(b.report()).assertEqual('');
    });

    it('framesHookedAfterTheWindowsFirstFrameReportNoLaunch', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const b: Bench = new Bench();
      b.tracker.onAbilityCreated();
      b.tracker.attachContext('page-2');
      b.frame(900, false);
      b.frame(16, true); // nothing may revive the launch once its first frame was missed
      expect(b.report()).assertEqual('');
    });

    it('aSourceThatCannotNameTheFirstFrameNeedsTheHookBeforeAnyView', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const late: Bench = new Bench();
      late.tracker.onAbilityCreated();
      late.tracker.onViewStarted();
      late.tracker.attachContext('page-1');
      late.frame(200, null);
      expect(late.report()).assertEqual('');

      const inTime: Bench = new Bench();
      inTime.tracker.onAbilityCreated();
      inTime.tracker.attachContext('page-1');
      inTime.tracker.onViewStarted();
      inTime.frame(200, null);
      expect(inTime.report()).assertEqual('ttid:cold_start@99700+500');
    });

    it('aFrameMoreThan60sAfterTheStartReportsNoLaunch', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const b: Bench = new Bench();
      b.ageMs = 0;
      b.tracker.onAbilityCreated();
      b.tracker.attachContext('page-1');
      b.frame(60_001, true); // Android's cap: past one minute is no time to initial display
      expect(b.report()).assertEqual('');

      const atLimit: Bench = new Bench();
      atLimit.ageMs = 0;
      atLimit.tracker.onAbilityCreated();
      atLimit.tracker.attachContext('page-1');
      atLimit.frame(60_000, true);
      expect(atLimit.report()).assertEqual('ttid:cold_start@100000+60000');
    });

    it('goingToTheBackgroundBeforeTheFirstFrameReportsNoLaunch', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const b: Bench = new Bench();
      b.tracker.onAbilityCreated();
      b.tracker.attachContext('page-1');
      b.tracker.onBackground();
      b.frame(200, true);
      expect(b.report()).assertEqual('');
    });

    it('anUnknownProcessAgeReportsNoLaunch', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const b: Bench = new Bench();
      b.ageMs = null;
      b.coldLaunched();
      expect(b.report()).assertEqual('');
    });

    it('fullDisplayWhileADrawIsPassedOnKeepsItsOwnTime', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      // A draw is passed on some time after it was made: a full display in between came after it.
      const warm = (): Bench => {
        const b: Bench = new Bench();
        b.coldLaunched();
        b.tracker.onBackground();
        b.tracker.onAbilityDestroyed();
        b.nowMs = 200_000;
        b.tracker.onForeground();
        b.tracker.onAbilityCreated();
        b.tracker.attachContext('page-2');
        return b;
      };
      const after: Bench = warm();
      after.nowMs += 210;
      after.tracker.onFullyDisplayed();
      after.nowMs += 40;
      after.drawMadeAt('page-2', 200_150);
      expect(after.report()).assertEqual(
        'ttid:cold_start@99700+500 ttid:warm_start@200000+150 ttfd:warm_start@200000+210');

      // Before the draw was made: reported with it, at the same value.
      const before: Bench = warm();
      before.nowMs += 100;
      before.tracker.onFullyDisplayed();
      before.nowMs += 150;
      before.drawMadeAt('page-2', 200_150);
      expect(before.report()).assertEqual(
        'ttid:cold_start@99700+500 ttid:warm_start@200000+150 ttfd(=ttid):warm_start@200000+150');
    });

    it('fullDisplayRunsFromTheLaunchStartAfterItsFirstFrame', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const b: Bench = new Bench();
      b.tracker.onAbilityCreated();
      b.tracker.attachContext('page-1');
      b.frame(200, true);
      b.nowMs += 1_000;
      b.tracker.onFullyDisplayed();
      b.nowMs += 1_000;
      b.tracker.onFullyDisplayed(); // once per launch
      expect(b.report()).assertEqual('ttid:cold_start@99700+500 ttfd:cold_start@99700+1500');
    });

    it('fullDisplayBeforeTheFirstFrameIsReportedWithItAtTheSameValue', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const b: Bench = new Bench();
      b.tracker.onAbilityCreated();
      b.tracker.attachContext('page-1');
      b.tracker.onFullyDisplayed(); // remembered, as on Android
      b.nowMs += 1_000;
      b.tracker.onFullyDisplayed(); // once per launch
      b.frame(200, true);
      b.nowMs += 1_000;
      b.tracker.onFullyDisplayed();
      expect(b.report()).assertEqual('ttid:cold_start@99700+1500 ttfd(=ttid):cold_start@99700+1500');

      // A launch whose first frame is never seen reports neither.
      const missed: Bench = new Bench();
      missed.tracker.onAbilityCreated();
      missed.tracker.attachContext('page-1');
      missed.tracker.onFullyDisplayed();
      missed.tracker.onBackground();
      missed.frame(200, true);
      expect(missed.report()).assertEqual('');
    });

    it('framesAreHookedOnlyWhileOneIsAwaited', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const b: Bench = new Bench();
      b.tracker.attachContext('page-0'); // nothing awaited yet
      expect(b.hooksMade).assertEqual(0);
      b.tracker.detachContext('page-0');
      b.tracker.onAbilityCreated();
      b.tracker.attachContext('page-1');
      expect(b.live()).assertEqual(1);
      b.frame(200, true);
      expect(b.live()).assertEqual(0); // measured: nothing awaited
      b.tracker.onBackground();
      expect(b.live()).assertEqual(0);
      b.tracker.onForeground(); // a hot start awaits its frame
      expect(b.live()).assertEqual(1);
      b.frame(30, false);
      expect(b.live()).assertEqual(0);
      b.tracker.expectViewLoad('detail'); // a shown page awaits its frame
      expect(b.live()).assertEqual(1);
      b.frame(20, false);
      expect(b.live()).assertEqual(0);
      b.tracker.expectViewLoad('other');
      b.tracker.cancelViewLoad('other');
      expect(b.live()).assertEqual(0);
      expect(b.report()).assertEqual('ttid:cold_start@99700+500 ttid:hot_start@100200+30');
      expect(b.loaded.join(' ')).assertEqual('detail@100250');
    });

    it('aWarmLaunchHooksAgainAndStillIgnoresOlderWindows', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const b: Bench = new Bench();
      b.coldLaunched();
      b.tracker.onBackground();
      b.tracker.onAbilityDestroyed();
      b.nowMs = 200_000;
      b.tracker.onAbilityCreated();
      expect(b.live()).assertEqual(1); // page-1 hooked again: it may still draw
      b.frameOn('page-1', 10, true); // but it is not this launch's window
      b.tracker.attachContext('page-2');
      b.frameOn('page-2', 140, true);
      expect(b.report()).assertEqual('ttid:cold_start@99700+500 ttid:warm_start@200000+150');
    });

    it('aFrameQueuedByAnUnhookedSubscriptionIsIgnored', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const b: Bench = new Bench();
      b.coldLaunched();
      b.tracker.onBackground();
      b.tracker.onForeground();
      const first: (firstDrawFrame: boolean | null) => void = b.callbackOf('page-1');
      b.tracker.onBackground(); // unhooked
      b.tracker.onForeground(); // hooked anew
      first(false); // delivered late by the old subscription
      b.frame(30, false);
      expect(b.report()).assertEqual('ttid:cold_start@99700+500 ttid:hot_start@100200+30');
    });

    it('aContextThatCannotBeHookedIsNotAskedAgain', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const b: Bench = new Bench();
      b.hookable = false;
      b.tracker.onAbilityCreated();
      b.tracker.attachContext('page-1');
      b.tracker.expectViewLoad('home');
      b.tracker.onBackground();
      b.tracker.onForeground();
      b.tracker.expectViewLoad('detail');
      expect(b.hooksMade).assertEqual(1);
    });

    it('fullDisplayBelongsToTheColdOrWarmLaunchNeverToAHotStart', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const b: Bench = new Bench();
      b.coldLaunched();
      b.tracker.onBackground();
      b.tracker.onForeground(); // a quick trip out while the first screen still loads
      b.nowMs += 1_000;
      b.tracker.onFullyDisplayed(); // the hot start is still waiting: the cold launch is reported
      b.frame(20, false);
      b.tracker.onFullyDisplayed();
      expect(b.report()).assertEqual(
        'ttid:cold_start@99700+500 ttfd:cold_start@99700+1500 ttid:hot_start@100200+1020');

      const onlyHot: Bench = new Bench();
      onlyHot.ageMs = null; // the cold launch could not be measured
      onlyHot.coldLaunched();
      onlyHot.tracker.onBackground();
      onlyHot.tracker.onForeground();
      onlyHot.frame(20, false);
      onlyHot.tracker.onFullyDisplayed();
      expect(onlyHot.report()).assertEqual('ttid:hot_start@100200+20');
    });

    it('fullDisplayWithoutALaunchOrPast90sIsDropped', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const none: Bench = new Bench();
      none.tracker.onFullyDisplayed();
      expect(none.report()).assertEqual('');

      const late: Bench = new Bench();
      late.ageMs = 0;
      late.coldLaunched();
      late.nowMs = 100_000 + 90_001;
      late.tracker.onFullyDisplayed();
      expect(late.report()).assertEqual('ttid:cold_start@100000+200');

      const atLimit: Bench = new Bench();
      atLimit.ageMs = 0;
      atLimit.coldLaunched();
      atLimit.nowMs = 100_000 + 90_000;
      atLimit.tracker.onFullyDisplayed();
      expect(atLimit.report()).assertEqual('ttid:cold_start@100000+200 ttfd:cold_start@100000+90000');
    });

    it('aStoppedTrackerUnhooksAndMeasuresNothing', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const b: Bench = new Bench();
      b.tracker.onAbilityCreated();
      b.tracker.attachContext('page-1');
      b.tracker.attachContext('page-1'); // once per context
      b.tracker.stop();
      expect(b.unhooked).assertEqual(1);
      b.frame(200, true);
      b.tracker.onAbilityDestroyed();
      b.tracker.onAbilityCreated();
      b.tracker.attachContext('page-2');
      b.frame(200, true);
      expect(b.report()).assertEqual('');
    });

    it('aFrameHandlerThatThrowsStaysInsideTheSdk', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      let onFrame: ((firstDrawFrame: boolean | null) => void) | null = null;
      let reached: boolean = false;
      const sink: AppLaunchSink = {
        initialDisplay: (_t: StartupType, _s: number, _d: number, _a: number, _f: boolean): void => {
          reached = true;
          throw new Error('sink failed');
        },
        fullDisplay: (_t: StartupType, _s: number, _d: number, _a: number): void => {},
        viewLoaded: (_k: string, _a: number): void => {}
      };
      const tracker: AppLaunchTracker = new AppLaunchTracker(sink,
        (_c: Object, cb: (firstDrawFrame: boolean | null) => void): (() => void) | null => {
          onFrame = cb;
          return (): void => {};
        }, (): number | null => 0, (): number => 0, (): number => 0);
      tracker.onAbilityCreated();
      tracker.attachContext('page-1');
      (onFrame as (firstDrawFrame: boolean | null) => void)(true); // must not throw
      expect(reached).assertTrue();
    });

    it('noFrameHookBelowApi12', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      expect(systemFrameHooks(11)({} as common.UIAbilityContext, (_f: boolean | null): void => {}, (_at: number): void => {})).assertNull();
    });

    it('api22HooksMeasuredFramesOfTheWindowAlways', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
      (fakes()['resetFakes'] as () => void)();
      const seen: Array<boolean | null> = [];
      const unhook: (() => void) | null = systemFrameHooks(22)(new UIContext(),
        (firstDrawFrame: boolean | null): void => {
          seen.push(firstDrawFrame);
        }, (_at: number): void => {});
      await settle();
      // No view, no foreground, any frequency: a launch's first frame comes first.
      const callbacks: Array<(m: Record<string, Object>) => void> =
        callbacksOf(fakeWindow(), 'frameMetricsMeasured') as Array<(m: Record<string, Object>) => void>;
      expect(callbacks.length).assertEqual(1);
      callbacks[0]({ 'firstDrawFrame': true });
      callbacks[0]({ 'firstDrawFrame': false });
      expect(seen.join(',')).assertEqual('true,false');
      (unhook as () => void)();
      expect(callbacksOf(fakeWindow(), 'frameMetricsMeasured').length).assertEqual(0);
    });

    it('api22PassesOnTheDrawsOfAWindowThatReportsNoFrameMetrics', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
      (fakes()['resetFakes'] as () => void)();
      const frames: Array<boolean | null> = [];
      const draws: number[] = [];
      const unhook: (() => void) | null = systemFrameHooks(22)(new UIContext(),
        (firstDrawFrame: boolean | null): void => {
          frames.push(firstDrawFrame);
        }, (atElapsedMs: number): void => {
          draws.push(atElapsedMs);
        });
      await settle();
      const observer: Record<string, Object> = (UIContext as Object as Record<string, Object>)['observer'] as Record<string, Object>;
      const willDraw: Array<() => void> = callbacksOf(observer, 'willDraw') as Array<() => void>;
      expect(willDraw.length).assertEqual(1);
      willDraw[0]();
      willDraw[0](); // a second draw while the first waits for metrics: still one
      expect(draws.length).assertEqual(0); // not before the metrics had their chance
      await pastDrawWait();
      expect(draws.length).assertEqual(1);
      expect(Number.isFinite(draws[0])).assertTrue();
      expect(frames.length).assertEqual(0); // a draw is not reported as a frame
      // Only the first draw is of use: the draws are no longer listened to.
      expect(callbacksOf(observer, 'willDraw').length).assertEqual(0);
      (unhook as () => void)();
      expect(callbacksOf(observer, 'willDraw').length).assertEqual(0);
      expect(callbacksOf(fakeWindow(), 'frameMetricsMeasured').length).assertEqual(0);
    });

    it('api22PassesOnNoDrawOfAWindowThatReportsFrameMetrics', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
      (fakes()['resetFakes'] as () => void)();
      const frames: Array<boolean | null> = [];
      let draws: number = 0;
      systemFrameHooks(22)(new UIContext(), (firstDrawFrame: boolean | null): void => {
        frames.push(firstDrawFrame);
      }, (_at: number): void => {
        draws += 1;
      });
      await settle();
      const observer: Record<string, Object> = (UIContext as Object as Record<string, Object>)['observer'] as Record<string, Object>;
      const willDraw: () => void = (callbacksOf(observer, 'willDraw') as Array<() => void>)[0];
      const metrics: (m: Record<string, Object>) => void =
        callbacksOf(fakeWindow(), 'frameMetricsMeasured')[0] as (m: Record<string, Object>) => void;
      // The draw comes first, its frame's metrics right after: the frame decides.
      willDraw();
      metrics({ 'firstDrawFrame': true });
      expect(callbacksOf(observer, 'willDraw').length).assertEqual(0); // no longer listened to
      await pastDrawWait();
      willDraw(); // and every later draw of that window
      await pastDrawWait();
      expect(draws).assertEqual(0);
      expect(frames.join(',')).assertEqual('true');
      (fakes()['resetFakes'] as () => void)();
    });

    it('api22LetsNoFailingUnsubscribeIntoTheHost', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
      const failingOff = (): void => {
        throw new Error('401: the window is gone');
      };
      // Metrics arriving stop the draws: the frame still gets through.
      (fakes()['resetFakes'] as () => void)();
      const frames: Array<boolean | null> = [];
      systemFrameHooks(22)(new UIContext(), (firstDrawFrame: boolean | null): void => {
        frames.push(firstDrawFrame);
      }, (_at: number): void => {});
      await settle();
      let observer: Record<string, Object> = (UIContext as Object as Record<string, Object>)['observer'] as Record<string, Object>;
      observer['off'] = failingOff;
      (callbacksOf(fakeWindow(), 'frameMetricsMeasured')[0] as (m: Record<string, Object>) => void)({ 'firstDrawFrame': true });
      expect(frames.join(',')).assertEqual('true');

      // The draw wait ending stops the draws: the draw still gets through.
      (fakes()['resetFakes'] as () => void)();
      const draws: number[] = [];
      const unhook: (() => void) | null = systemFrameHooks(22)(new UIContext(), (_f: boolean | null): void => {},
        (atElapsedMs: number): void => {
          draws.push(atElapsedMs);
        });
      await settle();
      observer = (UIContext as Object as Record<string, Object>)['observer'] as Record<string, Object>;
      observer['off'] = failingOff;
      (callbacksOf(observer, 'willDraw') as Array<() => void>)[0]();
      await pastDrawWait();
      expect(draws.length).assertEqual(1);
      (unhook as () => void)(); // and unhooking afterwards throws nothing either
      (fakes()['resetFakes'] as () => void)();
    });

    it('unhookingCancelsADrawWaitingForMetrics', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
      (fakes()['resetFakes'] as () => void)();
      let draws: number = 0;
      const unhook: (() => void) | null = systemFrameHooks(22)(new UIContext(), (_f: boolean | null): void => {},
        (_at: number): void => {
          draws += 1;
        });
      await settle();
      const observer: Record<string, Object> = (UIContext as Object as Record<string, Object>)['observer'] as Record<string, Object>;
      (callbacksOf(observer, 'willDraw') as Array<() => void>)[0]();
      (unhook as () => void)();
      await pastDrawWait();
      expect(draws).assertEqual(0);
      (fakes()['resetFakes'] as () => void)();
    });

    it('aMalformedFrameReportStaysOutOfTheSystemCallback', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
      (fakes()['resetFakes'] as () => void)();
      const seen: Array<boolean | null> = [];
      systemFrameHooks(22)(new UIContext(), (firstDrawFrame: boolean | null): void => {
        seen.push(firstDrawFrame);
      }, (_at: number): void => {});
      await settle();
      const callback: (m: Record<string, Object>) => void =
        callbacksOf(fakeWindow(), 'frameMetricsMeasured')[0] as (m: Record<string, Object>) => void;
      let threw: boolean = false;
      try {
        callback(null as Object as Record<string, Object>);
      } catch (_e) {
        threw = true;
      }
      expect(threw).assertFalse();
      expect(seen.length).assertEqual(0);
      // Negative control: a well-formed report still counts.
      callback({ 'firstDrawFrame': true });
      expect(seen.join(',')).assertEqual('true');
      (fakes()['resetFakes'] as () => void)();
    });

    it('api12to21HooksEveryWillDrawWhichCannotNameTheFirstFrame', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
      (fakes()['resetFakes'] as () => void)();
      const seen: Array<boolean | null> = [];
      const unhook: (() => void) | null = systemFrameHooks(18)({} as common.UIAbilityContext,
        (firstDrawFrame: boolean | null): void => {
          seen.push(firstDrawFrame);
        }, (_at: number): void => {});
      await settle();
      const observer: Record<string, Object> = (UIContext as Object as Record<string, Object>)['observer'] as Record<string, Object>;
      const callbacks: Array<() => void> = callbacksOf(observer, 'willDraw') as Array<() => void>;
      expect(callbacks.length).assertEqual(1); // no scroll needed
      expect(callbacksOf(observer, 'scrollEvent').length).assertEqual(0);
      callbacks[0]();
      expect(seen.length).assertEqual(1);
      expect(seen[0]).assertNull();
      (unhook as () => void)();
      expect(callbacksOf(observer, 'willDraw').length).assertEqual(0);
    });

    it('aDeviceWithoutFrameMetricsGetsNoHookAndNoThrow', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
      (fakes()['resetFakes'] as () => void)();
      fakeWindow()['failWith'] = 801;
      const unhook: (() => void) | null =
        systemFrameHooks(22)(new UIContext(), (_f: boolean | null): void => {}, (_at: number): void => {});
      await settle();
      (unhook as () => void)(); // nothing hooked: unhooking subscribes nothing off
      expect((fakeWindow()['calls'] as string[]).join(',')).assertEqual('');
      // A window lookup that throws is no hook either, and no throw.
      const findWindow: Object = fakes()['findWindow'];
      fakes()['findWindow'] = (_name: string): Object => {
        throw new Error('1300002');
      };
      try {
        expect(systemFrameHooks(22)(new UIContext(), (_f: boolean | null): void => {}, (_at: number): void => {})).assertNull();
      } finally {
        fakes()['findWindow'] = findWindow;
        (fakes()['resetFakes'] as () => void)();
      }
    });

    it('api22HooksAWindowWhosePageIsLoadedLaterWhenThePageAppears', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
      const late: LatePage = new LatePage();
      const frames: Array<boolean | null> = [];
      const unhook: (() => void) | null = systemFrameHooks(22)(late.ability, (firstDrawFrame: boolean | null): void => {
        frames.push(firstDrawFrame);
      }, (_at: number): void => {});
      await settle();
      expect(callbacksOf(fakeWindow(), 'frameMetricsMeasured').length).assertEqual(0);
      late.pageEvent(); // a page of another window: the main one still has none
      expect(callbacksOf(fakeWindow(), 'frameMetricsMeasured').length).assertEqual(0);
      late.loadContent();
      late.pageEvent();
      // Hooked inside the page event itself: any later may be after the first frame.
      expect(callbacksOf(fakeWindow(), 'frameMetricsMeasured').length).assertEqual(1);
      expect(late.waiting()).assertEqual(0);
      (callbacksOf(fakeWindow(), 'frameMetricsMeasured')[0] as (m: Record<string, Object>) => void)({ 'firstDrawFrame': true });
      expect(frames.join(',')).assertEqual('true');
      (unhook as () => void)();
      expect(callbacksOf(fakeWindow(), 'frameMetricsMeasured').length).assertEqual(0);
      (fakes()['resetFakes'] as () => void)();
    });

    it('api12to21HooksAWindowWhosePageIsLoadedLaterWhenThePageAppears', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
      const late: LatePage = new LatePage();
      const unhook: (() => void) | null = systemFrameHooks(18)(late.ability, (_f: boolean | null): void => {}, (_at: number): void => {});
      await settle();
      const observer: Record<string, Object> = (UIContext as Object as Record<string, Object>)['observer'] as Record<string, Object>;
      expect(callbacksOf(observer, 'willDraw').length).assertEqual(0);
      late.loadContent();
      late.pageEvent();
      expect(callbacksOf(observer, 'willDraw').length).assertEqual(1);
      expect(late.waiting()).assertEqual(0);
      (unhook as () => void)();
      expect(callbacksOf(observer, 'willDraw').length).assertEqual(0);
      (fakes()['resetFakes'] as () => void)();
    });

    it('anyLaterPageEventIsTooLateToHookALaunch', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
      // The window has drawn by then: its next draw would pass for the launch's first.
      const late: Array<(page: LatePage) => void> = [
        (page: LatePage): void => page.pageEvent(uiObserver.RouterPageState.ON_PAGE_SHOW),
        (page: LatePage): void => page.pageEvent(uiObserver.RouterPageState.ON_PAGE_HIDE),
        (page: LatePage): void => page.pageEvent(uiObserver.RouterPageState.ON_BACK_PRESS),
        (page: LatePage): void => page.pageEvent(uiObserver.RouterPageState.ABOUT_TO_APPEAR, 2),
        (page: LatePage): void => page.send(null)
      ];
      for (const event of late) {
        const page: LatePage = new LatePage();
        const unhook: (() => void) | null = systemFrameHooks(18)(page.ability, (_f: boolean | null): void => {}, (_at: number): void => {});
        await settle();
        expect(page.waiting()).assertEqual(1);
        page.loadContent();
        event(page);
        expect(page.waiting()).assertEqual(0);
        page.pageEvent(); // a page that replaces the first one
        const observer: Record<string, Object> = (UIContext as Object as Record<string, Object>)['observer'] as Record<string, Object>;
        expect(callbacksOf(observer, 'willDraw').length).assertEqual(0);
        (unhook as () => void)();
      }
      (fakes()['resetFakes'] as () => void)();
    });

    it('aMainWindowThatHasItsPageIsNotWaitedFor', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
      const page: LatePage = new LatePage();
      page.loadContent(1300002); // the window on top, asked first, has no page: the main one may have drawn
      const unhook: (() => void) | null = systemFrameHooks(22)(page.ability, (_f: boolean | null): void => {}, (_at: number): void => {});
      await settle();
      expect(page.waiting()).assertEqual(0);
      (unhook as () => void)();
      (fakes()['resetFakes'] as () => void)();
    });

    it('unhookingStopsWaitingForThePage', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
      const late: LatePage = new LatePage();
      const unhook: (() => void) | null = systemFrameHooks(22)(late.ability, (_f: boolean | null): void => {}, (_at: number): void => {});
      await settle();
      expect(late.waiting() > 0).assertTrue();
      (unhook as () => void)();
      expect(late.waiting()).assertEqual(0);
      late.loadContent();
      late.pageEvent();
      expect(callbacksOf(fakeWindow(), 'frameMetricsMeasured').length).assertEqual(0);
      (fakes()['resetFakes'] as () => void)();
    });

    it('aDeviceWithoutFrameMetricsIsAskedOnceMoreAtMost', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
      const late: LatePage = new LatePage();
      const unhook: (() => void) | null = systemFrameHooks(22)(late.ability, (_f: boolean | null): void => {}, (_at: number): void => {});
      await settle();
      late.loadContent(801);
      late.pageEvent();
      expect(late.waiting()).assertEqual(0);
      expect(callbacksOf(fakeWindow(), 'frameMetricsMeasured').length).assertEqual(0);
      (unhook as () => void)();
      (fakes()['resetFakes'] as () => void)();
    });

    it('anUnhookBeforeTheWindowIsFoundSubscribesNothing', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
      (fakes()['resetFakes'] as () => void)();
      const unhook: (() => void) | null =
        systemFrameHooks(22)({} as common.UIAbilityContext, (_f: boolean | null): void => {}, (_at: number): void => {});
      (unhook as () => void)();
      await settle();
      expect(callbacksOf(fakeWindow(), 'frameMetricsMeasured').length).assertEqual(0);
      const observer: Record<string, Object> = (UIContext as Object as Record<string, Object>)['observer'] as Record<string, Object>;
      expect(callbacksOf(observer, 'willDraw').length).assertEqual(0);
    });

    it('processAgeIsTheElapsedClockMinusTheProcessStartAndNeverNegative', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const p: Record<string, Object> = process as Object as Record<string, Object>;
      const clock: Record<string, Object | null> = systemDateTime as Object as Record<string, Object | null>;
      // A device 345.006 s after boot, its process started 147 ms ago: uptime()
      // answers 346 (whole seconds, rounded up), which made it 1141 ms.
      clock['elapsedMs'] = 345_006;
      p['uptimeSeconds'] = 346;
      p['startRealtimeMs'] = 344_859;
      expect(systemProcessAgeMs()).assertEqual(147);
      p['startRealtimeMs'] = 345_007;
      expect(systemProcessAgeMs()).assertNull();
      // A phone that slept 18.6 h since boot: the process start is on the clock
      // without deep sleep, so the sleep is not part of the process age.
      p['startRealtimeMs'] = 344_859;
      clock['asleepMs'] = 66_859_885;
      expect(systemProcessAgeMs()).assertEqual(147);
      // Launch durations are on the same clock: a launch start taken as
      // elapsed minus the process age is the process start.
      expect(systemElapsedMs() - (systemProcessAgeMs() as number)).assertEqual(344_859);
      clock['asleepMs'] = 0;
      clock['elapsedMs'] = null;
      p['uptimeSeconds'] = 0;
      p['startRealtimeMs'] = 0;
    });

    it('anUnreadableElapsedClockIsNoReadingNotAThrow', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const clock: Record<string, Object> = systemDateTime as Object as Record<string, Object>;
      const p: Record<string, Object> = process as Object as Record<string, Object>;
      p['startRealtimeMs'] = 1_000;
      clock['failing'] = true;
      try {
        expect(Number.isNaN(systemElapsedMs())).assertTrue();
        expect(systemProcessAgeMs()).assertNull();
      } finally {
        clock['failing'] = false;
        p['startRealtimeMs'] = 0;
      }
    });

    it('theVitalIsAnAndroidShapedAppLaunchOnTheOpenView', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const scope: CapturingScope = new CapturingScope();
      const configuration: RumConfiguration = new RumConfigurationBuilder('app-1').build();
      const monitor: DefaultRumMonitor = raw(new FakeCore(), configuration, scope);
      monitor.addAttribute('tier', 'gold');
      monitor.startView('home', 'Home', { 'view.url': 'pages/Index' });
      const now: number = Date.now();
      monitor.reportAppLaunch(APP_LAUNCH_TTID, StartupType.COLD, now - 700, 700 * MS_NS, now);
      const vitals: Array<Record<string, Object>> = scope.vitals();
      expect(vitals.length).assertEqual(1);
      const e: Record<string, Object> = vitals[0];
      expect(e['date']).assertEqual(now - 700);
      const vital: Record<string, Object> = e['vital'] as Record<string, Object>;
      expect(vital['type']).assertEqual('app_launch');
      expect(vital['name']).assertEqual('time_to_initial_display');
      expect(vital['app_launch_metric']).assertEqual('ttid');
      expect(vital['startup_type']).assertEqual('cold_start');
      expect(vital['duration']).assertEqual(700_000_000);
      expect(/^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$/.test(vital['id'] as string)).assertTrue();
      const view: Record<string, Object> = e['view'] as Record<string, Object>;
      expect(view['name']).assertEqual('Home');
      expect(view['url']).assertEqual('pages/Index');
      expect(typeof view['id']).assertEqual('string');
      const session: Record<string, Object> = e['session'] as Record<string, Object>;
      const homeView: Record<string, Object> = scope.written[0];
      expect(session['id']).assertEqual((homeView['session'] as Record<string, Object>)['id']);
      expect((e['context'] as Record<string, Object>)['tier']).assertEqual('gold');
      const dd: Record<string, Object> = e['_dd'] as Record<string, Object>;
      expect((dd['configuration'] as Record<string, Object>)['session_sample_rate']).assertEqual(100);
      expect(dd['document_version']).assertUndefined();

      monitor.reportAppLaunch(APP_LAUNCH_TTFD, StartupType.COLD, now - 700, 900 * MS_NS, now + 200);
      const full: Record<string, Object> = scope.vitals()[1]['vital'] as Record<string, Object>;
      expect(full['name']).assertEqual('time_to_full_display');
      expect(full['app_launch_metric']).assertEqual('ttfd');
    });

    it('coldOrWarmOncePerSessionHotEveryTimeFullDisplayOnce', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const scope: CapturingScope = new CapturingScope();
      const configuration: RumConfiguration = new RumConfigurationBuilder('app-1').build();
      const monitor: DefaultRumMonitor = raw(new FakeCore(), configuration, scope);
      monitor.startView('home', 'Home');
      const now: number = Date.now();
      monitor.reportAppLaunch(APP_LAUNCH_TTID, StartupType.COLD, now, MS_NS, now);
      monitor.reportAppLaunch(APP_LAUNCH_TTID, StartupType.WARM, now, MS_NS, now);
      monitor.reportAppLaunch(APP_LAUNCH_TTID, StartupType.HOT, now, MS_NS, now);
      monitor.reportAppLaunch(APP_LAUNCH_TTID, StartupType.HOT, now, MS_NS, now);
      monitor.reportAppLaunch(APP_LAUNCH_TTFD, StartupType.COLD, now, MS_NS, now);
      monitor.reportAppLaunch(APP_LAUNCH_TTFD, StartupType.HOT, now, MS_NS, now);
      const seen: string[] = scope.vitals().map((e: Record<string, Object>) => {
        const v: Record<string, Object> = e['vital'] as Record<string, Object>;
        return `${v['app_launch_metric']}:${v['startup_type']}`;
      });
      expect(seen.join(' ')).assertEqual('ttid:cold_start ttid:hot_start ttid:hot_start ttfd:cold_start');

      // A new session may report its own launch again.
      monitor.stopSession();
      monitor.startView('home', 'Home');
      monitor.reportAppLaunch(APP_LAUNCH_TTID, StartupType.WARM, now, MS_NS, Date.now());
      expect(scope.vitals().length).assertEqual(5);
    });

    it('aFullDisplayBeforeTheFirstFrameIsWrittenWithTheTtidAndOnlyWithIt', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const scope: CapturingScope = new CapturingScope();
      const configuration: RumConfiguration = new RumConfigurationBuilder('app-1').build();
      const monitor: DefaultRumMonitor = raw(new FakeCore(), configuration, scope);
      monitor.startView('home', 'Home');
      const now: number = Date.now();
      monitor.reportAppLaunch(APP_LAUNCH_TTID, StartupType.COLD, now - 700, 700 * MS_NS, now, true);
      // The session already reported its launch: neither the TTID nor the TTFD riding on it.
      monitor.reportAppLaunch(APP_LAUNCH_TTID, StartupType.WARM, now, 300 * MS_NS, now, true);
      monitor.reportAppLaunch(APP_LAUNCH_TTFD, StartupType.COLD, now - 700, 900 * MS_NS, now);
      const seen: string[] = scope.vitals().map((e: Record<string, Object>) => {
        const v: Record<string, Object> = e['vital'] as Record<string, Object>;
        return `${v['app_launch_metric']}:${v['startup_type']}:${(v['duration'] as number) / MS_NS}@${e['date']}`;
      });
      expect(seen.join(' ')).assertEqual(`ttid:cold_start:700@${now - 700} ttfd:cold_start:700@${now - 700}`);

      // A new session reports its own launch, with the full display riding on it.
      monitor.stopSession();
      monitor.startView('home', 'Home');
      monitor.reportAppLaunch(APP_LAUNCH_TTID, StartupType.WARM, now, 300 * MS_NS, now, true);
      const metrics: string[] = scope.vitals().slice(2).map(
        (e: Record<string, Object>) => (e['vital'] as Record<string, Object>)['app_launch_metric'] as string);
      expect(metrics.join(' ')).assertEqual('ttid ttfd');
    });

    it('aFullDisplayGoesOnlyWithTheLaunchWhoseInitialDisplayTheSessionReported', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const scope: CapturingScope = new CapturingScope();
      const configuration: RumConfiguration = new RumConfigurationBuilder('app-1').build();
      const monitor: DefaultRumMonitor = raw(new FakeCore(), configuration, scope);
      monitor.startView('home', 'Home');
      const now: number = Date.now();
      monitor.reportAppLaunch(APP_LAUNCH_TTID, StartupType.COLD, now - 5000, 500 * MS_NS, now - 4500);
      // A warm launch later in the same session: its TTID is the session's second, dropped...
      monitor.reportAppLaunch(APP_LAUNCH_TTID, StartupType.WARM, now, 100 * MS_NS, now + 100);
      // ...and its TTFD would pair a 150 ms warm full display with a 500 ms cold initial one.
      monitor.reportAppLaunch(APP_LAUNCH_TTFD, StartupType.WARM, now, 150 * MS_NS, now + 150);
      const seen = (): string => scope.vitals().map((e: Record<string, Object>) => {
        const v: Record<string, Object> = e['vital'] as Record<string, Object>;
        return `${v['app_launch_metric']}:${v['startup_type']}:${(v['duration'] as number) / MS_NS}`;
      }).join(' ');
      expect(seen()).assertEqual('ttid:cold_start:500');
      // The reported launch's own full display is still taken.
      monitor.reportAppLaunch(APP_LAUNCH_TTFD, StartupType.COLD, now - 5000, 900 * MS_NS, now - 4100);
      expect(seen()).assertEqual('ttid:cold_start:500 ttfd:cold_start:900');

      // Negative control: the same warm launch in a session of its own is reported in full.
      monitor.stopSession();
      monitor.startView('home', 'Home');
      monitor.reportAppLaunch(APP_LAUNCH_TTID, StartupType.WARM, now, 100 * MS_NS, now + 100);
      monitor.reportAppLaunch(APP_LAUNCH_TTFD, StartupType.WARM, now, 150 * MS_NS, now + 150);
      expect(seen()).assertEqual('ttid:cold_start:500 ttfd:cold_start:900 ttid:warm_start:100 ttfd:warm_start:150');
    });

    it('aFullDisplayAfterItsSessionEndedIsNotReportedInTheNextOne', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const scope: CapturingScope = new CapturingScope();
      const configuration: RumConfiguration = new RumConfigurationBuilder('app-1').build();
      const monitor: DefaultRumMonitor = raw(new FakeCore(), configuration, scope);
      monitor.startView('home', 'Home');
      const now: number = Date.now();
      monitor.reportAppLaunch(APP_LAUNCH_TTID, StartupType.COLD, now - 700, 700 * MS_NS, now);
      monitor.stopSession();
      monitor.startView('home', 'Home');
      monitor.reportAppLaunch(APP_LAUNCH_TTFD, StartupType.COLD, now - 700, 900 * MS_NS, now + 200);
      const sessions: string[] = scope.vitals().map((e: Record<string, Object>) =>
        `${(e['vital'] as Record<string, Object>)['app_launch_metric']}`);
      expect(sessions.join(' ')).assertEqual('ttid');
    });

    it('stoppingViewTrackingForEveryContextKeepsLaunchTiming', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const b: Bench = new Bench();
      const first: UIContext = new UIContext();
      const second: UIContext = new UIContext();
      RumNavigationTracker.configureLaunch(b.tracker);
      try {
        b.tracker.onAbilityCreated();
        RumNavigationTracker.attach(first);
        b.frame(200, true);
        b.tracker.onBackground();
        b.tracker.onForeground();
        expect(b.live()).assertEqual(1);
        RumNavigationTracker.detach(); // stopViewTracking() without a context
        expect(b.live()).assertEqual(0);
        b.tracker.onBackground();
        RumNavigationTracker.attach(second); // tracking again: launches are timed again
        b.nowMs = 300_000;
        b.tracker.onForeground();
        b.frame(40, false);
        expect(b.report()).assertEqual('ttid:cold_start@99700+500 ttid:hot_start@300000+40');
      } finally {
        RumNavigationTracker.configureLaunch(null);
      }
    });

    it('everyUIContextOfOneAbilityIsTrackedOnce', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      // getUIContext() answers a new object on every call; its host context is the ability's.
      const host: Object = new Object();
      const ofAbility = (): UIContext => {
        const ui: UIContext = new UIContext();
        (ui as Object as Record<string, Object>)['getHostContext'] = (): Object => host;
        return ui;
      };
      const routers = (): number => ((uiObserver as Object as Record<string, Object>)['routerPageUpdate'] as Array<Object>).length;
      const b: Bench = new Bench();
      RumNavigationTracker.configureLaunch(b.tracker);
      RumAutoInstrumentation.configure(new RumConfigurationBuilder('app-1').setTrackNavigation(true).build());
      const routersBefore: number = routers();
      try {
        b.tracker.onForeground();
        b.tracker.onAbilityCreated();
        FlashcatRum.startViewTracking(ofAbility());
        FlashcatRum.startViewTracking(ofAbility()); // the first page again, or another page of the ability
        expect(b.live()).assertEqual(1);
        expect(routers() - routersBefore).assertEqual(1);
        FlashcatRum.stopViewTracking(ofAbility());
        expect(b.live()).assertEqual(0);
        expect(routers() - routersBefore).assertEqual(0);
      } finally {
        FlashcatRum.stopViewTracking();
        RumNavigationTracker.configureLaunch(null);
        RumAutoInstrumentation.reset();
      }
    });

    it('anUnsampledSessionWritesNoLaunchVital', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const scope: CapturingScope = new CapturingScope();
      const configuration: RumConfiguration = new RumConfigurationBuilder('app-1').setSessionSampleRate(0).build();
      const monitor: DefaultRumMonitor = raw(new FakeCore(), configuration, scope);
      monitor.startView('home', 'Home');
      const now: number = Date.now();
      monitor.reportAppLaunch(APP_LAUNCH_TTID, StartupType.COLD, now, MS_NS, now);
      expect(scope.written.length).assertEqual(0);
    });

    it('rumFeedsTheAppLifecycleToTheLaunchTracker', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const core: FakeCore = new FakeCore();
      const configuration: RumConfiguration = new RumConfigurationBuilder('app-1').build();
      const feature: RumFeature = new RumFeature(core, configuration);
      feature.onInitialize();
      const monitor: DefaultRumMonitor = raw(core, configuration, new CapturingScope());
      const b: Bench = new Bench();
      feature.attachMonitor(monitor, null, b.tracker);
      feature.onReceive({ 'type': 'ability_created' });
      b.tracker.attachContext('page-1');
      b.frame(200, true);
      feature.onReceive({ 'type': 'app_background' });
      feature.onReceive({ 'type': 'app_foreground_detected' }); // not a return from the background
      b.frame(10, false);
      feature.onReceive({ 'type': 'app_foreground' });
      b.frame(30, false);
      expect(b.report()).assertEqual('ttid:cold_start@99700+500 ttid:hot_start@100210+30');
      expect(b.live()).assertEqual(0); // nothing awaited after the hot start
      feature.onReceive({ 'type': 'app_background' });
      feature.onReceive({ 'type': 'app_foreground' });
      expect(b.live()).assertEqual(1);
      feature.onStop();
      expect(b.live()).assertEqual(0);
    });

    it('rumHooksEachWindowTheCoreReportsAndLetsItGo', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const core: FakeCore = new FakeCore();
      const configuration: RumConfiguration = new RumConfigurationBuilder('app-1').build();
      const feature: RumFeature = new RumFeature(core, configuration);
      feature.onInitialize();
      const calls: string[] = [];
      const windows: WindowTracking = {
        track: (context: Object): void => {
          calls.push(`track:${context as string}`);
        },
        untrack: (context: Object): void => {
          calls.push(`untrack:${context as string}`);
        },
        untrackAll: (): void => {
          calls.push('untrackAll');
        }
      };
      // Before RUM is attached nothing is hooked: there is nothing to hook into yet.
      feature.onReceive({ 'type': 'window_stage_created', 'context': 'early' });
      feature.attachMonitor(raw(core, configuration, new CapturingScope()), null, null, windows);
      feature.onReceive({ 'type': 'window_stage_created', 'context': 'main' });
      feature.onReceive({ 'type': 'window_stage_created' }); // no context: nothing to hook
      feature.onReceive({ 'type': 'window_stage_destroyed', 'context': 'main' });
      expect(calls.join(',')).assertEqual('track:main,untrack:main');
    });

    it('rumEnabledAfterTheWindowsCameUpHooksThemOnAttach', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const core: FakeCore = new FakeCore();
      core.windows = ['first', 'second'];
      const configuration: RumConfiguration = new RumConfigurationBuilder('app-1').build();
      const feature: RumFeature = new RumFeature(core, configuration);
      feature.onInitialize();
      const tracked: string[] = [];
      const windows: WindowTracking = {
        track: (context: Object): void => {
          tracked.push(context as string);
        },
        untrack: (_context: Object): void => {},
        untrackAll: (): void => {}
      };
      feature.attachMonitor(raw(core, configuration, new CapturingScope()), null, null, windows);
      expect(tracked.join(',')).assertEqual('first,second');
    });

    it('aWindowThatCannotBeHookedCostsOnlyItsOwnFrames', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const core: FakeCore = new FakeCore();
      core.windows = ['gone', 'alive'];
      const configuration: RumConfiguration = new RumConfigurationBuilder('app-1').build();
      const feature: RumFeature = new RumFeature(core, configuration);
      feature.onInitialize();
      const tracked: string[] = [];
      const windows: WindowTracking = {
        track: (context: Object): void => {
          if (context === 'gone') {
            throw new Error('window is gone');
          }
          tracked.push(context as string);
        },
        untrack: (_context: Object): void => {
          throw new Error('window is gone');
        },
        untrackAll: (): void => {}
      };
      feature.attachMonitor(raw(core, configuration, new CapturingScope()), null, null, windows);
      feature.onReceive({ 'type': 'window_stage_created', 'context': 'gone' });
      feature.onReceive({ 'type': 'window_stage_destroyed', 'context': 'alive' });
      feature.onReceive({ 'type': 'window_stage_created', 'context': 'next' });
      expect(tracked.join(',')).assertEqual('alive,next');
    });

    it('stoppingRumLetsEveryWindowGo', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const core: FakeCore = new FakeCore();
      const configuration: RumConfiguration = new RumConfigurationBuilder('app-1').build();
      const feature: RumFeature = new RumFeature(core, configuration);
      feature.onInitialize();
      const calls: string[] = [];
      const windows: WindowTracking = {
        track: (_context: Object): void => {},
        untrack: (_context: Object): void => {},
        untrackAll: (): void => {
          calls.push('untrackAll');
        }
      };
      feature.attachMonitor(raw(core, configuration, new CapturingScope()), null, null, windows);
      feature.onStop();
      feature.onStop(); // a second stop holds nothing to let go of
      feature.onReceive({ 'type': 'window_stage_created', 'context': 'late' });
      expect(calls.join(',')).assertEqual('untrackAll');
    });

    it('rumTellsTheTrackerAboutAnAppFoundInTheForeground', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const core: FakeCore = new FakeCore();
      const configuration: RumConfiguration = new RumConfigurationBuilder('app-1').build();
      const feature: RumFeature = new RumFeature(core, configuration);
      feature.onInitialize();
      const b: Bench = new Bench();
      feature.attachMonitor(raw(core, configuration, new CapturingScope()), null, b.tracker);
      feature.onReceive({ 'type': 'app_foreground_detected' });
      feature.onReceive({ 'type': 'ability_created' }); // created in front of the user
      b.tracker.attachContext('page-2');
      b.frame(200, true);
      expect(b.report()).assertEqual('');
      feature.onStop();
    });

    it('rumEnabledInTheForegroundSeesNoLaunchInAnAbilityOpenedLater', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      // RUM enabled after the core's foreground probe answered (e.g. behind a
      // consent dialog): no foreground message is coming for it.
      const run = (foreground: boolean): string => {
        const core: FakeCore = new FakeCore();
        core.foreground = foreground;
        const configuration: RumConfiguration = new RumConfigurationBuilder('app-1').build();
        const feature: RumFeature = new RumFeature(core, configuration);
        feature.onInitialize();
        const b: Bench = new Bench();
        feature.attachMonitor(raw(core, configuration, new CapturingScope()), null, b.tracker);
        feature.onReceive({ 'type': 'ability_created' }); // a second ability the user opens
        b.tracker.attachContext('page-2');
        b.frame(200, true);
        feature.onStop();
        return b.report();
      };
      expect(run(true)).assertEqual('');
      // Negative control: an app the core has not seen in the foreground launches.
      expect(run(false)).assertEqual('ttid:cold_start@99700+500');
    });

    it('reportAppFullyDisplayedGoesThroughTheTracker', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const scope: CapturingScope = new CapturingScope();
      const configuration: RumConfiguration = new RumConfigurationBuilder('app-1').build();
      const b: Bench = new Bench();
      const monitor: DefaultRumMonitor =
        new DefaultRumMonitor(new FakeCore(), scope, configuration, null, null, null, b.tracker);
      monitor.stopKeepAlive();
      b.tracker.onAbilityCreated();
      b.tracker.attachContext('page-1');
      b.frame(200, true);
      b.nowMs += 300;
      monitor.reportAppFullyDisplayed();
      expect(b.report()).assertEqual('ttid:cold_start@99700+500 ttfd:cold_start@99700+800');
      // Without a tracker it is a logged no-op, never a throw.
      raw(new FakeCore(), configuration, scope).reportAppFullyDisplayed();
    });
  });
}
