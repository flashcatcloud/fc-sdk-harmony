import { describe, expect, it, Level, Size, TestType } from '@ohos/hypium';
import { errorManager } from '@kit.AbilityKit';
import { Feature, FeatureScope, RUM_FEATURE_NAME } from '@flashcatcloud/core';
import { LongTaskObserver } from '../main/ets/internal/vitals/LongTaskObserver';
import { RumRawEvent } from '../main/ets/internal/scope/RumScope';
import { RumApplicationScope } from '../main/ets/internal/scope/RumApplicationScope';
import { DefaultRumMonitor } from '../main/ets/internal/monitor/DefaultRumMonitor';
import { RumConfiguration, RumConfigurationBuilder } from '../main/ets/RumConfiguration';
import { FlashcatRum } from '../main/ets/FlashcatRum';
import { GlobalRumMonitor } from '../main/ets/RumMonitor';
import { RumFeature } from '../main/ets/internal/RumFeature';
import { CapturingScope, FakeCore, raw } from './ViewVitals.test';

const MS: number = 1_000_000;
const UUID: RegExp = /^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$/;

/** The shim's record of the calls made to errorManager. */
interface ErrorManagerCall {
  call: string;
  type: string;
  args?: Object[];
}

function loopCalls(): ErrorManagerCall[] {
  return ((errorManager as Object as Record<string, Object>)['calls'] as ErrorManagerCall[])
    .filter((c: ErrorManagerCall) => c.type === 'loopObserver');
}

/** Tells the last registered loop observer, as the system does, that a task took `ms`. */
function taskEnded(ms: number): void {
  const calls: ErrorManagerCall[] = loopCalls();
  ((calls[calls.length - 1].args as Object[])[1] as errorManager.LoopObserver).onLoopTimeOut(ms);
}

function observing(seen: number[], thresholdMs: number = 100): LongTaskObserver {
  const observer: LongTaskObserver = new LongTaskObserver(thresholdMs, (durationNs: number): void => {
    seen.push(durationNs);
  });
  observer.setForeground(true);
  return observer;
}

/** A core in the foreground that keeps the registered feature and what it writes. */
class RumCore extends FakeCore {
  readonly scope: CapturingScope = new CapturingScope();
  feature: Feature | null = null;

  registerFeature(feature: Feature): void {
    this.feature = feature;
  }

  getFeature(featureName: string): FeatureScope | null {
    return featureName === RUM_FEATURE_NAME && this.feature !== null ? this.scope : null;
  }
}

function monitorOn(scope: CapturingScope): DefaultRumMonitor {
  const configuration: RumConfiguration = new RumConfigurationBuilder('app-1').build();
  const monitor: DefaultRumMonitor = new DefaultRumMonitor(new FakeCore(), scope, configuration);
  monitor.stopKeepAlive();
  return monitor;
}

function longTasks(scope: CapturingScope): Array<Record<string, Object>> {
  return scope.written.filter((e: Record<string, Object>) => e['type'] === 'long_task');
}

function longTaskCountOf(view: Record<string, Object>): number {
  return (view['long_task'] as Record<string, Object>)['count'] as number;
}

export default function longTaskTests(): void {
  describe('LongTask', (): void => {
    it('aTaskOverTheThresholdIsALongTask',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
        const seen: number[] = [];
        observing(seen);
        const calls: ErrorManagerCall[] = loopCalls();
        expect((calls[calls.length - 1].args as Object[])[0]).assertEqual(100);
        taskEnded(400);
        // Negative controls: at or under the threshold.
        taskEnded(100);
        taskEnded(80);
        expect(seen.join(',')).assertEqual(`${400 * MS}`);
      });

    it('aFractionalThresholdIsRegisteredInWholeMillisecondsAndComparedExactly',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
        const seen: number[] = [];
        observing(seen, 0.5);
        const calls: ErrorManagerCall[] = loopCalls();
        expect((calls[calls.length - 1].args as Object[])[0]).assertEqual(1); // 0 would mean every task
        observing(seen, 100.5);
        taskEnded(100);
        expect(seen.length).assertEqual(0);
        taskEnded(101);
        expect(seen.length).assertEqual(1);
      });

    it('theObserverIsRegisteredAgainOnEveryReturnToTheForegroundAndNeverRemoved',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
        const before: number = loopCalls().length;
        const seen: number[] = [];
        const observer: LongTaskObserver = observing(seen);
        expect(loopCalls().length - before).assertEqual(1);
        observer.setForeground(false);
        taskEnded(5000);
        expect(seen.length).assertEqual(0); // in the background
        observer.setForeground(true);
        expect(loopCalls().length - before).assertEqual(2);
        taskEnded(400);
        expect(seen.length).assertEqual(1);
        observer.stop();
        taskEnded(400);
        observer.setForeground(true);
        expect(seen.length).assertEqual(1); // stopped for good
        // `off` would remove an observer someone else registered since.
        expect(loopCalls().slice(before).map((c: ErrorManagerCall) => c.call).join(',')).assertEqual('on,on');
      });

    it('nothingIsRegisteredWhenLongTasksAreOff',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
        const before: number = loopCalls().length;
        observing([], 0);
        expect(loopCalls().length).assertEqual(before);
      });

    it('aLongTaskEventHasTheAndroidShapeAndCountsOnTheView',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
        const scope: CapturingScope = new CapturingScope();
        const monitor: DefaultRumMonitor = monitorOn(scope);
        monitor.startView('home', 'Home');
        const before: number = Date.now();
        monitor.addLongTask(400_123_456);
        const after: number = Date.now();
        monitor.addLongTask(800 * MS);
        monitor.drainPending();

        const tasks: Array<Record<string, Object>> = longTasks(scope);
        expect(tasks.length).assertEqual(2);
        const first: Record<string, Object> = tasks[0];
        // date is when the task started: when it was seen, minus its duration.
        expect(first['date'] as number >= before - 400).assertTrue();
        expect(first['date'] as number <= after - 400).assertTrue();
        const task: Record<string, Object> = first['long_task'] as Record<string, Object>;
        expect(task['duration']).assertEqual(400_123_456); // nanoseconds, as on Android
        expect(task['is_frozen_frame']).assertFalse();
        expect(UUID.test(task['id'] as string)).assertTrue();
        expect(((tasks[1]['long_task'] as Record<string, Object>)['is_frozen_frame'])).assertTrue();
        expect((first['view'] as Record<string, Object>)['name']).assertEqual('Home');
        expect((first['view'] as Record<string, Object>)['id']).assertEqual(scope.views()[0]['id']);

        const views: Array<Record<string, Object>> = scope.views();
        expect(longTaskCountOf(views[0])).assertEqual(0);
        expect(longTaskCountOf(views[views.length - 1])).assertEqual(2);
      });

    it('enablingRumReportsTheTasksTheSystemTimes',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
        const core: RumCore = new RumCore();
        core.foreground = true;
        FlashcatRum.enable(new RumConfigurationBuilder('app-1').build(), core);
        const monitor: DefaultRumMonitor = GlobalRumMonitor.get() as DefaultRumMonitor;
        monitor.startView('home', 'Home');
        taskEnded(80);
        taskEnded(400);
        monitor.drainPending();
        const tasks: Array<Record<string, Object>> = longTasks(core.scope);
        monitor.stopKeepAlive();
        (core.feature as Object as RumFeature).onStop();
        GlobalRumMonitor.reset();
        expect(tasks.length).assertEqual(1);
        expect((tasks[0]['long_task'] as Record<string, Object>)['duration']).assertEqual(400 * MS);
      });

    it('aLongTaskOutsideAViewOrASessionIsDropped',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
        const scope: CapturingScope = new CapturingScope();
        const app: RumApplicationScope = new RumApplicationScope(scope, new FakeCore(), 'app-1', 100);
        const task: (atMs: number) => void = (atMs: number): void => {
          const e: RumRawEvent = raw('addLongTask', atMs);
          e.longTaskDurationNs = 200 * MS;
          app.handleEvent(e);
        };
        const now: number = Date.now();
        task(now); // no session yet: a long task does not start one
        expect(app.getCurrentSessionId()).assertUndefined();
        app.handleEvent(raw('startView', now + 1, 'home'));
        app.handleEvent(raw('stopView', now + 2, 'home'));
        task(now + 3); // between two views
        expect(longTasks(scope).length).assertEqual(0);
        app.handleEvent(raw('startView', now + 4, 'next'));
        task(now + 5);
        expect(longTasks(scope).length).assertEqual(1); // control
      });

    it('aLongTaskDoesNotKeepAnIdleSessionAlive',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
        const minute: number = 60 * 1000;
        const sessionsAround: (idleKind: string, actionAfterMin: number) => string[] =
          (idleKind: string, actionAfterMin: number): string[] => {
            const app: RumApplicationScope = new RumApplicationScope(new CapturingScope(), new FakeCore(), 'app-1', 100);
            const start: number = Date.now();
            app.handleEvent(raw('startView', start, 'home'));
            const before: string = app.getCurrentSessionId() as string;
            const idle: RumRawEvent = raw(idleKind, start + 6 * minute, 'tap');
            idle.longTaskDurationNs = 120 * MS;
            app.handleEvent(idle);
            app.handleEvent(raw('addAction', start + actionAfterMin * minute, 'tap'));
            return [before, app.getCurrentSessionId() as string];
          };
        const idle: string[] = sessionsAround('addLongTask', 16);
        expect(idle[0] === idle[1]).assertFalse();
        const used: string[] = sessionsAround('addAction', 16); // control: an action does
        expect(used[0]).assertEqual(used[1]);
        const short: string[] = sessionsAround('addLongTask', 14); // control: not idle for 15 minutes
        expect(short[0]).assertEqual(short[1]);
      });

    it('trackLongTasksDefaultsTo100MsAndZeroTurnsItOff',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
        expect(new RumConfigurationBuilder('a').build().longTaskThresholdMs).assertEqual(100);
        expect(new RumConfigurationBuilder('a').trackLongTasks().build().longTaskThresholdMs).assertEqual(100);
        expect(new RumConfigurationBuilder('a').trackLongTasks(250).build().longTaskThresholdMs).assertEqual(250);
        expect(new RumConfigurationBuilder('a').trackLongTasks(0).build().longTaskThresholdMs).assertEqual(0);
        expect(new RumConfigurationBuilder('a').trackLongTasks(-5).build().longTaskThresholdMs).assertEqual(0);
        expect(new RumConfigurationBuilder('a').trackLongTasks(NaN).build().longTaskThresholdMs).assertEqual(0);
      });
  });
}
