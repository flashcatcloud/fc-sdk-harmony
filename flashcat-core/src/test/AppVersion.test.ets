import { describe, expect, it, Level, Size, TestType } from '@ohos/hypium';
import { common } from '@kit.AbilityKit';
import { SDK_VERSION } from '../main/ets/internal/Version';
import { Configuration, ConfigurationBuilder } from '../main/ets/config/Configuration';
import { BatchProcessingLevel, BatchSize, UploadFrequency } from '../main/ets/config/Batching';
import { FlashcatSite } from '../main/ets/FlashcatSite';
import { ContextProvider } from '../main/ets/internal/context/ContextProvider';
import { DataUploader } from '../main/ets/internal/upload/DataUploader';

// The unit-test shim reports this bundle versionName.
const BUNDLE_VERSION_NAME: string = '1.0.0-test';

function versionReported(configuration: Configuration): string {
  const context: common.Context = { 'filesDir': '/tmp/flashcat-app-version' } as Object as common.Context;
  const provider: ContextProvider = new ContextProvider(context, configuration, false);
  const version: string = provider.snapshot().version;
  provider.stop();
  return version;
}

export default function appVersionTests(): void {
  describe('AppVersion', (): void => {
    it('reportsTheBundleVersionNameByDefault', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      expect(versionReported(new ConfigurationBuilder('token', 'prod').build())).assertEqual(BUNDLE_VERSION_NAME);
    });

    it('reportsTheConfiguredVersionInPlaceOfTheBundleOne',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
        const configuration: Configuration = new ConfigurationBuilder('token', 'prod').setVersion('2.4.0-hotfix').build();
        expect(versionReported(configuration)).assertEqual('2.4.0-hotfix');
      });

    it('ignoresABlankConfiguredVersion', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      for (const blank of ['', '   ']) {
        const configuration: Configuration = new ConfigurationBuilder('token', 'prod').setVersion(blank).build();
        expect(configuration.version === undefined).assertTrue();
        expect(versionReported(configuration)).assertEqual(BUNDLE_VERSION_NAME);
      }
    });

    it('keepsAConfiguredVersionWhenABlankOneFollows', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      expect(new ConfigurationBuilder('token', 'prod').setVersion('2.4.0').setVersion(' ').build().version)
        .assertEqual('2.4.0');
    });

    it('keepsTheConstructorOfEarlierReleasesWorking', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const configuration: Configuration = new Configuration('token', 'prod', '', undefined, FlashcatSite.CN,
        UploadFrequency.AVERAGE, BatchSize.MEDIUM, BatchProcessingLevel.MEDIUM, '', 71001, false, true, false, '');
      expect(configuration.version === undefined).assertTrue();
      expect(versionReported(configuration)).assertEqual(BUNDLE_VERSION_NAME);
    });

    it('dropsWhitespaceAroundTheConfiguredVersion', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      expect(new ConfigurationBuilder('token', 'prod').setVersion(' 2.4.0 ').build().version).assertEqual('2.4.0');
    });

    it('tagsUploadsWithTheConfiguredVersionWithoutAContext',
      TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
        const configuration: Configuration = new ConfigurationBuilder('token', 'prod')
          .setVersion('2.4.0')
          .setCustomEndpoint('https://intake.example')
          .build();

        expect(DataUploader.endpointFor(configuration, '/api/v2/rum')).assertEqual(
          `https://intake.example/api/v2/rum?ddsource=harmony&ddtags=sdk_version%3A${SDK_VERSION}%2Cenv%3Aprod%2Cversion%3A2.4.0`
        );
      });
  });
}
