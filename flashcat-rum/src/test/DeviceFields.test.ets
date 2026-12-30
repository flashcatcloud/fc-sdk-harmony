import { describe, expect, it, Level, Size, TestType } from '@ohos/hypium';
import { FlashcatContext } from '@flashcatcloud/core';
import { RumEventAssembler } from '../main/ets/internal/assembly/RumEventAssembler';
import { RumFeature } from '../main/ets/internal/RumFeature';

function context(withState: boolean): FlashcatContext {
  const c: FlashcatContext = {
    env: 'prod',
    variant: '',
    service: 'svc',
    version: '1.0.0',
    bundleId: 'com.example.demo',
    source: 'harmony',
    sdkVersion: '0.10.3',
    device: {
      brand: 'HUAWEI', model: 'Pura', osName: 'HarmonyOS', osVersion: 'NEXT',
      apiVersion: 22, deviceType: 'phone'
    },
    user: {},
    network: { status: 'connected', interfaces: ['wifi'] },
    featureContext: {}
  };
  if (withState) {
    c.device.locale = 'zh-Hans-CN';
    c.device.locales = ['zh-Hans-CN', 'en-US'];
    c.device.timeZone = 'Asia/Shanghai';
    c.device.batteryLevel = 0.42;
    c.device.powerSavingMode = true;
  }
  return c;
}

/** One event of each kind the assembler builds, with `c`. */
function eventsWith(c: FlashcatContext): Record<string, Record<string, Object>> {
  const out: Record<string, Record<string, Object>> = {};
  out['view'] = RumEventAssembler.view(c, 'app', 's', 'v', 'Home', 1, 0, 0, 0, 0, 0, 1, true, {});
  out['error'] = RumEventAssembler.error(c, 'app', 's', 'v', 'Home', 'boom', 'source', undefined, false,
    'handled', 1, {});
  out['app_launch'] = RumEventAssembler.appLaunch(c, 'app', 's', null, 'ttid', 'cold_start', 1, 1000, {});
  out['action'] = RumEventAssembler.action(c, 'app', 's', 'v', 'Home', 'a', 'tap', 'Buy', 1, 0, {});
  out['resource'] = RumEventAssembler.resource(c, 'app', 's', 'v', 'Home', 'r', 'https://a.example.com/x', 'GET',
    'native', 200, 10, 1, 1000, undefined, undefined, '', {}, {});
  return out;
}

function deviceOf(event: Record<string, Object>): Record<string, Object> {
  return event['device'] as Record<string, Object>;
}

export default function deviceFieldsTests(): void {
  describe('DeviceFields', (): void => {
    it('languagesAndTimeZoneGoOnEveryEvent',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
        const events: Record<string, Record<string, Object>> = eventsWith(context(true));
        for (const type of Object.keys(events)) {
          const device: Record<string, Object> = deviceOf(events[type]);
          expect(device['locale']).assertEqual('zh-Hans-CN');
          expect((device['locales'] as string[]).join(',')).assertEqual('zh-Hans-CN,en-US');
          expect(device['time_zone']).assertEqual('Asia/Shanghai');
        }
      });

    it('batteryAndPowerSavingGoOnViewsErrorsAndLaunchesOnly',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
        const events: Record<string, Record<string, Object>> = eventsWith(context(true));
        for (const type of ['view', 'error', 'app_launch']) {
          expect(deviceOf(events[type])['battery_level']).assertEqual(0.42);
          expect(deviceOf(events[type])['power_saving_mode']).assertTrue();
        }
        // Negative control: the same context leaves them off the other events.
        for (const type of ['action', 'resource']) {
          expect(deviceOf(events[type])['battery_level']).assertUndefined();
          expect(deviceOf(events[type])['power_saving_mode']).assertUndefined();
        }
      });

    it('aValueTheSystemDidNotGiveIsLeftOut',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
        const events: Record<string, Record<string, Object>> = eventsWith(context(false));
        for (const type of Object.keys(events)) {
          const keys: string[] = Object.keys(deviceOf(events[type]));
          for (const key of ['locale', 'locales', 'time_zone', 'battery_level', 'power_saving_mode']) {
            expect(keys.indexOf(key)).assertEqual(-1);
          }
        }
      });

    it('aReplayedCrashCarriesTheDeviceStateOfTheRunThatCrashed',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
        const crashedRun: Record<string, Object> = RumEventAssembler.view(
          context(true), 'app', 's', 'v', 'Home', 1, 0, 0, 0, 0, 0, 1, true, {});
        const now: FlashcatContext = context(true);
        now.device.batteryLevel = 0.9;
        now.device.timeZone = 'Europe/London';
        const replayed: Record<string, Object> = RumFeature.withCrashedRunContext(
          RumEventAssembler.error(now, 'app', 's', 'v', 'Home', 'boom', 'source', undefined, true, 'unhandled', 1, {}),
          crashedRun);
        expect(deviceOf(replayed)['battery_level']).assertEqual(0.42);
        expect(deviceOf(replayed)['time_zone']).assertEqual('Asia/Shanghai');
      });

    it('aReplayedCrashFromAnOlderSdkSnapshotHasNoLanguageOrTimeZone',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
        // The snapshot was written by a version that did not put languages or the time zone on events.
        const crashedRun: Record<string, Object> = RumEventAssembler.view(
          context(false), 'app', 's', 'v', 'Home', 1, 0, 0, 0, 0, 0, 1, true, {});
        let threw: boolean = false;
        let replayed: Record<string, Object> = {};
        try {
          replayed = RumFeature.withCrashedRunContext(
            RumEventAssembler.error(context(true), 'app', 's', 'v', 'Home', 'boom', 'source', undefined, true,
              'unhandled', 1, {}),
            crashedRun);
        } catch (_e) {
          threw = true;
        }
        expect(threw).assertFalse();
        const device: Record<string, Object> = deviceOf(replayed);
        expect(device['brand']).assertEqual('HUAWEI');
        for (const key of ['locale', 'locales', 'time_zone']) {
          expect(Object.keys(device).indexOf(key)).assertEqual(-1);
        }
      });

    it('theBuildNumberGoesOnEveryEvent',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
        const known: FlashcatContext = context(true);
        known.buildVersion = '31802';
        const events: Record<string, Record<string, Object>> = eventsWith(known);
        for (const type of Object.keys(events)) {
          expect(events[type]['build_version']).assertEqual('31802');
        }
        // Not read from the system: left out, never an empty string.
        const unknown: FlashcatContext = context(true);
        unknown.buildVersion = '';
        const without: Record<string, Record<string, Object>> = eventsWith(unknown);
        for (const type of Object.keys(without)) {
          expect(Object.keys(without[type]).indexOf('build_version')).assertEqual(-1);
        }
      });

    it('aReplayedCrashCarriesTheBuildThatCrashed',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
        const crashedRun: FlashcatContext = context(true);
        crashedRun.buildVersion = '31802';
        const updated: FlashcatContext = context(true);
        updated.buildVersion = '31803'; // the app was updated between the crash and this launch
        const snapshot: Record<string, Object> = RumEventAssembler.view(
          crashedRun, 'app', 's', 'v', 'Home', 1, 0, 0, 0, 0, 0, 1, true, {});
        const error: Record<string, Object> = RumEventAssembler.error(
          updated, 'app', 's', 'v', 'Home', 'boom', 'source', undefined, true, 'unhandled', 1, {});
        expect(RumFeature.withCrashedRunContext(error, snapshot)['build_version']).assertEqual('31802');
        // The snapshot of an SDK that did not report it: unknown, not the updated build.
        const older: Record<string, Object> = RumEventAssembler.view(
          context(true), 'app', 's', 'v', 'Home', 1, 0, 0, 0, 0, 0, 1, true, {});
        expect(Object.keys(RumFeature.withCrashedRunContext(error, older)).indexOf('build_version')).assertEqual(-1);
      });
  });
}
