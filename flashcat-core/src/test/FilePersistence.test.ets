import { describe, expect, it, Level, Size, TestType } from '@ohos/hypium';
import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { FilePersistenceStrategy, Batch } from '../main/ets/internal/persistence/FilePersistenceStrategy';
import { recoveriesDone } from './SegmentFiles';
import { completeLines } from '../main/ets/internal/persistence/completeLines';

/** What an upload of the batch reads. */
function batchText(batch: Batch): string {
  return completeLines(fs.readTextSync(batch.path)).join('\n');
}

let dirSeq: number = 0;

function fakeContext(): common.Context {
  const ctx: Record<string, Object> = {
    'filesDir': `/tmp/flashcat-persist-test-${Date.now()}-${dirSeq++}`
  };
  return ctx as Object as common.Context;
}

function eventLine(dateMs: number, marker: string): string {
  return `{"type":"view","date":${dateMs},"marker":"${marker}"}`;
}

async function readAllBatches(persistence: FilePersistenceStrategy): Promise<string> {
  await recoveriesDone(persistence);
  let all: string = '';
  for (let i: number = 0; i < 50; i++) {
    const batch: Batch | null = persistence.readNextBatch();
    if (batch === null) {
      break;
    }
    all += batchText(batch) + '\n';
    persistence.deleteBatch(batch.batchId);
  }
  return all;
}

/** Writes the event in a batch of its own: seals the segment, as a flush does. */
function writeBatch(persistence: FilePersistenceStrategy, line: string): void {
  persistence.write(line);
  persistence.rollActive();
}

function calls(): Record<string, number> {
  return (fs as Object as Record<string, Object>)['calls'] as Record<string, number>;
}

function batchCount(context: common.Context): number {
  const dir: string = `${(context as Object as Record<string, Object>)['filesDir'] as string}/flashcat/rum`;
  return fs.listFileSync(dir).filter((n: string) => n.endsWith('.ndjson')).length;
}

export default function filePersistenceTests(): void {
  describe('FilePersistence', (): void => {
    it('aBatchSetAsideIsKeptAndClaimedAfterTheOthers', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
      const persistence: FilePersistenceStrategy = new FilePersistenceStrategy(fakeContext(), 'rum');
      for (const marker of ['a', 'b', 'c']) {
        writeBatch(persistence, eventLine(Date.now(), marker));
      }
      await recoveriesDone(persistence);
      persistence.setAside(persistence.readNextBatch() as Batch); // 'a' could not be read
      let order: string = '';
      for (let batch: Batch | null = persistence.readNextBatch(); batch !== null; batch = persistence.readNextBatch()) {
        order += JSON.parse(batchText(batch))['marker'];
        persistence.deleteBatch(batch.batchId);
      }
      expect(order).assertEqual('bc');
      expect(batchText(persistence.readNextBatch() as Batch).indexOf('"a"') > 0).assertTrue(); // the next drain
    });

    it('migrationDropsEventsOlderThanRetentionWindow',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        const persistence: FilePersistenceStrategy =
          new FilePersistenceStrategy(fakeContext(), 'rum');
        const staleMs: number = Date.now() - 30 * 60 * 60 * 1000; // 30 h old
        const freshMs: number = Date.now() - 60 * 1000;

        expect(persistence.writePending(eventLine(staleMs, 'stale'))).assertTrue();
        expect(persistence.writePending(eventLine(freshMs, 'fresh'))).assertTrue();
        persistence.migratePending();

        const uploaded: string = await readAllBatches(persistence);
        // The intake silently discards >24 h events — migrating them is waste.
        expect(uploaded.indexOf('stale')).assertEqual(-1);
        expect(uploaded.indexOf('fresh') >= 0).assertTrue();
      });

    it('fullPendingBufferEvictsTheOldestNotNewWrites',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        const persistence: FilePersistenceStrategy =
          new FilePersistenceStrategy(fakeContext(), 'rum');
        // ~1 KB per line; the 4 MB cap needs ~4100 lines to trip.
        const filler: string = 'x'.repeat(1000);
        const total: number = 4200;
        for (let i: number = 0; i < total; i++) {
          persistence.writePending(`{"type":"view","date":${Date.now()},"seq":${i},"pad":"${filler}"}`);
        }
        persistence.migratePending();
        const uploaded: string = await readAllBatches(persistence);
        // The NEWEST write must have survived; the very first must be gone.
        expect(uploaded.indexOf(`"seq":${total - 1},`) >= 0).assertTrue();
        expect(uploaded.indexOf('"seq":0,')).assertEqual(-1);
      });

    it('wipeAllRemovesCollectedBatchesAndPending',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        const ctx: common.Context = fakeContext();
        const persistence: FilePersistenceStrategy = new FilePersistenceStrategy(ctx, 'rum');
        writeBatch(persistence, eventLine(Date.now(), 'collected'));
        persistence.writePending(eventLine(Date.now(), 'buffered'));

        persistence.wipeAll();

        await recoveriesDone(persistence);
        expect(persistence.readNextBatch()).assertNull();
        persistence.migratePending();
        await recoveriesDone(persistence);
        expect(persistence.readNextBatch()).assertNull();
      });

    it('tornTrailingLineIsDroppedNotShipped',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        const ctx: common.Context = fakeContext();
        const persistence: FilePersistenceStrategy = new FilePersistenceStrategy(ctx, 'rum');
        writeBatch(persistence, eventLine(Date.now(), 'good'));

        // Simulate a mid-append kill: raw partial JSON without trailing newline.
        const dir: string = `${(ctx as Object as Record<string, Object>)['filesDir'] as string}/flashcat/rum`;
        const names: string[] = fs.listFileSync(dir)
          .filter((n: string) => n.endsWith('.ndjson'));
        const file = fs.openSync(`${dir}/${names[0]}`,
          fs.OpenMode.READ_WRITE | fs.OpenMode.APPEND);
        fs.writeSync(file.fd, '{"type":"view","date":123,"torn');
        fs.closeSync(file);

        await recoveriesDone(persistence);
        const batch: Batch | null = persistence.readNextBatch();
        expect(batch !== null).assertTrue();
        if (batch !== null) {
          expect(batchText(batch).indexOf('good') >= 0).assertTrue();
          expect(batchText(batch).indexOf('torn')).assertEqual(-1);
        }
      });

    it('theByteQuotaBindsNotTheFileCount',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
        // Offline, small batches pile up: 300 of them hold far less than the
        // byte quota and must all be kept (a 200-file cap used to evict them).
        const context: common.Context = fakeContext();
        const persistence: FilePersistenceStrategy = new FilePersistenceStrategy(context, 'rum');
        for (let i: number = 0; i < 300; i++) {
          writeBatch(persistence, eventLine(Date.now(), `e${i}`));
        }
        expect(batchCount(context)).assertEqual(300);
      });

    it('theByteQuotaStillEvictsTheOldestBatches',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        const context: common.Context = fakeContext();
        const persistence: FilePersistenceStrategy = new FilePersistenceStrategy(context, 'rum');
        const big: string = 'x'.repeat(400 * 1024);
        for (let i: number = 0; i < 14; i++) { // ~5.6 MB written, quota 4 MB
          writeBatch(persistence, `{"marker":"m${i}","pad":"${big}"}`);
        }
        const kept: string = await readAllBatches(persistence);
        expect(kept.indexOf('"m0"')).assertEqual(-1); // the oldest went
        expect(kept.indexOf('"m13"') >= 0).assertTrue(); // the newest stayed
      });

    it('openingABatchDoesNotRescanTheDirectory',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
        const persistence: FilePersistenceStrategy = new FilePersistenceStrategy(fakeContext(), 'rum');
        writeBatch(persistence, eventLine(Date.now(), 'first')); // first quota pass scans once
        const before: Record<string, number> = { 'list': calls()['listFileSync'], 'stat': calls()['statSync'],
          'access': calls()['accessSync'] };
        for (let i: number = 0; i < 200; i++) {
          writeBatch(persistence, eventLine(Date.now(), `e${i}`)); // each opens a new batch
        }
        expect(calls()['statSync'] - before['stat']).assertEqual(0);
        expect(calls()['listFileSync'] - before['list']).assertEqual(0);
        expect(calls()['accessSync'] - before['access']).assertEqual(0); // no dir check per write
      });

    it('evictionCountsWhatIsOnDiskNotWhatWasDeletedElsewhere',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        const context: common.Context = fakeContext();
        const dir: string = `${(context as Object as Record<string, Object>)['filesDir'] as string}/flashcat/rum`;
        const persistence: FilePersistenceStrategy = new FilePersistenceStrategy(context, 'rum');
        for (let i: number = 0; i < 5; i++) {
          writeBatch(persistence, eventLine(Date.now(), `keep${i}`)); // oldest, small
        }
        const keep: string[] = fs.listFileSync(dir).filter((n: string) => n.endsWith('.ndjson'));
        const big: string = 'x'.repeat(400 * 1024);
        for (let i: number = 0; i < 9; i++) { // + 3.6 MB, still under the 4 MB quota
          writeBatch(persistence, `{"marker":"old${i}","pad":"${big}"}`);
        }
        await recoveriesDone(persistence);
        expect(persistence.readNextBatch() !== null).assertTrue(); // a drain accounts for all of them
        // The deferred-upload process uploads and deletes the big ones.
        for (const n of fs.listFileSync(dir)) {
          if (n.endsWith('.ndjson') && keep.indexOf(n) < 0) {
            fs.unlinkSync(`${dir}/${n}`);
          }
        }
        for (let i: number = 0; i < 9; i++) {
          writeBatch(persistence, `{"marker":"new${i}","pad":"${big}"}`);
        }
        persistence.readNextBatch();
        // Stale accounting would count 7.2 MB and evict the small, still
        // undelivered batches to make room.
        const left: string[] = fs.listFileSync(dir);
        for (const n of keep) { // plain, or claimed by one of the drains
          expect(left.some((l: string) => l.startsWith(n))).assertTrue();
        }
      });

    it('anIdleDrainLooksForOrphanedClaimsAtMostOncePerMinute',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, async (): Promise<void> => {
        const persistence: FilePersistenceStrategy = new FilePersistenceStrategy(fakeContext(), 'rum');
        await recoveriesDone(persistence);
        persistence.readNextBatch();
        const before: number = calls()['listFileSync'];
        for (let i: number = 0; i < 10; i++) {
          expect(persistence.readNextBatch()).assertNull();
        }
        // One listing per idle pass (the batch list), not two.
        expect(calls()['listFileSync'] - before).assertEqual(10);
      });
  });
}
