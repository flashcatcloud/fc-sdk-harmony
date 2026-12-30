import { describe, expect, it, Level, Size, TestType } from '@ohos/hypium';
import { GlobalRumMonitor } from '../main/ets/RumMonitor';
import { RumActionType, RumErrorSource, RumResourceKind, RumResourceMethod } from '../main/ets/RumTypes';
import crashReportTests from './CrashReport.test';
import phase2Tests from './Phase2AutoInstrumentation.test';
import schemaAlignmentTests from './SchemaAlignment.test';
import resourceKindTests from './ResourceKind.test';
import crashAttributionTests from './CrashAttribution.test';
import remoteConfigTests from './RemoteConfig.test';
import sessionOnErrorTests from './SessionOnError.test';
import viewVitalsTests from './ViewVitals.test';
import frameVitalsTests from './FrameVitals.test';
import appLaunchTests from './AppLaunch.test';
import viewLoadingTimeTests from './ViewLoadingTime.test';
import resourceDurationBackgroundTests from './ResourceDurationBackground.test';
import activeBeaconTests from './ActiveBeacon.test';
import dispatchQueueTests from './DispatchQueue.test';
import resourcePhasesTests from './ResourcePhases.test';
import clearedSnapshotTests from './LastViewCleared.test';
import viewAttributesTests from './ViewAttributes.test';
import customTimingTests from './CustomTiming.test';
import eventAssemblyTests from './EventAssembly.test';
import replayOnErrorTests from './ReplayOnError.test';
import tapTrackingTests from './TapTracking.test';
import pageViewsTests from './PageViews.test';
import deviceFieldsTests from './DeviceFields.test';

export default function testsuite(): void {
  crashReportTests();
  replayOnErrorTests();
  pageViewsTests();
  phase2Tests();
  schemaAlignmentTests();
  resourceKindTests();
  crashAttributionTests();
  remoteConfigTests();
  sessionOnErrorTests();
  viewVitalsTests();
  frameVitalsTests();
  appLaunchTests();
  viewLoadingTimeTests();
  resourceDurationBackgroundTests();
  activeBeaconTests();
  dispatchQueueTests();
  resourcePhasesTests();
  clearedSnapshotTests();
  viewAttributesTests();
  customTimingTests();
  eventAssemblyTests();
  tapTrackingTests();
  deviceFieldsTests();
  describe('flashcat-rum', (): void => {
    it('defaultMonitorIsNoOp', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const monitor = GlobalRumMonitor.get();
      monitor.startView('view-key', 'Home');
      monitor.addAction(RumActionType.CUSTOM, 'tap');
      monitor.startResource('resource-key', RumResourceMethod.GET, 'https://example.com');
      monitor.stopResource('resource-key', 200, 0, RumResourceKind.NATIVE);
      monitor.addError('message', RumErrorSource.CUSTOM);

      let currentSessionId: string | undefined = 'unexpected';
      monitor.getCurrentSessionId((sessionId: string | undefined): void => {
        currentSessionId = sessionId;
      });
      expect(currentSessionId).assertUndefined();
    });
  });
}
