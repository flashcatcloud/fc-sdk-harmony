import { Flashcat, SdkCore } from '@flashcatcloud/core';
import { SessionReplayConfiguration } from './SessionReplayConfiguration';
import { SessionReplayFeature } from './internal/SessionReplayFeature';

/**
 * Session Replay: records what is on screen as wireframes (boxes and texts, no
 * screenshots) and plays it back next to the RUM session. Needs RUM: only RUM
 * sessions are recorded, each segment filed under its RUM view.
 */
export class FlashcatSessionReplay {
  /** Call after `Flashcat.initialize` and `FlashcatRum.enable`. */
  static enable(configuration: SessionReplayConfiguration, sdkCore?: SdkCore): void {
    const core: SdkCore = sdkCore ?? Flashcat.getInstance();
    core.registerFeature(new SessionReplayFeature(core, configuration));
  }
}
