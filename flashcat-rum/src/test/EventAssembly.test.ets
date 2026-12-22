import { describe, expect, it, Level, Size, TestType } from '@ohos/hypium';
import { common } from '@kit.AbilityKit';
import { commonEventManager, power } from '@kit.BasicServicesKit';
import { i18n } from '@kit.LocalizationKit';
import { connection } from '@kit.NetworkKit';
import {
  ConfigurationBuilder, EventWriter, Flashcat, FlashcatContext, FeatureScope, SdkCore, SESSION_REPLAY_FEATURE_NAME,
  TrackingConsent
} from '@flashcatcloud/core';
import { RumConfiguration, RumConfigurationBuilder } from '../main/ets/RumConfiguration';
import { DefaultRumMonitor } from '../main/ets/internal/monitor/DefaultRumMonitor';
import { RumEventMapperHolder } from '../main/ets/internal/RumEventMapperHolder';
import { RumFeature } from '../main/ets/internal/RumFeature';
import {
  FeatureOperationFailureReason, RumActionType, RumErrorSource, RumResourceKind, RumResourceMethod
} from '../main/ets/RumTypes';
import { ASSEMBLY_GOLDEN } from './EventAssemblyGolden';

let instanceSeq: number = 0;

// The unit-test shims expose what the system reports as plain fields a test sets.
const powerKit: Record<string, Object> = power as Object as Record<string, Object>;
const i18nKit: Record<string, Object> = i18n as Object as Record<string, Object>;
const systemEvents: Record<string, Object> = commonEventManager as Object as Record<string, Object>;
const netKit: Record<string, Object> = connection as Object as Record<string, Object>;

type NetHandler = (arg?: Object) => void;

function deliver(event: string): void {
  (systemEvents['deliver'] as (e: string) => void)(event);
}

/** What reaches storage: each event as serialized at the moment it is written, and the event itself. */
class RecordingScope implements FeatureScope {
  readonly lines: string[] = [];
  readonly events: Array<Record<string, Object>> = [];
  /** The consent each event was written under. */
  readonly consents: string[] = [];
  private readonly core: SdkCore;

  constructor(core: SdkCore) {
    this.core = core;
  }

  withWriteContext(callback: (context: FlashcatContext, writer: EventWriter) => void): void {
    const writer: EventWriter = {
      write: (event: Record<string, Object>, _forceFlush?: boolean): boolean => {
        this.lines.push(JSON.stringify(event));
        this.events.push(event);
        this.consents.push(`${this.core.getTrackingConsent()}`);
        return true;
      }
    };
    callback(this.core.getContext(), writer);
  }

  sendEvent(_event: Record<string, Object>): void {}

  /** The last event written, parsed back. */
  last(): Record<string, Object> {
    return JSON.parse(this.lines[this.lines.length - 1]) as Record<string, Object>;
  }

  lastOfType(type: string): Record<string, Object> {
    for (let i: number = this.lines.length - 1; i >= 0; i--) {
      const event: Record<string, Object> = JSON.parse(this.lines[i]) as Record<string, Object>;
      if (event['type'] === type) {
        return event;
      }
    }
    return {};
  }
}

interface Rig {
  name: string;
  core: SdkCore;
  scope: RecordingScope;
  monitor: DefaultRumMonitor;
}

function fakeAppContext(): common.Context {
  const ctx: Record<string, Object> = {
    'filesDir': `/tmp/flashcat-event-assembly-test-${Date.now()}-${instanceSeq}`,
    'getApplicationContext': (): Record<string, Object> => {
      return { 'on': (): number => 0, 'off': (): void => {} } as Record<string, Object>;
    }
  };
  return ctx as Object as common.Context;
}

/** The real core and its context, a RUM monitor writing through it; every call is processed on the spot. */
function rig(): Rig {
  instanceSeq += 1;
  const name: string = `event-assembly-${instanceSeq}`;
  const core: SdkCore = Flashcat.initialize(fakeAppContext(),
    new ConfigurationBuilder('token', 'prod').build(), TrackingConsent.GRANTED, name) as SdkCore;
  const scope: RecordingScope = new RecordingScope(core);
  const configuration: RumConfiguration = new RumConfigurationBuilder('app-1').build();
  const monitor: DefaultRumMonitor = new DefaultRumMonitor(core, scope, configuration);
  monitor.stopKeepAlive();
  return { name: name, core: core, scope: scope, monitor: monitor };
}

function stop(r: Rig): void {
  RumEventMapperHolder.reset();
  Flashcat.stopInstance(r.name);
}

/** One of each kind of event, and the context changes between them. */
function drive(r: Rig): void {
  const m: DefaultRumMonitor = r.monitor;
  m.addAttribute('g.tier', 'gold');
  m.addAttribute('g.count', 3);
  r.core.setUserInfo({ id: 'u-1', name: 'Ann', email: 'ann@example.com', extraInfo: { 'plan': 'pro' } });
  m.startView('home', 'Home', { 'view.url': 'pages/Home', 'screen': 'main' });
  m.addAction(RumActionType.TAP, 'Buy', { 'item': 7 });
  m.startResource('r1', RumResourceMethod.POST, 'https://api.example.com/cart', { 'phase': 'start' });
  m.stopResource('r1', 201, 512, RumResourceKind.NATIVE, { 'phase': 'stop' });
  m.addError('boom', RumErrorSource.SOURCE, 'Error: boom\n    at f (a.ets:1:1)',
    { 'error.type': 'TypeError', 'code': 5 });
  m.addTiming('tm');
  m.addViewAttributes({ 'tab': 'deals' });
  m.addAction(RumActionType.CUSTOM, 'Scroll');
  m.removeAttribute('g.count');
  r.core.setUserInfo({ id: 'u-1', name: 'Ann', email: 'ann@example.com', extraInfo: { 'plan': 'pro', 'team': 'blue' } });
  m.addAction(RumActionType.TAP, 'Again', { 'g.tier': 'call-wins' });
  m.removeViewAttributes(['screen']);
  m.startFeatureOperation('checkout', 'k1', { 'step': 1 });
  m.failFeatureOperation('checkout', 'k1', FeatureOperationFailureReason.ERROR);
  m.addError('gone', RumErrorSource.NETWORK);
  r.core.clearUserInfo();
  m.addAction(RumActionType.SWIPE, 'Anonymous');
  m.stopView('home');
  m.startView('cart', 'Cart');
  m.addAction(RumActionType.TAP, 'Pay');
}

const UUID: RegExp = /[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/g;
const CLOCK: RegExp = /"(date|time_spent|loading_time|duration|tm)":\d+/g;

/** Ids become their order of appearance and clock readings 0: what is left must not change. */
function normalized(lines: string[]): string[] {
  const ids: Map<string, string> = new Map<string, string>();
  return lines.map((line: string): string => line
    .replace(UUID, (id: string): string => {
      if (!ids.has(id)) {
        ids.set(id, `id-${ids.size}`);
      }
      return ids.get(id) as string;
    })
    .replace(CLOCK, (_m: string, key: string): string => `"${key}":0`));
}

function sectionOf(event: Record<string, Object>, key: string): Record<string, Object> {
  return (event[key] ?? {}) as Record<string, Object>;
}

export default function eventAssemblyTests(): void {
  describe('EventAssembly', (): void => {
    it('writesEventsIdenticalToTheGolden', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const r: Rig = rig();
      try {
        drive(r);
        expect(normalized(r.scope.lines).join('\n')).assertEqual(ASSEMBLY_GOLDEN.join('\n'));
      } finally {
        stop(r);
      }
    });

    it('anEventWrittenEarlierNeverChangesAfterwards', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      // Events share what does not change between them: whatever is written
      // later must not reach into one written before.
      const r: Rig = rig();
      try {
        drive(r);
        const now: string[] = r.scope.events.map((e: Record<string, Object>): string => JSON.stringify(e));
        expect(now.join('\n')).assertEqual(r.scope.lines.join('\n'));
      } finally {
        stop(r);
      }
    });

    it('theMapperGetsEventsOfItsOwn', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      // A mapper editing every part of what it is handed: the next events are
      // assembled as if it had not, and the ones written stay as it left them.
      const r: Rig = rig();
      const seen: string[] = [];
      RumEventMapperHolder.configure((event: Record<string, Object>): Record<string, Object> => {
        seen.push(JSON.stringify(event));
        for (const key of Object.keys(event)) {
          const part: Object = event[key];
          if (typeof part === 'object' && part !== null && !Array.isArray(part)) {
            const section: Record<string, Object> = part as Record<string, Object>;
            for (const field of Object.keys(section)) {
              const value: Object = section[field];
              if (Array.isArray(value)) {
                (value as Object[]).push('mapped');
              } else if (typeof value === 'object' && value !== null) {
                (value as Record<string, Object>)['mapped'] = true;
              }
              section[field] = typeof value === 'string' ? 'mapped' : value;
            }
            section['mapped'] = true;
          }
        }
        return event;
      });
      try {
        drive(r);
        expect(normalized(seen).join('\n')).assertEqual(ASSEMBLY_GOLDEN.join('\n'));
        const now: string[] = r.scope.events.map((e: Record<string, Object>): string => JSON.stringify(e));
        expect(now.join('\n')).assertEqual(r.scope.lines.join('\n'));
      } finally {
        stop(r);
      }
    });

    it('userInfoReachesTheVeryNextEvent', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const r: Rig = rig();
      try {
        r.monitor.startView('home', 'Home');
        r.monitor.addAction(RumActionType.TAP, 'a');
        expect(sectionOf(r.scope.last(), 'usr')['id']).assertUndefined();
        r.core.setUserInfo({ id: 'u-1', extraInfo: { 'plan': 'free' } });
        r.monitor.addAction(RumActionType.TAP, 'b');
        expect(sectionOf(r.scope.lastOfType('action'), 'usr')['id']).assertEqual('u-1');
        expect(sectionOf(r.scope.last(), 'usr')['plan']).assertEqual('free'); // the view document too
        r.core.setUserInfo({ id: 'u-1', extraInfo: { 'plan': 'pro' } });
        r.monitor.addAction(RumActionType.TAP, 'c');
        expect(sectionOf(r.scope.lastOfType('action'), 'usr')['plan']).assertEqual('pro');
        r.core.clearUserInfo();
        r.monitor.addAction(RumActionType.TAP, 'd');
        expect(sectionOf(r.scope.lastOfType('action'), 'usr')['id']).assertUndefined();
        expect(sectionOf(r.scope.lastOfType('action'), 'usr')['plan']).assertUndefined();
      } finally {
        stop(r);
      }
    });

    it('aUserRecordChangedAfterTheCallIsNotReported', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      // The user is what setUserInfo was called with, as on Android.
      const r: Rig = rig();
      try {
        const extra: Record<string, Object> = { 'plan': 'free' };
        r.core.setUserInfo({ id: 'u-1', extraInfo: extra });
        extra['plan'] = 'changed after the call';
        r.monitor.startView('home', 'Home');
        expect(sectionOf(r.scope.last(), 'usr')['plan']).assertEqual('free');
      } finally {
        stop(r);
      }
    });

    it('globalAttributesReachTheVeryNextEvent', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const r: Rig = rig();
      try {
        r.monitor.startView('home', 'Home');
        r.monitor.addAttribute('g', 1);
        r.monitor.addAction(RumActionType.TAP, 'a');
        expect(sectionOf(r.scope.lastOfType('action'), 'context')['g']).assertEqual(1);
        r.monitor.addAttribute('g', 2);
        r.monitor.addAction(RumActionType.TAP, 'b');
        expect(sectionOf(r.scope.lastOfType('action'), 'context')['g']).assertEqual(2);
        r.monitor.removeAttribute('g');
        r.monitor.addAction(RumActionType.TAP, 'c');
        expect(sectionOf(r.scope.lastOfType('action'), 'context')['g']).assertUndefined();
        r.monitor.addAttribute('h', true);
        r.monitor.addAction(RumActionType.TAP, 'with h');
        expect(sectionOf(r.scope.lastOfType('action'), 'context')['h']).assertTrue();
        r.monitor.clearAttributes();
        r.monitor.addAction(RumActionType.TAP, 'd');
        expect(Object.keys(sectionOf(r.scope.lastOfType('action'), 'context')).length).assertEqual(0);
      } finally {
        stop(r);
      }
    });

    it('viewAttributesReachTheVeryNextEvent', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const r: Rig = rig();
      try {
        r.monitor.startView('home', 'Home', { 'v': 1 });
        r.monitor.addViewAttributes({ 'v': 2 });
        r.monitor.addAction(RumActionType.TAP, 'a');
        expect(sectionOf(r.scope.lastOfType('action'), 'context')['v']).assertEqual(2);
        expect(sectionOf(r.scope.last(), 'context')['v']).assertEqual(2); // the view document
        r.monitor.removeViewAttributes(['v']);
        r.monitor.addAction(RumActionType.TAP, 'b');
        expect(sectionOf(r.scope.lastOfType('action'), 'context')['v']).assertUndefined();
        expect(sectionOf(r.scope.last(), 'context')['v']).assertUndefined();
        r.monitor.addViewAttributes({ 'view.url': 'pages/Moved' });
        r.monitor.addAction(RumActionType.TAP, 'c');
        expect(sectionOf(r.scope.lastOfType('action'), 'view')['url']).assertEqual('pages/Moved');
        expect(sectionOf(r.scope.last(), 'view')['url']).assertEqual('pages/Moved');
      } finally {
        stop(r);
      }
    });

    it('consentReachesTheVeryNextEvent', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      // Consent is read when each event is written, not when anything was assembled before.
      const r: Rig = rig();
      try {
        r.monitor.startView('home', 'Home');
        r.monitor.addAction(RumActionType.TAP, 'a');
        Flashcat.setTrackingConsent(TrackingConsent.PENDING, r.name);
        r.monitor.addAction(RumActionType.TAP, 'b');
        Flashcat.setTrackingConsent(TrackingConsent.GRANTED, r.name);
        r.monitor.addAction(RumActionType.TAP, 'c');
        const n: number = r.scope.consents.length;
        expect(r.scope.consents.slice(n - 6).join(',')).assertEqual(
          [TrackingConsent.GRANTED, TrackingConsent.GRANTED, TrackingConsent.PENDING, TrackingConsent.PENDING,
            TrackingConsent.GRANTED, TrackingConsent.GRANTED].join(','));
      } finally {
        stop(r);
      }
    });

    it('deviceAndNetworkChangesReachTheVeryNextEvent', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0,
      async (): Promise<void> => {
        const handlers: Map<string, NetHandler> = new Map<string, NetHandler>();
        const realCreate: Object = netKit['createNetConnection'];
        netKit['createNetConnection'] = (): Object => ({
          'on': (type: string, handler: NetHandler): void => {
            handlers.set(type, handler);
          },
          'register': (): void => {},
          'unregister': (): void => {}
        } as Record<string, Object>);
        const r: Rig = rig();
        netKit['createNetConnection'] = realCreate;
        const languages: Object = i18nKit['languages'];
        // The system-event subscription is set up asynchronously.
        await new Promise<void>((resolve: () => void) => setTimeout(resolve, 0));
        try {
          r.monitor.startView('home', 'Home');
          r.monitor.addAction(RumActionType.TAP, 'a');
          expect(sectionOf(r.scope.last(), 'device')['power_saving_mode']).assertFalse();
          expect(sectionOf(r.scope.last(), 'connectivity')['status']).assertEqual('maybe');

          powerKit['powerMode'] = 601;
          deliver('usual.event.POWER_SAVE_MODE_CHANGED');
          r.monitor.addAction(RumActionType.TAP, 'b');
          expect(sectionOf(r.scope.last(), 'device')['power_saving_mode']).assertTrue();

          i18nKit['languages'] = ['en-GB'];
          deliver('usual.event.LOCALE_CHANGED');
          r.monitor.addAction(RumActionType.TAP, 'c');
          expect(sectionOf(r.scope.lastOfType('action'), 'device')['locale']).assertEqual('en-GB');
          expect(sectionOf(r.scope.last(), 'device')['locale']).assertEqual('en-GB');

          (handlers.get('netLost') as NetHandler)();
          r.monitor.addAction(RumActionType.TAP, 'd');
          expect(sectionOf(r.scope.lastOfType('action'), 'connectivity')['status']).assertEqual('not_connected');
        } finally {
          powerKit['powerMode'] = 600;
          i18nKit['languages'] = languages;
          stop(r);
        }
      });

    it('eventsOfARecordedSessionSayItHasAReplay', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const r: Rig = rig();
      try {
        r.monitor.startView('home', 'Home');
        const id: string = sectionOf(r.scope.last(), 'session')['id'] as string;
        expect(sectionOf(r.scope.last(), 'session')['has_replay']).assertUndefined();
        r.core.updateFeatureContext(SESSION_REPLAY_FEATURE_NAME, { 'recorded_session_id': id });
        r.monitor.addAction(RumActionType.TAP, 'a');
        expect(sectionOf(r.scope.lastOfType('action'), 'session')['has_replay']).assertEqual(true);
        expect(sectionOf(r.scope.lastOfType('view'), 'session')['has_replay']).assertEqual(true);
        // The next session is not the recorded one, until Session Replay says so.
        r.monitor.stopSession();
        r.monitor.addAction(RumActionType.TAP, 'b');
        expect(sectionOf(r.scope.lastOfType('action'), 'session')['has_replay']).assertUndefined();
      } finally {
        stop(r);
      }
    });

    it('theOpenViewIsReportedAgainWhenItsReplayStarts', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const r: Rig = rig();
      try {
        const feature: RumFeature = new RumFeature(r.core, new RumConfigurationBuilder('app-1').build());
        feature.attachMonitor(r.monitor);
        r.monitor.startView('home', 'Home');
        const before: number = r.scope.events.length;
        const first: Record<string, Object> = r.scope.last();
        r.core.updateFeatureContext(SESSION_REPLAY_FEATURE_NAME,
          { 'recorded_session_id': sectionOf(first, 'session')['id'] });
        feature.onReceive({ 'type': 'session_replay_started' });
        expect(r.scope.events.length).assertEqual(before + 1);
        const again: Record<string, Object> = r.scope.lastOfType('view');
        expect(sectionOf(again, 'view')['id']).assertEqual(sectionOf(first, 'view')['id']);
        expect(sectionOf(again, 'session')['has_replay']).assertEqual(true);
      } finally {
        stop(r);
      }
    });

    it('aRenewedSessionReachesTheVeryNextEvent', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const r: Rig = rig();
      try {
        r.monitor.startView('home', 'Home');
        r.monitor.addAction(RumActionType.TAP, 'a');
        const first: string = sectionOf(r.scope.lastOfType('action'), 'session')['id'] as string;
        r.monitor.stopSession();
        r.monitor.addAction(RumActionType.TAP, 'b');
        const action: Record<string, Object> = r.scope.lastOfType('action');
        const second: string = sectionOf(action, 'session')['id'] as string;
        expect(second.length > 0 && second !== first).assertTrue();
        expect(sectionOf(r.scope.last(), 'session')['id']).assertEqual(second); // its restarted view too
        expect(sectionOf(action, 'view')['id'] !== '').assertTrue();
      } finally {
        stop(r);
      }
    });
  });
}
