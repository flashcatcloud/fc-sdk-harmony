import { describe, expect, it, Level, Size, TestType } from '@ohos/hypium';
import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { CrashPendingStore } from '../main/ets/internal/persistence/CrashPendingStore';

let seq: number = 0;

function newDir(): string {
  return `/tmp/flashcat-crash-store-test-${Date.now()}-${seq++}`;
}

function storeIn(dir: string): CrashPendingStore {
  return new CrashPendingStore({ 'filesDir': dir } as Object as common.Context, false);
}

function command(store: CrashPendingStore, fields: Record<string, Object>): Record<string, Object> {
  store.onReceive(fields);
  return fields;
}

function writeLastView(store: CrashPendingStore, serialized: string): boolean {
  return command(store, { 'type': 'crash_storage_write_last_view', 'serialized': serialized })['success'] === true;
}

function readLastView(store: CrashPendingStore): string {
  return command(store, { 'type': 'crash_storage_read_last_view' })['serialized'] as string;
}

export default function crashPendingStoreTests(): void {
  describe('CrashPendingStore', (): void => {
    it('theLastViewReadIsTheLastWritten', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const dir: string = newDir();
      const store: CrashPendingStore = storeIn(dir);
      expect(readLastView(store)).assertEqual('');
      // Longer, then shorter, with characters of several bytes: what is left of a longer one is ignored.
      const views: string[] = ['{"v":1}', `{"v":"${'\u4e2d\u6587'.repeat(50)}"}`, '{"v":3,"a":"b"}', '{"v":4}', '{"v":55}'];
      for (const view of views) {
        expect(writeLastView(store, view)).assertTrue();
        expect(readLastView(storeIn(dir))).assertEqual(view); // as the next launch reads it
      }
    });

    it('aLastViewWriteCutShortLeavesTheOneBefore', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const older: string = '{"v":"older, and the longest of the three"}';
      const next: string = '{"v":"cut short"}';
      const whole: string = `3\n${next}\n3\n`;
      // Killed after any number of the bytes of the third write, which goes over the first.
      for (let kept: number = 0; kept < whole.length - 1; kept += 1) {
        const dir: string = newDir();
        const store: CrashPendingStore = storeIn(dir);
        writeLastView(store, older);
        writeLastView(store, '{"v":"before"}');
        const fd: number = fs.openSync(`${dir}/flashcat/crash-pending/last-view-1.dat`, fs.OpenMode.READ_WRITE).fd;
        if (kept > 0) {
          fs.writeSync(fd, whole.substring(0, kept), { offset: 0 });
        }
        fs.closeSync(fd);
        const relaunched: CrashPendingStore = storeIn(dir);
        expect(readLastView(relaunched)).assertEqual('{"v":"before"}');
        // The next write goes over the broken one, never over the only whole one.
        expect(writeLastView(relaunched, next)).assertTrue();
        expect(readLastView(storeIn(dir))).assertEqual(next);
      }
    });

    it('aLastViewWriteThatFailsIsReportedAndLeavesTheOneBefore',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
        const dir: string = newDir();
        const store: CrashPendingStore = storeIn(dir);
        expect(writeLastView(store, '{"v":1}')).assertTrue();
        const blocked: string = `${dir}/flashcat/crash-pending/last-view-0.dat`;
        fs.mkdirSync(blocked); // the other file cannot be opened
        expect(writeLastView(store, '{"v":2}')).assertFalse();
        expect(readLastView(store)).assertEqual('{"v":1}');
        fs.rmdirSync(blocked);
        expect(writeLastView(store, '{"v":2}')).assertTrue();
        expect(readLastView(store)).assertEqual('{"v":2}');
      });

    it('deletingTheLastViewLeavesNoDataAndLaterWritesLand',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
        const dir: string = newDir();
        const store: CrashPendingStore = storeIn(dir);
        writeLastView(store, '{"v":1}');
        writeLastView(store, '{"v":2}');
        store.onReceive({ 'type': 'crash_storage_delete_last_view' });
        for (const name of fs.listFileSync(`${dir}/flashcat/crash-pending`)) {
          expect(fs.statSync(`${dir}/flashcat/crash-pending/${name}`).size).assertEqual(0);
        }
        expect(readLastView(store)).assertEqual('');
        expect(writeLastView(store, '{"v":3}')).assertTrue();
        expect(readLastView(storeIn(dir))).assertEqual('{"v":3}');
        // Another instance on the same directory deletes it: what this one writes next is still found.
        storeIn(dir).onReceive({ 'type': 'crash_storage_delete_last_view' });
        expect(readLastView(storeIn(dir))).assertEqual('');
        expect(writeLastView(store, '{"v":4}')).assertTrue();
        expect(readLastView(storeIn(dir))).assertEqual('{"v":4}');
        store.close();
        expect(writeLastView(store, '{"v":5}')).assertTrue();
        expect(readLastView(storeIn(dir))).assertEqual('{"v":5}');
      });

    it('theSnapshotOfAnEarlierSdkVersionIsRead', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const dir: string = newDir();
      const store: CrashPendingStore = storeIn(dir);
      writeLastView(store, '{"v":"left by this version before a downgrade"}');
      const legacy: string = `${dir}/flashcat/crash-pending/last-view.json`;
      const fd: number = fs.openSync(legacy, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE).fd;
      fs.writeSync(fd, '{"v":"earlier"}');
      fs.closeSync(fd);
      const relaunched: CrashPendingStore = storeIn(dir);
      expect(readLastView(relaunched)).assertEqual('{"v":"earlier"}');
      // Read once, even when RUM can make nothing of it: it must not hide what is written next.
      expect(fs.accessSync(legacy)).assertFalse();
      expect(writeLastView(relaunched, '{"v":"next"}')).assertTrue();
      expect(readLastView(storeIn(dir))).assertEqual('{"v":"next"}');
    });
  });
}
