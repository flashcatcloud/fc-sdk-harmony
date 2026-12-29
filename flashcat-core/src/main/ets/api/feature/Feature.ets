import { FlashcatContext } from '../context/FlashcatContext';

/** Well-known feature names registered against the core. */
export const RUM_FEATURE_NAME = 'rum';
export const LOGS_FEATURE_NAME = 'logs';
export const TRACE_FEATURE_NAME = 'trace';
export const CRASH_FEATURE_NAME = 'crash';
export const SESSION_REPLAY_FEATURE_NAME = 'session-replay';

/**
 * A pluggable SDK feature (RUM, Logs, Trace, Crash...). Registered against the
 * core after `Flashcat.initialize`. Mirrors Android's `Feature` interface.
 */
export interface Feature {
  readonly name: string;
  /** Called when the feature is registered. Install instrumentation here. */
  onInitialize(): void;
  /** Called on SDK stop. Tear down instrumentation and flush. */
  onStop(): void;
  /**
   * Sends one stored batch (a file: its events, one per line, oldest first) for a
   * feature whose intake does not take the NDJSON batch request (Session Replay's
   * multipart segments). Resolves to the HTTP status, 0 when the request got no
   * answer, or UNREADABLE_BATCH when the file could not be read; the core retries, backs off and deletes the batch from it exactly
   * as for its own request. Without it, batches go to `/api/v2/<feature name>`.
   */
  readonly sendBatch?: (path: string) => Promise<number>;
}

/**
 * Listener for messages on the inter-feature bus. e.g. the RUM feature registers
 * a receiver to consume crash events published by the Crash feature.
 */
export interface FeatureEventReceiver {
  onReceive(event: Record<string, Object>): void;
}

/**
 * Writes an assembled event into the feature's storage→upload pipeline. The core
 * implementation serializes the event to one NDJSON line and persists it
 * (subject to tracking consent). Returns false if the event was dropped.
 */
export interface EventWriter {
  /**
   * @param forceFlush when true (e.g. error/crash events), the event is persisted
   * and its batch is rolled + an immediate upload is triggered, instead of waiting
   * for the size/age threshold.
   */
  write(event: Record<string, Object>, forceFlush?: boolean): boolean;
}

/**
 * Per-feature handle returned by the core. Lets a feature read context + write
 * events, and publish messages onto the inter-feature bus.
 */
export interface FeatureScope {
  /** Snapshot the current context and obtain the writer to emit events. */
  withWriteContext(callback: (context: FlashcatContext, writer: EventWriter) => void): void;
  /** Publish a message onto the inter-feature bus (routed by `event.target`). */
  sendEvent(event: Record<string, Object>): void;
}
