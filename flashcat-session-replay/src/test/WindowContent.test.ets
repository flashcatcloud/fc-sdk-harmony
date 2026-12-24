import { describe, expect, it, Level, Size, TestType } from '@ohos/hypium';
import { UIContext } from '@kit.ArkUI';
import { SdkCore } from '@flashcatcloud/core';
import { SessionReplayConfigurationBuilder } from '../main/ets/SessionReplayConfiguration';
import { SessionReplayFeature } from '../main/ets/internal/SessionReplayFeature';
import { uiContextOnceLoaded } from '../main/ets/internal/WindowRecorder';

/** The part of a main window and its stage the recorder uses. */
interface FakeMainWindow {
  getUIContext: () => UIContext;
}

interface FakeStage {
  getMainWindowSync: () => FakeMainWindow;
}

/** An ability whose window has no page, and so no UIContext, until loadContent(). */
class FakeAbility {
  looks: number = 0;
  observed: string[] = [];
  readonly windowStage: FakeStage;
  private loaded: boolean = false;

  constructor() {
    const ui: UIContext = {
      getUIObserver: () => ({
        on: (type: string): void => { this.observed.push(type); },
        off: (_type: string): void => {}
      })
    } as Object as UIContext;
    this.windowStage = {
      getMainWindowSync: (): FakeMainWindow => ({
        getUIContext: (): UIContext => {
          this.looks++;
          if (!this.loaded) {
            throw new Error('Uicontent is nullptr');
          }
          return ui;
        }
      })
    };
  }

  loadContent(): void {
    this.loaded = true;
  }
}

function wait(ms: number): Promise<void> {
  return new Promise<void>((resolve: () => void) => setTimeout(resolve, ms));
}

function newFeature(): SessionReplayFeature {
  const core: Record<string, Object> = {
    'setEventReceiver': (): void => {},
    'removeEventReceiver': (): void => {},
    'liveWindowContexts': (): Object[] => [],
    'getFeature': (): null => null,
    'getContext': (): Object => ({ 'featureContext': {} } as Record<string, Object>),
    'getTrackingConsent': (): string => 'granted'
  };
  const feature: SessionReplayFeature = new SessionReplayFeature(core as Object as SdkCore,
    new SessionReplayConfigurationBuilder(100).build());
  feature.onInitialize();
  return feature;
}

export default function windowContentTests(): void {
  describe('WindowContent', () => {
    it('waitsForThePageTheAppLoadsLater', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
      const ability: FakeAbility = new FakeAbility();
      setTimeout(() => ability.loadContent(), 10);
      const found: UIContext | null = await uiContextOnceLoaded(ability, () => true, 1);
      expect(found !== null).assertTrue();
      expect(ability.looks > 1).assertTrue();
    });

    it('stopsLookingOnceTheWindowIsGone', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
      const ability: FakeAbility = new FakeAbility();
      const found: UIContext | null = await uiContextOnceLoaded(ability, () => ability.looks < 2, 1);
      expect(found).assertNull();
      expect(ability.looks).assertEqual(2);
    });

    it('givesUpOnAContextWithoutWindows', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
      let message: string = '';
      try {
        await uiContextOnceLoaded({} as Record<string, Object>, () => true, 1);
      } catch (e) {
        message = (e as Error).message;
      }
      expect(message).assertEqual('the context has no window stage');
    });

    it('recordsAWindowOnceItsPageIsLoaded', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
      const feature: SessionReplayFeature = newFeature();
      const ability: FakeAbility = new FakeAbility();
      feature.onReceive({ 'type': 'window_stage_created', 'context': ability });
      // Told twice: still one recorder.
      feature.onReceive({ 'type': 'window_stage_created', 'context': ability });
      ability.loadContent();
      await wait(300);
      expect(ability.observed.join(',')).assertEqual('willDraw,didLayout,willClick');
      feature.onStop();
    });

    it('forgetsAWindowDestroyedOrStoppedBeforeItsPage', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0,
      async (): Promise<void> => {
        const feature: SessionReplayFeature = newFeature();
        const destroyed: FakeAbility = new FakeAbility();
        const stopped: FakeAbility = new FakeAbility();
        feature.onReceive({ 'type': 'window_stage_created', 'context': destroyed });
        feature.onReceive({ 'type': 'window_stage_destroyed', 'context': destroyed });
        feature.onReceive({ 'type': 'window_stage_created', 'context': stopped });
        feature.onStop();
        destroyed.loadContent();
        stopped.loadContent();
        await wait(300);
        expect(destroyed.observed.length + stopped.observed.length).assertEqual(0);
      });
  });
}
