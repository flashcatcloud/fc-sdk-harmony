import { describe, expect, it, Level, Size, TestType } from '@ohos/hypium';
import { common } from '@kit.AbilityKit';
import { fileIo } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import storage from 'libflashcat_storage.so';
import { Configuration, ConfigurationBuilder } from '../main/ets/config/Configuration';
import { TrackingConsent } from '../main/ets/privacy/TrackingConsent';
import { FlashcatCore } from '../main/ets/internal/FlashcatCore';
import { EventWriter, Feature, FeatureScope } from '../main/ets/api/feature/Feature';
import { FlashcatContext, UserInfo } from '../main/ets/api/context/FlashcatContext';
import { Flashcat } from '../main/ets/Flashcat';
import { SdkCore } from '../main/ets/api/SdkCore';
import { FlashcatLog } from '../main/ets/internal/FlashcatLog';
import { UploadScheduler } from '../main/ets/internal/upload/UploadScheduler';
import { UploadPersistence, Batch } from '../main/ets/internal/persistence/FilePersistenceStrategy';
import { BatchUploader, UploadStatus } from '../main/ets/internal/upload/DataUploader';

function delay(ms: number): Promise<void> {
  return new Promise<void>((resolve: () => void) => setTimeout(resolve, ms));
}

/** Storage whose first read throws (a transient file-system failure), then is empty. */
class FlakyPersistence implements UploadPersistence {
  reads: number = 0;
  recovery(): Promise<void> | null {
    return null;
  }

  readNextBatch(): Batch | null {
    this.reads += 1;
    if (this.reads === 1) {
      throw new Error('EIO');
    }
    return null;
  }
  deleteBatch(_batchId: string): void {}
  setAside(_batch: Batch): void {}

  restoreBatch(_batch: Batch): void {}
}

/** Hands out one batch, then nothing; records what was handed back. */
class OneBatchPersistence implements UploadPersistence {
  private given: boolean = false;
  readonly restored: string[] = [];
  recovery(): Promise<void> | null {
    return null;
  }

  readNextBatch(): Batch | null {
    if (this.given) {
      return null;
    }
    this.given = true;
    return { batchId: 'b-1', path: '' };
  }
  deleteBatch(_batchId: string): void {}
  setAside(_batch: Batch): void {}

  restoreBatch(batch: Batch): void {
    this.restored.push(batch.batchId);
  }
}

class ThrowingUploader implements BatchUploader {
  async upload(_batch: Batch): Promise<UploadStatus> {
    throw new Error('http unavailable');
  }
}

/** Always has a batch to hand out. */
class EndlessBatches implements UploadPersistence {
  private seq: number = 0;
  recovery(): Promise<void> | null {
    return null;
  }

  readNextBatch(): Batch | null {
    this.seq += 1;
    return { batchId: `b-${this.seq}`, path: '' };
  }
  deleteBatch(_batchId: string): void {}
  setAside(_batch: Batch): void {}

  restoreBatch(_batch: Batch): void {}
}

/** Fails every upload after a delay, like a request that runs into its timeout. */
class SlowFailingUploader implements BatchUploader {
  async upload(_batch: Batch): Promise<UploadStatus> {
    await delay(150);
    return UploadStatus.RETRY;
  }
}

class NeverUploader implements BatchUploader {
  async upload(_batch: Batch): Promise<UploadStatus> {
    return UploadStatus.SUCCESS;
  }
}

let instanceSeq: number = 0;

function fakeContext(): common.Context {
  const ctx: Record<string, Object> = {
    'filesDir': `/tmp/flashcat-host-safety-test-${Date.now()}-${instanceSeq++}`,
    'getApplicationContext': (): Record<string, Object> => {
      return {
        'on': (): void => {},
        'off': (): void => {}
      } as Record<string, Object>;
    }
  };
  return ctx as Object as common.Context;
}

class NoopFeature implements Feature {
  readonly name: string = 'rum';
  onInitialize(): void {}
  onStop(): void {}
}

/** A feature that fails at start or at stop, and records whether it was stopped. */
class FaultyFeature implements Feature {
  readonly name: string;
  private readonly failInit: boolean;
  private readonly failStop: boolean;
  stopped: boolean = false;

  constructor(name: string, failInit: boolean, failStop: boolean) {
    this.name = name;
    this.failInit = failInit;
    this.failStop = failStop;
  }
  onInitialize(): void {
    if (this.failInit) {
      throw new Error('init failed');
    }
  }
  onStop(): void {
    this.stopped = true;
    if (this.failStop) {
      throw new Error('stop failed');
    }
  }
}

function batchFiles(filesDir: string): number {
  return fileIo.listFileSync(`${filesDir}/flashcat/rum`).filter((n: string) => n.endsWith('.ndjson')).length;
}

function writeForced(core: FlashcatCore, event: Record<string, Object>): void {
  const scope: FeatureScope | null = core.getFeature('rum');
  if (scope !== null) {
    scope.withWriteContext((_context: FlashcatContext, writer: EventWriter) => {
      writer.write(event, true);
    });
  }
}

function write(core: FlashcatCore, event: Record<string, Object>): boolean {
  const scope: FeatureScope | null = core.getFeature('rum');
  let written: boolean = false;
  if (scope !== null) {
    scope.withWriteContext((_context: FlashcatContext, writer: EventWriter) => {
      written = writer.write(event);
    });
  }
  return written;
}

export default function hostSafetyTests(): void {
  describe('HostSafety', (): void => {
    it('anEventThatCannotBeSerializedIsDroppedNotThrown',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
        const core: FlashcatCore = new FlashcatCore(`hs-${instanceSeq++}`, fakeContext(),
          new ConfigurationBuilder('token', 'prod').build(), TrackingConsent.GRANTED);
        core.initialize();
        core.registerFeature(new NoopFeature());
        // A host attribute holding a cycle: JSON.stringify throws on it.
        const cyclic: Record<string, Object> = {};
        cyclic['self'] = cyclic;
        let threw: boolean = false;
        let written: boolean = true;
        try {
          written = write(core, { 'type': 'action', 'context': cyclic });
        } catch (_e) {
          threw = true;
        }

        expect(threw).assertFalse();
        expect(written).assertFalse();
        // Negative control: an ordinary event is still written.
        expect(write(core, { 'type': 'action', 'context': { 'k': 'v' } })).assertTrue();
        core.stop();
      });

    it('aNullUserIsTreatedAsNoUser',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
        // Every event reads the user's fields: a null user would fail each one.
        const core: FlashcatCore = new FlashcatCore(`hs-${instanceSeq++}`, fakeContext(),
          new ConfigurationBuilder('token', 'prod').build(), TrackingConsent.GRANTED);
        core.initialize();
        core.setUserInfo(null as Object as UserInfo);
        expect(JSON.stringify(core.getContext().user)).assertEqual('{}');
        core.stop();
      });

    it('offlineErrorsDoNotOpenABatchFileEach',
      TestType.FUNCTION | Size.MEDIUMTEST | Level.LEVEL0, async (): Promise<void> => {
        // The unit-test network always fails: the first forced error triggers an
        // upload that fails, and the scheduler backs off. Errors written during
        // the backoff must join the active batch instead of each closing it.
        const context: common.Context = fakeContext();
        const filesDir: string = (context as Object as Record<string, Object>)['filesDir'] as string;
        const core: FlashcatCore = new FlashcatCore(`hs-${instanceSeq++}`, context,
          new ConfigurationBuilder('token', 'prod').build(), TrackingConsent.GRANTED);
        core.initialize();
        core.registerFeature(new NoopFeature());
        writeForced(core, { 'type': 'error', 'n': 0 });
        await delay(300); // the triggered upload fails; backoff starts
        const before: number = batchFiles(filesDir);
        for (let i: number = 1; i <= 20; i++) {
          writeForced(core, { 'type': 'error', 'n': i });
        }
        // At most one new (active) batch for all 20, not one per error.
        expect(batchFiles(filesDir) - before <= 1).assertTrue();
        core.stop();
      });

    it('hostCallsOnAnInstanceThatDoesNotExistAreNoOps',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        let threw: boolean = false;
        try {
          Flashcat.setTrackingConsent(TrackingConsent.GRANTED, 'never-initialized');
          Flashcat.flush('never-initialized');
          await Flashcat.flushAndWait('never-initialized');
          Flashcat.stopInstance('never-initialized');
        } catch (_e) {
          threw = true;
        }
        expect(threw).assertFalse();
      });

    it('aStoppedCoreAcceptsNoNewFeature',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
        const core: FlashcatCore = new FlashcatCore(`hs-${instanceSeq++}`, fakeContext(),
          new ConfigurationBuilder('token', 'prod').build(), TrackingConsent.GRANTED);
        core.initialize();
        core.stop();
        core.registerFeature(new NoopFeature());
        expect(core.getFeature('rum') === null).assertTrue();
      });

    it('aFeatureThatFailsToStartOrStopNeverReachesTheHost',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
        const core: FlashcatCore = new FlashcatCore(`hs-${instanceSeq++}`, fakeContext(),
          new ConfigurationBuilder('token', 'prod').build(), TrackingConsent.GRANTED);
        core.initialize();
        const failsToStop: FaultyFeature = new FaultyFeature('trace', false, true);
        const healthy: FaultyFeature = new FaultyFeature('crash', false, false);
        let threw: boolean = false;
        let registeredAfterFailedStart: boolean = false;
        try {
          core.registerFeature(new FaultyFeature('rum', true, false));
          // Kept registered: what it set up before failing stays consistent with it.
          registeredAfterFailedStart = core.getFeature('rum') !== null;
          core.registerFeature(failsToStop);
          core.registerFeature(healthy);
          core.stop();
        } catch (_e) {
          threw = true;
        }
        expect(threw).assertFalse();
        expect(registeredAfterFailedStart).assertTrue();
        expect(failsToStop.stopped).assertTrue();
        expect(healthy.stopped).assertTrue(); // stopped although an earlier feature failed
      });

    it('aMissingNativeLibraryIsReportedOnceAndNothingIsStored',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
        // The import reads as undefined, as on a device whose HAP left the library out.
        const native: Record<string, Object> = storage as Object as Record<string, Object>;
        const hilogKit: Record<string, Object> = hilog as Object as Record<string, Object>;
        const realError: Object = hilogKit['error'];
        const errors: string[] = [];
        hilogKit['error'] = (_domain: number, _tag: string, _format: string, message: string): void => {
          errors.push(message);
        };
        FlashcatLog.setEnabled(false); // the default: only what the integrator must see is logged
        const ctx: common.Context = fakeContext();
        const filesDir: string = (ctx as Object as Record<string, Object>)['filesDir'] as string;
        // A feature dir an earlier launch left: the upload extension would open it.
        fileIo.mkdirSync(`${filesDir}/flashcat/rum`, true);
        const name: string = `hs-missing-${instanceSeq++}`;
        const config: Configuration = new ConfigurationBuilder('token', 'prod').build();
        let threw: boolean = false;
        let errorsAfterInit: number = -1;
        let errorsAfterExtension: number = -1;
        let started: boolean = true;
        let written: boolean = true;
        native['unitTestMissing'] = true;
        try {
          // Persists GRANTED for the extension; initialize alone stores nothing.
          Flashcat.initialize(ctx, config, TrackingConsent.GRANTED, name);
          Flashcat.stopInstance(name);
          errorsAfterInit = errors.length;
          Flashcat.initializeForDeferredUpload(ctx, config, name);
          errorsAfterExtension = errors.length;
          Flashcat.stopInstance(name);
          const core: SdkCore = Flashcat.initialize(ctx, config, TrackingConsent.GRANTED, name) as SdkCore;
          core.registerFeature(new NoopFeature());
          core.registerFeature(new FaultyFeature('crash', false, false));
          started = core.getFeature('rum') !== null || core.getFeature('crash') !== null;
          written = write(core as Object as FlashcatCore, { 'type': 'action' });
          Flashcat.stopInstance(name);
        } catch (_e) {
          threw = true;
        } finally {
          native['unitTestMissing'] = false;
          hilogKit['error'] = realError;
        }
        expect(threw).assertFalse();
        expect(errorsAfterInit).assertEqual(0);
        expect(errorsAfterExtension).assertEqual(1); // the upload extension reports it too
        expect(errors.length).assertEqual(1); // once per process, not once per feature
        expect(errors[0].includes('libflashcat_storage.so could not be loaded: the SDK records nothing')).assertTrue();
        expect(started).assertFalse();
        expect(written).assertFalse();
        expect(fileIo.listFileSync(`${filesDir}/flashcat/rum`).length).assertEqual(0);
        // Negative control: with the library back, the same feature starts and stores.
        const core: SdkCore = Flashcat.initialize(ctx, config, TrackingConsent.GRANTED, name) as SdkCore;
        core.registerFeature(new NoopFeature());
        expect(write(core as Object as FlashcatCore, { 'type': 'action' })).assertTrue();
        Flashcat.stopInstance(name);
      });

    it('aClaimedBatchIsHandedBackWhenTheUploadThrows',
      TestType.FUNCTION | Size.MEDIUMTEST | Level.LEVEL0, async (): Promise<void> => {
        const persistence: OneBatchPersistence = new OneBatchPersistence();
        const scheduler: UploadScheduler = new UploadScheduler(persistence, new ThrowingUploader(), 20, 10);
        scheduler.start();
        await delay(150);
        scheduler.stop();
        expect(persistence.restored.length).assertEqual(1);
      });

    it('aRetryInFlightCountsAsBackingOff',
      TestType.FUNCTION | Size.MEDIUMTEST | Level.LEVEL0, async (): Promise<void> => {
        // Offline, a retry runs until its timeout: errors written meanwhile must
        // not each close a batch either.
        const scheduler: UploadScheduler = new UploadScheduler(new EndlessBatches(), new SlowFailingUploader(), 20, 10);
        scheduler.start();
        await delay(40); // first attempt fails, backoff starts
        let sawInFlightRetry: boolean = false;
        for (let i: number = 0; i < 40; i++) {
          await delay(10);
          if ((scheduler as Object as Record<string, Object>)['draining'] === true) {
            sawInFlightRetry = sawInFlightRetry || scheduler.isBackingOff();
          }
        }
        scheduler.stop();
        expect(sawInFlightRetry).assertTrue();
      });

    it('aStorageFailureDoesNotEndTheUploadChain',
      TestType.FUNCTION | Size.MEDIUMTEST | Level.LEVEL0, async (): Promise<void> => {
        const persistence: FlakyPersistence = new FlakyPersistence();
        const scheduler: UploadScheduler = new UploadScheduler(persistence, new NeverUploader(), 20, 10);
        scheduler.start();
        await delay(300);
        scheduler.stop();
        // The first drain threw; later drains still ran.
        expect(persistence.reads >= 2).assertTrue();
      });
  });
}
