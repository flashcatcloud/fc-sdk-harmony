import { describe, expect, it, Level, Size, TestType } from '@ohos/hypium';
import { EventWriter, FeatureScope, FlashcatContext } from '@flashcatcloud/core';
import { RumApplicationScope } from '../main/ets/internal/scope/RumApplicationScope';
import { RumRawEvent } from '../main/ets/internal/scope/RumScope';
import { RumEventMapperHolder } from '../main/ets/internal/RumEventMapperHolder';
import { RemoteConfigStore, RemoteConfigValues } from '../main/ets/internal/remoteconfig/RemoteConfigStore';
import { ApplyOutcome, RemoteConfigController } from '../main/ets/internal/remoteconfig/RemoteConfigController';
import { RemoteConfigFetcher, RemoteConfigResponse } from '../main/ets/internal/remoteconfig/RemoteConfigFetcher';
import { BeforeSamplingContext } from '../main/ets/RumTypes';
import { addError, CapturingScope, FakeCore, newStore, raw, startView } from './SessionOnError.test';

/** Session Replay on the bus: what RUM asks of it, and whether RUM had already marked the session. */
class FakeReplay implements FeatureScope {
  readonly released: string[] = [];
  withWriteContext(_callback: (context: FlashcatContext, writer: EventWriter) => void): void {}
  sendEvent(event: Record<string, Object>): void {
    if (event['type'] === 'session_replay_release') {
      this.released.push(event['session_id'] as string);
    }
  }
}

class Core extends FakeCore {
  /** What each feature published. */
  readonly published: Record<string, Record<string, Object>> = { 'rum': {}, 'session-replay': {} };
  updateFeatureContext(featureName: string, update: Record<string, Object>): void {
    super.updateFeatureContext(featureName, update);
    for (const k of Object.keys(update)) {
      this.published[featureName][k] = update[k];
    }
  }
  getContext(): FlashcatContext {
    const context: FlashcatContext = super.getContext();
    context.featureContext = this.published;
    return context;
  }
}

class Rig {
  readonly core: Core = new Core();
  readonly replay: FakeReplay = new FakeReplay();
  readonly scope: CapturingScope = new CapturingScope();
  readonly app: RumApplicationScope;

  constructor(rate: number, onError: boolean, replayOnError: boolean, store: boolean = false,
    beforeSampling: ((context: BeforeSamplingContext) => number | undefined) | null = null) {
    this.core.replayScope = this.replay;
    this.scope.core = this.core;
    this.app = new RumApplicationScope(this.scope, this.core, 'app-1', rate, store ? newStore(this.core) : null,
      beforeSampling, null, onError, null, replayOnError);
  }

  id(): string {
    return this.app.getCurrentSessionId() as string;
  }

  /** Session Replay holds a screen of the running session. */
  held(): Rig {
    this.core.updateFeatureContext('session-replay', { 'error_session_id': this.id() });
    return this;
  }

  session(type: string, index: number = 0): Record<string, Object> {
    return this.scope.ofType(type)[index]['session'] as Record<string, Object>;
  }
}

class NoFetcher implements RemoteConfigFetcher {
  fetch(_url: string, _ifNoneMatch: string | null): Promise<RemoteConfigResponse> {
    return Promise.resolve({ code: 304, body: '', etag: null } as RemoteConfigResponse);
  }
}

export default function replayOnErrorTests(): void {
  describe('rum-session-replay-on-error', (): void => {
    it('theFirstErrorOfASessionKeepsItsReplay', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const r: Rig = new Rig(100, false, true);
      startView(r.app, Date.now());
      r.held();
      expect(r.core.published['rum']['session.replay_on_error']).assertEqual(true);
      expect(r.replay.released.length).assertEqual(0);
      addError(r.app, Date.now());
      addError(r.app, Date.now());
      expect(r.replay.released.join()).assertEqual(r.id()); // once
      expect(r.core.published['rum']['session.replay_released']).assertEqual(r.id());
      expect(r.session('error')['has_replay']).assertEqual(true);
      expect(r.session('error')['sampled_for_error_replay']).assertUndefined();
    });

    it('viewsSayTheReplayWasKeptForAnError', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const r: Rig = new Rig(100, false, true);
      startView(r.app, Date.now());
      r.held();
      r.app.handleEvent(raw('keepAlive', Date.now()));
      const before: number = r.scope.ofType('view').length - 1;
      expect(r.session('view', before)['has_replay']).assertUndefined();
      expect(r.session('view', before)['sampled_for_error_replay']).assertUndefined();
      r.core.updateFeatureContext('session-replay', { 'recorded_session_id': r.id() });
      addError(r.app, Date.now());
      const after: number = r.scope.ofType('view').length - 1;
      expect(r.session('view', after)['has_replay']).assertEqual(true);
      expect(r.session('view', after)['sampled_for_error_replay']).assertEqual(true);
    });

    it('offChangesNothing', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      for (const onError of [false, true]) {
        const r: Rig = new Rig(onError ? 0 : 100, onError, false);
        startView(r.app, Date.now());
        addError(r.app, Date.now());
        r.app.handleEvent(raw('markCrash', Date.now()));
        expect(r.app.awaitsError()).assertFalse();
        expect(r.replay.released.length).assertEqual(0);
        expect(r.core.published['rum']['session.replay_released']).assertUndefined();
        expect(r.session('error')['has_replay']).assertUndefined();
      }
    });

    it('anErrorNotStoredKeepsNothing', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const refused: Rig = new Rig(100, false, true);
      refused.scope.refuseType = 'error';
      startView(refused.app, Date.now());
      addError(refused.app, Date.now());
      expect(refused.replay.released.length).assertEqual(0);
      RumEventMapperHolder.configure((event: Record<string, Object>): Record<string, Object> | null =>
        event['type'] === 'error' ? null : event);
      try {
        const dropped: Rig = new Rig(100, false, true);
        startView(dropped.app, Date.now());
        addError(dropped.app, Date.now());
        expect(dropped.replay.released.length).assertEqual(0);
      } finally {
        RumEventMapperHolder.reset();
      }
    });

    it('aCrashKeepsTheReplayBeforeTheProcessDies', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      for (const onError of [false, true]) {
        const r: Rig = new Rig(onError ? 0 : 100, onError, true);
        startView(r.app, Date.now());
        expect(r.app.awaitsError()).assertTrue(); // so the mapper is asked about the crash first
        r.app.handleEvent(raw('markCrash', Date.now()));
        expect(r.replay.released.join()).assertEqual(r.id());
      }
    });

    it('aWithheldSessionReleasesItsReplayWithItsEvents', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const r: Rig = new Rig(0, true, true);
      startView(r.app, Date.now());
      r.held();
      addError(r.app, Date.now());
      expect(r.replay.released.length).assertEqual(0); // the jitter
      r.app.releaseScheduledWithheld();
      expect(r.replay.released.join()).assertEqual(r.id());
      expect(r.session('view')['sampled_for_error_replay']).assertEqual(true);
      expect(r.session('view')['has_replay']).assertEqual(true);
      expect(r.session('error')['has_replay']).assertEqual(true);
      // Negative control: no error, no replay.
      const quiet: Rig = new Rig(0, true, true);
      startView(quiet.app, Date.now());
      quiet.app.stopCurrentSession(Date.now());
      expect(quiet.replay.released.length).assertEqual(0);
    });

    it('anErrorOfAnEndedSessionLeavesTheNextOneAlone', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const r: Rig = new Rig(100, false, true);
      startView(r.app, Date.now());
      r.app.handleEvent(raw('startResource', Date.now(), 'req'));
      const first: string = r.id();
      r.held();
      r.app.stopCurrentSession(Date.now());
      startView(r.app, Date.now());
      expect(r.id() === first).assertFalse();
      const failed: RumRawEvent = raw('stopResourceWithError', Date.now(), 'req');
      failed.errorMessage = 'timeout';
      r.app.handleEvent(failed);
      expect(r.replay.released.length).assertEqual(0);
      expect(r.scope.ofType('error').length).assertEqual(1);
      expect(r.session('error')['has_replay']).assertUndefined();
    });

    it('aRateTheHookSetsToZeroSwitchesItOff', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const off: Rig = new Rig(100, true, true, false, (): number => 0);
      startView(off.app, Date.now());
      expect(off.core.published['rum']['session.replay_on_error']).assertEqual(false);
      const kept: Rig = new Rig(0, false, true, false, (): number => 100);
      startView(kept.app, Date.now());
      expect(kept.core.published['rum']['session.replay_on_error']).assertEqual(true);
    });

    it('theConsoleHasTheLastWord', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const r: Rig = new Rig(100, false, false, true);
      const store: RemoteConfigStore = newStore(r.core);
      const controller: RemoteConfigController =
        new RemoteConfigController(store, new NoFetcher(), 'https://x/config', (): void => {});
      const body = (rum: string, version: number): string =>
        `{"schema_version":1,"version":${version},"enabled":true,"ttl":300,"rum":${rum}}`;
      expect(controller.apply(body('{"sessionReplayOnError":true}', 1), null)).assertEqual(ApplyOutcome.APPLIED);
      expect((store.read() as RemoteConfigValues).sessionReplayOnError).assertEqual(true);
      startView(r.app, Date.now());
      expect(r.core.published['rum']['session.replay_on_error']).assertEqual(true);
      controller.apply(body('{}', 2), null);
      expect((store.read() as RemoteConfigValues).sessionReplayOnError).assertNull();
      r.app.stopCurrentSession(Date.now());
      startView(r.app, Date.now());
      expect(r.core.published['rum']['session.replay_on_error']).assertEqual(false);
    });
  });
}
