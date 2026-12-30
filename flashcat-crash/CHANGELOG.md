# Changelog

## 0.10.3

- No changes; released together with `@flashcatcloud/core` 0.10.3.

## 0.10.2

- No changes; released together with `@flashcatcloud/rum` 0.10.2.

## 0.10.1

- Removed: the system's main-thread jank reports (`error.category = "Jank"`,
  `error.type = "MAIN_THREAD_JANK"`), with
  `CrashConfigurationBuilder.setTrackMainThreadJank()` and
  `CrashConfiguration.trackMainThreadJank`. Code that uses either no longer
  compiles: delete it. A jank is a performance signal, not an error, and its
  stack need not show the code that blocked: the system starts sampling once the
  slow task has ended. Slow main-thread work is
  reported as `long_task` events by `@flashcatcloud/rum`, on by default, while
  the app is in the foreground and a view is open. Error
  counts go down where janks were counted. Freezes are reported as before. The
  SDK no longer sets the process-wide `MAIN_THREAD_JANK` sampling config, so the
  app's own one is left alone.

## 0.10.0

- No changes; released together with `@flashcatcloud/session-replay` 0.10.0.

## 0.9.4

- No changes; released together with `@flashcatcloud/rum` 0.9.4.

## 0.9.3

- No changes; released together with `@flashcatcloud/rum` 0.9.3.

## 0.9.2

- An uncaught error that carries a business error code (for example a
  `BusinessError` thrown by a system API such as `resourceManager.getStringSync`)
  is reported once instead of twice. The two error callbacks of the fault now
  agree on its fingerprint; the code itself is in the reported stack.

## 0.9.1

- No changes; released together with `@flashcatcloud/core`, `rum`, `trace` and `axios` 0.9.1.

## 0.9.0

- The thread budget of a crash counts UTF-8 bytes with the runtime's native
  `buffer.byteLength`. A surrogate pair now counts its real 4 bytes instead of
  6, so a dump with emoji in thread names or symbols can keep slightly more
  threads; the 200,000-byte budget itself is unchanged.

## 0.8.2

- No changes; released together with `@flashcatcloud/core`, `rum`, `trace` and `axios` 0.8.2.

## 0.8.1

- Crash and freeze reports carry the system's foreground state at the fault
  as `in_foreground` (`true` or `false`, absent when the system does not say),
  replacing `in_background`.
- A persisted JS crash records whether the app was in the foreground and
  whether its session was drawn by the sample rate, so the next launch reports
  them as they were at the crash. Incidents written by an earlier version
  replay without them.

## 0.8.0

- New: main-thread jank is reported as a handled RUM error in the current
  session (`error.category = "Jank"`, `error.type = "MAIN_THREAD_JANK"`,
  `is_crash = false`) with the stack the system sampled and
  `context.jank.duration_ms`. On by default;
  `CrashConfigurationBuilder.setTrackMainThreadJank(false)` turns it off. On
  API 15+ the module asks the system for stack samples and up to 3 events per
  process; that setting is process-wide.
- Crash and freeze reports say when the system reported the app in the
  background at the fault (`in_background`), so RUM can report a background
  fault of a session without a view in its `Background` view.
- A JS crash of a session that was not sampled, persisted under
  `REPORT_AND_RECOVER` whose restart then failed, stays sampled out. Rewriting
  the incident as an exit lost the flag, so the next launch reported it in a
  session of its own drawn again.

- A native crash raised by the kernel for a fault (`SIGSEGV`, `SIGBUS`,
  `SIGILL`, `SIGFPE`, `SIGTRAP` with a fault code) reports its faulting
  address in `fault_address` (`0x0` for a null pointer dereference). The
  message stays without it, so every occurrence of one fault still shares one
  message. A signal sent by a process (`abort()`, `kill`) has no fault address.
- Crash and freeze reports carry their error type (`error_type`): the signal
  of a native crash (`SIGSEGV`), the exception name of an ArkTS crash
  (`TypeError`, `SyntaxError`, …), the fault name of a freeze
  (`THREAD_BLOCK_6S`, `APP_INPUT_BLOCK`, …).
- A native crash's message names its signal and signal code
  (`SIGSEGV(SEGV_MAPERR)`), followed by the system's reason when it gives one,
  instead of `NativeCrash`. The fault address is not part of it.
- An app freeze's message is a fixed description of its kind
  (`APP_INPUT_BLOCK: User input is not responding`,
  `THREAD_BLOCK_6S: App main thread is not responding`,
  `LIFECYCLE_TIMEOUT: Ability lifecycle timed out`, otherwise
  `App is not responding`). The system's text for one kind varies and can carry
  log status (`User input does not respond!FREEZE_HALF_HIVIEW_LOG write
  success`), which split one freeze into several issues; it is now reported in
  `freeze.reason`. Existing freeze issues are succeeded by new ones once after
  the upgrade, as the message changes.
- An ArkTS crash during launch no longer reports the runtime's
  `SourceMap is not initialized yet` line as the first line of its stack, and
  the line is never taken for the crash's message. A stack replayed from the
  system's crash event now drops the same runtime lines as one captured live
  (also `Cannot get SourceMap info`).

## 0.7.11

- No changes; released together with `@flashcatcloud/rum` 0.7.11.

## 0.7.10

- No changes; released together with `@flashcatcloud/rum` 0.7.10.

## 0.7.9

- No changes; released together with `@flashcatcloud/rum` 0.7.9.

## 0.7.8

- No changes; released together with `@flashcatcloud/rum` 0.7.8.

## 0.7.7

- Crash and freeze reports carry the id of the process that faulted
  (`process_id`), so RUM can tell whether its last view belongs to it.

## 0.7.6

- No changes; released together with `@flashcatcloud/rum` 0.7.6.

## 0.7.5

- Native crashes (`NativeCrash`) and app freezes (`APP_FREEZE`) now report
  every thread of the fault's thread dump as `error.threads` (name, state,
  stack). The faulting thread — the signalled thread for a native crash, the
  blocked main thread for a freeze — is marked `crashed` and listed first;
  the list is capped in size, never dropping the faulting thread. ArkTS
  crashes carry no thread dump and report no threads.
- Process and device memory at the fault (`params.memory`, API 22+) of
  native crashes and freezes are reported as `crash.memory.rss_kb`, `crash.memory.sys_free_kb`,
  `crash.memory.sys_avail_kb` and `crash.memory.sys_total_kb` (KB). ArkTS
  crashes are reported from the SDK's own in-process capture and carry no
  memory.
- App freezes (`APP_FREEZE`) now carry the blocked main thread's stack:
  the frames of the thread whose tid equals the process id are taken from the
  fault's thread dump. Previously the error had no stack.
- The freeze message no longer embeds the watchdog dump's wall-clock time
  (`THREAD_BLOCK_6S: App main thread is not response!`), so repeated freezes
  share one message; the time is kept in the `freeze.dump_started_at`
  attribute.

## 0.7.4

- No changes; released with the other packages.

## 0.7.3

- Whichever live error callback arrives first carries the crash under the
  active policy; an OS build that delivers only `onException` no longer
  leaves `REPORT_THEN_EXIT` / `REPORT_AND_RECOVER` apps running.
- Exception messages are bounded (4096 characters) for parsing and
  persistence, and multi-line or very long messages no longer break
  deduplication between the live report and the platform's APP_CRASH copy.
- `FlashcatCrash.enable` never throws.

## 0.7.2

- New `JsCrashPolicy.REPORT_AND_CONTINUE`: an uncaught main-thread ArkTS
  exception keeps the process running, like `OBSERVE_ONLY`, but is reported as
  a crash (`is_crash: true`) into the live RUM session and counted in the view's
  crash count. It is not gated by `setTrackErrors(false)` and persists no crash
  incident. Use it when the app keeps the process alive on purpose (for example
  next to another crash reporter's JS crash protection) and the crash must still
  count toward the crash rate.
- The two live error callbacks of one fault are deduplicated in either order; a
  fault that repeats after a completed pair is reported again.
- Consumed crash entries are capped at the newest 100, and a fault repeating in
  a loop no longer rewrites the dedup file on every repeat.

## 0.7.1

- Version bump to keep the SDK packages in lockstep (see `@flashcatcloud/rum`
  0.7.1: remote configuration survives app upgrades).

## 0.7.0

- An uncaught exception that terminates the process, in a session that RUM is
  holding back for error-session capture, is no longer persisted or reported
  when the RUM event mapper drops it (see `@flashcatcloud/rum` 0.7.0:
  error-session capture). Other sessions and policies are unchanged.

## 0.6.0

- Version bump to keep the SDK packages in lockstep (see `@flashcatcloud/rum`
  0.6.0: remote configuration).

## 0.5.1

- Version bump to keep the SDK packages in lockstep (see `@flashcatcloud/rum`
  0.5.1: app freezes are now categorized as ANR).

## 0.5.0

- Version bump to keep the SDK packages in lockstep.

## 0.4.0

- Version bump to keep the SDK packages in lockstep.

## 0.3.2

- Version bump to keep the SDK packages in lockstep. Native crashes and freezes
  replayed through this module are now attributed to the session and view that
  died (see `@flashcatcloud/rum` 0.3.2).

## 0.3.1

- Version bump to keep the SDK packages in lockstep (see `@flashcatcloud/core`
  0.3.1: the consent value passed at initialization is authoritative again).

## 0.3.0

- **Behavior change**: `error.stack` now carries frames only. The errorManager
  callback's label lines (`Error name:` / `Error message:` / `Stacktrace:`) and
  the "Cannot get SourceMap info" banner are a callback FORMAT, not stack
  content — shipping them made the backend read `Error name:Error` as the
  exception header, mis-titling issues and polluting the stack view. Crash
  fingerprints are unaffected whenever the stack has real frames (the first
  `at `/`#` line is used); only crashes with no parseable frame at all can hash
  differently than on 0.2.0.
- Exactly-once-oriented delivery: incidents deleted only after RUM acks a
  durable write; replay/watcher deduplicate against each other by fingerprint
  and consumption-time-keyed retention; live/watcher fingerprint parity.
- Original-session attribution snapshot includes view.url and origin sampling.
- Crash-loop guard hardening (atomic sidecars, future-timestamp discard);
  `crash.recovered` downgraded on failed restart; NOT_GRANTED persists no crash
  data while preserving recovery restarts.

## 0.2.0

- Default JS crash behavior is now `REPORT_THEN_EXIT`: the SDK no longer silently keeps the app alive after an uncaught exception (behavior fix); set `JsCrashPolicy.OBSERVE_ONLY` to restore the previous behavior.
- Add synchronous crash-pending persistence, next-launch RUM replay, and live/cross-launch deduplication for ArkTS crash callbacks and `APP_CRASH` fault events.
- Add the three-state `JsCrashPolicy`; `REPORT_AND_RECOVER` now enables HarmonyOS app recovery and restarts after synchronous reporting.
- Add persisted crash-loop protection for recovery restarts, with configurable threshold, rolling window, and cool-down.
- Mark replayed soft-landed crashes with the `crash.recovered` event attribute.

## 0.1.3

- Maintenance release; version aligned across the FlashCat HarmonyOS SDK packages.

## 0.1.2

- Maintenance release; version aligned across the FlashCat HarmonyOS SDK packages.

## 0.1.0

- Initial HarmonyOS crash reporting release.
