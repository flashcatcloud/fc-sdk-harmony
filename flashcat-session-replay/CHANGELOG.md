# Changelog

## Unreleased

- Batches are read, encoded, compressed and sent off the main thread.
- A window that did not redraw is no longer read every five seconds. Reading the
  screen blocks the main thread; it now happens after a redraw, or for a view that
  started without one.
- While the screen scrolls or animates, only the places and texts of its components
  are read, which blocks the main thread for a fraction of the time. Until the
  screen settles, or for a few seconds when it does not, a component that first
  appears during the motion shows without its colours and font. Inside a list, grid
  or swiper, buttons and inputs show without their text, and check boxes, switches
  and sliders are left out.

## 0.10.2

- With RUM's new `setSessionReplayOnError(true)`, a session the replay sample
  rate did not draw is still replayed when it reports an error: the minute before
  the error, then the rest of the session. Off by default.

## 0.10.1

- No changes; released together with `@flashcatcloud/rum` 0.10.1.

## 0.10.0

- New package. Records the app's screens as wireframes (boxes and texts, no
  screenshots) together with taps on clickable components, and uploads them as
  Session Replay segments of the current RUM session and view. Needs RUM.
- Text privacy levels: `MASK_ALL` (default), `MASK_ALL_INPUTS`,
  `MASK_SENSITIVE_INPUTS`. Password fields are always masked. Images, canvases,
  videos and web views are recorded as placeholders.
- Switches, check boxes, radios, sliders, progress bars, circles, ellipses,
  rectangles, dividers, and the cards of dialogs, alerts and sheets are drawn;
  components that draw themselves (loading spinners, QR codes, ratings, gauges) are placeholders.
- Components are drawn in their `zIndex` order, so title bars and tab bars that
  float over the content stay over it.
- An overlay covered by another (a dialog opened over a full-screen cover) stays
  in the replay, drawn as it last was on top: the system describes only the
  topmost one.
- `SESSION_REPLAY_HIDDEN`: a component whose id starts with it is replayed as a
  Hidden box, with nothing inside it recorded.
- An app that loads its first page some time after its window is created is
  recorded from that page on.
- Segments are stored on the device and uploaded with the SDK's other data, so
  they survive the app being killed or offline.
- Swipes are not recorded yet: the system reports gestures to an observer only
  from API 19.
- A screen is read once it has gone 120 ms without a redraw, and no later than
  a second after the first redraw while it keeps redrawing, so captures stay
  out of scrolling and animations. Each read blocks the main thread for about 20–40 ms on a screen
  of some fifty components.
