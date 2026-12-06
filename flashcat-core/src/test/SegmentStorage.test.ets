import { describe, expect, it, Level, Size, TestType } from '@ohos/hypium';
import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { Batch, FilePersistenceStrategy, MAX_EVENT_BYTES } from '../main/ets/internal/persistence/FilePersistenceStrategy';
import { segmentText } from './SegmentFiles';

let dirSeq: number = 0;

function fakeContext(): common.Context {
  const ctx: Record<string, Object> = {
    'filesDir': `/tmp/flashcat-segment-test-${Date.now()}-${dirSeq++}`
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

function batchFiles(dir: string): string[] {
  return fs.listFileSync(dir).filter((n: string) => n.endsWith('.ndjson'));
}

export default function segmentStorageTests(): void {
  describe('SegmentStorage', (): void => {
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
        // ~2.6 MB: segments fill and are sealed in the background, others are
        // sealed by force rolls in between. Another process (the upload
        // extension, or the next launch) drains by name only.
        const context: common.Context = fakeContext();
        const writer: FilePersistenceStrategy = new FilePersistenceStrategy(context, 'rum');
        const total: number = 3000;
        for (let i: number = 0; i < total; i++) {
          expect(writer.write(event(`e${i}`, 800), i % 700 === 699)).assertTrue();
        }
        writer.rollActive();
        expect(batchFiles(rumDir(context)).length > 6).assertTrue();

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
