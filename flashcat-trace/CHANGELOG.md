# Changelog

## Unreleased

- A request that has a `tracestate` but no `traceparent` no longer carries the old `tracestate`
  into the new trace. The value described another trace, and an invalid entry in it could make
  the receiver discard the whole header. Applies to the rcp interceptor and `FlashcatHttp`. A
  request that already has a `traceparent` is still sent unchanged.

## 0.10.3

- No changes; released together with `@flashcatcloud/core` 0.10.3.

## 0.10.2

- No changes; released together with `@flashcatcloud/rum` 0.10.2.

## 0.10.1

- No changes; released together with `@flashcatcloud/rum` 0.10.1.

## 0.10.0

- No changes; released together with `@flashcatcloud/session-replay` 0.10.0.

## 0.9.4

- No changes; released together with `@flashcatcloud/rum` 0.9.4.

## 0.9.3

- No changes; released together with `@flashcatcloud/rum` 0.9.3.

## 0.9.2

- No changes; released together with `@flashcatcloud/crash` 0.9.2.

## 0.9.1

- No changes; released together with `@flashcatcloud/core`, `crash`, `rum` and `axios` 0.9.1.

## 0.9.0

- `stopTracedResource` takes an optional `timing`: the `performanceTiming` of an
  `@ohos.net.http` response. The resource then carries the same phases as one
  made through `FlashcatHttp`.

## 0.8.2

- No changes; released together with `@flashcatcloud/core`, `crash`, `rum` and `axios` 0.8.2.

## 0.8.1

- No changes; released together with `@flashcatcloud/core`, `crash`, `rum` and `axios` 0.8.1.

## 0.8.0

- `FlashcatHttp` and the rcp interceptor hand the network kit's timing of each
  request to RUM, which reports it as the resource's phases. For rcp the
  timing exists only when the session sets
  `requestConfiguration.tracing.collectTimeInfo`, which is off by default; the
  interceptor does not change the session.
- A request to one of the `firstPartyHosts` is marked as first-party on its RUM
  resource, whichever way it was reported (`FlashcatHttp`, rcp,
  `startTracedResource`).

## 0.7.11

- No changes; released together with `@flashcatcloud/rum` 0.7.11.

## 0.7.10

- No changes; released together with `@flashcatcloud/rum` 0.7.10.

## 0.7.9

- No changes; released together with `@flashcatcloud/rum` 0.7.9.

## 0.7.8

- No changes; released together with `@flashcatcloud/rum` 0.7.8.

## 0.7.7

- A failed request reports the network kit's own reason and error code on
  its RUM error (for example `Failed to connect to the server (code
  2300007)`), for `FlashcatHttp` and the rcp interceptor. The kits reject
  with BusinessError objects, which are not `Error` instances, so every
  failure was reported as `network request failed`.

## 0.7.6

- No changes; released together with `@flashcatcloud/rum` 0.7.6.

## 0.7.5

- `stopTracedResource` / `failTracedResource` ignore a missing key instead
  of throwing.

## 0.7.4

- No changes; released with the other packages.

## 0.7.3

- **Behavior change:** with no `setFirstPartyHosts` configured, trace headers
  are injected nowhere (previously: into every request, third parties
  included). List the hosts that should receive them.
- The rcp interceptor and `FlashcatHttp` never stop, fail or alter the host's
  request: telemetry failures are contained, the host's rejection is passed
  through unchanged (non-Error values included), and `FlashcatHttp` no
  longer writes headers into the caller's options.
- `FlashcatTrace.enable`, `startTracedResource`, `stopTracedResource`,
  `failTracedResource` and `getHeaders` never throw.

## 0.7.2

- Version bump to keep the SDK packages in lockstep (see `@flashcatcloud/crash`
  0.7.2: `REPORT_AND_CONTINUE` crash policy).

## 0.7.1

- Version bump to keep the SDK packages in lockstep (see `@flashcatcloud/rum`
  0.7.1: remote configuration survives app upgrades).

## 0.7.0

- Version bump to keep the SDK packages in lockstep (see `@flashcatcloud/rum`
  0.7.0: error-session capture).

## 0.6.0

- Version bump to keep the SDK packages in lockstep (see `@flashcatcloud/rum`
  0.6.0: remote configuration).

## 0.5.1

- Version bump to keep the SDK packages in lockstep (see `@flashcatcloud/rum`
  0.5.1: app freezes are now categorized as ANR).

## 0.5.0

- Version bump to keep the SDK packages in lockstep.

## 0.4.0

- **Breaking**: `FlashcatHttp.hostOf()` removed. Host parsing moved behind the
  first-party gate inside the SDK and the method had no callers left; it was a
  URL helper on a public class rather than part of what this package does.
  Applications that called it can extract the host themselves — it was a plain
  string operation with no SDK state behind it.
- `FlashcatTrace.startTracedResource(url, method, injectTrace?)` +
  `stopTracedResource` / `failTracedResource`: report a request as a RUM
  resource from any network stack the SDK cannot instrument itself — axios, a
  custom client, a WebSocket handshake. Returns the `traceparent` /
  `tracestate` to send, with consent and first-party gating, sampled-only trace
  correlation and the decimal `_dd.span_id` encoding all handled inside the SDK.
  Requires `setTrackNetworkRequests(true)`, like every other network path.
- `FlashcatHttp` now builds on the same entry point instead of duplicating the
  injection and resource-lifecycle logic.

## 0.3.2

- Version bump to keep the SDK packages in lockstep.

## 0.3.1

- Version bump to keep the SDK packages in lockstep (see `@flashcatcloud/core`
  0.3.1: the consent value passed at initialization is authoritative again).

## 0.3.0

- `_dd.span_id` emitted as unsigned decimal (RUM↔APM correlation fixed).
- Trace ids attached to RUM resources only for SAMPLED traces; rcp interceptor
  honors `firstPartyHosts`; `getHeaders(url?)` applies the first-party gate;
  IPv6 literals parsed correctly; dead-core guard after stop().

## 0.2.0

- Version bump to keep the SDK packages in lockstep.

## 0.1.3

- Maintenance release; version aligned across the FlashCat HarmonyOS SDK packages.

## 0.1.2

- Put the `dd=` vendor entry first in the W3C `tracestate` header (upstream convention).

## 0.1.0

- Initial HarmonyOS trace propagation release.
