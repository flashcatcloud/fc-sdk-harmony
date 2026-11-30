/** The view that holds what a session records before its first view. */
export const APPLICATION_LAUNCH_VIEW: string = 'ApplicationLaunch';
/** The view that holds a crash of a session that had no view, while the app was in the background. */
export const BACKGROUND_VIEW: string = 'Background';
/**
 * The URLs of those two views: the reserved ones the Android and iOS SDKs send, which the
 * backend and the console match to leave these views out of the pages users visit.
 */
export const APPLICATION_LAUNCH_VIEW_URL: string = 'com/datadog/application-launch/view';
export const BACKGROUND_VIEW_URL: string = 'com/datadog/background/view';

/**
 * Internal raw event passed down the scope hierarchy. Scopes react to these and
 * emit assembled RUM events (view / error) to the writer.
 * Mirrors Android's RumRawEvent sealed hierarchy (phase-1 subset).
 */
export interface RumRawEvent {
  kind: string;                 // 'startView' | 'stopView' | 'addAction' | 'addError'
                                // | 'startResource' | 'stopResource' | 'stopResourceWithError'
                                // | 'keepAlive' | 'markCrash' | 'appLaunch' | 'addViewLoadingTime'
                                // | 'openLaunchView' | 'operationStep' | 'addLongTask'
                                // | 'addViewAttributes' | 'removeViewAttributes' | 'addTiming'
                                // markCrash: bump the active view's error+crash counts without
                                // writing an error event (the error itself is delivered by the
                                // durable pending-incident replay at next launch).
                                // openLaunchView: a JS fault is about to be handled; a session
                                // that has never had a view opens the ApplicationLaunch view for it
                                // (an action, a resource or an error does the same on its own).
  key?: string;                 // view key, or resource key
  name?: string;
  attributes: Record<string, Object>;
  // The global attributes alone, as they were at the call: what a view opened
  // for this event carries (its own attributes stay on the event).
  globalAttributes?: Record<string, Object>;
  timestampMs: number;          // epoch ms

  // action specifics (kind === 'addAction')
  actionType?: string;          // RumActionType value, e.g. 'tap'
  actionId?: string;            // unique action id
  actionDurationNs?: number;    // 0 for instantaneous (addAction), measured for start/stop

  // error specifics (kind === 'addError' | 'stopResourceWithError')
  errorMessage?: string;
  errorSource?: string;
  errorStack?: string;
  errorHandling?: string;       // 'handled' | 'unhandled'
  isCrash?: boolean;

  // app launch vital (kind === 'appLaunch'); timestampMs is when it was measured
  launchMetric?: string;        // 'ttid' | 'ttfd'
  startupType?: string;         // StartupType value
  launchStartMs?: number;       // epoch ms the launch started: the vital's date
  launchDurationNs?: number;
  launchFullyDisplayed?: boolean; // ttid: also report it as the ttfd (fully displayed first)

  // feature operation step (kind === 'operationStep'); `name` is the operation's name
  operationKey?: string;
  operationStepType?: string;   // 'start' | 'end'
  operationFailureReason?: string; // FeatureOperationFailureReason value, on a failed end only

  // long task (kind === 'addLongTask'); timestampMs is when it was seen, after it ended
  longTaskDurationNs?: number;

  // view loading time (kind === 'addViewLoadingTime'); timestampMs is when the view loaded
  overwrite?: boolean;          // manual: replace a value an earlier manual call set
  loadingTimeAuto?: boolean;    // measured by the SDK for the router page `key`

  // view attributes (kind === 'addViewAttributes' carries them in `attributes`)
  attributeKeys?: string[];     // kind === 'removeViewAttributes': the keys to remove

  // resource specifics (kind === 'startResource' | 'stopResource')
  url?: string;
  method?: string;              // 'GET' | 'POST' | ...
  statusCode?: number;
  sizeBytes?: number;
  resourceKind?: string;        // RumResourceKind value, e.g. 'native'
}

/**
 * A node in the App → Session → View hierarchy. Each scope handles an event,
 * possibly forwards it to children, and returns itself or null when it has
 * expired (so the parent can prune it).
 */
export interface RumScope {
  handleEvent(event: RumRawEvent): RumScope | null;
}
