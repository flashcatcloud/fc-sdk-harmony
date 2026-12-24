import { TextAndInputPrivacy } from './internal/WireframeBuilder';

/** Configuration for Session Replay. Built with {@link SessionReplayConfigurationBuilder}. */
export class SessionReplayConfiguration {
  /** Percentage [0,100] of RUM-sampled sessions that are recorded. */
  readonly replaySampleRate: number;
  /** How much of the text on screen is recorded. Default MASK_ALL. */
  readonly textAndInputPrivacy: TextAndInputPrivacy;

  constructor(replaySampleRate: number, textAndInputPrivacy: TextAndInputPrivacy) {
    this.replaySampleRate = Math.min(100, Math.max(0, replaySampleRate));
    this.textAndInputPrivacy = textAndInputPrivacy;
  }
}

export class SessionReplayConfigurationBuilder {
  private readonly replaySampleRate: number;
  private textAndInputPrivacy: TextAndInputPrivacy = TextAndInputPrivacy.MASK_ALL;

  /** @param replaySampleRate percentage [0,100] of RUM-sampled sessions to record. */
  constructor(replaySampleRate: number) {
    this.replaySampleRate = replaySampleRate;
  }

  setTextAndInputPrivacy(privacy: TextAndInputPrivacy): SessionReplayConfigurationBuilder {
    this.textAndInputPrivacy = privacy;
    return this;
  }

  build(): SessionReplayConfiguration {
    return new SessionReplayConfiguration(this.replaySampleRate, this.textAndInputPrivacy);
  }
}
