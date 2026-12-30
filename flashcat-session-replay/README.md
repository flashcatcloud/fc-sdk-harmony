# @flashcatcloud/session-replay

Session Replay for HarmonyOS NEXT. Records what is on screen as wireframes
(boxes and texts read from the ArkUI inspector tree, no screenshots) and plays
it back next to the RUM session it belongs to.

## Install

```sh
ohpm install @flashcatcloud/session-replay
```

## Usage

```ts
import { FlashcatSessionReplay, SessionReplayConfigurationBuilder } from '@flashcatcloud/session-replay';

// After Flashcat.initialize(...) and FlashcatRum.enable(...):
FlashcatSessionReplay.enable(new SessionReplayConfigurationBuilder(20).build()); // record 20% of RUM sessions
```

By default every text and input is masked (see [Privacy](#privacy)).

To keep the replays of errors, whatever that rate, turn on RUM's
`setSessionReplayOnError`:

```ts
FlashcatRum.enable(new RumConfigurationBuilder(applicationId).setSessionReplayOnError(true).build());
FlashcatSessionReplay.enable(new SessionReplayConfigurationBuilder(0).build()); // replays of errors only
```

A session the replay rate did not draw then keeps the last minute of its replay
in memory. Its first error stores that minute, and the session is recorded from
there on; a session that ends without an error uploads no replay. What is held
is lost when the process is killed first: a native crash or a freeze has no
replay unless the session errored earlier.

Only sessions RUM keeps are recorded, and every segment is filed under the RUM
view on screen when it was recorded. Windows are picked up as the SDK learns of
them; nothing else needs to be wired.

## What is recorded

- Boxes, texts, switches, check boxes, radios, sliders and progress bars, with
  their colours, corner radii and borders; dialogs, alerts and sheets with their
  cards (a background blur is drawn nearly opaque).
- Taps on components that handle a click (`onClick`); a touch on anything else is not
  recorded. Swipes and scrolls show as the content moving.
- Circles, ellipses, rectangles and dividers in their colour; a gradient
  background as its first colour.
- Images, icons, canvases, videos and web views as grey placeholders, and so
  are components that draw themselves (loading spinners, QR codes, ratings, gauges, data panels,
  pattern locks, paths, polygons and lines).
- Approximated: a text keeps its size and colour, not its weight or decoration,
  and a text made of spans takes one colour; rotation, scaling and shadows are
  not drawn.
- An overlay covered by another (a dialog opened over a full-screen cover) is
  drawn as it last was on top: a change in it shows once it is on top again.
  One that was covered before it could be read, or while the window was resized,
  appears then too.
- Not recorded: toasts and other system windows (the keyboard, the system's
  save-password prompt).
- One window at a time: an app showing several windows at once (split screen
  on a tablet or 2-in-1) replays them as one, mixed together.

## Privacy

`setTextAndInputPrivacy` decides how much text is kept: `MASK_ALL` (default)
replaces every character with `x`, `MASK_ALL_INPUTS` masks what is typed into
inputs, `MASK_SENSITIVE_INPUTS` masks only password, e-mail and phone inputs.

Keep the default unless the screens you record show nothing private. A looser
mode records the text on screen as it is:

```ts
import { FlashcatSessionReplay, SessionReplayConfigurationBuilder, TextAndInputPrivacy } from '@flashcatcloud/session-replay';

FlashcatSessionReplay.enable(new SessionReplayConfigurationBuilder(20)
  .setTextAndInputPrivacy(TextAndInputPrivacy.MASK_ALL_INPUTS) // page text kept, inputs masked
  .build());
```

To leave something out entirely, give it an id that starts with
`SESSION_REPLAY_HIDDEN`. The replay shows a grey Hidden box in its place and
nothing inside it is recorded:

```ts
import { SESSION_REPLAY_HIDDEN } from '@flashcatcloud/session-replay';

Row() { Text(this.cardNumber) }.id(`${SESSION_REPLAY_HIDDEN}-card`)
```

## Delivery and cost

Segments are stored on the device and uploaded by the core with the other
features' data, so they survive the app being killed or offline and follow the
tracking consent. A segment is cut every 5 seconds, when the app goes to the
background and when the view changes.

Reading the screen blocks the main thread: on a current phone, about 20–40 ms
for a screen of some fifty components, longer for larger screens and while the
screen animates. To keep that out of scrolling and animations, a screen is read
once it has gone 120 ms without a redraw, and no later than a second after the
first redraw while it keeps redrawing. A screen read before it has settled is read
for the places and texts of its components only, in a fraction of the time. Until
the next full read, once the screen settles or after four such reads, a component
that first appeared during the motion shows without its colours and font. A list,
grid or swiper may give a component to another of its items while it scrolls, so
inside one, buttons and inputs show without their text, and check boxes, switches,
sliders and progress bars are left out, until then. After
each capture the recorder also waits at least ten times as long as the capture took. The replay sample rate (the
`SessionReplayConfigurationBuilder` argument) limits the cost to the sessions
it records; with `setSessionReplayOnError(true)` every session RUM keeps pays it,
and holds up to about 2 MB in memory.
