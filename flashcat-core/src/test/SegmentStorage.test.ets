import { afterAll, describe, expect, it, Level, Size, TestType } from '@ohos/hypium';
import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import {
  Batch, FilePersistenceStrategy, MAX_EVENT_BYTES, MAX_PENDING_BYTES, MAX_TOTAL_BYTES
} from '../main/ets/internal/persistence/FilePersistenceStrategy';
import storage from 'libflashcat_storage.so';
import { segmentFiles, segmentText, writeDeadSegment } from './SegmentFiles';
import { ConfigurationBuilder } from '../main/ets/config/Configuration';
import { TrackingConsent } from '../main/ets/privacy/TrackingConsent';
import { FlashcatCore } from '../main/ets/internal/FlashcatCore';
import { EventWriter, Feature, FeatureScope } from '../main/ets/api/feature/Feature';
import { FlashcatContext } from '../main/ets/api/context/FlashcatContext';

let dirSeq: number = 0;
// Every files dir the tests create, removed once they are done.
const scratchDirs: string[] = [];

function scratchDir(): string {
  const dir: string = `/tmp/flashcat-segment-test-${Date.now()}-${dirSeq++}`;
  scratchDirs.push(dir);
  return dir;
}

function fakeContext(): common.Context {
  const ctx: Record<string, Object> = {
    'filesDir': scratchDir()
  };
  return ctx as Object as common.Context;
}

function rumDir(context: common.Context): string {
  return `${(context as Object as Record<string, Object>)['filesDir'] as string}/flashcat/rum`;
}

function event(marker: string, pad: number = 0): string {
  return `{"type":"view","date":${Date.now()},"marker":"${marker}","pad":"${'x'.repeat(pad)}"}`;
}

/** Every event's marker, in the order the drain hands the batches out. */
function drainMarkers(persistence: FilePersistenceStrategy): string[] {
  const markers: string[] = [];
  for (let i: number = 0; i < 1000; i++) {
    const batch: Batch | null = persistence.readNextBatch();
    if (batch === null) {
      break;
    }
    for (const line of batch.data.split('\n')) {
      markers.push((JSON.parse(line) as Record<string, Object>)['marker'] as string);
    }
    persistence.deleteBatch(batch.batchId);
  }
  return markers;
}

/** A context a FlashcatCore can run on. */
function coreContext(): common.Context {
  const ctx: Record<string, Object> = {
    'filesDir': scratchDir(),
    'getApplicationContext': (): Record<string, Object> => {
      return { 'on': (): void => {}, 'off': (): void => {} } as Record<string, Object>;
    }
  };
  return ctx as Object as common.Context;
}

class RumFeature implements Feature {
  readonly name: string = 'rum';
  onInitialize(): void {}
  onStop(): void {}
}

/** A dead process's segment whose seal fails: a directory stands where its batch is written first. */
function deadSegmentThatCannotBeSealed(dir: string, marker: string): void {
  fs.mkdirSync(dir, true);
  writeDeadSegment(dir, 'seg-dead.seg', 1000, [event(marker)]);
  fs.mkdirSync(`${dir}/batch-1000-00000001-7.ndjson.tmp`);
}

/** Bytes in the batch files of `dir`. */
function batchBytes(dir: string): number {
  return batchFiles(dir).reduce((sum: number, n: string) => sum + fs.statSync(`${dir}/${n}`).size, 0);
}

function batchFiles(dir: string): string[] {
  return fs.listFileSync(dir).filter((n: string) => n.endsWith('.ndjson'));
}

/** Segment and batch files in `dir`, which may not exist. */
function eventFiles(dir: string): string[] {
  try {
    return fs.listFileSync(dir).filter((n: string) => n.endsWith('.seg') || n.endsWith('.ndjson'));
  } catch (_e) {
    return [];
  }
}

/** A core on `context` with the RUM feature registered. */
function startCore(context: common.Context, consent: TrackingConsent): FlashcatCore {
  const core: FlashcatCore = new FlashcatCore(`segment-core-${dirSeq++}`, context,
    new ConfigurationBuilder('token', 'prod').build(), consent, false);
  core.initialize();
  core.registerFeature(new RumFeature());
  return core;
}

/** Writes an event with each marker through the core's RUM writer; returns that writer. */
function writeThroughCore(core: FlashcatCore, markers: string[]): EventWriter[] {
  const writers: EventWriter[] = [];
  core.getFeature('rum')?.withWriteContext((_context: FlashcatContext, writer: EventWriter) => {
    for (const marker of markers) {
      writer.write({ 'type': 'action', 'date': Date.now(), 'marker': marker }, false);
    }
    writers.push(writer);
  });
  return writers;
}

export default function segmentStorageTests(): void {
  describe('SegmentStorage', (): void => {
    afterAll((): void => {
      for (const dir of scratchDirs.splice(0)) {
        try {
          fs.rmdirSync(dir);
        } catch (_e) {
          // already gone
        }
      }
    });

    it('aWrittenEventIsInItsSegmentWhenWriteReturns',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
        // What a process killed right after the write leaves on disk: the event
        // is in the segment file (the kernel's page cache), not in this process.
        const context: common.Context = fakeContext();
        const persistence: FilePersistenceStrategy = new FilePersistenceStrategy(context, 'rum');
        expect(persistence.write(event('first'))).assertTrue();
        expect(persistence.write(event('second'))).assertTrue();

        const text: string = segmentText(rumDir(context));
        expect(text.indexOf('"first"') >= 0).assertTrue();
        expect(text.indexOf('"second"') > text.indexOf('"first"')).assertTrue();
        expect(batchFiles(rumDir(context)).length).assertEqual(0); // not sealed: not drainable yet
      });

    it('batchesDrainInWriteOrderHereAndInAnotherProcess',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
        // ~2.6 MB: segments fill and are sealed in the background, with force
        // rolls in between (sealed by the next drain, here the final roll).
        // Another process (the upload extension, or the next launch) drains by
        // name only.
        const context: common.Context = fakeContext();
        const writer: FilePersistenceStrategy = new FilePersistenceStrategy(context, 'rum');
        const total: number = 3000;
        for (let i: number = 0; i < total; i++) {
          expect(writer.write(event(`e${i}`, 800), i % 700 === 699)).assertTrue();
        }
        writer.rollActive();
        expect(batchFiles(rumDir(context)).length >= 5).assertTrue();

        const markers: string[] = drainMarkers(new FilePersistenceStrategy(context, 'rum'));
        expect(markers.length).assertEqual(total);
        let ordered: boolean = true;
        for (let i: number = 0; i < markers.length; i++) {
          ordered = ordered && markers[i] === `e${i}`;
        }
        expect(ordered).assertTrue();
      });

    it('preConsentEventsUploadBetweenTheEventsWrittenBeforeAndAfterThem',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
        const persistence: FilePersistenceStrategy = new FilePersistenceStrategy(fakeContext(), 'rum');
        persistence.write(event('granted-before'));
        persistence.writePending(event('pending-1'));
        persistence.writePending(event('pending-2'));
        persistence.migratePending();
        persistence.write(event('granted-after'));
        persistence.rollActive();

        expect(drainMarkers(persistence).join(','))
          .assertEqual('granted-before,pending-1,pending-2,granted-after');
      });

    it('thePreConsentFileOfAnEarlierVersionMigratesFirst',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
        const context: common.Context = fakeContext();
        const pendingDir: string = `${rumDir(context)}/pending`;
        fs.mkdirSync(pendingDir, true);
        const legacy = fs.openSync(`${pendingDir}/pending.ndjson`, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE);
        fs.writeSync(legacy.fd, `${event('legacy-1')}\n${event('legacy-2')}\n`);
        fs.closeSync(legacy);
        const persistence: FilePersistenceStrategy = new FilePersistenceStrategy(context, 'rum');
        persistence.writePending(event('pending'));
        persistence.migratePending();

        expect(drainMarkers(persistence).join(',')).assertEqual('legacy-1,legacy-2,pending');
        expect(fs.listFileSync(pendingDir).filter((n: string) => n.endsWith('.ndjson')).length).assertEqual(0);
      });

    it('wipeAllDiscardsEventsNotSealedYet',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
        const context: common.Context = fakeContext();
        const persistence: FilePersistenceStrategy = new FilePersistenceStrategy(context, 'rum');
        persistence.write(event('sealed'), true);
        persistence.write(event('in-segment'));
        persistence.writePending(event('pending'));
        persistence.wipeAll();
        persistence.rollActive();
        persistence.migratePending();

        expect(drainMarkers(persistence).length).assertEqual(0);
        expect(segmentText(rumDir(context))).assertEqual('');
        expect(segmentText(`${rumDir(context)}/pending`)).assertEqual('');
        persistence.write(event('after'), true);
        expect(drainMarkers(persistence).join(',')).assertEqual('after');
      });

    it('revokedPreConsentEventsLeaveNoSegmentAfterAFailedSeal',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
        // A grant whose pending seal fails (here: a file stands where the
        // directory was, for a moment) must still release the segment, or a
        // later revocation can neither seal nor delete it while this process
        // lives.
        const context: common.Context = fakeContext();
        const pendingDir: string = `${rumDir(context)}/pending`;
        const persistence: FilePersistenceStrategy = new FilePersistenceStrategy(context, 'rum');
        persistence.writePending(event('revoked'));
        fs.renameSync(pendingDir, `${pendingDir}-away`);
        fs.closeSync(fs.openSync(pendingDir, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE));
        persistence.migratePending();
        fs.unlinkSync(pendingDir);
        fs.renameSync(`${pendingDir}-away`, pendingDir);
        expect(segmentText(pendingDir).indexOf('"revoked"') >= 0).assertTrue(); // the seal did fail

        persistence.wipeAll();

        expect(segmentText(pendingDir)).assertEqual('');
        expect(fs.listFileSync(pendingDir).filter((n: string) => n.endsWith('.ndjson')).length).assertEqual(0);
        expect(drainMarkers(persistence).length).assertEqual(0);
      });

    it('stopReleasesTheStoresAndTheNextInstanceUploadsEverythingInOrder',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
        // A stopped SDK keeps no segment, spare or lock: what it wrote is in
        // batches, and an instance started after it (same process or the next
        // launch) takes it from there.
        const context: common.Context = coreContext();
        const core: FlashcatCore = new FlashcatCore(`segment-stop-${dirSeq++}`, context,
          new ConfigurationBuilder('token', 'prod').build(), TrackingConsent.GRANTED, false);
        core.initialize();
        core.registerFeature(new RumFeature());
        const scope: FeatureScope | null = core.getFeature('rum');
        for (let i: number = 0; i < 5; i++) {
          scope?.withWriteContext((_context: FlashcatContext, writer: EventWriter) => {
            writer.write({ 'type': 'action', 'date': Date.now(), 'marker': `e${i}` }, false);
          });
        }
        core.stop();

        expect(segmentFiles(rumDir(context)).join(',')).assertEqual('');
        expect(drainMarkers(new FilePersistenceStrategy(context, 'rum')).join(',')).assertEqual('e0,e1,e2,e3,e4');
      });

    it('aStoppedCoreRefusesWritesAndKeepsNoStore',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
        // A writer the host kept past stop() must not open a store again: its
        // segments would be held by this process, out of reach of the next
        // instance — a revocation could not delete them.
        const context: common.Context = coreContext();
        const core: FlashcatCore = startCore(context, TrackingConsent.GRANTED);
        const kept: EventWriter[] = writeThroughCore(core, ['e0']);
        core.stop();

        expect(kept.length).assertEqual(1);
        expect(kept[0].write({ 'type': 'action', 'date': Date.now(), 'marker': 'late' }, false)).assertFalse();
        expect(kept[0].write({ 'type': 'error', 'date': Date.now(), 'marker': 'late-error' }, true)).assertFalse();
        // No segment, not even the spare every open store keeps.
        expect(segmentFiles(rumDir(context)).join(',')).assertEqual('');
        expect(segmentFiles(`${rumDir(context)}/pending`).join(',')).assertEqual('');

        const next: FlashcatCore = startCore(context, TrackingConsent.NOT_GRANTED);
        next.stop();
        expect(eventFiles(rumDir(context)).join(',')).assertEqual('');
        expect(eventFiles(`${rumDir(context)}/pending`).join(',')).assertEqual('');
      });

    it('preConsentEventsOfAStoppedCoreAreGoneOnceTheNextOneIsRefusedConsent',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
        const context: common.Context = coreContext();
        const pending: FlashcatCore = startCore(context, TrackingConsent.PENDING);
        const kept: EventWriter[] = writeThroughCore(pending, ['p0', 'p1', 'p2']);
        pending.stop();
        expect(kept[0].write({ 'type': 'action', 'date': Date.now(), 'marker': 'late' }, false)).assertFalse();

        const refused: FlashcatCore = startCore(context, TrackingConsent.NOT_GRANTED);
        expect(eventFiles(`${rumDir(context)}/pending`).join(',')).assertEqual('');
        // A later grant has nothing to migrate.
        refused.setTrackingConsent(TrackingConsent.GRANTED);
        refused.stop();
        expect(eventFiles(`${rumDir(context)}/pending`).join(',')).assertEqual('');
        expect(drainMarkers(new FilePersistenceStrategy(context, 'rum')).join(',')).assertEqual('');
      });

    it('preConsentEventsOfAStoppedCoreUploadInOrderOnceTheNextOneIsGranted',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
        const context: common.Context = coreContext();
        const pending: FlashcatCore = startCore(context, TrackingConsent.PENDING);
        writeThroughCore(pending, ['p0', 'p1', 'p2']);
        pending.stop();

        const granted: FlashcatCore = startCore(context, TrackingConsent.GRANTED);
        writeThroughCore(granted, ['g0', 'g1']);
        granted.stop();
        expect(eventFiles(`${rumDir(context)}/pending`).join(',')).assertEqual('');
        expect(drainMarkers(new FilePersistenceStrategy(context, 'rum')).join(','))
          .assertEqual('p0,p1,p2,g0,g1');
      });

    it('forceRolledWritesLeaveTheSealToTheNextDrainAndShareABatch',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
        // An error burst: no batch file is written on the caller's thread, and
        // the events do not take one segment each. The drain the writer
        // triggers right after still hands all of them out, in order.
        const context: common.Context = fakeContext();
        const persistence: FilePersistenceStrategy = new FilePersistenceStrategy(context, 'rum');
        expect(persistence.write(event('before'))).assertTrue();
        for (let i: number = 0; i < 50; i++) {
          expect(persistence.write(event(`error${i}`), true)).assertTrue();
        }
        expect(batchFiles(rumDir(context)).length).assertEqual(0);
        expect(segmentFiles(rumDir(context)).length <= 2).assertTrue(); // the segment being written and the spare

        const batch: Batch | null = persistence.readNextBatch();
        expect(batch !== null && batch.eventCount === 51).assertTrue();
        const markers: string[] = (batch as Batch).data.split('\n')
          .map((line: string) => (JSON.parse(line) as Record<string, Object>)['marker'] as string);
        let ordered: boolean = markers[0] === 'before';
        for (let i: number = 0; i < 50; i++) {
          ordered = ordered && markers[i + 1] === `error${i}`;
        }
        expect(ordered).assertTrue();
        persistence.close();
      });

    it('wipeAllReleasesTheStoreAndTheNextWriteOpensANewOne',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
        const context: common.Context = fakeContext();
        const persistence: FilePersistenceStrategy = new FilePersistenceStrategy(context, 'rum');
        persistence.write(event('wiped'));
        persistence.writePending(event('wiped-pending'));
        persistence.wipeAll();

        // No segment left, not even the preallocated spare of a store kept open.
        expect(segmentFiles(rumDir(context)).join(',')).assertEqual('');
        expect(segmentFiles(`${rumDir(context)}/pending`).join(',')).assertEqual('');
        expect(persistence.write(event('after'), true)).assertTrue();
        expect(drainMarkers(persistence).join(',')).assertEqual('after');
        persistence.close();
      });

    it('wipesDeleteADeadProcesssSegmentsEvenWhenTheyCannotBeSealed',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
        // On a full disk a seal fails; discarded events must not survive it
        // and be uploaded later.
        const context: common.Context = fakeContext();
        const persistence: FilePersistenceStrategy = new FilePersistenceStrategy(context, 'rum');
        deadSegmentThatCannotBeSealed(rumDir(context), 'dead');
        deadSegmentThatCannotBeSealed(`${rumDir(context)}/pending`, 'dead-pending');
        persistence.wipeAll();

        expect(segmentFiles(rumDir(context)).join(',')).assertEqual('');
        expect(segmentFiles(`${rumDir(context)}/pending`).join(',')).assertEqual('');
      });

    it('writesKeepTheDiskWithinTheQuotaWhileNothingIsUploaded',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
        // Uploads backing off or a device offline: no drain runs, the writes
        // themselves evict the oldest batches. 12 MB written, 4 MB quota.
        const context: common.Context = fakeContext();
        const persistence: FilePersistenceStrategy = new FilePersistenceStrategy(context, 'rum');
        for (let i: number = 0; i < 12 * 1024; i++) {
          persistence.write(event(`e${i}`, 1000));
          persistence.writePending(event(`p${i}`, 1000));
        }
        const segment: number = MAX_EVENT_BYTES;
        expect(batchBytes(rumDir(context)) <= MAX_TOTAL_BYTES + segment).assertTrue();
        expect(batchBytes(`${rumDir(context)}/pending`) <= MAX_PENDING_BYTES + segment).assertTrue();
        expect(batchBytes(rumDir(context)) > MAX_TOTAL_BYTES - 2 * segment).assertTrue(); // the newest are kept
        persistence.close();
      });

    it('openRefusesASizeOrAnAgeThatIsNotANumberInRange',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
        const dir: string = `${rumDir(fakeContext())}/open`;
        expect(storage.fcOpen(dir, NaN, 1000) === null).assertTrue();
        expect(storage.fcOpen(dir, 4096, NaN) === null).assertTrue();
        expect(storage.fcOpen(dir, 4096, Infinity) === null).assertTrue();
        expect(storage.fcOpen(dir, Infinity, 1000) === null).assertTrue();
        const store: Object | null = storage.fcOpen(dir, 4096, 1000);
        expect(store !== null).assertTrue();
        if (store !== null) {
          storage.fcClose(store);
        }
      });

    it('anEventLargerThanABatchIsRefused',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
        // MAX_EVENT_BYTES counts the newline.
        const persistence: FilePersistenceStrategy = new FilePersistenceStrategy(fakeContext(), 'rum');
        expect(persistence.write('x'.repeat(MAX_EVENT_BYTES))).assertFalse();
        expect(persistence.write('y'.repeat(MAX_EVENT_BYTES - 1))).assertTrue();
        expect(persistence.write(event('next'), true)).assertTrue();
        const batch: Batch | null = persistence.readNextBatch();
        expect(batch !== null && batch.eventCount === 1 && batch.data.length === MAX_EVENT_BYTES - 1).assertTrue();
      });
  });
}
