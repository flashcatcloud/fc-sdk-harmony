import { describe, expect, it, Level, Size, TestType } from '@ohos/hypium';
import { common, appManager, ApplicationStateChangeCallback, AbilityLifecycleCallback, UIAbility } from '@kit.AbilityKit';
import { process } from '@kit.ArkTS';
import { window } from '@kit.ArkUI';
import { deviceInfo } from '@kit.BasicServicesKit';
import { ConfigurationBuilder } from '../main/ets/config/Configuration';
import { TrackingConsent } from '../main/ets/privacy/TrackingConsent';
import { FlashcatCore } from '../main/ets/internal/FlashcatCore';
import { FeatureEventReceiver, RUM_FEATURE_NAME } from '../main/ets/api/feature/Feature';

let instanceSeq: number = 0;

/** An application context whose state callback the test fires, and whose
 * process probe answers `state` for this process. */
class FakeApp {
  callback: ApplicationStateChangeCallback | null = null;
  abilities: AbilityLifecycleCallback | null = null;
  abilitiesOff: number = 0;
  state: appManager.ProcessState;

  constructor(state: appManager.ProcessState) {
    this.state = state;
  }

  context(): common.Context {
    const ctx: Record<string, Object> = {
      'filesDir': `/tmp/flashcat-foreground-test-${Date.now()}-${instanceSeq++}`,
      'getApplicationContext': (): Record<string, Object> => {
        return {
          'on': (type: string, callback: Object): number => {
            if (type === 'abilityLifecycle') {
              this.abilities = callback as AbilityLifecycleCallback;
              return 7;
            }
            this.callback = callback as ApplicationStateChangeCallback;
            return 0;
          },
          'off': (type: string, id?: number): void => {
            if (type === 'abilityLifecycle' && id === 7) {
              this.abilitiesOff += 1;
            }
          },
          'getRunningProcessInformation': (): Promise<Array<Record<string, Object>>> => {
            const info: Record<string, Object> = { 'pid': process.pid, 'state': this.state };
            return Promise.resolve([info]);
          }
        } as Record<string, Object>;
      }
    };
    return ctx as Object as common.Context;
  }
}

function build(app: FakeApp, received: string[],
  consent: TrackingConsent = TrackingConsent.GRANTED): FlashcatCore {
  const core: FlashcatCore = new FlashcatCore(`fg-${instanceSeq++}`, app.context(),
    new ConfigurationBuilder('token', 'prod').build(), consent, false);
  const receiver: FeatureEventReceiver = {
    onReceive: (event: Record<string, Object>): void => {
      received.push(event['type'] as string);
    }
  };
  core.setEventReceiver(RUM_FEATURE_NAME, receiver);
  core.initialize();
  return core;
}

/** Like `build`, keeping each event RUM receives whole. */
function buildCapturing(app: FakeApp, events: Array<Record<string, Object>>): FlashcatCore {
  const core: FlashcatCore = new FlashcatCore(`fg-${instanceSeq++}`, app.context(),
    new ConfigurationBuilder('token', 'prod').build(), TrackingConsent.GRANTED, false);
  const receiver: FeatureEventReceiver = {
    onReceive: (event: Record<string, Object>): void => {
      events.push(event);
    }
  };
  core.setEventReceiver(RUM_FEATURE_NAME, receiver);
  core.initialize();
  return core;
}

/** The test double of `window` (scripts/unit-node/shims/kit-arkui.js). */
function windowShim(): Record<string, Object> {
  return window as Object as Record<string, Object>;
}

/** The app's window on top belongs to the ability whose context is `context`. */
function hostOfLastWindow(context: Object): void {
  const host: Record<string, Object> = { 'getHostContext': (): Object => context };
  (windowShim()['fake'] as Record<string, Object>)['getUIContext'] = (): Object => host;
}

function resetWindowShim(): void {
  (windowShim()['resetFakes'] as () => void)();
  apiVersion(12);
}

/** The device's API level the core reads (the shim's `deviceInfo`). */
function apiVersion(level: number): void {
  (deviceInfo as Object as Record<string, Object>)['sdkApiVersion'] = level;
}

function settle(): Promise<void> {
  return new Promise<void>((resolve: () => void) => setTimeout(resolve, 5));
}

/** Past the grace an app gets to bring one of its abilities back to the foreground. */
function pastAbilityGrace(): Promise<void> {
  return new Promise<void>((resolve: () => void) => setTimeout(resolve, 600));
}

function count(received: string[], type: string): number {
  return received.filter((t: string) => t === type).length;
}

/** A core known to be in the foreground (the startup probe said so), its ability `main` in front. */
async function inForeground(app: FakeApp, received: string[], main: UIAbility): Promise<FlashcatCore> {
  const core: FlashcatCore = build(app, received);
  await settle();
  (app.abilities as AbilityLifecycleCallback).onAbilityForeground(main);
  received.length = 0;
  return core;
}

export default function appForegroundTests(): void {
  describe('AppForeground', (): void => {
    it('anSdkInitializedInTheForegroundKnowsIt', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
      // Initialized after the app reached the foreground: no callback comes.
      const received: string[] = [];
      const core: FlashcatCore = build(new FakeApp(appManager.ProcessState.STATE_ACTIVE), received);
      expect(core.isAppInForeground()).assertFalse();
      // Not yet answered: unknown, not background.
      expect(core.isAppStateKnown()).assertFalse();
      await settle();
      expect(core.isAppInForeground()).assertTrue();
      expect(core.isAppStateKnown()).assertTrue();
      expect(received.indexOf('app_foreground_detected') !== -1).assertTrue();
      // Not a return from the background: RUM must not refresh its remote
      // configuration for it, so the app_foreground message is not sent.
      expect(received.indexOf('app_foreground')).assertEqual(-1);
      expect(received.indexOf('app_background')).assertEqual(-1);
      core.stop();
    });

    it('aLaunchingProcessIsNeitherForegroundNorBackground', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
      // Initialized in onCreate: the probe sees the process still being created.
      const received: string[] = [];
      const app: FakeApp = new FakeApp(appManager.ProcessState.STATE_CREATE);
      const core: FlashcatCore = build(app, received);
      await settle();
      expect(received.indexOf('app_foreground_detected')).assertEqual(-1);
      expect(received.indexOf('app_background')).assertEqual(-1);
      // Neither said: the state stays unknown until a callback says it.
      expect(core.isAppStateKnown()).assertFalse();
      (app.callback as ApplicationStateChangeCallback).onApplicationForeground();
      expect(core.isAppStateKnown()).assertTrue();
      core.stop();
    });

    it('aBackgroundLaunchIsNotForeground', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
      const received: string[] = [];
      const app: FakeApp = new FakeApp(appManager.ProcessState.STATE_BACKGROUND);
      const core: FlashcatCore = build(app, received);
      await settle();
      expect(core.isAppInForeground()).assertFalse();
      // Said: background, not unknown.
      expect(core.isAppStateKnown()).assertTrue();
      expect(received.indexOf('app_foreground_detected')).assertEqual(-1);
      // Announced like a move to the background: the process can be frozen.
      expect(received.filter((t: string) => t === 'app_background').length).assertEqual(1);

      (app.callback as ApplicationStateChangeCallback).onApplicationForeground();
      expect(core.isAppInForeground()).assertTrue();
      (app.callback as ApplicationStateChangeCallback).onApplicationBackground();
      expect(core.isAppInForeground()).assertFalse();
      expect(received.filter((t: string) => t === 'app_background').length).assertEqual(2);
      core.stop();
    });

    it('aStateCallbackOutranksTheStartupProbe', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
      // The probe answered "foreground" but the app went away before it landed.
      const received: string[] = [];
      const app: FakeApp = new FakeApp(appManager.ProcessState.STATE_FOREGROUND);
      const core: FlashcatCore = build(app, received);
      (app.callback as ApplicationStateChangeCallback).onApplicationBackground();
      await settle();
      expect(core.isAppInForeground()).assertFalse();
      core.stop();
    });

    it('backgroundIsAnnouncedBeforeTheFlushWritesTheViews', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const received: string[] = [];
      const app: FakeApp = new FakeApp(appManager.ProcessState.STATE_BACKGROUND);
      const core: FlashcatCore = build(app, received);
      (app.callback as ApplicationStateChangeCallback).onApplicationForeground();
      received.length = 0;
      (app.callback as ApplicationStateChangeCallback).onApplicationBackground();
      expect(received.join(',')).assertEqual('app_background,keep_alive');
      core.stop();
    });

    it('windowStagesReachRumWithTheirAbilitysContext', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const events: Array<Record<string, Object>> = [];
      const app: FakeApp = new FakeApp(appManager.ProcessState.STATE_BACKGROUND);
      const core: FlashcatCore = buildCapturing(app, events);
      const abilities: AbilityLifecycleCallback = app.abilities as AbilityLifecycleCallback;
      const context: Object = { 'name': 'entry' };
      const ability: UIAbility = { 'context': context } as Record<string, Object> as Object as UIAbility;
      const stage: window.WindowStage = {} as Object as window.WindowStage;
      events.length = 0;
      abilities.onWindowStageCreate(ability, stage);
      abilities.onWindowStageCreate(ability, stage); // the same stage again: one hook
      expect(core.liveWindowContexts().length).assertEqual(1);
      expect(core.liveWindowContexts()[0] === context).assertTrue();
      abilities.onWindowStageDestroy(ability, stage);
      abilities.onAbilityDestroy(ability); // already let go: no second destroy
      expect(events.map((e: Record<string, Object>) => e['type'] as string).join(','))
        .assertEqual('window_stage_created,window_stage_destroyed,ability_destroyed');
      expect(events[0]['context'] === context).assertTrue();
      expect(events[1]['context'] === context).assertTrue();
      expect(core.liveWindowContexts().length).assertEqual(0);
      core.stop();
    });

    it('anAbilityDestroyedWithItsWindowStageStillUpLetsTheWindowGo', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const events: Array<Record<string, Object>> = [];
      const app: FakeApp = new FakeApp(appManager.ProcessState.STATE_BACKGROUND);
      const core: FlashcatCore = buildCapturing(app, events);
      const abilities: AbilityLifecycleCallback = app.abilities as AbilityLifecycleCallback;
      const ability: UIAbility = { 'context': { 'name': 'entry' } as Object } as Record<string, Object> as Object as UIAbility;
      abilities.onWindowStageCreate(ability, {} as Object as window.WindowStage);
      events.length = 0;
      abilities.onAbilityDestroy(ability);
      expect(events.map((e: Record<string, Object>) => e['type'] as string).join(','))
        .assertEqual('window_stage_destroyed,ability_destroyed');
      expect(core.liveWindowContexts().length).assertEqual(0);
      core.stop();
    });

    it('stoppingTheCoreForgetsTheWindows', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const app: FakeApp = new FakeApp(appManager.ProcessState.STATE_BACKGROUND);
      const core: FlashcatCore = buildCapturing(app, []);
      const ability: UIAbility = { 'context': { 'name': 'entry' } as Object } as Record<string, Object> as Object as UIAbility;
      (app.abilities as AbilityLifecycleCallback).onWindowStageCreate(ability, {} as Object as window.WindowStage);
      core.stop();
      expect(core.liveWindowContexts().length).assertEqual(0);
    });

    it('aCoreInitializedAfterTheWindowCameUpFindsIt', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
      const context: Object = { 'name': 'entry' };
      hostOfLastWindow(context);
      apiVersion(14);
      const events: Array<Record<string, Object>> = [];
      const app: FakeApp = new FakeApp(appManager.ProcessState.STATE_FOREGROUND);
      const core: FlashcatCore = buildCapturing(app, events);
      await settle();
      expect(core.liveWindowContexts().length).assertEqual(1);
      expect(core.liveWindowContexts()[0] === context).assertTrue();
      const created: Array<Record<string, Object>> =
        events.filter((e: Record<string, Object>) => e['type'] === 'window_stage_created');
      expect(created.length).assertEqual(1);
      expect(created[0]['context'] === context).assertTrue();
      // The system reporting the same ability's window stage later hooks nothing twice.
      const ability: UIAbility = { 'context': context } as Record<string, Object> as Object as UIAbility;
      (app.abilities as AbilityLifecycleCallback).onWindowStageCreate(ability, {} as Object as window.WindowStage);
      expect(core.liveWindowContexts().length).assertEqual(1);
      core.stop();
      resetWindowShim();
    });

    it('aCoreInitializedBeforeAnyWindowFindsNone', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
      resetWindowShim(); // a window with no ability behind it, as before content is loaded
      const events: Array<Record<string, Object>> = [];
      const core: FlashcatCore = buildCapturing(new FakeApp(appManager.ProcessState.STATE_BACKGROUND), events);
      await settle();
      expect(core.liveWindowContexts().length).assertEqual(0);
      expect(events.some((e: Record<string, Object>) => e['type'] === 'window_stage_created')).assertFalse();
      core.stop();
    });

    it('aCoreOnApi13DoesNotLookForAWindow', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
      hostOfLastWindow({ 'name': 'entry' } as Object);
      apiVersion(13);
      const core: FlashcatCore = buildCapturing(new FakeApp(appManager.ProcessState.STATE_FOREGROUND), []);
      await settle();
      expect(core.liveWindowContexts().length).assertEqual(0);
      core.stop();
      resetWindowShim();
    });

    it('aCoreStoppedBeforeTheLookupAnswersKeepsNoWindow', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
      hostOfLastWindow({ 'name': 'entry' } as Object);
      apiVersion(14);
      const core: FlashcatCore = buildCapturing(new FakeApp(appManager.ProcessState.STATE_FOREGROUND), []);
      core.stop();
      await settle();
      expect(core.liveWindowContexts().length).assertEqual(0);
      resetWindowShim();
    });

    it('abilitiesLeavingTheForegroundPutTheAppInTheBackgroundWhenTheSystemDoesNotSaySo',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        const received: string[] = [];
        const app: FakeApp = new FakeApp(appManager.ProcessState.STATE_FOREGROUND);
        const main: UIAbility = {} as UIAbility;
        const core: FlashcatCore = await inForeground(app, received, main);
        const abilities: AbilityLifecycleCallback = app.abilities as AbilityLifecycleCallback;

        abilities.onAbilityBackground(main);
        // Not at once: another ability of the app may be coming up.
        expect(core.isAppInForeground()).assertTrue();
        await pastAbilityGrace();
        expect(core.isAppInForeground()).assertFalse();
        expect(received.join(',')).assertEqual('app_background,keep_alive');

        received.length = 0;
        abilities.onAbilityForeground(main);
        expect(core.isAppInForeground()).assertTrue();
        expect(received.join(',')).assertEqual('app_foreground');
        core.stop();
      });

    it('anAppMovingBetweenItsAbilitiesStaysInTheForeground',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        const received: string[] = [];
        const app: FakeApp = new FakeApp(appManager.ProcessState.STATE_FOREGROUND);
        const main: UIAbility = {} as UIAbility;
        const core: FlashcatCore = await inForeground(app, received, main);
        const abilities: AbilityLifecycleCallback = app.abilities as AbilityLifecycleCallback;

        abilities.onAbilityBackground(main);
        abilities.onAbilityForeground({} as UIAbility);
        await pastAbilityGrace();
        expect(core.isAppInForeground()).assertTrue();
        expect(received.length).assertEqual(0);
        core.stop();
      });

    it('anAbilityLeavingWhileAnotherStaysInFrontIsNoBackground',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        const received: string[] = [];
        const app: FakeApp = new FakeApp(appManager.ProcessState.STATE_FOREGROUND);
        const main: UIAbility = {} as UIAbility;
        const core: FlashcatCore = await inForeground(app, received, main);
        const abilities: AbilityLifecycleCallback = app.abilities as AbilityLifecycleCallback;
        const second: UIAbility = {} as UIAbility;
        abilities.onAbilityForeground(second);

        abilities.onAbilityDestroy(second);
        await pastAbilityGrace();
        expect(core.isAppInForeground()).assertTrue();
        expect(received.indexOf('app_background')).assertEqual(-1);
        core.stop();
      });

    it('anSdkStartedAfterItsAbilityCameUpFollowsItFromItsNextForeground',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        // Initialized after the app's ability came up (behind a consent dialog, say).
        const received: string[] = [];
        const app: FakeApp = new FakeApp(appManager.ProcessState.STATE_FOREGROUND);
        const core: FlashcatCore = build(app, received);
        await settle();
        received.length = 0;
        const main: UIAbility = {} as UIAbility;
        const abilities: AbilityLifecycleCallback = app.abilities as AbilityLifecycleCallback;

        // Never seen in front, so not known to be the only one: its background says nothing.
        abilities.onAbilityBackground(main);
        await pastAbilityGrace();
        expect(core.isAppInForeground()).assertTrue();
        expect(received.length).assertEqual(0);

        // Seen from its next foreground on.
        abilities.onAbilityForeground(main);
        abilities.onAbilityBackground(main);
        await pastAbilityGrace();
        expect(core.isAppInForeground()).assertFalse();
        expect(received.join(',')).assertEqual('app_background,keep_alive');
        core.stop();
      });

    it('twoAbilitiesInFrontBeforeTheSdkStartedOneLeavingIsNoBackground',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        const received: string[] = [];
        const app: FakeApp = new FakeApp(appManager.ProcessState.STATE_FOREGROUND);
        const core: FlashcatCore = build(app, received);
        await settle();

        (app.abilities as AbilityLifecycleCallback).onAbilityBackground({} as UIAbility);
        await pastAbilityGrace();
        expect(core.isAppInForeground()).assertTrue();
        expect(received.indexOf('app_background')).assertEqual(-1);
        core.stop();
      });

    it('anAbilityNeverSeenInFrontLeavingIsNoBackgroundWhileASeenOneIsInFront',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        const received: string[] = [];
        const app: FakeApp = new FakeApp(appManager.ProcessState.STATE_FOREGROUND);
        const core: FlashcatCore = await inForeground(app, received, {} as UIAbility);

        (app.abilities as AbilityLifecycleCallback).onAbilityBackground({} as UIAbility);
        await pastAbilityGrace();
        expect(core.isAppInForeground()).assertTrue();
        expect(received.indexOf('app_background')).assertEqual(-1);
        core.stop();
      });

    it('aLateStateCallbackDoesNotFlushTheBackgroundAgain',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        const received: string[] = [];
        const app: FakeApp = new FakeApp(appManager.ProcessState.STATE_FOREGROUND);
        const main: UIAbility = {} as UIAbility;
        const core: FlashcatCore = await inForeground(app, received, main);
        (app.abilities as AbilityLifecycleCallback).onAbilityBackground(main);
        await pastAbilityGrace();
        (app.callback as ApplicationStateChangeCallback).onApplicationBackground();
        expect(received.join(',')).assertEqual('app_background,keep_alive');
        core.stop();
      });

    it('aLaunchTheSystemDoesNotReportIsTakenFromAnAbilityStayingInFront',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        // Still being created when asked, and no state callback comes.
        const received: string[] = [];
        const app: FakeApp = new FakeApp(appManager.ProcessState.STATE_CREATE);
        const core: FlashcatCore = build(app, received);
        await settle();
        const abilities: AbilityLifecycleCallback = app.abilities as AbilityLifecycleCallback;
        const main: UIAbility = {} as UIAbility;

        abilities.onAbilityForeground(main);
        expect(core.isAppStateKnown()).assertFalse();
        await pastAbilityGrace();
        expect(core.isAppInForeground()).assertTrue();
        // A launch, not a return from the background.
        expect(count(received, 'app_foreground_detected')).assertEqual(1);
        expect(received.indexOf('app_foreground')).assertEqual(-1);

        abilities.onAbilityBackground(main);
        await pastAbilityGrace();
        expect(core.isAppInForeground()).assertFalse();
        expect(count(received, 'app_background')).assertEqual(1);
        core.stop();
      });

    it('aLaunchTheSystemReportsIsNotTakenFromTheAbilities',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        const received: string[] = [];
        const app: FakeApp = new FakeApp(appManager.ProcessState.STATE_CREATE);
        const core: FlashcatCore = build(app, received);
        await settle();

        (app.abilities as AbilityLifecycleCallback).onAbilityForeground({} as UIAbility);
        (app.callback as ApplicationStateChangeCallback).onApplicationForeground();
        await pastAbilityGrace();
        expect(count(received, 'app_foreground')).assertEqual(1);
        expect(received.indexOf('app_foreground_detected')).assertEqual(-1);
        core.stop();
      });

    it('theStartupProbeDoesNotOverrideAnAbilitySeenSinceItWasAsked',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        // Asked in the foreground; the user left before the answer landed.
        const received: string[] = [];
        const app: FakeApp = new FakeApp(appManager.ProcessState.STATE_FOREGROUND);
        const core: FlashcatCore = build(app, received);
        const abilities: AbilityLifecycleCallback = app.abilities as AbilityLifecycleCallback;
        const main: UIAbility = {} as UIAbility;
        abilities.onAbilityForeground(main);
        abilities.onAbilityBackground(main);
        await pastAbilityGrace();
        expect(core.isAppInForeground()).assertFalse();
        expect(received.indexOf('app_foreground_detected')).assertEqual(-1);
        core.stop();

        // Asked in the background; an ability came to the front before the answer.
        const received2: string[] = [];
        const app2: FakeApp = new FakeApp(appManager.ProcessState.STATE_BACKGROUND);
        const core2: FlashcatCore = build(app2, received2);
        (app2.abilities as AbilityLifecycleCallback).onAbilityForeground({} as UIAbility);
        await pastAbilityGrace();
        expect(core2.isAppInForeground()).assertTrue();
        expect(received2.indexOf('app_background')).assertEqual(-1);
        core2.stop();
      });

    it('theStartupProbeDoesNotOverrideAnAbilityInFrontBeforeTheSdkLeaving',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        // Initialized with the ability already in front; it left before the probe answered.
        const received: string[] = [];
        const app: FakeApp = new FakeApp(appManager.ProcessState.STATE_FOREGROUND);
        const core: FlashcatCore = build(app, received);
        (app.abilities as AbilityLifecycleCallback).onAbilityBackground({} as UIAbility);
        await settle();
        expect(core.isAppInForeground()).assertFalse();
        expect(received.indexOf('app_foreground_detected')).assertEqual(-1);
        core.stop();
      });

    it('fromApi14OnTheAbilitiesDoNotDecideTheAppState',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        apiVersion(14);
        const received: string[] = [];
        const app: FakeApp = new FakeApp(appManager.ProcessState.STATE_FOREGROUND);
        const main: UIAbility = {} as UIAbility;
        const core: FlashcatCore = await inForeground(app, received, main);
        (app.abilities as AbilityLifecycleCallback).onAbilityBackground(main);
        await pastAbilityGrace();
        expect(core.isAppInForeground()).assertTrue();
        expect(received.indexOf('app_background')).assertEqual(-1);
        // The system's own report still decides.
        (app.callback as ApplicationStateChangeCallback).onApplicationBackground();
        expect(core.isAppInForeground()).assertFalse();
        core.stop();
        apiVersion(12);
      });

    it('fromApi14OnEveryStateReportIsAnnounced',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        apiVersion(14);
        // Found in the foreground by the probe, then reported by the system: both reach RUM.
        const received: string[] = [];
        const app: FakeApp = new FakeApp(appManager.ProcessState.STATE_FOREGROUND);
        const core: FlashcatCore = build(app, received);
        await settle();
        const state: ApplicationStateChangeCallback = app.callback as ApplicationStateChangeCallback;
        state.onApplicationForeground();
        expect(count(received, 'app_foreground_detected')).assertEqual(1);
        expect(count(received, 'app_foreground')).assertEqual(1);
        // Each background report flushes.
        state.onApplicationBackground();
        state.onApplicationBackground();
        expect(count(received, 'app_background')).assertEqual(2);
        expect(count(received, 'keep_alive')).assertEqual(2);
        core.stop();
        apiVersion(12);
      });

    it('theStateCallbackAndTheAbilitiesAnnounceEachChangeOnce',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        const received: string[] = [];
        const app: FakeApp = new FakeApp(appManager.ProcessState.STATE_FOREGROUND);
        const main: UIAbility = {} as UIAbility;
        const core: FlashcatCore = await inForeground(app, received, main);
        const abilities: AbilityLifecycleCallback = app.abilities as AbilityLifecycleCallback;
        const state: ApplicationStateChangeCallback = app.callback as ApplicationStateChangeCallback;

        // A system that reports both: the ability first, the application's state after.
        abilities.onAbilityBackground(main);
        state.onApplicationBackground();
        await pastAbilityGrace();
        expect(count(received, 'app_background')).assertEqual(1);
        expect(count(received, 'keep_alive')).assertEqual(1);

        // And the other way round on the way back.
        state.onApplicationForeground();
        abilities.onAbilityForeground(main);
        expect(count(received, 'app_foreground')).assertEqual(1);
        expect(core.isAppInForeground()).assertTrue();
        core.stop();
      });

    it('anAbilityThatDoesNotStayInFrontDecidesNothingDuringTheLaunch',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        // Still being created: the probe says neither, so the state is unknown.
        const received: string[] = [];
        const app: FakeApp = new FakeApp(appManager.ProcessState.STATE_CREATE);
        const core: FlashcatCore = build(app, received);
        await settle();
        const abilities: AbilityLifecycleCallback = app.abilities as AbilityLifecycleCallback;
        const main: UIAbility = {} as UIAbility;

        // A launch is no return from the background: no app_foreground for it.
        abilities.onAbilityForeground(main);
        expect(core.isAppStateKnown()).assertFalse();
        abilities.onAbilityBackground(main);
        await pastAbilityGrace();
        expect(core.isAppStateKnown()).assertFalse();
        expect(received.indexOf('app_foreground')).assertEqual(-1);
        expect(received.indexOf('app_background')).assertEqual(-1);
        core.stop();
      });

    it('aStoppedCoreDoesNotGoToTheBackgroundAfterItsAbilitiesLeft',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        const received: string[] = [];
        const app: FakeApp = new FakeApp(appManager.ProcessState.STATE_FOREGROUND);
        const main: UIAbility = {} as UIAbility;
        const core: FlashcatCore = await inForeground(app, received, main);

        (app.abilities as AbilityLifecycleCallback).onAbilityBackground(main);
        core.stop();
        await pastAbilityGrace();
        expect(received.indexOf('app_background')).assertEqual(-1);
      });

    it('abilityCreationAndDestructionReachRum', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const received: string[] = [];
      const app: FakeApp = new FakeApp(appManager.ProcessState.STATE_BACKGROUND);
      const core: FlashcatCore = build(app, received);
      const abilities: AbilityLifecycleCallback = app.abilities as AbilityLifecycleCallback;
      received.length = 0;
      abilities.onAbilityCreate({} as UIAbility);
      abilities.onAbilityForeground({} as UIAbility);
      abilities.onAbilityDestroy({} as UIAbility);
      expect(received.join(',')).assertEqual('ability_created,ability_destroyed');
      core.stop();
      expect(app.abilitiesOff).assertEqual(1);
    });

    it('userAndConsentChangesAreAnnouncedToRum', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const received: string[] = [];
      const core: FlashcatCore =
        build(new FakeApp(appManager.ProcessState.STATE_CREATE), received, TrackingConsent.PENDING);
      core.setUserInfo({ id: 'u1' });
      core.clearUserInfo();
      expect(received.filter((t: string) => t === 'user_changed').length).assertEqual(2);
      core.setTrackingConsent(TrackingConsent.GRANTED);
      expect(received.indexOf('consent_granted') !== -1).assertTrue();
      core.stop();
    });

    it('rumDrainsItsQueueBeforeTheUserOrTheConsentChanges', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const received: string[] = [];
      const core: FlashcatCore =
        build(new FakeApp(appManager.ProcessState.STATE_CREATE), received, TrackingConsent.PENDING);
      received.length = 0;
      core.setUserInfo({ id: 'u1' });
      core.clearUserInfo();
      expect(received.join(',')).assertEqual('drain_pending,user_changed,drain_pending,user_changed');
      received.length = 0;
      core.setTrackingConsent(TrackingConsent.PENDING);
      expect(received.length).assertEqual(0);
      core.setTrackingConsent(TrackingConsent.GRANTED);
      expect(received[0]).assertEqual('drain_pending');
      expect(received.indexOf('consent_granted') > 0).assertTrue();
      core.stop();
    });
  });
}
