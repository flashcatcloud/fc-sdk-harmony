// Public API surface of @flashcatcloud/core.
// Anything not exported here is internal and may change without notice.

export { Flashcat } from './src/main/ets/Flashcat';
export { Configuration, ConfigurationBuilder } from './src/main/ets/config/Configuration';
export { UploadFrequency, BatchSize, BatchProcessingLevel } from './src/main/ets/config/Batching';
export { FlashcatSite } from './src/main/ets/FlashcatSite';
export { TrackingConsent } from './src/main/ets/privacy/TrackingConsent';
export { SdkCore, IntakeTarget } from './src/main/ets/api/SdkCore';

// Feature SDK authoring surface — used by flashcat-rum / flashcat-trace /
// flashcat-crash, not by app developers directly. (LOGS_FEATURE_NAME is
// reserved plumbing; a logs feature module is not shipped yet.)
export { Feature, FeatureScope, FeatureEventReceiver, EventWriter,
  RUM_FEATURE_NAME, LOGS_FEATURE_NAME, TRACE_FEATURE_NAME, CRASH_FEATURE_NAME,
  SESSION_REPLAY_FEATURE_NAME } from './src/main/ets/api/feature/Feature';
export { FlashcatContext, DeviceInfo, UserInfo, NetworkInfo } from './src/main/ets/api/context/FlashcatContext';
// The SDK's own requests, off the app's main thread.
export { BackgroundRequest, BackgroundResponse, UNREADABLE_BATCH } from './src/main/ets/internal/upload/performRequest';
export { requestInBackground } from './src/main/ets/internal/upload/BackgroundRequest';
export { DataWriter } from './src/main/ets/api/storage/DataWriter';
// Largest serialized event (UTF-8 bytes) storage accepts; larger writes are refused.
export { MAX_EVENT_BYTES } from './src/main/ets/internal/persistence/FilePersistenceStrategy';
export { FlashcatLog } from './src/main/ets/internal/FlashcatLog';
