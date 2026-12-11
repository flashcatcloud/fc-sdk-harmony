# @flashcatcloud/session-replay

Session Replay for HarmonyOS NEXT. Records what is on screen as wireframes
(boxes and texts read from the ArkUI inspector tree, no screenshots) and plays
it back next to the RUM session it belongs to.

```ts
import { FlashcatSessionReplay, SessionReplayConfigurationBuilder, TextAndInputPrivacy } from '@flashcatcloud/session-replay';

// After Flashcat.initialize(...) and FlashcatRum.enable(...):
FlashcatSessionReplay.enable(new SessionReplayConfigurationBuilder(20) // record 20% of RUM sessions
  .setTextAndInputPrivacy(TextAndInputPrivacy.MASK_SENSITIVE_INPUTS)
  .build());
```

Only sessions RUM keeps are recorded, and every segment is filed under the RUM
view on screen when it was recorded. Windows are picked up as the SDK learns of
them; nothing else needs to be wired.
