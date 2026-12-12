import { describe, expect, it, Level, Size, TestType } from '@ohos/hypium';
import { SDK_VERSION } from '../main/ets/internal/Version';
import { ConfigurationBuilder } from '../main/ets/config/Configuration';
import { DataUploader, FeatureBatchUploader, UploadContext, UploadStatus } from '../main/ets/internal/upload/DataUploader';

export default function dataUploaderTests(): void {
  describe('DataUploader', (): void => {
    it('addsSourceAndTagsToRumEndpoint', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const config = new ConfigurationBuilder('token', 'prod')
        .setService('checkout')
        .setCustomEndpoint('https://intake.example')
        .build();
      const context: UploadContext = {
        env: 'prod',
        service: 'checkout',
        version: '1.2.3',
        source: 'harmony'
      };

      const endpoint = DataUploader.endpointFor(config, '/api/v2/rum', () => context);

      expect(endpoint).assertEqual(
        `https://intake.example/api/v2/rum?ddsource=harmony&ddtags=sdk_version%3A${SDK_VERSION}%2Cenv%3Aprod%2Cservice%3Acheckout%2Cversion%3A1.2.3`
      );
    });

    it('omitsEmptyTags', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const config = new ConfigurationBuilder('token', 'prod')
        .setCustomEndpoint('https://intake.example')
        .build();
      const context: UploadContext = {
        env: 'prod',
        service: '',
        version: '',
        source: 'harmony'
      };

      const endpoint = DataUploader.endpointFor(config, '/api/v2/rum', () => context);

      expect(endpoint).assertEqual(
        `https://intake.example/api/v2/rum?ddsource=harmony&ddtags=sdk_version%3A${SDK_VERSION}%2Cenv%3Aprod`
      );
    });

    it('featureBatchUploaderSendsTheEventsAndReadsTheStatus', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0,
      async (): Promise<void> => {
        let sent: string[] = [];
        let code: number = 202;
        const uploader: FeatureBatchUploader = new FeatureBatchUploader((events: string[]): Promise<number> => {
          sent = events;
          return Promise.resolve(code);
        });
        const batch = { batchId: 'batch-1', data: '{"a":1}\n{"b":2}\n', eventCount: 2 };
        expect(await uploader.upload(batch)).assertEqual(UploadStatus.SUCCESS);
        expect(sent.length).assertEqual(2);
        expect(sent[1]).assertEqual('{"b":2}');
        code = 0;
        expect(await uploader.upload(batch)).assertEqual(UploadStatus.RETRY);
        code = 503;
        expect(await uploader.upload(batch)).assertEqual(UploadStatus.RETRY);
        code = 400;
        expect(await uploader.upload(batch)).assertEqual(UploadStatus.DROP);
        const failing: FeatureBatchUploader = new FeatureBatchUploader((_events: string[]): Promise<number> =>
          Promise.reject(new Error('boom')));
        expect(await failing.upload(batch)).assertEqual(UploadStatus.RETRY);
      });
  });
}