import { describe, expect, it, Level, Size, TestType } from '@ohos/hypium';
import { common } from '@kit.AbilityKit';
import { batteryInfo, commonEventManager, power } from '@kit.BasicServicesKit';
import { i18n } from '@kit.LocalizationKit';
import { ConfigurationBuilder } from '../main/ets/config/Configuration';
import { ContextProvider } from '../main/ets/internal/context/ContextProvider';
import { DeviceInfo } from '../main/ets/api/context/FlashcatContext';
import { TrackingConsent } from '../main/ets/privacy/TrackingConsent';
import { Flashcat } from '../main/ets/Flashcat';
import { SdkCore } from '../main/ets/api/SdkCore';

// The unit-test shims expose what the system reports as plain fields the test sets.
const battery: Record<string, Object> = batteryInfo as Object as Record<string, Object>;
const powerKit: Record<string, Object> = power as Object as Record<string, Object>;
const i18nKit: Record<string, Object> = i18n as Object as Record<string, Object>;
const events: Record<string, Object> = commonEventManager as Object as Record<string, Object>;

function deliver(event: string): void {
  (events['deliver'] as (e: string) => void)(event);
}

function subscriberCount(): number {
  return (events['subscribers'] as Object[]).length;
}

/** Lets the asynchronous subscription to system events complete. */
function settle(): Promise<void> {
  return new Promise<void>((resolve: () => void) => setTimeout(resolve, 0));
}

type CreateSubscriber = (info: Record<string, Object>) => Promise<Object>;

/** Holds every subscriber the provider asks for until `release` is called. */
class HeldSubscriberCreation {
  private readonly real: CreateSubscriber;
  private readonly waiting: Array<() => void> = [];

  constructor() {
    this.real = events['createSubscriber'] as CreateSubscriber;
    events['createSubscriber'] = (info: Record<string, Object>): Promise<Object> =>
      new Promise<Object>((resolve: (s: Object) => void) => {
        this.waiting.push((): void => {
          this.real(info).then(resolve);
        });
      });
  }

  release(): void {
    this.waiting.splice(0).forEach((go: () => void) => go());
  }

  restore(): void {
    events['createSubscriber'] = this.real;
  }
}

/** Restores the shims' defaults after each test's changes. */
function reset(): void {
  Object.defineProperty(battery, 'batterySOC', { value: 80, writable: true, configurable: true });
  powerKit['powerMode'] = 600;
  powerKit['getPowerMode'] = (): number => powerKit['powerMode'] as number;
  i18nKit['languages'] = ['zh-Hans-CN', 'en-US'];
  i18nKit['timeZoneId'] = 'Asia/Shanghai';
  (i18nKit['System'] as Record<string, Object>)['getPreferredLanguageList'] =
    (): string[] => (i18nKit['languages'] as string[]).slice();
}

function provider(nowMs: () => number = (): number => Date.now()): ContextProvider {
  const context: common.Context = { 'filesDir': '/tmp/flashcat-context-device' } as Object as common.Context;
  return new ContextProvider(context, new ConfigurationBuilder('token', 'prod').build(), false, nowMs);
}

function deviceOf(p: ContextProvider): DeviceInfo {
  return p.snapshot().device;
}

export default function contextDeviceTests(): void {
  describe('ContextDevice', (): void => {
    it('initializeDoesNotWaitForTheSystemEventSubscription',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        reset();
        const held: HeldSubscriberCreation = new HeldSubscriberCreation();
        const name: string = `context-device-${Date.now()}`;
        const context: common.Context = { 'filesDir': '/tmp/flashcat-context-device' } as Object as common.Context;
        try {
          const before: number = subscriberCount();
          const core: SdkCore | null = Flashcat.initialize(context, new ConfigurationBuilder('token', 'prod').build(),
            TrackingConsent.GRANTED, name);
          // Returned with the subscription still pending; the values read at init are there.
          expect(core !== null).assertTrue();
          expect(subscriberCount()).assertEqual(before);
          expect((core as SdkCore).getContext().device.locale).assertEqual('zh-Hans-CN');

          held.release();
          await settle();
          expect(subscriberCount()).assertEqual(before + 1);
          i18nKit['languages'] = ['en-GB'];
          deliver('usual.event.LOCALE_CHANGED');
          expect((core as SdkCore).getContext().device.locale).assertEqual('en-GB');
        } finally {
          Flashcat.stopInstance(name);
          held.restore();
          reset();
        }
      });

    it('stoppedBeforeTheSubscriberExistsNeverSubscribes',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        reset();
        const held: HeldSubscriberCreation = new HeldSubscriberCreation();
        try {
          const before: number = subscriberCount();
          const p: ContextProvider = provider();
          p.stop();
          held.release();
          await settle();
          expect(subscriberCount()).assertEqual(before); // nothing left subscribed
          i18nKit['languages'] = ['en-GB'];
          deliver('usual.event.LOCALE_CHANGED');
          expect(deviceOf(p).locale).assertEqual('zh-Hans-CN');
          // Negative control: the same steps without the stop subscribe and update.
          const q: ContextProvider = provider();
          held.release();
          await settle();
          expect(subscriberCount()).assertEqual(before + 1);
          deliver('usual.event.LOCALE_CHANGED');
          expect(deviceOf(q).locale).assertEqual('en-GB');
          q.stop();
          expect(subscriberCount()).assertEqual(before);
        } finally {
          held.restore();
          reset();
        }
      });

    it('aDeliveryAlreadyUnderwayWhenStoppedChangesNothing',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        reset();
        // Unsubscribing does not recall a delivery the system has already dispatched.
        const realUnsubscribe: Object = events['unsubscribe'];
        events['unsubscribe'] = (): void => {};
        const before: number = subscriberCount();
        try {
          const p: ContextProvider = provider();
          await settle();
          // Negative control: while running, a delivery updates the device.
          i18nKit['languages'] = ['en-GB'];
          deliver('usual.event.LOCALE_CHANGED');
          expect(deviceOf(p).locale).assertEqual('en-GB');
          p.stop();
          i18nKit['languages'] = ['fr-FR'];
          deliver('usual.event.LOCALE_CHANGED');
          expect(deviceOf(p).locale).assertEqual('en-GB');
        } finally {
          events['unsubscribe'] = realUnsubscribe;
          events['subscribers'] = (events['subscribers'] as Object[]).slice(0, before);
          reset();
        }
      });

    it('readsLanguagesTimeZoneBatteryAndPowerSaving',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
        reset();
        const p: ContextProvider = provider();
        try {
          const device: DeviceInfo = deviceOf(p);
          expect(device.locale).assertEqual('zh-Hans-CN');
          expect((device.locales as string[]).join(',')).assertEqual('zh-Hans-CN,en-US');
          expect(device.timeZone).assertEqual('Asia/Shanghai');
          expect(device.batteryLevel).assertEqual(0.8);
          expect(device.powerSavingMode).assertFalse();
          // Read once at init, kept: the base fields are still there.
          expect(device.brand).assertEqual('TestBrand');
        } finally {
          p.stop();
        }
      });

    it('powerSavingIsTheThreeSavingModesOnly',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
        const modes: number[] = [600, 601, 602, 603, 650];
        const seen: string[] = [];
        for (const mode of modes) {
          reset();
          powerKit['powerMode'] = mode;
          const p: ContextProvider = provider();
          seen.push(`${mode}:${deviceOf(p).powerSavingMode}`);
          p.stop();
        }
        expect(seen.join(',')).assertEqual('600:false,601:true,602:false,603:true,650:true');
      });

    it('aChangeEventUpdatesTheNextEventsAndStopEndsTheSubscription',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        reset();
        const p: ContextProvider = provider();
        await settle();
        i18nKit['languages'] = ['en-GB'];
        i18nKit['timeZoneId'] = 'Europe/London';
        powerKit['powerMode'] = 601;
        // Negative control: nothing is re-read until the system says it changed.
        expect(deviceOf(p).locale).assertEqual('zh-Hans-CN');
        expect(deviceOf(p).timeZone).assertEqual('Asia/Shanghai');
        expect(deviceOf(p).powerSavingMode).assertFalse();

        deliver('usual.event.LOCALE_CHANGED');
        expect(deviceOf(p).locale).assertEqual('en-GB');
        expect(deviceOf(p).timeZone).assertEqual('Asia/Shanghai'); // only what the event is about
        deliver('usual.event.TIMEZONE_CHANGED');
        expect(deviceOf(p).timeZone).assertEqual('Europe/London');
        deliver('usual.event.POWER_SAVE_MODE_CHANGED');
        expect(deviceOf(p).powerSavingMode).assertTrue();

        p.stop();
        i18nKit['languages'] = ['fr-FR'];
        deliver('usual.event.LOCALE_CHANGED');
        expect(deviceOf(p).locale).assertEqual('en-GB');
      });

    it('snapshotsWithoutAChangeShareOneDeviceAndReadNothingAgain',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        reset();
        let batteryReads: number = 0;
        Object.defineProperty(battery, 'batterySOC', {
          get: (): number => {
            batteryReads++;
            return 80;
          }, configurable: true
        });
        let now: number = 1_000_000;
        const p: ContextProvider = provider((): number => now);
        await settle();
        try {
          const first: DeviceInfo = deviceOf(p);
          const readsAfterFirst: number = batteryReads;
          now += 30_000;
          const second: DeviceInfo = deviceOf(p);
          expect(second === first).assertTrue(); // built once, not per event
          expect(second.locales?.join(',')).assertEqual(first.locales?.join(','));
          expect(second.batteryLevel).assertEqual(0.8);
          expect(batteryReads).assertEqual(readsAfterFirst); // no provider was read again
          // Negative control: a locale change rebuilds, so the next snapshot differs.
          i18nKit['languages'] = ['en-GB'];
          deliver('usual.event.LOCALE_CHANGED');
          const third: DeviceInfo = deviceOf(p);
          expect(third === first).assertFalse();
          expect(third.locale).assertEqual('en-GB');
          expect((third.locales as string[]).join(',')).assertEqual('en-GB');
          // The battery poll also rebuilds, once the minute is up.
          now += 60_000;
          deviceOf(p);
          expect(batteryReads).assertEqual(readsAfterFirst + 1);
        } finally {
          p.stop();
          reset();
        }
      });

    it('theBatteryLevelIsReadAtMostOnceAMinute',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
        reset();
        let now: number = 1_000_000;
        const p: ContextProvider = provider((): number => now);
        try {
          expect(deviceOf(p).batteryLevel).assertEqual(0.8);
          battery['batterySOC'] = 55;
          now += 59_000;
          expect(deviceOf(p).batteryLevel).assertEqual(0.8);
          now += 1_000;
          expect(deviceOf(p).batteryLevel).assertEqual(0.55);
        } finally {
          p.stop();
        }
      });

    it('aFailingSystemCallLeavesItsFieldOutAndNeverThrows',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        reset();
        Object.defineProperty(battery, 'batterySOC', {
          get: (): number => {
            throw new Error('battery service unavailable');
          }, configurable: true
        });
        powerKit['getPowerMode'] = (): number => {
          throw new Error('power service unavailable');
        };
        (i18nKit['System'] as Record<string, Object>)['getPreferredLanguageList'] = (): string[] => {
          throw new Error('i18n unavailable');
        };
        let threw: boolean = false;
        let device: DeviceInfo | null = null;
        let p: ContextProvider | null = null;
        try {
          p = provider();
          device = deviceOf(p);
          await settle();
          deliver('usual.event.LOCALE_CHANGED');
          deliver('usual.event.POWER_SAVE_MODE_CHANGED');
        } catch (_e) {
          threw = true;
        }
        expect(threw).assertFalse();
        const d: DeviceInfo = device as DeviceInfo;
        expect(d.locale).assertUndefined();
        expect(d.locales).assertUndefined();
        expect(d.batteryLevel).assertUndefined();
        expect(d.powerSavingMode).assertUndefined();
        expect(d.timeZone).assertEqual('Asia/Shanghai'); // the call that works still reports
        // An out-of-range reading is no reading.
        reset();
        battery['batterySOC'] = -1;
        const q: ContextProvider = provider();
        expect(deviceOf(q).batteryLevel).assertUndefined();
        q.stop();
        (p as ContextProvider).stop();
        reset();
      });
  });
}
