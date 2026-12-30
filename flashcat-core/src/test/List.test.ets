import { describe, expect, it, Level, Size, TestType } from '@ohos/hypium';
import { Flashcat } from '../main/ets/Flashcat';
import backgroundRequestTests from './BackgroundRequest.test';
import dataUploaderTests from './DataUploader.test';
import deferredUploadTests from './DeferredUpload.test';
import uploadThrottleTests from './UploadThrottle.test';

export default function testsuite(): void {
  backgroundRequestTests();
  dataUploaderTests();
  deferredUploadTests();
  uploadThrottleTests();
  describe('flashcat-core', (): void => {
    it('defaultInstanceStartsUninitialized', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      expect(Flashcat.isInitialized()).assertFalse();
    });
  });
}
