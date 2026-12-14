# @flashcatcloud/core

FlashCat HarmonyOS SDK core package.

This package provides SDK initialization, configuration, context collection,
message bus, local persistence, batched upload, and privacy consent primitives
used by the feature packages.

## Install

```sh
ohpm install @flashcatcloud/core
```

## Usage

```ts
import { Flashcat, ConfigurationBuilder, FlashcatSite, TrackingConsent } from '@flashcatcloud/core';

const config = new ConfigurationBuilder('<client-token>', 'prod')
  .useSite(FlashcatSite.CN)
  .setService('my-harmony-app')
  .build();

Flashcat.initialize(context, config, TrackingConsent.GRANTED);
```

Pass the context of the module the SDK runs in: the `AbilityStage` or
`UIAbility` context (or `this.context` of an extension declared in that module),
not `getApplicationContext()`. The SDK stores events under that context's
`filesDir` and the consent record in that context's preferences, so the main
process and the upload extension (see [Deferred upload](#deferred-upload-optional-background-delivery))
must use contexts of the same module to share them.

Every event carries the app version from the bundle's `versionName`. To report a
different one (for example a hot-update build), set it on the builder:

```ts
new ConfigurationBuilder('<client-token>', 'prod').setVersion('2.4.0-hotfix')
```

Use the same value in the upload extension's configuration.

## Permissions

Declare in your app's `module.json5` (`requestPermissions`):

- `ohos.permission.INTERNET` — required; uploads fail without it.
- `ohos.permission.GET_NETWORK_INFO` — optional but recommended; without it the
  `connectivity` context on every event degrades to `maybe` (unknown) instead of
  the real network status/interfaces.

## Storage

Events are written to memory-mapped files by a small native library that ships
inside this package (`libflashcat_storage.so`, for arm64-v8a devices and the
x86_64 emulator); there is nothing to configure. A stored event survives the
app being killed, a native crash or a freeze (not a power loss), and is
uploaded on the next launch or by the upload extension. Each feature keeps up to two 512 KB files reserved in advance, besides
its 4 MB upload quota. When the disk is full, new events are dropped instead of
risking a crash, until space is free again.

## Upload pacing

Event uploads share the uplink with the app's own requests. On a narrow
connection that competition is measurable, so three settings control how much
airtime the SDK takes. They are the same three the Android, iOS, and Flutter
SDKs expose, with the same names and the same values — tuning advice transfers
between platforms unchanged.

```ts
import { UploadFrequency, BatchSize, BatchProcessingLevel } from '@flashcatcloud/core';

const config = new ConfigurationBuilder('<client-token>', 'prod')
  .setUploadFrequency(UploadFrequency.RARE)              // default AVERAGE
  .setBatchSize(BatchSize.LARGE)                         // default MEDIUM
  .setBatchProcessingLevel(BatchProcessingLevel.LOW)     // default MEDIUM
  .build();
```

| Setting | Cases | Default |
|---|---|---|
| `setUploadFrequency` | `FREQUENT` 500 ms · `AVERAGE` 2 s · `RARE` 5 s | `AVERAGE` |
| `setBatchSize` | `SMALL` 3 s · `MEDIUM` 10 s · `LARGE` 35 s | `MEDIUM` |
| `setBatchProcessingLevel` | `LOW` 1 · `MEDIUM` 20 · `HIGH` 100 batches per cycle | `MEDIUM` |

- **`setBatchSize`** is how long the active batch collects events before it is
  rolled and becomes drainable. Larger packs more events into each request and
  compresses better, so the same events cost fewer bytes. The cost is latency: an
  event can wait this long before it is eligible to ship (`Flashcat.flush()` and
  backgrounding still roll it early).
- **`setBatchProcessingLevel`** is how many batches ship back-to-back before the
  cycle yields for one interval. This is what bounds a burst: at `HIGH`, a
  backlog built up while offline drains in one near-uninterrupted run.

**If the app has latency-sensitive requests on a narrow uplink**, set
`BatchProcessingLevel.LOW` and `BatchSize.LARGE`.

**If uploads must not overlap one specific operation at all**, pacing is not
enough — a cycle already in flight cannot be recalled. Gate uploads instead:
`Flashcat.setTrackingConsent(TrackingConsent.PENDING)` stops every drain and
buffers new events; `GRANTED` migrates the buffer back and resumes. Keep the
pause short — the buffer is capped at 4 MB and evicts its oldest events when full.
Do not use `NOT_GRANTED` for this: it wipes collected data rather than buffering.

**If event volume itself is the problem**, pacing only redistributes bytes.
Reduce events at the source with `RumConfigurationBuilder`'s
`setSessionSampleRate` (drops whole sessions before anything is written) or
`setEventMapper` returning `null` (drops individual events before they reach
disk).

> A batch becomes visible to uploads only once it is complete, so the main
> process and the upload extension may use different batch windows without
> losing data. Building the configuration once and sharing it is still the
> recommended shape — see below.

## Deferred upload (optional, background delivery)

Uploads normally happen while the app runs. To also deliver batches when the
system grants background time (charging / Wi-Fi windows), declare a
`WorkSchedulerExtensionAbility` and point the SDK at it:

```ts
// main process init
const config = new ConfigurationBuilder('<client-token>', 'prod')
  .setDeferredUploadWork('UploadExtAbility')   // ability name from module.json5
  .build();
Flashcat.initialize(context, config, TrackingConsent.PENDING);
```

```ts
// UploadExtAbility.ets — the extension runs in a SEPARATE process
import { WorkSchedulerExtensionAbility, workScheduler } from '@kit.BackgroundTasksKit';
import { Flashcat } from '@flashcatcloud/core';

export default class UploadExtAbility extends WorkSchedulerExtensionAbility {
  async onWorkStart(_work: workScheduler.WorkInfo): Promise<void> {
    // NOT plain initialize: this entry point acts only on the user's last
    // persisted consent decision and never writes consent/identity back.
    Flashcat.initializeForDeferredUpload(this.context, buildTheSameConfig());
    await Flashcat.flushAndWait();
  }
  onWorkStop(_work: workScheduler.WorkInfo): void {}
}
```

Both processes must initialize with a context of the same module: the main
process with its `AbilityStage` or `UIAbility` context, the extension with its
own `this.context`, the extension being declared in that module. Do not pass
`getApplicationContext()` in either. The SDK keeps events under the context's
`filesDir` and the consent record in the context's preferences; with contexts
of different modules (or the application context on one side), the extension
sees neither the app's events nor its consent, and deferred upload silently
uploads nothing.

The persisted job is registered only while consent is GRANTED and is cancelled
on revocation and on SDK stop.

## License

Apache-2.0
