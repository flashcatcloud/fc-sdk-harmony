import { describe, expect, it, Level, Size, TestType } from '@ohos/hypium';
import { JsCrashPolicy } from '../main/ets/CrashConfiguration';
import { CrashEventMapper } from '../main/ets/internal/CrashEventMapper';
import { CrashIncidentRecord } from '../main/ets/internal/CrashIncident';
import { APP_FREEZE_PID, appFreezeParams } from './AppFreezeFixture';

export default function crashEventMapperTests(): void {
  describe('CrashEventMapper', (): void => {
    it('mapsArkTsCrash', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const exception: Record<string, Object> = {
        'name': 'TypeError',
        'message': "Cannot read property 'x' of undefined",
        'stack': 'at foo (entry/src/main/ets/pages/Index.ets:42:13)'
      };
      const params: Record<string, Object> = {
        'crash_type': 'JsError',
        'exception': exception
      };
      const ev: Record<string, Object> = CrashEventMapper.fromAppCrash(params);
      expect(ev['type']).assertEqual('crash_report');
      expect(ev['target']).assertEqual('rum');
      expect(ev['is_crash']).assertEqual(true);
      expect(ev['crash_kind']).assertEqual('crash');
      expect(ev['source']).assertEqual('source');
      expect((ev['message'] as string).indexOf('TypeError')).assertLarger(-1);
      expect((ev['stack'] as string).indexOf('Index.ets:42')).assertLarger(-1);
    });

    it('mapsNativeCrashWithBinaryImages', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const exception: Record<string, Object> = {
        'signal': 11,
        'message': 'SIGSEGV',
        'stack': '#00 pc 00001234 /data/app/libdemo.so'
      };
      const images: Array<Record<string, Object>> = [
        { 'uuid': 'demo-build', 'name': 'libdemo.so', 'arch': 'arm64' }
      ];
      const params: Record<string, Object> = {
        'crash_type': 'NativeCrash',
        'exception': exception,
        'arch': 'arm64',
        'binary_images': images
      };
      const ev: Record<string, Object> = CrashEventMapper.fromAppCrash(params);
      expect(ev['crash_kind']).assertEqual('crash');
      expect(ev['arch']).assertEqual('arm64');
      expect(ev['build_id']).assertEqual('demo-build');
      expect((ev['stack'] as string).indexOf('libdemo.so')).assertLarger(-1);
      const mappedImages: Array<Record<string, Object>> = ev['binary_images'] as Array<Record<string, Object>>;
      expect(mappedImages.length).assertEqual(1);
      expect(mappedImages[0]['name']).assertEqual('libdemo.so');
      expect(mappedImages[0]['arch']).assertEqual('arm64');
    });

    // Real on-device hiAppEvent APP_CRASH shape for a NATIVE crash (captured from an
    // emulator 2026-06-23): exception has NO name/message/stack — the stack lives in
    // `exception.frames` (array of objects), arch is `cpu_abi`, and there is no
    // top-level `binary_images`. The mapper must serialize frames into the text stack
    // that fc-rum's stack.ParseHarmony understands, derive a message, and synthesize
    // binary_images from the native frames' build ids.
    it('mapsNativeFramesArrayToParseableStack', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const frames: Array<Record<string, Object>> = [
        {
          'buildId': '0df21d9613830e786e65dd55781b762c60e48e35',
          'file': '/data/storage/el1/bundle/libs/arm64/libentry.so',
          'offset': 0,
          'pc': '0000000000001e10',
          'symbol': ''
        },
        {
          'column': 14,
          'file': 'entry/src/main/ets/pages/Index.ets',
          'line': 96,
          'packageName': 'entry',
          'symbol': 'triggerNativeCrash'
        }
      ];
      const exception: Record<string, Object> = { 'frames': frames };
      const params: Record<string, Object> = {
        'crash_type': 'NativeCrash',
        'cpu_abi': 'arm64-v8a',
        'exception': exception
      };
      const ev: Record<string, Object> = CrashEventMapper.fromAppCrash(params);
      const stack: string = ev['stack'] as string;
      // Native frame rendered in bionic "#NN pc <addr> <lib>" form.
      expect(stack.indexOf('pc 0000000000001e10')).assertLarger(-1);
      expect(stack.indexOf('libentry.so')).assertLarger(-1);
      // ArkTS frame rendered in V8 "at func (file:line:col)" form.
      expect(stack.indexOf('at triggerNativeCrash (entry/src/main/ets/pages/Index.ets:96:14)')).assertLarger(-1);
      // arch is normalized to the token used by fc-rum native symbol storage.
      expect(ev['arch']).assertEqual('arm64');
      expect(ev['build_id']).assertEqual('0df21d9613830e786e65dd55781b762c60e48e35');
      // message is not the useless fallback.
      expect((ev['message'] as string).indexOf('Unknown crash')).assertEqual(-1);
      expect((ev['message'] as string).length > 0).assertTrue();
      // binary_images synthesized from native frames carries the build id + lib name.
      const images: Array<Record<string, Object>> = ev['binary_images'] as Array<Record<string, Object>>;
      expect(images.length).assertEqual(1);
      expect(images[0]['uuid']).assertEqual('0df21d9613830e786e65dd55781b762c60e48e35');
      expect(images[0]['name']).assertEqual('libentry.so');
      expect(images[0]['arch']).assertEqual('arm64');
    });

    it('dropsNativeImagesWithoutBuildId', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const frames: Array<Record<string, Object>> = [
        {
          'file': '/data/storage/el1/bundle/libs/arm64/libentry.so',
          'pc': '0000000000001e10'
        }
      ];
      const exception: Record<string, Object> = { 'frames': frames };
      const ev: Record<string, Object> = CrashEventMapper.fromAppCrash({
        'crash_type': 'NativeCrash',
        'cpu_abi': 'arm64-v8a',
        'exception': exception
      });

      expect((ev['binary_images'] as Array<Record<string, Object>>).length).assertEqual(0);
      expect(ev['build_id']).assertEqual('');
    });

    it('mapsFreeze', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const exception: Record<string, Object> = { 'message': 'App freeze: THREAD_BLOCK_6S' };
      const params: Record<string, Object> = { 'exception': exception };
      const ev: Record<string, Object> = CrashEventMapper.fromAppFreeze(params);
      expect(ev['crash_kind']).assertEqual('freeze');
      expect(ev['is_crash']).assertEqual(true);
      // No kind named: the generic description; the system's text is kept aside.
      expect(ev['message']).assertEqual('App is not responding');
      expect(ev['freeze.reason']).assertEqual('App freeze: THREAD_BLOCK_6S');
    });

    it('mapsFreezeMainThreadFramesToStack', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const ev: Record<string, Object> = CrashEventMapper.fromAppFreeze(appFreezeParams('2026-10-27 23:51:37.517'));
      const lines: string[] = (ev['stack'] as string).split('\n');
      expect(ev['crash_kind']).assertEqual('freeze');
      expect(lines.length).assertEqual(27);
      expect(lines[0]).assertEqual(
        '#0 pc 0000000000458028 /system/lib64/module/arkcompiler/stub.an (BCStub_HandleLdtrueStwCopy+8)');
      expect(lines[1]).assertEqual('at anonymous (entry/src/main/ets/pages/Index.ets:175:9)');
      expect(lines[14]).assertEqual('#14 pc 00000000000ebcc4 /system/lib64/platformsdk/libappkit_native.z.so' +
        ' (OHOS::AppExecFwk::MainThread::Start()+244)');
      // Only the main thread: the watchdog thread's frames must not leak in.
      expect((ev['stack'] as string).indexOf('pthread_cond_timedwait')).assertEqual(-1);
      expect(ev['arch']).assertEqual('arm64');
      expect((ev['binary_images'] as Array<Record<string, Object>>).length).assertLarger(0);
    });

    it('stripsDumpTimeFromFreezeMessage', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const first: Record<string, Object> = CrashEventMapper.fromAppFreeze(appFreezeParams('2026-10-27 23:51:37.517'));
      const second: Record<string, Object> = CrashEventMapper.fromAppFreeze(appFreezeParams('2026-10-27 23:58:02.004'));
      expect(first['message']).assertEqual('THREAD_BLOCK_6S: App main thread is not responding');
      expect(second['message']).assertEqual(first['message']);
      expect(first['freeze.reason']).assertEqual('App main thread is not response!');
      expect(second['stack']).assertEqual(first['stack']);
      expect(first['freeze.dump_started_at']).assertEqual('2026-10-27 23:51:37.517');
      expect(second['freeze.dump_started_at']).assertEqual('2026-10-27 23:58:02.004');
    });

    it('givesEveryFreezeOfOneKindOneMessage', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      // Two APP_INPUT_BLOCK freezes as the system reports them: different text, log status appended.
      const freeze = (name: string, message: string): Record<string, Object> => {
        const exception: Record<string, Object> = { 'name': name, 'message': message };
        return CrashEventMapper.fromAppFreeze({ 'exception': exception });
      };
      const first: Record<string, Object> =
        freeze('APP_INPUT_BLOCK', 'User input does not respond!FREEZE_HALF_HIVIEW_LOG write success');
      const second: Record<string, Object> =
        freeze('APP_INPUT_BLOCK', 'App main thread is not response!Main handler dump start time: 2026-01-02 03:04:05.678');
      expect(first['message']).assertEqual('APP_INPUT_BLOCK: User input is not responding');
      expect(second['message']).assertEqual(first['message']);
      // The system's own text stays available, without the dump time.
      expect(first['freeze.reason']).assertEqual('User input does not respond!FREEZE_HALF_HIVIEW_LOG write success');
      expect(second['freeze.reason']).assertEqual('App main thread is not response!');
      expect(second['freeze.dump_started_at']).assertEqual('2026-01-02 03:04:05.678');
      expect(freeze('LIFECYCLE_TIMEOUT', 'ability:EntryAbility foreground timeout')['message'])
        .assertEqual('LIFECYCLE_TIMEOUT: Ability lifecycle timed out');
      // Negative control: another kind with the same text keeps its own message.
      expect(freeze('THREAD_BLOCK_6S', 'App main thread is not response!')['message'])
        .assertEqual('THREAD_BLOCK_6S: App main thread is not responding');
    });

    it('keepsInlineFreezeStackWithoutThreadDump', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const exception: Record<string, Object> = {
        'name': 'THREAD_BLOCK_6S',
        'message': 'App main thread is not response!',
        'stack': 'at busy (entry/src/main/ets/pages/Index.ets:12:3)'
      };
      const ev: Record<string, Object> = CrashEventMapper.fromAppFreeze({ 'exception': exception });
      expect(ev['stack']).assertEqual('at busy (entry/src/main/ets/pages/Index.ets:12:3)');
      expect(ev['freeze.dump_started_at']).assertUndefined();
    });

    it('leavesFreezeStackEmptyWithoutMainThread', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const params: Record<string, Object> = appFreezeParams('2026-10-27 23:51:37.517');
      params['pid'] = APP_FREEZE_PID + 1;
      const ev: Record<string, Object> = CrashEventMapper.fromAppFreeze(params);
      expect(ev['stack']).assertEqual('');
      expect(ev['message']).assertEqual('THREAD_BLOCK_6S: App main thread is not responding');
    });

    it('mapsPendingIncidentAsCrash', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const incident: CrashIncidentRecord = new CrashIncidentRecord(
        'incident-1',
        123456,
        'TypeError',
        'boom',
        'TypeError: boom\n    at run (Index.ets:1:2)',
        'fp-1',
        JsCrashPolicy.REPORT_THEN_EXIT,
        '0.10.0',
        'session-1',
        'view-1',
        'Home');

      const ev: Record<string, Object> = CrashEventMapper.fromPendingIncident(incident);

      expect(ev['type']).assertEqual('crash_report');
      expect(ev['is_crash']).assertEqual(true);
      expect(ev['incident_id']).assertEqual('incident-1');
      expect(ev['fingerprint']).assertEqual('fp-1');
      expect(ev['timestamp_ms']).assertEqual(123456);
      expect(ev['original_session_id']).assertEqual('session-1');
      expect(ev['original_view_id']).assertEqual('view-1');
      expect(ev['crash.recovered']).assertUndefined();
    });

    it('marksRecoveredPendingIncident', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const incident: CrashIncidentRecord = new CrashIncidentRecord(
        'incident-recovered',
        123456,
        'TypeError',
        'boom',
        'TypeError: boom\n    at run (Index.ets:1:2)',
        'fp-recovered',
        JsCrashPolicy.REPORT_AND_RECOVER,
        '0.10.0',
        'session-1',
        'view-1',
        'Home');

      const ev: Record<string, Object> = CrashEventMapper.fromPendingIncident(incident);

      expect(ev['crash.recovered']).assertEqual(true);
    });

    it('truncatesOversizedStackAndMessage', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const longReason: string = 'x'.repeat(5000);
      const longStack: string = 'y'.repeat(80000);
      const exception: Record<string, Object> = { 'name': 'E', 'message': longReason, 'stack': longStack };
      const params: Record<string, Object> = { 'exception': exception };
      const ev: Record<string, Object> = CrashEventMapper.fromAppCrash(params);
      expect((ev['message'] as string).length <= 2100).assertTrue();
      expect((ev['stack'] as string).length <= 50100).assertTrue();
      expect((ev['stack'] as string).indexOf('truncated')).assertLarger(-1);
    });

    it('dropsOversizedBinaryImages', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const big: Array<Record<string, Object>> = [];
      for (let i = 0; i < 5000; i++) {
        big.push({ 'name': `lib_${i}_aaaaaaaaaaaaaaaaaaaaaaaaaaaa.so`, 'arch': 'arm64' });
      }
      const params: Record<string, Object> = { 'exception': {} as Record<string, Object>, 'binary_images': big };
      const ev: Record<string, Object> = CrashEventMapper.fromAppCrash(params);
      expect((ev['binary_images'] as Array<Record<string, Object>>).length).assertEqual(0);
    });

    it('mapsNativeCrashThreadsFaultingFirst', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const ev: Record<string, Object> = CrashEventMapper.fromAppCrash(nativeCrashWithThreads());
      const threads: Array<Record<string, Object>> = ev['threads'] as Array<Record<string, Object>>;
      expect(threads.length).assertEqual(2);
      expect(threads[0]['name']).assertEqual('example.app');
      expect(threads[0]['crashed']).assertEqual(true);
      expect(threads[0]['state']).assertEqual('R');
      expect(threads[0]['stack']).assertEqual(
        '#0 pc 0000000000001e10 /data/storage/el1/bundle/libs/arm64/libentry.so (crashHere+16)\n' +
        '#1 pc 0000000000001df4 /data/storage/el1/bundle/libs/arm64/libentry.so');
      expect(threads[1]['name']).assertEqual('worker');
      expect(threads[1]['crashed']).assertEqual(false);
      expect(threads[1]['state']).assertUndefined();
      expect(threads[1]['stack']).assertEqual(
        '#0 pc 00000000000ebcc4 /system/lib/ld-musl-aarch64.so.1 (pthread_cond_timedwait+188)');
    });

    it('takesFaultingThreadFromExceptionWhenDumpLacksIt',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
        const params: Record<string, Object> = nativeCrashWithThreads();
        params['threads'] = [(params['threads'] as Array<Object>)[0]]; // only the worker
        const threads: Array<Record<string, Object>> =
          CrashEventMapper.fromAppCrash(params)['threads'] as Array<Record<string, Object>>;
        expect(threads.length).assertEqual(2);
        expect(threads[0]['name']).assertEqual('example.app');
        expect(threads[0]['crashed']).assertEqual(true);
        expect(threads[1]['crashed']).assertEqual(false);
      });

    it('skipsThreadsWithoutFrames', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const params: Record<string, Object> = nativeCrashWithThreads();
      const worker: Record<string, Object> = { 'thread_name': 'idle', 'tid': 102, 'frames': [] };
      params['threads'] = (params['threads'] as Array<Object>).concat([worker, 'not-a-thread']);
      const threads: Array<Record<string, Object>> =
        CrashEventMapper.fromAppCrash(params)['threads'] as Array<Record<string, Object>>;
      expect(threads.length).assertEqual(2);
    });

    it('omitsThreadsAndMemoryForArkTsCrash', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const exception: Record<string, Object> = {
        'name': 'TypeError', 'message': 'x is undefined', 'stack': 'at f (entry/src/main/ets/a.ets:1:1)',
        'thread_name': 'example.app'
      };
      const ev: Record<string, Object> = CrashEventMapper.fromAppCrash({ 'crash_type': 'JsError', 'exception': exception });
      expect(ev['threads']).assertUndefined();
      expect(ev['memory']).assertUndefined();
    });

    it('marksFreezeMainThreadAsCrashed', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const ev: Record<string, Object> = CrashEventMapper.fromAppFreeze(appFreezeParams('2026-10-27 23:51:37.517'));
      const threads: Array<Record<string, Object>> = ev['threads'] as Array<Record<string, Object>>;
      expect(threads.length).assertEqual(2);
      expect(threads[0]['name']).assertEqual('example.app');
      expect(threads[0]['crashed']).assertEqual(true);
      expect(threads[0]['stack']).assertEqual(ev['stack']);
      expect(threads[1]['name']).assertEqual('OS_DfxWatchdog');
      expect(threads[1]['crashed']).assertEqual(false);
    });

    it('capsThreadsKeepingFaultingThread', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const params: Record<string, Object> = nativeCrashWithThreads();
      const frames: Array<Object> = [];
      for (let i = 0; i < 400; i++) {
        const frame: Record<string, Object> = {
          'pc': '0000000000001234', 'file': '/system/lib64/platformsdk/libark_jsruntime.so', 'symbol': `fn${i}`
        };
        frames.push(frame);
      }
      const dump: Array<Object> = [];
      for (let i = 0; i < 60; i++) {
        const thread: Record<string, Object> = { 'thread_name': `pool-${i}`, 'tid': 200 + i, 'frames': frames };
        dump.push(thread);
      }
      params['threads'] = dump.concat(params['threads'] as Array<Object>);
      const threads: Array<Record<string, Object>> =
        CrashEventMapper.fromAppCrash(params)['threads'] as Array<Record<string, Object>>;
      expect(threads[0]['name']).assertEqual('example.app');
      expect(threads.length < 61).assertTrue();
      expect(JSON.stringify(threads).length <= 200000).assertTrue();
    });

    it('budgetsThreadsInUtf8Bytes', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const params: Record<string, Object> = nativeCrashWithThreads();
      const frames: Array<Object> = [];
      for (let i = 0; i < 400; i++) {
        const frame: Record<string, Object> = { 'pc': '0000000000001234', 'file': '/data/库.so', 'symbol': `函数${i}` };
        frames.push(frame);
      }
      const dump: Array<Object> = [];
      for (let i = 0; i < 60; i++) {
        const thread: Record<string, Object> = { 'thread_name': `线程-${i}`, 'tid': 200 + i, 'frames': frames };
        dump.push(thread);
      }
      params['threads'] = dump.concat(params['threads'] as Array<Object>);
      const threads: Array<Record<string, Object>> =
        CrashEventMapper.fromAppCrash(params)['threads'] as Array<Record<string, Object>>;
      const json: string = JSON.stringify(threads);
      let bytes: number = 0;
      for (let i = 0; i < json.length; i++) {
        const code: number = json.charCodeAt(i);
        bytes += code < 0x80 ? 1 : (code < 0x800 ? 2 : 3);
      }
      expect(threads[0]['name']).assertEqual('example.app');
      expect(bytes <= 200000).assertTrue();
    });

    it('keepsAnOversizedFaultingThreadTruncated', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const params: Record<string, Object> = nativeCrashWithThreads();
      const frames: Array<Object> = [];
      for (let i = 0; i < 5000; i++) {
        const frame: Record<string, Object> = { 'pc': '0000000000001234', 'file': '/data/libentry.so', 'symbol': `fn${i}` };
        frames.push(frame);
      }
      const faulting: Record<string, Object> = { 'thread_name': 'example.app', 'tid': 100, 'frames': frames };
      params['threads'] = [faulting];
      const threads: Array<Record<string, Object>> =
        CrashEventMapper.fromAppCrash(params)['threads'] as Array<Record<string, Object>>;
      expect(threads.length).assertEqual(1);
      expect(threads[0]['crashed']).assertEqual(true);
      expect((threads[0]['stack'] as string).endsWith('…[truncated]')).assertTrue();
    });

    it('matchesFaultingThreadAcrossTidTypes', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const params: Record<string, Object> = nativeCrashWithThreads();
      const exception: Record<string, Object> = params['exception'] as Record<string, Object>;
      exception['tid'] = '100';
      const threads: Array<Record<string, Object>> =
        CrashEventMapper.fromAppCrash(params)['threads'] as Array<Record<string, Object>>;
      expect(threads.length).assertEqual(2);
      expect(threads[0]['name']).assertEqual('example.app');
      expect(threads[0]['crashed']).assertEqual(true);
      expect(threads[1]['crashed']).assertEqual(false);
    });

    it('mapsMemoryAtFaultIgnoringInvalidValues', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const params: Record<string, Object> = nativeCrashWithThreads();
      const memory: Record<string, Object> = {
        'rss': 201674, 'sys_free_mem': -1, 'sys_avail_mem': '2641676', 'sys_total_mem': 4006880
      };
      params['memory'] = memory;
      const out: Record<string, Object> = CrashEventMapper.fromAppCrash(params)['memory'] as Record<string, Object>;
      expect(out['rss_kb']).assertEqual(201674);
      expect(out['sys_total_kb']).assertEqual(4006880);
      expect(out['sys_free_kb']).assertUndefined();
      expect(out['sys_avail_kb']).assertUndefined();
      expect(Object.keys(out).length).assertEqual(2);
    });

    it('carriesTheFaultingProcess', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      // The next launch matches it against the process that wrote the last view.
      const params: Record<string, Object> = nativeCrashWithThreads();
      expect(CrashEventMapper.fromAppCrash(params)['process_id']).assertEqual(100);
      // Negative control: no pid in the system event, none on the report.
      expect(CrashEventMapper.fromAppCrash({ 'crash_type': 'JsError' })['process_id']).assertUndefined();
    });

    it('aReplayedIncidentCarriesTheStateRecordedAtTheCrash', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const incident = (inForeground: boolean | undefined, sampled: boolean | undefined): CrashIncidentRecord =>
        new CrashIncidentRecord('inc-1', 1000, 'Error', 'boom', 's', 'fp-1', JsCrashPolicy.REPORT_THEN_EXIT,
          '0.10.0', 's-1', 'v-1', 'Home', '', true, inForeground, sampled);
      const background: Record<string, Object> = CrashEventMapper.fromPendingIncident(incident(false, false));
      expect(background['in_foreground']).assertEqual(false);
      expect(background['session_sampled']).assertEqual(false);
      const foreground: Record<string, Object> = CrashEventMapper.fromPendingIncident(incident(true, true));
      expect(foreground['in_foreground']).assertEqual(true);
      expect(foreground['session_sampled']).assertEqual(true);
      // Negative control: unknown at the crash, nothing on the replay.
      const unknown: Record<string, Object> = CrashEventMapper.fromPendingIncident(incident(undefined, undefined));
      expect(unknown['in_foreground']).assertUndefined();
      expect(unknown['session_sampled']).assertUndefined();
    });

    it('saysWhetherTheFaultHappenedInTheForeground', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      // The system's `foreground` flag, as it says it, for crashes and freezes alike.
      const background: Record<string, Object> = nativeCrashWithThreads();
      background['foreground'] = false;
      expect(CrashEventMapper.fromAppCrash(background)['in_foreground']).assertEqual(false);
      expect(CrashEventMapper.fromAppFreeze(background)['in_foreground']).assertEqual(false);
      const foreground: Record<string, Object> = nativeCrashWithThreads();
      foreground['foreground'] = true;
      expect(CrashEventMapper.fromAppCrash(foreground)['in_foreground']).assertEqual(true);
      expect(CrashEventMapper.fromAppFreeze(foreground)['in_foreground']).assertEqual(true);
      // Negative controls: not said, or not a boolean — unknown, so nothing is set (not false).
      expect(CrashEventMapper.fromAppCrash(nativeCrashWithThreads())['in_foreground']).assertUndefined();
      const odd: Record<string, Object> = nativeCrashWithThreads();
      odd['foreground'] = 'false';
      expect(CrashEventMapper.fromAppCrash(odd)['in_foreground']).assertUndefined();
    });

    it('namesANativeCrashBySignalAndCode', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      // A native SIGSEGV as delivered: no name, an empty message, the signal under exception.signal.
      const ev: Record<string, Object> = CrashEventMapper.fromAppCrash(nativeCrashWithSignal(11, 1, '0x0', ''));
      expect(ev['message']).assertEqual('SIGSEGV(SEGV_MAPERR)');
      expect(ev['error_type']).assertEqual('SIGSEGV');
      // The fault address is not part of the message: one fault, one message.
      const other: Record<string, Object> =
        CrashEventMapper.fromAppCrash(nativeCrashWithSignal(11, 1, '0x7f0000beef', ''));
      expect(other['message']).assertEqual(ev['message']);
      // Negative control: without a signal the crash type is all there is.
      const bare: Record<string, Object> = CrashEventMapper.fromAppCrash(nativeCrashWithSignal(undefined, 1, '0x0', ''));
      expect(bare['message']).assertEqual('NativeCrash');
      expect(bare['error_type']).assertEqual('NativeCrash');
    });

    it('reportsTheFaultAddressOfAKernelRaisedSignal', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const address = (signo: number, code: number | undefined, raw: string): Object | undefined =>
        CrashEventMapper.fromAppCrash(nativeCrashWithSignal(signo, code, raw, ''))['fault_address'];
      // The two spellings a device delivers: zero-padded without a prefix, and "0x"-prefixed.
      expect(address(11, 1, '000000000000000000')).assertEqual('0x0');
      expect(address(11, 2, '0x0000007F0000BEEF')).assertEqual('0x7f0000beef');
      expect(address(7, 1, '00000000deadbeef')).assertEqual('0xdeadbeef');
      // A signal a process sent carries the sender (pid and uid) in the address field: no fault address.
      expect(address(6, -6, '0x01317bf500005d9a')).assertUndefined();
      expect(address(11, 0, '0x0')).assertUndefined();
      expect(address(11, 0x80, '0x0')).assertUndefined();
      // Negative controls: no code, no usable address, no signal.
      expect(address(11, undefined, '0x0')).assertUndefined();
      expect(address(11, 1, '')).assertUndefined();
      expect(address(11, 1, 'not-an-address')).assertUndefined();
      expect(CrashEventMapper.fromAppCrash(nativeCrashWithSignal(undefined, 1, '0x0', ''))['fault_address'])
        .assertUndefined();
    });

    it('namesSignalCodesPerSignal', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const message = (signo: number, code: number | undefined): string =>
        CrashEventMapper.fromAppCrash(nativeCrashWithSignal(signo, code, '0x0', ''))['message'] as string;
      expect(message(11, 2)).assertEqual('SIGSEGV(SEGV_ACCERR)');
      expect(message(7, 1)).assertEqual('SIGBUS(BUS_ADRALN)');
      expect(message(8, 1)).assertEqual('SIGFPE(FPE_INTDIV)');
      expect(message(4, 1)).assertEqual('SIGILL(ILL_ILLOPC)');
      expect(message(5, 1)).assertEqual('SIGTRAP(TRAP_BRKPT)');
      expect(message(6, -6)).assertEqual('SIGABRT(SI_TKILL)');
      expect(message(6, 0)).assertEqual('SIGABRT(SI_USER)');
      // A code without a name stays a number; the same number under another signal has its own name.
      expect(message(6, 1)).assertEqual('SIGABRT(1)');
      expect(message(11, 42)).assertEqual('SIGSEGV(42)');
      expect(message(35, 1)).assertEqual('SIG35(1)');
      expect(message(11, undefined)).assertEqual('SIGSEGV');
    });

    it('keepsTheSystemReasonAfterTheSignal', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const ev: Record<string, Object> =
        CrashEventMapper.fromAppCrash(nativeCrashWithSignal(6, -6, '0x0', 'abort in libdemo'));
      expect(ev['message']).assertEqual('SIGABRT(SI_TKILL): abort in libdemo');
      expect(ev['error_type']).assertEqual('SIGABRT');
    });

    it('typesAnArkTsCrashByItsExceptionName', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const exception: Record<string, Object> = {
        'name': 'SyntaxError', 'message': 'Unexpected token', 'stack': 'at f (entry/src/main/ets/a.ets:1:1)'
      };
      const ev: Record<string, Object> = CrashEventMapper.fromAppCrash({ 'crash_type': 'JsError', 'exception': exception });
      expect(ev['error_type']).assertEqual('SyntaxError');
      expect(ev['message']).assertEqual('SyntaxError: Unexpected token');
      // Negative control: an unnamed ArkTS crash is an Error, not its crash type.
      const unnamed: Record<string, Object> = { 'message': 'boom', 'stack': 'at f (entry/src/main/ets/a.ets:1:1)' };
      expect(CrashEventMapper.fromAppCrash({ 'crash_type': 'JsError', 'exception': unnamed })['error_type'])
        .assertEqual('Error');
    });

    it('typesAReplayedIncidentByItsExceptionName', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const incident: CrashIncidentRecord = new CrashIncidentRecord('incident-1', 123456, 'RangeError',
        'index 3 out of bounds', 'at pick (Index.ets:12:5)', 'fp', JsCrashPolicy.REPORT_THEN_EXIT, '0.7.7',
        'session-1', 'view-1', 'Home');
      expect(CrashEventMapper.fromPendingIncident(incident)['error_type']).assertEqual('RangeError');
      // Negative control: an incident without a name is an Error.
      const unnamed: CrashIncidentRecord = new CrashIncidentRecord('incident-2', 123456, '',
        'index 3 out of bounds', 'at pick (Index.ets:12:5)', 'fp', JsCrashPolicy.REPORT_THEN_EXIT, '0.7.7',
        'session-1', 'view-1', 'Home');
      expect(CrashEventMapper.fromPendingIncident(unnamed)['error_type']).assertEqual('Error');
    });

    it('typesAFreezeByItsFaultName', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      expect(CrashEventMapper.fromAppFreeze(appFreezeParams('2026-10-27 23:51:37.517'))['error_type'])
        .assertEqual('THREAD_BLOCK_6S');
      const input: Record<string, Object> = { 'name': 'APP_INPUT_BLOCK', 'message': 'User input does not respond!' };
      expect(CrashEventMapper.fromAppFreeze({ 'exception': input })['error_type']).assertEqual('APP_INPUT_BLOCK');
      // Negative control: a freeze without a name is still typed by its system event.
      const unnamed: Record<string, Object> = { 'message': 'App main thread is not response!' };
      expect(CrashEventMapper.fromAppFreeze({ 'exception': unnamed })['error_type']).assertEqual('APP_FREEZE');
    });

    it('dropsTheSourceMapBannerOfALaunchCrash', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      // An ArkTS crash during launch as the next launch receives it in APP_CRASH.
      const exception: Record<string, Object> = {
        'name': 'Error', 'message': 'launch failed', 'stack': 'SourceMap is not initialized yet \n' +
        '    at onCreate (entry|entry|1.0.0|src/main/ets/entryability/EntryAbility.ts:19:19)\n' +
        'HybridStack:\n#00 pc 00000000004b1990 /system/lib64/platformsdk/libark_jsruntime.so'
      };
      const ev: Record<string, Object> = CrashEventMapper.fromAppCrash({ 'crash_type': 'JsError', 'exception': exception });
      expect((ev['stack'] as string).indexOf('    at onCreate')).assertEqual(0);
      expect((ev['stack'] as string).indexOf('SourceMap')).assertEqual(-1);
      expect((ev['stack'] as string).indexOf('#00 pc 00000000004b1990')).assertLarger(0);
      expect(ev['message']).assertEqual('Error: launch failed');
      // Negative control: a stack without a banner reaches RUM unchanged.
      const plain: Record<string, Object> = { 'name': 'Error', 'message': 'x', 'stack': '    at f (a.ets:1:1)' };
      expect(CrashEventMapper.fromAppCrash({ 'crash_type': 'JsError', 'exception': plain })['stack'])
        .assertEqual('    at f (a.ets:1:1)');
    });

    it('toleratesMissingFields', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const empty: Record<string, Object> = {};
      const ev: Record<string, Object> = CrashEventMapper.fromAppCrash(empty);
      expect(ev['type']).assertEqual('crash_report');
      expect(ev['message']).assertEqual('Unknown crash');
      expect(ev['stack']).assertEqual('');
      expect((ev['binary_images'] as Array<Record<string, Object>>).length).assertEqual(0);
      expect(ev['arch']).assertEqual('');
      expect(ev['build_id']).assertEqual('');
    });
  });
}

/** A trimmed NativeCrash payload: the faulting thread (tid 100) is listed after a worker. */
function nativeCrashWithThreads(): Record<string, Object> {
  const appFrames: Array<Object> = [
    { 'pc': '0000000000001e10', 'file': '/data/storage/el1/bundle/libs/arm64/libentry.so', 'symbol': 'crashHere',
      'offset': 16, 'buildId': 'aabbcc' },
    { 'pc': '0000000000001df4', 'file': '/data/storage/el1/bundle/libs/arm64/libentry.so', 'buildId': 'aabbcc' }
  ];
  const workerFrames: Array<Object> = [
    { 'pc': '00000000000ebcc4', 'file': '/system/lib/ld-musl-aarch64.so.1', 'symbol': 'pthread_cond_timedwait',
      'offset': 188 }
  ];
  const signal: Record<string, Object> = { 'signo': 11, 'code': 1, 'address': '0x0' };
  const exception: Record<string, Object> = {
    'message': 'Signal:SIGSEGV(SEGV_MAPERR)', 'signal': signal, 'thread_name': 'example.app', 'tid': 100,
    'frames': appFrames
  };
  const threads: Array<Object> = [
    { 'thread_name': 'worker', 'tid': 101, 'frames': workerFrames },
    { 'thread_name': 'example.app', 'tid': 100, 'state': 'R', 'frames': appFrames }
  ];
  return { 'crash_type': 'NativeCrash', 'pid': 100, 'cpu_abi': 'arm64-v8a', 'exception': exception, 'threads': threads };
}

/** A NativeCrash payload in the shape a device delivers it: the signal under `exception.signal`. */
function nativeCrashWithSignal(signo: number | undefined, code: number | undefined, address: string,
  message: string): Record<string, Object> {
  const frames: Array<Object> = [
    { 'pc': '0000000000001e10', 'file': '/data/storage/el1/bundle/libs/arm64/libentry.so', 'buildId': 'aabbcc' }
  ];
  const exception: Record<string, Object> = {
    'message': message, 'thread_name': 'example.app', 'tid': 100, 'frames': frames
  };
  if (signo !== undefined) {
    const signal: Record<string, Object> = { 'signo': signo, 'address': address };
    if (code !== undefined) {
      signal['code'] = code;
    }
    exception['signal'] = signal;
  }
  return { 'crash_type': 'NativeCrash', 'pid': 100, 'cpu_abi': 'arm64-v8a', 'exception': exception };
}
