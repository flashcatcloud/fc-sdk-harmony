import { afterAll, describe, expect, it, Level, Size, TestType } from '@ohos/hypium';
import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import {
  Batch, FilePersistenceStrategy, MAX_EVENT_BYTES, MAX_PENDING_BYTES, MAX_TOTAL_BYTES
} from '../main/ets/internal/persistence/FilePersistenceStrategy';
import storage from 'libflashcat_storage.so';
import { delay, recoveriesDone, segmentFiles, segmentText, waitFor, writeDeadSegment } from './SegmentFiles';
import { ConfigurationBuilder } from '../main/ets/config/Configuration';
import { TrackingConsent } from '../main/ets/privacy/TrackingConsent';
import { FlashcatCore } from '../main/ets/internal/FlashcatCore';
import { EventWriter, Feature, FeatureScope } from '../main/ets/api/feature/Feature';
import { FlashcatContext } from '../main/ets/api/context/FlashcatContext';
import { UploadScheduler } from '../main/ets/internal/upload/UploadScheduler';
import { BatchUploader, UploadStatus } from '../main/ets/internal/upload/DataUploader';
import { completeLines } from '../main/ets/internal/persistence/completeLines';

/** What an upload of the batch reads. */
function batchText(batch: Batch): string {
  return completeLines(fs.readTextSync(batch.path)).join('\n');
}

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

/** Every event's marker, in the order the drain hands the batches out (after the recoveries it waits for). */
async function drainMarkers(persistence: FilePersistenceStrategy): Promise<string[]> {
  await recoveriesDone(persistence);
  const markers: string[] = [];
  for (let i: number = 0; i < 1000; i++) {
    const batch: Batch | null = persistence.readNextBatch();
    if (batch === null) {
      break;
    }
    for (const line of batchText(batch).split('\n')) {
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

/** Records the markers of every batch it is handed, in order; every upload succeeds. */
class RecordingUploader implements BatchUploader {
  readonly markers: string[] = [];

  async upload(batch: Batch): Promise<UploadStatus> {
    for (const line of batchText(batch).split('\n')) {
      this.markers.push((JSON.parse(line) as Record<string, Object>)['marker'] as string);
    }
    return UploadStatus.SUCCESS;
  }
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

/** The file-system call counters of the fileIo shim. */
function fsCalls(): Record<string, number> {
  const counters: Record<string, number> = (fs as Object as Record<string, Object>)['calls'] as Record<string, number>;
  return { 'list': counters['listFileSync'], 'stat': counters['statSync'], 'access': counters['accessSync'],
    'read': counters['readTextSync'] };
}

/** How many calls of each kind were made since `before`. */
function fsCallsSince(before: Record<string, number>): string {
  const now: Record<string, number> = fsCalls();
  return `list=${now['list'] - before['list']} stat=${now['stat'] - before['stat']} ` +
    `access=${now['access'] - before['access']} read=${now['read'] - before['read']}`;
}

/** A batch file of `bytes` bytes of events with `marker`, as a process that sealed it at `createdMs` names it. */
function writeBatch(dir: string, createdMs: number, seq: number, marker: string, bytes: number): void {
  fs.mkdirSync(dir, true);
  const line: string = event(marker, Math.max(0, bytes - event(marker).length - 1));
  const file = fs.openSync(`${dir}/batch-${createdMs}-${String(seq).padStart(8, '0')}-1.ndjson`,
    fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE);
  fs.writeSync(file.fd, `${line}\n`);
  fs.closeSync(file);
}

/**
 * Runs `body` while every recovery of a pre-consent directory reports its lock
 * kept by another process (one frozen while it recovers) and leaves the
 * directory as it is; returns how many of them were started.
 */
async function withPendingLockKept(body: () => Promise<void>): Promise<number> {
  const native: Record<string, Object> = storage as Object as Record<string, Object>;
  const start: (dir: string, onDone: (recovered: number) => void) => Object | null = storage.fcRecoverStart;
  const idleDir: string = scratchDir();
  fs.mkdirSync(idleDir, true);
  let starts: number = 0;
  native['fcRecoverStart'] = (dir: string, onDone: (recovered: number) => void): Object | null => {
    if (!dir.endsWith('/pending')) {
      return start(dir, onDone);
    }
    starts += 1;
    // A real run on a worker thread, of an empty directory: it reports back
    // on a later turn, as a run that found the lock kept does.
    return start(idleDir, (_recovered: number) => onDone(-1));
  };
  try {
    await body();
  } finally {
    native['fcRecoverStart'] = start;
  }
  return starts;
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
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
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
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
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

        const markers: string[] = await drainMarkers(new FilePersistenceStrategy(context, 'rum'));
        expect(markers.length).assertEqual(total);
        let ordered: boolean = true;
        for (let i: number = 0; i < markers.length; i++) {
          ordered = ordered && markers[i] === `e${i}`;
        }
        expect(ordered).assertTrue();
      });

    it('preConsentEventsUploadBetweenTheEventsWrittenBeforeAndAfterThem',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        const persistence: FilePersistenceStrategy = new FilePersistenceStrategy(fakeContext(), 'rum');
        persistence.write(event('granted-before'));
        persistence.writePending(event('pending-1'));
        persistence.writePending(event('pending-2'));
        persistence.migratePending();
        persistence.write(event('granted-after'));
        persistence.rollActive();

        expect((await drainMarkers(persistence)).join(','))
          .assertEqual('granted-before,pending-1,pending-2,granted-after');
      });

    it('thePreConsentFileOfAnEarlierVersionMigratesFirst',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        const context: common.Context = fakeContext();
        const pendingDir: string = `${rumDir(context)}/pending`;
        fs.mkdirSync(pendingDir, true);
        const legacy = fs.openSync(`${pendingDir}/pending.ndjson`, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE);
        fs.writeSync(legacy.fd, `${event('legacy-1')}\n${event('legacy-2')}\n`);
        fs.closeSync(legacy);
        const persistence: FilePersistenceStrategy = new FilePersistenceStrategy(context, 'rum');
        persistence.writePending(event('pending'));
        persistence.migratePending();

        expect((await drainMarkers(persistence)).join(',')).assertEqual('legacy-1,legacy-2,pending');
        expect(eventFiles(pendingDir).join(',')).assertEqual('');
      });

    it('wipeAllDiscardsEventsNotSealedYet',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        const context: common.Context = fakeContext();
        const persistence: FilePersistenceStrategy = new FilePersistenceStrategy(context, 'rum');
        persistence.write(event('sealed'), true);
        persistence.write(event('in-segment'));
        persistence.writePending(event('pending'));
        persistence.wipeAll();
        persistence.rollActive();
        persistence.migratePending();

        expect((await drainMarkers(persistence)).length).assertEqual(0);
        expect(segmentText(rumDir(context))).assertEqual('');
        expect(segmentText(`${rumDir(context)}/pending`)).assertEqual('');
        persistence.write(event('after'), true);
        expect((await drainMarkers(persistence)).join(',')).assertEqual('after');
      });

    it('revokedPreConsentEventsLeaveNoSegmentAfterAFailedSeal',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        // A grant whose pending seal fails (here: a file stands where the
        // directory was, for a moment) must still release the segment, or a
        // later revocation can neither seal nor delete it while this process
        // lives.
        const context: common.Context = fakeContext();
        const pendingDir: string = `${rumDir(context)}/pending`;
        const persistence: FilePersistenceStrategy = new FilePersistenceStrategy(context, 'rum');
        persistence.writePending(event('revoked'));
        await recoveriesDone(persistence); // the migration below then runs at once
        fs.renameSync(pendingDir, `${pendingDir}-away`);
        fs.closeSync(fs.openSync(pendingDir, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE));
        persistence.migratePending();
        fs.unlinkSync(pendingDir);
        fs.renameSync(`${pendingDir}-away`, pendingDir);
        expect(segmentText(pendingDir).indexOf('"revoked"') >= 0).assertTrue(); // the seal did fail

        persistence.wipeAll();

        expect(segmentText(pendingDir)).assertEqual('');
        expect(fs.listFileSync(pendingDir).filter((n: string) => n.endsWith('.ndjson')).length).assertEqual(0);
        expect((await drainMarkers(persistence)).length).assertEqual(0);
      });

    it('stopReleasesTheStoresAndTheNextInstanceUploadsEverythingInOrder',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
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
        expect((await drainMarkers(new FilePersistenceStrategy(context, 'rum'))).join(',')).assertEqual('e0,e1,e2,e3,e4');
      });

    it('aStoppedCoreRefusesWritesAndKeepsNoStore',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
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
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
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
        expect((await drainMarkers(new FilePersistenceStrategy(context, 'rum'))).join(',')).assertEqual('');
      });

    it('preConsentEventsOfAStoppedCoreUploadInOrderOnceTheNextOneIsGranted',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        const context: common.Context = coreContext();
        const pending: FlashcatCore = startCore(context, TrackingConsent.PENDING);
        writeThroughCore(pending, ['p0', 'p1', 'p2']);
        pending.stop();

        const granted: FlashcatCore = startCore(context, TrackingConsent.GRANTED);
        writeThroughCore(granted, ['g0', 'g1']);
        expect(await waitFor(() => !fs.accessSync(`${rumDir(context)}/pending`))).assertTrue();
        granted.stop();
        expect(eventFiles(`${rumDir(context)}/pending`).join(',')).assertEqual('');
        expect((await drainMarkers(new FilePersistenceStrategy(context, 'rum'))).join(','))
          .assertEqual('p0,p1,p2,g0,g1');
      });

    it('forceRolledWritesLeaveTheSealToTheNextDrainAndShareABatch',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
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

        await recoveriesDone(persistence);
        const batch: Batch | null = persistence.readNextBatch();
        expect(batch !== null && batchText(batch).split('\n').length === 51).assertTrue();
        const markers: string[] = batchText(batch as Batch).split('\n')
          .map((line: string) => (JSON.parse(line) as Record<string, Object>)['marker'] as string);
        let ordered: boolean = markers[0] === 'before';
        for (let i: number = 0; i < 50; i++) {
          ordered = ordered && markers[i + 1] === `error${i}`;
        }
        expect(ordered).assertTrue();
        persistence.close();
      });

    it('wipeAllReleasesTheStoreAndTheNextWriteOpensANewOne',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        const context: common.Context = fakeContext();
        const persistence: FilePersistenceStrategy = new FilePersistenceStrategy(context, 'rum');
        persistence.write(event('wiped'));
        persistence.writePending(event('wiped-pending'));
        persistence.wipeAll();

        // No segment left, not even the preallocated spare of a store kept open.
        expect(segmentFiles(rumDir(context)).join(',')).assertEqual('');
        expect(segmentFiles(`${rumDir(context)}/pending`).join(',')).assertEqual('');
        expect(persistence.write(event('after'), true)).assertTrue();
        expect((await drainMarkers(persistence)).join(',')).assertEqual('after');
        persistence.close();
      });

    it('wipesDeleteADeadProcesssSegmentsEvenWhenTheyCannotBeSealed',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        // On a full disk a seal fails; discarded events must not survive it
        // and be uploaded later.
        // Planted before the store is constructed: its recovery, which starts
        // then, finds the segment that cannot be sealed already there.
        const context: common.Context = fakeContext();
        deadSegmentThatCannotBeSealed(rumDir(context), 'dead');
        deadSegmentThatCannotBeSealed(`${rumDir(context)}/pending`, 'dead-pending');
        const persistence: FilePersistenceStrategy = new FilePersistenceStrategy(context, 'rum');
        persistence.wipeAll();

        expect(segmentFiles(rumDir(context)).join(',')).assertEqual('');
        expect(segmentFiles(`${rumDir(context)}/pending`).join(',')).assertEqual('');
      });

    it('writesKeepTheDiskWithinTheQuotaWhileNothingIsUploaded',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        // Uploads backing off or a device offline: no drain runs, the writes
        // themselves evict the oldest batches. 12 MB written, 4 MB quota.
        // A write's quota pass counts the batches sealed so far; segments the
        // store's background thread is still sealing are counted by the next
        // one, so the bound is checked right after a pass that saw them all.
        const context: common.Context = fakeContext();
        const pendingDir: string = `${rumDir(context)}/pending`;
        const persistence: FilePersistenceStrategy = new FilePersistenceStrategy(context, 'rum');
        for (let i: number = 0; i < 12 * 1024; i++) {
          persistence.write(event(`e${i}`, 1000));
          persistence.writePending(event(`p${i}`, 1000));
        }
        const segment: number = MAX_EVENT_BYTES;
        const largest: string = event('last', segment - event('last').length - 1);
        // Main store: everything sealed here, then one event of a segment's
        // size starts a new segment and a quota pass.
        persistence.rollActive();
        expect(persistence.write(largest)).assertTrue();
        expect(batchBytes(rumDir(context)) <= MAX_TOTAL_BYTES).assertTrue();
        expect(batchBytes(rumDir(context)) > MAX_TOTAL_BYTES - segment).assertTrue(); // the newest are kept
        // Pre-consent store: once nothing is queued (the segment being written
        // and its spare are left), the same event rolls at most that segment
        // before the pass.
        expect(await waitFor(() => segmentFiles(pendingDir).length === 2)).assertTrue();
        expect(persistence.writePending(largest)).assertTrue();
        expect(await waitFor(() => segmentFiles(pendingDir).length === 2)).assertTrue();
        expect(batchBytes(pendingDir) <= MAX_PENDING_BYTES + segment).assertTrue();
        expect(batchBytes(pendingDir) > MAX_PENDING_BYTES - segment).assertTrue();
        persistence.close();
      });

    it('openRefusesASizeOrAnAgeThatIsNotANumberInRange',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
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
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        // MAX_EVENT_BYTES counts the newline.
        const persistence: FilePersistenceStrategy = new FilePersistenceStrategy(fakeContext(), 'rum');
        expect(persistence.write('x'.repeat(MAX_EVENT_BYTES))).assertFalse();
        expect(persistence.write('y'.repeat(MAX_EVENT_BYTES - 1))).assertTrue();
        expect(persistence.write(event('next'), true)).assertTrue();
        await recoveriesDone(persistence);
        const batch: Batch | null = persistence.readNextBatch();
        expect(batch !== null && batchText(batch).length === MAX_EVENT_BYTES - 1).assertTrue();
      });
    it('constructionReadsNothingAndRecoversOffTheCallingThread',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        // Construction runs on the host's main thread when a feature is
        // enabled: no listing, no stat, no read there. The dead segment of the
        // feature directory is sealed by a worker thread with no drain at all;
        // the pre-consent directory is left until its store is opened or its
        // data migrates (the upload extension never opens it).
        const context: common.Context = fakeContext();
        fs.mkdirSync(`${rumDir(context)}/pending`, true);
        writeDeadSegment(rumDir(context), 'seg-dead.seg', Date.now() - 5000, [event('dead')]);
        writeDeadSegment(`${rumDir(context)}/pending`, 'seg-dead.seg', Date.now() - 5000, [event('dead-pending')]);
        writeBatch(rumDir(context), Date.now() - 6000, 1, 'sealed', 100);
        const before: Record<string, number> = fsCalls();

        const persistence: FilePersistenceStrategy = new FilePersistenceStrategy(context, 'rum');

        expect(fsCallsSince(before)).assertEqual('list=0 stat=0 access=0 read=0');
        expect(await waitFor(() => segmentFiles(rumDir(context)).length === 0)).assertTrue();
        expect(segmentFiles(`${rumDir(context)}/pending`).join(',')).assertEqual('seg-dead.seg');
        expect(fs.accessSync(`${rumDir(context)}/pending/recover.lock`)).assertFalse();
        expect((await drainMarkers(persistence)).join(',')).assertEqual('sealed,dead');
      });

    it('enablingAFeatureUnderGrantedListsNothingAndRecoversNothing',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        // A launch after one that used the pre-consent store, was granted and
        // was then killed: its batches and a segment are left. Enabling the
        // feature checks only that there is no pre-consent data to settle.
        const context: common.Context = coreContext();
        const first: FlashcatCore = startCore(context, TrackingConsent.PENDING);
        writeThroughCore(first, ['p0']);
        first.setTrackingConsent(TrackingConsent.GRANTED);
        writeThroughCore(first, ['g0']);
        expect(await waitFor(() => !fs.accessSync(`${rumDir(context)}/pending`))).assertTrue(); // migrated
        first.stop();
        writeDeadSegment(rumDir(context), 'seg-dead.seg', Date.now() + 1, [event('killed')]);
        const core: FlashcatCore = new FlashcatCore(`segment-enable-${dirSeq++}`, context,
          new ConfigurationBuilder('token', 'prod').build(), TrackingConsent.GRANTED, false);
        core.initialize();
        const before: Record<string, number> = fsCalls();

        core.registerFeature(new RumFeature());

        expect(fsCallsSince(before)).assertEqual('list=0 stat=0 access=1 read=0'); // the pre-consent dir is gone
        core.stop();
        expect((await drainMarkers(new FilePersistenceStrategy(context, 'rum'))).join(',')).assertEqual('p0,g0,killed');
      });

    it('aDeadProcesssEventsUploadBeforeThoseWrittenAndSealedBeforeTheFirstDrain',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        // The intake keeps the last view update to arrive: what a killed
        // process wrote goes first, even when this one has written and sealed
        // batches of its own before anything was recovered.
        const context: common.Context = fakeContext();
        fs.mkdirSync(rumDir(context), true);
        writeDeadSegment(rumDir(context), 'seg-dead.seg', Date.now() - 5000, [event('dead-1'), event('dead-2')]);
        const persistence: FilePersistenceStrategy = new FilePersistenceStrategy(context, 'rum');
        persistence.write(event('new-1'));
        persistence.rollActive();
        persistence.write(event('new-2'), true);

        expect((await drainMarkers(persistence)).join(',')).assertEqual('dead-1,dead-2,new-1,new-2');
        persistence.close();
      });

    it('anUploadOnlyInstanceRecoversADeadProcesssEventsOnItsFirstDrainInOrder',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        // The upload extension: initializing it opens a pipeline per feature
        // dir; the killed main process's segment is taken in order with the
        // batches, and a live writer's is left alone.
        const context: common.Context = coreContext();
        const main: FlashcatCore = startCore(context, TrackingConsent.GRANTED); // persists GRANTED
        writeThroughCore(main, ['m0']);
        main.stop();
        writeDeadSegment(rumDir(context), 'seg-dead.seg', Date.now() + 1, [event('killed')]);
        const live: FilePersistenceStrategy = new FilePersistenceStrategy(context, 'rum');
        live.write(event('live'));
        const extension: FlashcatCore = new FlashcatCore(`segment-ext-${dirSeq++}`, context,
          new ConfigurationBuilder('token', 'prod').build(), TrackingConsent.NOT_GRANTED, true);
        extension.initialize();
        extension.stop();

        expect((await drainMarkers(new FilePersistenceStrategy(context, 'rum'))).join(',')).assertEqual('m0,killed');
        expect(segmentText(rumDir(context)).indexOf('"live"') >= 0).assertTrue();
        live.close();
      });

    it('revokingOrClearingBeforeTheFirstDrainDeletesADeadProcesssEvents',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        for (const how of ['revoke', 'clear', 'refused-at-start']) {
          const context: common.Context = coreContext();
          fs.mkdirSync(`${rumDir(context)}/pending`, true);
          writeDeadSegment(rumDir(context), 'seg-dead.seg', Date.now() - 5000, [event('dead')]);
          writeDeadSegment(`${rumDir(context)}/pending`, 'seg-dead.seg', Date.now() - 5000, [event('dead-pending')]);
          const core: FlashcatCore = startCore(context,
            how === 'refused-at-start' ? TrackingConsent.NOT_GRANTED : TrackingConsent.GRANTED);
          if (how === 'revoke') {
            core.setTrackingConsent(TrackingConsent.NOT_GRANTED);
          } else if (how === 'clear') {
            core.clearAllData();
          }
          core.stop();
          expect(`${how}: ${segmentFiles(rumDir(context)).join(',')}`).assertEqual(`${how}: `);
          expect(`${how}: ${eventFiles(`${rumDir(context)}/pending`).join(',')}`).assertEqual(`${how}: `);
          expect(`${how}: ${(await drainMarkers(new FilePersistenceStrategy(context, 'rum'))).join(',')}`)
            .assertEqual(`${how}: `);
        }
      });

    it('theFirstDrainKeepsTheQuotaOverWhatAnEarlierLaunchLeft',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        // 6 MB of batches and a segment left: sizes are first counted by the
        // drain, which still evicts the oldest before it claims.
        const context: common.Context = fakeContext();
        const base: number = Date.now() - 60000;
        for (let i: number = 0; i < 12; i++) {
          writeBatch(rumDir(context), base + i, 1, `b${i}`, 512 * 1024 - 64);
        }
        writeDeadSegment(rumDir(context), 'seg-dead.seg', base + 100, [event('dead')]);
        const persistence: FilePersistenceStrategy = new FilePersistenceStrategy(context, 'rum');

        await recoveriesDone(persistence);
        const batch: Batch | null = persistence.readNextBatch();
        const left: string[] = fs.listFileSync(rumDir(context)).filter((n: string) => n.startsWith('batch-'));
        const bytes: number = left.reduce((sum: number, n: string) => sum + fs.statSync(`${rumDir(context)}/${n}`).size, 0);
        expect(bytes <= MAX_TOTAL_BYTES).assertTrue();
        expect(bytes > MAX_TOTAL_BYTES - MAX_EVENT_BYTES).assertTrue(); // only the oldest went
        expect(batch !== null && batchText(batch).indexOf('"b4"') >= 0).assertTrue(); // the oldest one kept
        persistence.deleteBatch((batch as Batch).batchId);
        expect((await drainMarkers(persistence)).join(',')).assertEqual('b5,b6,b7,b8,b9,b10,b11,dead');
      });

    it('writesBeforeTheFirstDrainKeepTheQuotaOverWhatAnEarlierLaunchLeft',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        // Offline from the start: no drain, the writes count the sizes themselves.
        const context: common.Context = fakeContext();
        for (let i: number = 0; i < 12; i++) {
          writeBatch(rumDir(context), Date.now() - 60000 + i, 1, `b${i}`, 512 * 1024 - 64);
        }
        const persistence: FilePersistenceStrategy = new FilePersistenceStrategy(context, 'rum');
        for (let i: number = 0; i < 1024; i++) {
          persistence.write(event(`e${i}`, 1000));
        }
        expect(batchBytes(rumDir(context)) <= MAX_TOTAL_BYTES + MAX_EVENT_BYTES).assertTrue();
        persistence.close();
      });

    it('preConsentDataThatCannotBeMigratedKeepsItsDirectoryForTheNextGrant',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        // The pre-consent directory is removed only once empty: a segment
        // whose seal fails stays, and a later grant (here: the next launch)
        // still finds and migrates it.
        const context: common.Context = coreContext();
        const pendingDir: string = `${rumDir(context)}/pending`;
        deadSegmentThatCannotBeSealed(pendingDir, 'dead-pending');
        const first: FilePersistenceStrategy = new FilePersistenceStrategy(context, 'rum');
        first.migratePending();
        await recoveriesDone(first);
        expect(segmentFiles(pendingDir).join(',')).assertEqual('seg-dead.seg');
        first.close();

        fs.rmdirSync(`${pendingDir}/batch-1000-00000001-7.ndjson.tmp`);
        const core: FlashcatCore = startCore(context, TrackingConsent.GRANTED);
        writeThroughCore(core, ['g0']);
        // Migrated once the recovery of the pre-consent directory is done; g0,
        // written meanwhile, migrates after it.
        expect(await waitFor(() => !fs.accessSync(pendingDir))).assertTrue();
        core.stop();
        expect(fs.accessSync(pendingDir)).assertFalse();
        expect((await drainMarkers(new FilePersistenceStrategy(context, 'rum'))).join(',')).assertEqual('dead-pending,g0');
      });
    it('launchesKilledBeforeConsentIsDecidedLeaveABoundedPendingStore',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        // Consent stays PENDING over 20 launches, each killed after it wrote
        // ~300 KB (6 MB in all). Each launch seals what the one before left,
        // off the calling thread, and trims the pre-consent store to its quota:
        // no segment piles up, so the eventual grant has nothing to seal.
        const context: common.Context = coreContext();
        const pendingDir: string = `${rumDir(context)}/pending`;
        fs.mkdirSync(pendingDir, true);
        for (let i: number = 0; i < 20; i++) {
          await delay(3);
          // What the previous launch left when it was killed.
          writeDeadSegment(pendingDir, `seg-killed-${i}.seg`, Date.now() - 1, [event(`k${i}`, 300 * 1024)]);
          const launch: FlashcatCore = startCore(context, TrackingConsent.PENDING);
          writeThroughCore(launch, [`p${i}`]);
          await waitFor(() => segmentFiles(pendingDir).indexOf(`seg-killed-${i}.seg`) < 0, 300);
          launch.stop();
        }
        expect(segmentFiles(pendingDir).join(',')).assertEqual('');
        expect(batchBytes(pendingDir) <= MAX_PENDING_BYTES + MAX_EVENT_BYTES).assertTrue();

        const granted: FlashcatCore = startCore(context, TrackingConsent.GRANTED);
        writeThroughCore(granted, ['g0']);
        expect(await waitFor(() => !fs.accessSync(pendingDir))).assertTrue();
        granted.stop();
        const markers: string[] = await drainMarkers(new FilePersistenceStrategy(context, 'rum'));
        expect(markers.indexOf('k0')).assertEqual(-1); // the oldest went
        expect(markers.slice(markers.length - 3).join(',')).assertEqual('k19,p19,g0');
      });

    it('launchesKilledBeforeTheirFirstDrainLeaveNoSegments',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        // GRANTED, 20 launches each killed before its first drain (a crash
        // loop, a quick open and close): each launch seals what the one before
        // left without a drain, and keeps the quota over it. The first launch
        // that lives on drains without sealing anything.
        const context: common.Context = coreContext();
        const dir: string = rumDir(context);
        fs.mkdirSync(dir, true);
        for (let i: number = 0; i < 20; i++) {
          await delay(3);
          writeDeadSegment(dir, `seg-killed-${i}.seg`, Date.now() - 1, [event(`k${i}`, 300 * 1024)]);
          const launch: FlashcatCore = startCore(context, TrackingConsent.GRANTED);
          writeThroughCore(launch, [`g${i}`]);
          await waitFor(() => segmentFiles(dir).indexOf(`seg-killed-${i}.seg`) < 0 &&
            batchBytes(dir) <= MAX_TOTAL_BYTES + MAX_EVENT_BYTES, 300);
          launch.stop();
        }
        expect(segmentFiles(dir).join(',')).assertEqual('');
        expect(batchBytes(dir) <= MAX_TOTAL_BYTES + MAX_EVENT_BYTES).assertTrue();
        const markers: string[] = await drainMarkers(new FilePersistenceStrategy(context, 'rum'));
        expect(markers.indexOf('k0')).assertEqual(-1); // the oldest went
        expect(markers.slice(markers.length - 2).join(',')).assertEqual('k19,g19');
      });

    it('aRunningDrainerTakesADeadProcesssEventsBeforeThoseOfTheNextLaunch',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        // The upload extension runs and has just looked for dead segments; the
        // app is killed and launched again, and the new launch seals a batch
        // before its first drain. The extension, which looks again only a
        // minute later, must not get the new launch's events before the killed
        // one's: the new launch has sealed those already, off its thread.
        const context: common.Context = fakeContext();
        fs.mkdirSync(rumDir(context), true);
        writeDeadSegment(rumDir(context), 'seg-p0.seg', Date.now() - 10, [event('p0')]);
        const extension: FilePersistenceStrategy = new FilePersistenceStrategy(context, 'rum');
        const got: string[] = [];
        const drainSome = (): boolean => {
          for (let batch: Batch | null = extension.readNextBatch(); batch !== null;
            batch = extension.readNextBatch()) {
            for (const line of batchText(batch).split('\n')) {
              got.push((JSON.parse(line) as Record<string, Object>)['marker'] as string);
            }
            extension.deleteBatch(batch.batchId);
          }
          return got.length > 0;
        };
        expect(await waitFor(drainSome)).assertTrue();
        await delay(3);
        writeDeadSegment(rumDir(context), 'seg-old.seg', Date.now() - 1, [event('old')]); // the killed launch
        const next: FilePersistenceStrategy = new FilePersistenceStrategy(context, 'rum'); // the next launch
        await waitFor(() => segmentFiles(rumDir(context)).indexOf('seg-old.seg') < 0, 300);
        next.write(event('new'));
        next.rollActive();
        drainSome();

        expect(got.join(',')).assertEqual('p0,old,new');
        next.close();
      });

    it('theEmptyPendingDirectoryIsRemovedWithoutARecursiveDelete',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        // The recovery leaves its lock file in the directory: it is deleted
        // first, and the directory is removed once it is empty.
        const context: common.Context = fakeContext();
        const pendingDir: string = `${rumDir(context)}/pending`;
        const persistence: FilePersistenceStrategy = new FilePersistenceStrategy(context, 'rum');
        persistence.writePending(event('pending')); // starts the recovery of the directory, which takes the lock
        await recoveriesDone(persistence);
        const counters: Record<string, number> = (fs as Object as Record<string, Object>)['calls'] as Record<string, number>;
        const notEmpty: number = counters['rmdirSyncNotEmpty'];
        const removals: number = counters['rmdirSync'];

        persistence.migratePending();
        await recoveriesDone(persistence); // the migration waits for that recovery

        expect(fs.accessSync(pendingDir)).assertFalse();
        expect(counters['rmdirSync'] - removals).assertEqual(1);
        expect(counters['rmdirSyncNotEmpty'] - notEmpty).assertEqual(0);
        expect((await drainMarkers(persistence)).join(',')).assertEqual('pending');
      });
    it('aPreConsentDirectoryWhoseLockAnotherProcessKeepsDoesNotStopTheUploads',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        // Enabled under GRANTED with pre-consent data an earlier launch left,
        // while another process keeps the lock of its recovery. The recovery
        // is given up on after a few attempts, as that of the feature
        // directory is: the drain goes on, and the pre-consent data migrates
        // after what was written before it and before what was written since.
        const context: common.Context = fakeContext();
        const pendingDir: string = `${rumDir(context)}/pending`;
        writeBatch(pendingDir, Date.now() - 6000, 1, 'pre', 200);
        writeDeadSegment(rumDir(context), 'seg-dead.seg', Date.now() - 5000, [event('dead')]);
        const persistence: FilePersistenceStrategy = new FilePersistenceStrategy(context, 'rum');
        const uploader: RecordingUploader = new RecordingUploader();
        let gaveUp: boolean = false;
        const starts: number = await withPendingLockKept(async (): Promise<void> => {
          persistence.migratePending(); // registration: waits for the recovery of the pre-consent directory
          persistence.write(event('g0'));
          persistence.write(event('g1'), true);
          gaveUp = await waitFor(() => persistence.recovery() === null);
          if (gaveUp) { // a drain would wait for ever otherwise
            await new UploadScheduler(persistence, uploader, 60000).flushForWork(10);
          }
        });

        expect(gaveUp).assertTrue();
        expect(starts).assertEqual(3);
        expect(uploader.markers.join(',')).assertEqual('dead,pre,g0,g1');
        expect(fs.accessSync(pendingDir)).assertFalse();
        persistence.close();
      });

    it('aPreConsentRecoveryGivenUpOnMigratesNothingBeforeTheGrant',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        // Consent PENDING, the lock kept by another process: giving the
        // recovery up ends the wait, not the wait for consent.
        const context: common.Context = fakeContext();
        writeBatch(`${rumDir(context)}/pending`, Date.now() - 6000, 1, 'pre', 200);
        const persistence: FilePersistenceStrategy = new FilePersistenceStrategy(context, 'rum');
        let gaveUp: boolean = false;
        const starts: number = await withPendingLockKept(async (): Promise<void> => {
          persistence.writePending(event('p0')); // opens the pre-consent store and starts its recovery
          gaveUp = await waitFor(() => persistence.recovery() === null);
        });
        expect(gaveUp).assertTrue();
        expect(starts).assertEqual(3);
        expect((await drainMarkers(persistence)).join(',')).assertEqual('');

        persistence.migratePending();
        persistence.write(event('g0'));
        persistence.rollActive();
        expect((await drainMarkers(persistence)).join(',')).assertEqual('pre,p0,g0');
        persistence.close();
      });

    it('aDrainClaimsNothingWhileARecoveryRunsAndTheSchedulerWaitsForIt',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        // The recovery started by the constructor reports back on a later
        // turn: until then a drain claims nothing, even a batch this process
        // sealed. The upload extension flushes right after it is initialized:
        // its scheduler waits for the recovery (without blocking) and uploads
        // the dead process's events first.
        const context: common.Context = fakeContext();
        fs.mkdirSync(rumDir(context), true);
        writeDeadSegment(rumDir(context), 'seg-dead.seg', Date.now() - 5000, [event('dead')]);
        const persistence: FilePersistenceStrategy = new FilePersistenceStrategy(context, 'rum');
        persistence.write(event('new'));
        persistence.rollActive();
        expect(persistence.readNextBatch() === null).assertTrue();

        const uploader: RecordingUploader = new RecordingUploader();
        await new UploadScheduler(persistence, uploader, 60000).flushForWork(10);
        expect(uploader.markers.join(',')).assertEqual('dead,new');
        persistence.close();
      });

    it('aRevocationStopsARecoveryUnderWay',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        // 100 dead segments (20 MB) take a while to seal: the revocation lands
        // while the recovery is under way. It must not go on sealing after the
        // wipe, which would leave refused events as batches.
        const context: common.Context = coreContext();
        fs.mkdirSync(rumDir(context), true);
        for (let i: number = 0; i < 100; i++) {
          writeDeadSegment(rumDir(context), `seg-dead-${i}.seg`, Date.now() - 5000 + i, [event(`d${i}`, 200 * 1024)]);
        }
        const core: FlashcatCore = startCore(context, TrackingConsent.GRANTED);
        core.setTrackingConsent(TrackingConsent.NOT_GRANTED);
        await delay(500); // a recovery that went on would have sealed them all by now
        core.stop();
        expect(eventFiles(rumDir(context)).join(',')).assertEqual('');
      });
  });
}
