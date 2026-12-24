import { describe, expect, it, Level, Size, TestType } from '@ohos/hypium';
import { common } from '@kit.AbilityKit';
import { FrameNode, uiObserver } from '@kit.ArkUI';
import {
  FlashcatContext, FeatureScope, EventWriter, SdkCore, TrackingConsent,
  Feature, FeatureEventReceiver, UserInfo, IntakeTarget
} from '@flashcatcloud/core';
import { DefaultRumMonitor } from '../main/ets/internal/monitor/DefaultRumMonitor';
import { RumAutoInstrumentation } from '../main/ets/internal/RumAutoInstrumentation';
import { RumFeature } from '../main/ets/internal/RumFeature';
import { RumTapTracker } from '../main/ets/internal/RumTapTracker';
import { tapTargetName } from '../main/ets/internal/TapTargetName';
import { FlashcatRum } from '../main/ets/FlashcatRum';
import { RumConfigurationBuilder } from '../main/ets/RumConfiguration';
import { GlobalRumMonitor } from '../main/ets/RumMonitor';
import { RumActionType, RumErrorSource } from '../main/ets/RumTypes';

const AFTER_HOLD_MS: number = 560;

type Click = (event: Object, node?: Object) => void;

function testContext(): FlashcatContext {
  return {
    env: 'prod', variant: '', service: 'svc', version: '1.0.0', bundleId: 'com.example.demo',
    source: 'harmony', sdkVersion: '0.10.0',
    device: {
      brand: 'HUAWEI', model: 'Pura', osName: 'HarmonyOS', osVersion: 'NEXT', apiVersion: 22, deviceType: 'phone'
    },
    user: {}, anonymousId: 'anon-device-1', network: { status: 'connected', interfaces: ['wifi'] },
    featureContext: {}
  };
}

class RecordingScope implements FeatureScope {
  readonly written: Array<Record<string, Object>> = [];

  withWriteContext(callback: (context: FlashcatContext, writer: EventWriter) => void): void {
    const sink: Array<Record<string, Object>> = this.written;
    callback(testContext(), {
      write: (event: Record<string, Object>, _forceFlush?: boolean): boolean => {
        sink.push(event);
        return true;
      }
    });
  }

  sendEvent(_event: Record<string, Object>): void {}

  /** `name@view` of every action, in the order written. */
  taps(): string {
    return this.written.filter((e: Record<string, Object>) => e['type'] === 'action')
      .map((e: Record<string, Object>) => {
        const target: Record<string, Object> = (e['action'] as Record<string, Object>)['target'] as Record<string, Object>;
        return `${target['name'] as string}@${(e['view'] as Record<string, Object>)['name'] as string}`;
      }).join(',');
  }

  types(): string {
    return this.written.map((e: Record<string, Object>) => e['type'] as string)
      .filter((t: string) => t !== 'view').join(',');
  }
}

class FakeCore implements SdkCore {
  readonly name: string = 'test';
  scope: FeatureScope | null = null;
  readonly rumScope: RecordingScope = new RecordingScope();
  windows: Array<Object> = [];

  feature: Feature | null = null;

  registerFeature(feature: Feature): void {
    this.feature = feature;
    this.scope = this.rumScope;
  }
  getFeature(featureName: string): FeatureScope | null {
    return featureName === 'rum' ? this.scope : null;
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
  isAppInForeground(): boolean {
    return true;
  }
  isAppStateKnown(): boolean {
    return true;
  }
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

/** A component as FrameNode shows it. */
class FakeNode {
  private readonly type: string;
  private readonly id: string;
  private readonly attrs: Record<string, Object>;
  private readonly children: FakeNode[];
  reads: number = 0;
  parentType: string = 'Row';

  constructor(type: string, id: string = '', attrs: Record<string, Object> = {}, children: FakeNode[] = []) {
    this.type = type;
    this.id = id;
    this.attrs = attrs;
    this.children = children;
  }

  getId(): string {
    return this.id;
  }
  getNodeType(): string {
    return this.type;
  }
  getInspectorInfo(): Object {
    this.reads += 1;
    return { '$attrs': this.attrs } as Record<string, Object>;
  }
  getParent(): FakeNode | null {
    return new FakeNode(this.parentType);
  }
  getChildrenCount(): number {
    return this.children.length;
  }
  getChild(index: number): FakeNode | null {
    return this.children[index] ?? null;
  }
}

function nameOf(node: FakeNode): string {
  return tapTargetName(node as Object as FrameNode);
}

function text(content: string): FakeNode {
  return new FakeNode('Text', '', { 'content': content } as Record<string, Object>);
}

/** A window: the page tree it shows has its own click listeners, and there is none before it loads. */
class FakeWindow {
  clicks: Click[] = [];
  private loaded: boolean;

  constructor(loaded: boolean = true) {
    this.loaded = loaded;
  }

  /** loadContent: a new page tree, without the listeners of the one before. */
  load(): void {
    this.loaded = true;
    this.clicks = [];
  }

  getUIContext(): Object {
    if (!this.loaded) {
      throw new Error('no page');
    }
    const observer: Record<string, Object> = {
      'on': (_type: string, c: Click): void => {
        this.clicks.push(c);
      },
      'off': (_type: string, c: Click): void => {
        this.clicks = this.clicks.filter((x: Click) => x !== c);
      }
    };
    return { 'getUIObserver': (): Object => observer } as Record<string, Object>;
  }

  tap(node?: FakeNode): void {
    this.clicks.slice().forEach((c: Click) => c({} as Object, node));
  }
}

function abilityWith(main: FakeWindow, subs: FakeWindow[] = []): Object {
  return {
    'windowStage': {
      'getMainWindowSync': (): Object => main,
      'getSubWindow': (): Promise<Object> => Promise.resolve(subs)
    } as Record<string, Object>
  } as Record<string, Object>;
}

function pageShown(): void {
  const listeners: Array<(info: Object) => void> =
    (uiObserver as Object as Record<string, Object>)['routerPageUpdate'] as Array<(info: Object) => void>;
  listeners.slice().forEach((c: (info: Object) => void) =>
    c({ 'state': uiObserver.RouterPageState.ON_PAGE_SHOW, 'index': 1, 'path': 'pages/Index', 'name': '', 'pageId': '1' } as Record<string, Object>));
}

function wait(ms: number): Promise<void> {
  return new Promise<void>((resolve: () => void): void => {
    setTimeout(resolve, ms);
  });
}

function monitorOn(scope: RecordingScope): DefaultRumMonitor {
  const monitor: DefaultRumMonitor =
    new DefaultRumMonitor(new FakeCore(), scope, new RumConfigurationBuilder('app-1').build());
  monitor.startView('home', 'Home');
  return monitor;
}

export default function tapTrackingTests(): void {
  describe('TapTargetName', (): void => {
    it('idThenCaptionThenType', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const label: Record<string, Object> = { 'label': 'Pay now' };
      expect(nameOf(new FakeNode('Button', 'pay_button', label))).assertEqual('pay_button');
      expect(nameOf(new FakeNode('Button', '', label))).assertEqual('Pay now');
      expect(nameOf(new FakeNode('MenuItem', '', label))).assertEqual('Pay now');
      expect(nameOf(new FakeNode('Image'))).assertEqual('Image');
      expect(tapTargetName(undefined)).assertEqual('unknown_target');
    });

    it('tabIsNamedAfterItsCaption', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const tab: FakeNode =
        new FakeNode('Column', '', { 'label': 'Home' } as Record<string, Object>, [new FakeNode('Image'), text('Home')]);
      expect(nameOf(tab)).assertEqual('Column');
      tab.parentType = 'TabBar';
      expect(nameOf(tab)).assertEqual('Home');
    });

    it('systemIdsAreNoNames', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      expect(nameOf(new FakeNode('BackButton', '__NavdestinationField__BackButton__Back__'))).assertEqual('BackButton');
    });

    it('buttonWrappingOneTextIsNamedAfterIt', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      expect(nameOf(new FakeNode('Button', '', {}, [text('OK')]))).assertEqual('OK');
      expect(nameOf(new FakeNode('Button', '', {}, [new FakeNode('Row', '', {}, [text('OK')])]))).assertEqual('OK');
    });

    it('contentOnScreenIsNotRead', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      expect(nameOf(text('13800000000'))).assertEqual('Text');
      expect(nameOf(new FakeNode('ListItem', '', {}, [text('Jane Doe')]))).assertEqual('ListItem');
      // A button laid out as a card carries content, not a caption.
      expect(nameOf(new FakeNode('Button', '', {}, [new FakeNode('Image'), text('Jane Doe')]))).assertEqual('Button');
      const input: FakeNode = new FakeNode('TextInput', '', { 'text': 'secret', 'label': 'secret', 'content': 'secret' });
      expect(nameOf(input)).assertEqual('TextInput');
      expect(input.reads).assertEqual(0);
    });
  });

  describe('HeldTap', (): void => {
    it('reportedOnceWhenTheAppReportsNothing', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
      const scope: RecordingScope = new RecordingScope();
      const monitor: DefaultRumMonitor = monitorOn(scope);
      const beforeMs: number = Date.now();
      monitor.holdTap('Button');
      const afterMs: number = Date.now();
      expect(scope.taps()).assertEqual('');
      await wait(AFTER_HOLD_MS);
      expect(scope.taps()).assertEqual('Button@Home');
      // It is dated when it happened, not when it was sent.
      const date: number = scope.written.filter((e: Record<string, Object>) => e['type'] === 'action')[0]['date'] as number;
      expect(date >= beforeMs && date <= afterMs).assertTrue();
      monitor.stopKeepAlive();
    });

    it('replacedByTheAppsOwnTap', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
      const scope: RecordingScope = new RecordingScope();
      const monitor: DefaultRumMonitor = monitorOn(scope);
      monitor.holdTap('Button');
      monitor.addAction(RumActionType.TAP, 'checkout');
      await wait(AFTER_HOLD_MS);
      expect(scope.taps()).assertEqual('checkout@Home');
      // An action that is no tap leaves it alone.
      monitor.holdTap('Button');
      monitor.addAction(RumActionType.CUSTOM, 'custom');
      await wait(AFTER_HOLD_MS);
      expect(scope.taps()).assertEqual('checkout@Home,custom@Home,Button@Home');
      monitor.stopKeepAlive();
    });

    it('stillReplacedAfterAskingForTheSession', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
      const scope: RecordingScope = new RecordingScope();
      const monitor: DefaultRumMonitor = monitorOn(scope);
      monitor.holdTap('Button');
      monitor.getCurrentSessionId((_id: string | undefined): void => {});
      monitor.isWithholding();
      monitor.addAction(RumActionType.TAP, 'login');
      await wait(AFTER_HOLD_MS);
      expect(scope.taps()).assertEqual('login@Home');
      monitor.stopKeepAlive();
    });

    it('replacedByATimedTap', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
      const scope: RecordingScope = new RecordingScope();
      const monitor: DefaultRumMonitor = monitorOn(scope);
      monitor.holdTap('Button');
      monitor.startAction(RumActionType.TAP, 'pay');
      await wait(AFTER_HOLD_MS);
      monitor.stopAction(RumActionType.TAP, 'pay');
      expect(scope.taps()).assertEqual('pay@Home');
      monitor.stopKeepAlive();
    });

    it('stillReplacedOnceTabsHaveSlidOver', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
      const scope: RecordingScope = new RecordingScope();
      const monitor: DefaultRumMonitor = monitorOn(scope);
      monitor.holdTap('Home');
      await wait(400);
      monitor.addAction(RumActionType.TAP, 'tab_home');
      await wait(AFTER_HOLD_MS);
      expect(scope.taps()).assertEqual('tab_home@Home');
      monitor.stopKeepAlive();
    });

    it('quickTapsAreAllReported', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
      const scope: RecordingScope = new RecordingScope();
      const monitor: DefaultRumMonitor = monitorOn(scope);
      monitor.holdTap('a');
      monitor.holdTap('b');
      monitor.holdTap('c');
      await wait(AFTER_HOLD_MS);
      expect(scope.taps()).assertEqual('a@Home,b@Home,c@Home');
      monitor.stopKeepAlive();
    });

    it('staysOnTheViewItWasMadeOn', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
      const scope: RecordingScope = new RecordingScope();
      const monitor: DefaultRumMonitor = monitorOn(scope);
      monitor.holdTap('open');
      monitor.startView('detail', 'Detail');
      monitor.holdTap('back');
      monitor.stopView('detail');
      await wait(AFTER_HOLD_MS);
      expect(scope.taps()).assertEqual('open@Home,back@Detail');
      monitor.stopKeepAlive();
    });

    it('sentBeforeAnErrorOrAFlush', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
      const scope: RecordingScope = new RecordingScope();
      const monitor: DefaultRumMonitor = monitorOn(scope);
      monitor.holdTap('crashes');
      monitor.addError('boom', RumErrorSource.SOURCE);
      expect(scope.types()).assertEqual('action,error');
      monitor.holdTap('leaves');
      monitor.keepAlive();
      expect(scope.taps()).assertEqual('crashes@Home,leaves@Home');
      monitor.holdTap('stops');
      monitor.stopKeepAlive();
      expect(scope.taps()).assertEqual('crashes@Home,leaves@Home,stops@Home');
      await wait(AFTER_HOLD_MS);
      expect(scope.taps()).assertEqual('crashes@Home,leaves@Home,stops@Home');
    });
  });

  describe('RumTapTracker', (): void => {
    it('oneListenerPerWindowHoweverManyPagesAreShown', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
      const names: string[] = [];
      const tracker: RumTapTracker = new RumTapTracker((name: string): void => { names.push(name); });
      const main: FakeWindow = new FakeWindow();
      const subs: FakeWindow[] = [];
      const ability: Object = abilityWith(main, subs);
      const appClick: Click = (): void => {};
      main.clicks.push(appClick);
      tracker.attach(ability);
      tracker.attach(ability);
      const sub: FakeWindow = new FakeWindow();
      subs.push(sub);
      pageShown();
      pageShown();
      await wait(0);
      expect(main.clicks.length).assertEqual(2);
      expect(sub.clicks.length).assertEqual(1);
      main.tap(new FakeNode('Button', 'main'));
      sub.tap(new FakeNode('Button', 'sub'));
      expect(names.join(',')).assertEqual('main,sub');

      tracker.detach(ability);
      await wait(0);
      pageShown();
      await wait(0);
      expect(main.clicks.length === 1 && main.clicks[0] === appClick).assertTrue();
      expect(sub.clicks.length).assertEqual(0);
    });

    it('pageLoadedLateOrAgainIsListenedTo', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
      const names: string[] = [];
      const tracker: RumTapTracker = new RumTapTracker((name: string): void => { names.push(name); });
      const main: FakeWindow = new FakeWindow(false);
      tracker.attach(abilityWith(main));
      expect(main.clicks.length).assertEqual(0);
      main.load();
      pageShown();
      main.tap(new FakeNode('Button', 'first'));
      main.load();
      pageShown();
      main.tap(new FakeNode('Button', 'second'));
      expect(names.join(',')).assertEqual('first,second');
      tracker.detachAll();
      await wait(0);
      expect(main.clicks.length).assertEqual(0);
    });

    it('letGoBeforeTheSubWindowsAreHandedOver', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
      const tracker: RumTapTracker = new RumTapTracker((_name: string): void => {});
      const main: FakeWindow = new FakeWindow();
      const sub: FakeWindow = new FakeWindow();
      let delayMs: number = 20; // the first answer comes after the second
      const ability: Object = {
        'windowStage': {
          'getMainWindowSync': (): Object => main,
          'getSubWindow': async (): Promise<Object> => {
            const mine: number = delayMs;
            delayMs = 0;
            await wait(mine);
            return [sub];
          }
        } as Record<string, Object>
      } as Record<string, Object>;
      tracker.attach(ability);
      tracker.detach(ability);
      await wait(40);
      expect(sub.clicks.length).assertEqual(0);
    });

    it('nothingIsThrownIntoTheHost', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const tracker: RumTapTracker = new RumTapTracker((_name: string): void => {
        throw new Error('sdk bug');
      });
      const main: FakeWindow = new FakeWindow();
      tracker.attach(abilityWith(main));
      main.tap(new FakeNode('Button', 'pay'));
      tracker.attach({} as Object); // a context without windows
      tracker.detachAll();
    });
  });

  describe('AutoTapEndToEnd', (): void => {
    it('onlyWithTrackUserInteractions', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
      const results: string[] = [];
      for (const enabled of [false, true]) {
        const core: FakeCore = new FakeCore();
        const main: FakeWindow = new FakeWindow();
        core.windows = [abilityWith(main)];
        FlashcatRum.enable(new RumConfigurationBuilder('app-1').setTrackUserInteractions(enabled).build(), core);
        GlobalRumMonitor.get().startView('home', 'Home');
        const listeners: number = main.clicks.length;
        main.tap(new FakeNode('Button', 'auto'));
        await wait(AFTER_HOLD_MS);
        main.tap(new FakeNode('Button', 'auto'));
        FlashcatRum.trackTap('named');
        await wait(AFTER_HOLD_MS);
        results.push(`${listeners}:${core.rumScope.taps()}`);
        (GlobalRumMonitor.get() as DefaultRumMonitor).stopKeepAlive();
        (core.feature as RumFeature).onStop();
        results.push(`${main.clicks.length}`);
        FlashcatRum.startViewTracking(core.windows[0] as common.UIAbilityContext); // after stop: nothing
        results.push(`${main.clicks.length}`);
        FlashcatRum.stopViewTracking();
        GlobalRumMonitor.reset();
        RumAutoInstrumentation.reset();
      }
      expect(results.join(' ')).assertEqual('0: 0 0 1:auto@Home,named@Home 0 0');
    });
  });
}
