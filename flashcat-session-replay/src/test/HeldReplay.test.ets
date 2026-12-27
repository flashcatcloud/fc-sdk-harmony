import { describe, expect, it, Level, Size, TestType } from '@ohos/hypium';
import {
  EventWriter, Feature, FeatureEventReceiver, FeatureScope, FlashcatContext, IntakeTarget, SdkCore, TrackingConsent, UserInfo
} from '@flashcatcloud/core';
import { HELD_DURATION_MS, HELD_MAX_CHARS, HeldReplay } from '../main/ets/internal/HeldReplay';
import { Segment, SegmentRecorder } from '../main/ets/internal/SegmentRecorder';
import { SessionReplayFeature } from '../main/ets/internal/SessionReplayFeature';
import { Screen } from '../main/ets/internal/WireframeBuilder';
import { SessionReplayConfigurationBuilder } from '../main/ets/SessionReplayConfiguration';

function segment(start: number, end: number, sessionId: string = 's1', text: string = ''): Segment {
  return {
    application: { 'id': 'app' }, session: { 'id': sessionId }, view: { 'id': 'v1' }, start: start, end: end,
    records_count: 1, index_in_view: 0, has_full_snapshot: true, source: 'harmony', records: [{ 'data': text }]
  };
}

function starts(segments: Segment[]): string {
  return segments.map((s: Segment) => `${s.start}`).join();
}

/** Storage and the context bus, as the replay feature sees them. */
class FakeCore implements SdkCore {
  readonly name: string = 'test';
  readonly contexts: Record<string, Record<string, Object>> = { 'rum': {}, 'session-replay': {} };
  readonly stored: Segment[] = [];
  readonly uploadedNow: boolean[] = [];
  readonly toRum: string[] = [];
  registerFeature(_feature: Feature): void {}
  getFeature(featureName: string): FeatureScope | null {
    return {
      withWriteContext: (callback: (context: FlashcatContext, writer: EventWriter) => void): void => {
        callback(this.getContext(), {
          write: (event: Record<string, Object>, forceFlush?: boolean): boolean => {
            this.stored.push(event as Object as Segment);
            this.uploadedNow.push(forceFlush === true);
            return true;
          }
        });
      },
      sendEvent: (event: Record<string, Object>): void => {
        this.toRum.push(`${featureName}:${event['type']}`);
      }
    };
  }
  setEventReceiver(_featureName: string, _receiver: FeatureEventReceiver): void {}
  removeEventReceiver(_featureName: string): void {}
  updateFeatureContext(featureName: string, update: Record<string, Object>): void {
    for (const k of Object.keys(update)) {
      this.contexts[featureName][k] = update[k];
    }
  }
  getContext(): FlashcatContext {
    return { featureContext: this.contexts } as Object as FlashcatContext;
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
    return [];
  }
  setUserInfo(_user: UserInfo): void {}
  clearUserInfo(): void {}
  getIntakeTarget(): IntakeTarget {
    return { host: '', clientToken: '' };
  }
  readSetting(_key: string): string | null {
    return null;
  }
  writeSetting(_key: string, _value: string | null): void {}
}

/** The feature with its screens fed by hand: no window is read. */
class Rig {
  readonly core: FakeCore = new FakeCore();
  readonly feature: SessionReplayFeature;
  private color: number = 0;

  constructor(replayRate: number, onError: boolean, sampledForError: boolean = false) {
    this.feature = new SessionReplayFeature(this.core, new SessionReplayConfigurationBuilder(replayRate).build());
    this.core.updateFeatureContext('rum', {
      'application.id': 'app', 'view.id': 'v1', 'session.id': 's1', 'session.sampled': true,
      'session.sampled_for_error': sampledForError, 'session.replay_on_error': onError
    });
  }

  screen(): void {
    const segments: SegmentRecorder = (this.feature as Object as Record<string, Object>)['segments'] as SegmentRecorder;
    const screen: Screen = {
      width: 360, height: 780, wireframes: [{
        id: 1, type: 'shape', x: 0, y: 0, width: 10, height: 10, shapeStyle: { backgroundColor: `#${this.color++}` }
      }]
    };
    segments.onScreen(screen);
  }

  send(type: string): void {
    this.feature.onReceive({ 'type': type, 'session_id': 's1' });
  }

  /** What RUM does when the session errors. */
  error(): void {
    this.send('session_replay_release');
    this.core.updateFeatureContext('rum', { 'session.replay_released': 's1' });
  }
}

export default function heldReplayTests(): void {
  describe('HeldReplay', (): void => {
    it('keepsTheLastMinuteAndTheScreenItStartedOn', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const held: HeldReplay = new HeldReplay();
      held.hold(segment(0, 4000));
      held.hold(segment(5000, 9000)); // on screen until 60000
      held.hold(segment(60000, 64000));
      held.hold(segment(65000, 66000));
      expect(starts(held.take('s1'))).assertEqual('5000,60000,65000');
      expect(held.take('s1').length).assertEqual(0);
    });

    it('keepsTheNewestHoweverOldOrLarge', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const held: HeldReplay = new HeldReplay();
      const third: string = 'x'.repeat(HELD_MAX_CHARS / 3);
      held.hold(segment(1, 2, 's1', third));
      held.hold(segment(3, 4, 's1', third));
      held.hold(segment(5, 6, 's1', third));
      expect(starts(held.take('s1'))).assertEqual('3,5');
      held.hold(segment(7, 8, 's1', 'x'.repeat(HELD_MAX_CHARS + 1)));
      expect(starts(held.take('s1'))).assertEqual('7');
      expect(HELD_DURATION_MS).assertEqual(60000);
    });

    it('holdsOneSessionAtATime', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const held: HeldReplay = new HeldReplay();
      held.hold(segment(1, 2, 's1'));
      held.hold(segment(3, 4, 's2'));
      expect(held.take('s1').length).assertEqual(0);
      expect(starts(held.take('s2'))).assertEqual('3');
    });
  });

  describe('SessionReplayOnError', (): void => {
    it('storesNothingUntilTheErrorThenEverything', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const r: Rig = new Rig(0, true);
      r.screen();
      r.send('flush');
      r.screen();
      expect(r.core.stored.length).assertEqual(0);
      expect(r.core.contexts['session-replay']['error_session_id']).assertEqual('s1');
      expect(r.core.contexts['session-replay']['recorded_session_id']).assertUndefined();
      r.error();
      expect(r.core.stored.length).assertEqual(2); // what was on screen at the error included
      expect(r.core.uploadedNow.join()).assertEqual('false,false');
      expect(r.core.contexts['session-replay']['recorded_session_id']).assertEqual('s1');
      r.screen();
      r.send('flush');
      expect(r.core.stored.length).assertEqual(3); // recorded from there on, as usual
      expect(r.core.uploadedNow[2]).assertTrue();
      expect(r.core.stored.map((s: Segment) => `${s.index_in_view}`).join()).assertEqual('0,1,2');
    });

    it('aSessionThatNeverErrorsStoresNothing', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const r: Rig = new Rig(0, true);
      r.screen();
      r.send('app_background');
      r.send('app_foreground');
      r.screen();
      r.core.updateFeatureContext('rum', { 'session.id': 's2', 'view.id': 'v2' });
      r.screen();
      r.send('sdk_stopping');
      expect(r.core.stored.length).assertEqual(0);
    });

    it('anErrorBeforeTheFirstScreenRecordsFromThere', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const r: Rig = new Rig(0, true);
      r.error();
      r.screen();
      r.send('flush');
      expect(r.core.stored.length).assertEqual(1);
      expect(r.core.contexts['session-replay']['recorded_session_id']).assertEqual('s1');
      expect(r.core.contexts['session-replay']['error_session_id']).assertEqual('s1');
    });

    it('aRevokedConsentForgetsWhatIsHeld', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const r: Rig = new Rig(0, true);
      r.screen();
      r.send('flush');
      r.send('consent_revoked');
      r.error();
      expect(r.core.stored.length).assertEqual(0);
      expect(r.core.contexts['session-replay']['recorded_session_id']).assertUndefined();
      r.screen(); // granted again
      r.send('flush');
      expect(r.core.stored.length).assertEqual(1);
      expect(r.core.contexts['session-replay']['recorded_session_id']).assertEqual('s1');
    });

    it('aSessionTheReplayRateDrewIsRecordedAsEver', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const r: Rig = new Rig(100, true);
      r.screen();
      r.send('flush');
      expect(r.core.stored.length).assertEqual(1);
      expect(r.core.contexts['session-replay']['error_session_id']).assertUndefined();
      expect(r.core.toRum.join()).assertEqual('rum:session_replay_started');
    });

    it('offRecordsNoSessionTheRatesMissed', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      for (const r of [new Rig(0, false), new Rig(100, false, true)]) {
        r.screen();
        r.error();
        r.screen();
        r.send('flush');
        expect(r.core.stored.length).assertEqual(0);
      }
      const both: Rig = new Rig(100, true, true); // kept on error, switch on
      both.screen();
      both.send('flush');
      expect(both.core.stored.length).assertEqual(0);
      both.error();
      expect(both.core.stored.length).assertEqual(1);
    });
  });
}
