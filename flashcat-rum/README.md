# @flashcatcloud/rum

FlashCat HarmonyOS RUM package.

This package provides RUM sessions, views, actions, resources, errors, and event
mapping support. It depends on `@flashcatcloud/core`.

## Install

```sh
ohpm install @flashcatcloud/rum
```

## Usage

```ts
import { FlashcatRum, GlobalRumMonitor, RumConfigurationBuilder } from '@flashcatcloud/rum';

const rumConfig = new RumConfigurationBuilder('<application-id>')
  .setTrackUserInteractions(true)
  .setTrackNetworkRequests(true)
  .build();

FlashcatRum.enable(rumConfig);
GlobalRumMonitor.get().startView('home', 'Home');
```

## Instrumentation coverage (read before integrating)

- **Network resources** require `setTrackNetworkRequests(true)` AND one of the
  instrumented paths: the rcp interceptor (`FlashcatTrace.interceptor()`), the
  `FlashcatHttp.request` wrapper, or manual `startResource`/`stopResource`.
  Plain `@ohos.net.http` calls are NOT hooked automatically.
- **Frames and app launch timing** need no call: the SDK hooks each ability's
  window when its window stage is created, before its first frame, and lets it
  go when the window stage is destroyed. An SDK initialized after the window
  came up (once a consent prompt is answered, say) hooks the window on top at
  initialization; that launch's timing is not reported. Initialize the SDK and
  enable RUM in `AbilityStage.onCreate` for every launch to be timed. Apps that
  already call `startViewTracking(ctx)` / `stopViewTracking(ctx)` keep working;
  the same ability is never hooked twice.
- **View auto-tracking** with `setTrackNavigation(true)` (off by default) covers
  `router` pages and the destinations of a `Navigation`.
  - A destination's view is named after its route name, dialogs
    (`NavDestinationMode.DIALOG`) included; its parameters are never read. Going
    back starts a new view of the destination shown again.
  - A `Navigation` showing its own content reports the page it is in. When the
    app pushes its first destination as the page opens, that page has a view of a
    few milliseconds first.
  - Not views: switching `Tabs`, or content shown by a condition. Call
    `startView` for those.
  - RUM enabled once a page is on screen, after a consent dialog say, reports
    from the next navigation on.
  - With a `Navigation` in each tab, switching tabs is not a navigation: the
    view stays that of the destination opened last, until the next one.
  - An app that calls `startView` itself for its destinations should drop those
    calls or leave the option off, or each destination is reported twice.
- **Tap tracking** with `setTrackUserInteractions(true)` (off by default)
  records a `tap` action for every tap on a control with a click handler, in
  the main window and the sub-windows of each ability, dialogs, sheets and
  menus included. Nothing has to be called.
  - The action is named after the component's `id`, else the caption of a
    `Button`, `MenuItem` or tab, else the component type (`Row`, `Image`, …). Other
    text on screen, and anything typed, is never read. Give the controls you
    care about an `.id(...)`. Ids and captions are sent as they are: when one is
    built from personal data (`.id('contact_' + name)`, `Button(phoneNumber)`),
    edit or drop the action in `setEventMapper`.
  - `FlashcatRum.trackTap(name, attributes)` in the click handler (or
    `addAction` with `RumActionType.TAP`) chooses the name: it replaces the
    automatic action of that tap when called within 500 ms of it and before
    the view, session, user or consent changes or an error is reported. Called
    later, both are recorded.
  - Controls that only handle `onTouch` are not seen: call `trackTap` there.

## Automatic error capture

RUM registers both `errorManager.on('error')` and
`errorManager.on('unhandledRejection')`. The error observer captures uncaught
main-thread ArkTS exceptions. Unhandled Promise rejections are reported as
ordinary, non-crashing RUM errors with `error.source_type: promise`; they do not
enter the crash-policy path.

## Crash policies

When `@flashcatcloud/crash` is enabled, that module governs the behavior of
uncaught main-thread ArkTS exceptions. See the
[crash module documentation](../flashcat-crash/README.md) for
`REPORT_THEN_EXIT`, `REPORT_AND_RECOVER`, `REPORT_AND_CONTINUE`, and
`OBSERVE_ONLY`.

`REPORT_THEN_EXIT` is now the default. This is a behavior change: initializing
the SDK previously suppressed the host app's exit after an uncaught ArkTS
exception. The default now reports synchronously and restores exit semantics.

Without `@flashcatcloud/crash`, RUM applies the same default itself: an uncaught
main-thread ArkTS exception is reported as a crash (`is_crash: true`) into the
current session and the process exits, as it would without the SDK. (Before
0.7.3 the app kept running after the exception.)

An app that keeps itself running after an uncaught exception on purpose — its
own `errorManager` observer, or another crash reporter's JS crash protection —
must enable `@flashcatcloud/crash` with `REPORT_AND_CONTINUE` or `OBSERVE_ONLY`;
RUM cannot see another observer and otherwise ends the process.

## License

Apache-2.0
