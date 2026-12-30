import {
  DeviceInfo, FlashcatContext, NetworkInfo, SESSION_REPLAY_FEATURE_NAME, UserInfo
} from '@flashcatcloud/core';
import { util } from '@kit.ArkTS';
import { DrawnConfiguration } from '../remoteconfig/RemoteConfigStore';
import { ReplayOnError } from '../scope/ReplayOnError';

const VIEW_URL_ATTRIBUTE: string = 'view.url';
const BUILD_ID_ATTRIBUTE: string = 'build_id';
const ERROR_BINARY_IMAGES_ATTRIBUTE: string = 'error.binary_images';
const ERROR_CATEGORY_ATTRIBUTE: string = 'error.category';
const ERROR_TYPE_ATTRIBUTE: string = 'error.type';
const ERROR_SOURCE_TYPE_ATTRIBUTE: string = 'error.source_type';
const ERROR_META_CODE_TYPE_ATTRIBUTE: string = 'error.meta.code_type';
const ERROR_THREADS_ATTRIBUTE: string = 'error.threads';
// Stamped on fatal errors only (crashes, freezes): whether the app was in the
// foreground at the fault, and whether the session was drawn by the sample rate
// (or forced) rather than kept only because it errored. Absent when unknown.
const VIEW_IN_FOREGROUND_ATTRIBUTE: string = 'view.in_foreground';
const SESSION_SAMPLED_ATTRIBUTE: string = 'session.sampled';

// Android parity (RumViewScope.FROZEN_FRAME_THRESHOLD_NS).
const LONG_TASK_FROZEN_ABOVE_NS: number = 700_000_000;

export const APP_LAUNCH_TTID: string = 'ttid';
export const APP_LAUNCH_TTFD: string = 'ttfd';

// The same object in every event: `_dd.session`.
const SESSION_PLAN: Record<string, Object> = { 'plan': 1 } as Record<string, Object>;
// Event keys whose value is shared between events (SharedParts, `application`); `_dd.session` too.
const SHARED_KEYS: string[] = ['application', 'os', 'device', 'connectivity', 'usr'];

/**
 * The parts of an event that change only with the context, built once per
 * change. The context replaces a part (device, network, user) when it changes
 * and never edits it in place, so the part's identity says whether it is the
 * one these were built from.
 */
class SharedParts {
  applicationId: string = '';
  application: Record<string, Object> | null = null;
  device: DeviceInfo | null = null;
  os: Record<string, Object> = {};
  deviceUnpowered: Record<string, Object> = {};
  devicePowered: Record<string, Object> = {};
  network: NetworkInfo | null = null;
  connectivity: Record<string, Object> = {};
  user: UserInfo | null = null;
  anonymousId: string | undefined = undefined;
  usr: Record<string, Object> | null = null;
}

/** The view an app launch vital is reported on. */
export interface LaunchView {
  readonly id: string;
  readonly name: string;
  readonly url: string;
}

/**
 * Builds RUM event objects (View / Error / Resource) for phase 1. Fields follow
 * the shared `rum-events-format` ViewEvent / ErrorEvent / ResourceEvent shapes.
 *
 * NOTE: the rum-events-format schema submodule is not yet wired into this repo,
 * so these objects are hand-assembled. When schema-driven model generation is
 * added, validate field names/nesting against the generated models.
 *
 * Built as explicit `Record<string, Object>` sub-objects (not nested literals)
 * to satisfy ArkTS's strict object-literal typing.
 */
export class RumEventAssembler {
  private static readonly shared: SharedParts = new SharedParts();

  static view(
    context: FlashcatContext,
    applicationId: string,
    sessionId: string,
    viewId: string,
    name: string,
    dateMs: number,
    timeSpentNs: number,
    actionCount: number,
    errorCount: number,
    resourceCount: number,
    crashCount: number,
    documentVersion: number,
    isActive: boolean,
    attributes: Record<string, Object>,
    draw: DrawnConfiguration | null = null,
    sampledForError: boolean = false,
    vitalFields: Record<string, Object> = {}
  ): Record<string, Object> {
    const event: Record<string, Object> = {};
    event['type'] = 'view';
    event['date'] = dateMs; // view START time — stable across all updates of this view.id
    event['_dd'] = RumEventAssembler.dd(documentVersion, draw, sampledForError);
    event['application'] = RumEventAssembler.application(applicationId);
    const session: Record<string, Object> = RumEventAssembler.session(context, sessionId);
    if (sampledForError) {
      // Kept only because it errored: its detail starts where the withheld
      // buffer reached, so the gap before reads as "not collected", not missing.
      session['sampled_for_error'] = true;
    }
    if (session['has_replay'] === true && ReplayOnError.isHeld(context, sessionId)) {
      session['sampled_for_error_replay'] = true;
    }
    event['session'] = session;

    const view: Record<string, Object> = {};
    view['id'] = viewId;
    view['url'] = RumEventAssembler.viewUrl(name, attributes);
    view['name'] = name;
    view['time_spent'] = timeSpentNs;
    view['is_active'] = isActive;
    view['action'] = RumEventAssembler.count(actionCount);
    view['error'] = RumEventAssembler.count(errorCount);
    view['resource'] = RumEventAssembler.count(resourceCount);
    // view.crash.count feeds the backend's session_crash_count (SUM over views) →
    // crash-free rate. Without it every session reads as crash-free even when
    // is_crash errors were reported. Counts is_crash errors, matching 崩溃次数.
    view['crash'] = RumEventAssembler.count(crashCount);
    // Only the keys that have samples behind them (memory, CPU, frames).
    for (const k of Object.keys(vitalFields)) {
      view[k] = vitalFields[k];
    }
    event['view'] = view;

    RumEventAssembler.applyContext(event, context, attributes, true);
    return event;
  }

  static error(
    context: FlashcatContext,
    applicationId: string,
    sessionId: string,
    viewId: string | undefined,
    viewName: string | undefined,
    message: string,
    source: string,
    stack: string | undefined,
    isCrash: boolean,
    handling: string,
    dateMs: number,
    attributes: Record<string, Object>,
    resourceMethod?: string,
    resourceStatusCode?: number,
    resourceUrl?: string,
    resourceFirstPartyHost: string = ''
  ): Record<string, Object> {
    const event: Record<string, Object> = {};
    event['type'] = 'error';
    event['date'] = dateMs;
    event['_dd'] = RumEventAssembler.dd(0);
    const buildId: string = RumEventAssembler.asString(attributes[BUILD_ID_ATTRIBUTE]);
    if (buildId.length > 0) {
      event['build_id'] = buildId;
    }
    event['application'] = RumEventAssembler.application(applicationId);
    const session: Record<string, Object> = RumEventAssembler.session(context, sessionId);
    event['session'] = session;
    if (viewId !== undefined) {
      const view: Record<string, Object> = {};
      view['id'] = viewId;
      view['url'] = RumEventAssembler.viewUrl(viewName ?? '', attributes);
      view['name'] = viewName ?? '';
      event['view'] = view;
    }

    const error: Record<string, Object> = {};
    // Client-side id so the intake's dedup key is stable across redeliveries —
    // without it the backend mints a new UUID per processing attempt and a
    // Kafka retry inserts the same error twice.
    error['id'] = util.generateRandomUUID(true);
    error['message'] = message;
    error['source'] = source;
    const errorType: string = RumEventAssembler.asString(attributes[ERROR_TYPE_ATTRIBUTE]);
    if (errorType.length > 0) {
      error['type'] = errorType;
    }
    if (stack !== undefined) {
      error['stack'] = stack;
    }
    error['is_crash'] = isCrash;
    error['handling'] = handling; // 'handled' | 'unhandled'
    const category: string = RumEventAssembler.asString(attributes[ERROR_CATEGORY_ATTRIBUTE]);
    if (category.length > 0) {
      error['category'] = category;
    }
    const sourceType: string = RumEventAssembler.asString(attributes[ERROR_SOURCE_TYPE_ATTRIBUTE]);
    if (sourceType.length > 0) {
      error['source_type'] = sourceType;
    }
    const binaryImages: Object | undefined = attributes[ERROR_BINARY_IMAGES_ATTRIBUTE];
    if (Array.isArray(binaryImages) && binaryImages.length > 0) {
      error['binary_images'] = binaryImages;
    }
    const threads: Object | undefined = attributes[ERROR_THREADS_ATTRIBUTE];
    if (Array.isArray(threads) && threads.length > 0) {
      error['threads'] = threads;
    }
    const codeType: string = RumEventAssembler.asString(attributes[ERROR_META_CODE_TYPE_ATTRIBUTE]);
    if (codeType.length > 0) {
      const meta: Record<string, Object> = {};
      meta['code_type'] = codeType;
      error['meta'] = meta;
    }
    // Failed-resource errors (source 'network') carry the request that failed.
    if (resourceUrl !== undefined) {
      const errResource: Record<string, Object> = {};
      errResource['method'] = resourceMethod ?? 'GET';
      errResource['status_code'] = resourceStatusCode ?? 0;
      errResource['url'] = resourceUrl;
      RumEventAssembler.setProvider(errResource, resourceFirstPartyHost);
      error['resource'] = errResource;
    }
    event['error'] = error;
    if (isCrash) {
      const inForeground: Object | undefined = attributes[VIEW_IN_FOREGROUND_ATTRIBUTE];
      const view: Object | undefined = event['view'];
      if (typeof inForeground === 'boolean' && view !== undefined) {
        (view as Record<string, Object>)['in_foreground'] = inForeground;
      }
      const sampled: Object | undefined = attributes[SESSION_SAMPLED_ATTRIBUTE];
      if (typeof sampled === 'boolean') {
        session['sampled'] = sampled;
      }
    }

    RumEventAssembler.applyContext(event, context, attributes, true);
    return event;
  }

  /**
   * A copy of `attributes` saying whether the session an error is written in was
   * drawn — unless they already say it (a replayed crash carries what its run
   * recorded). Only a crash reports it.
   */
  static withSessionSampled(attributes: Record<string, Object>, sampled: boolean): Record<string, Object> {
    if (typeof attributes[SESSION_SAMPLED_ATTRIBUTE] === 'boolean') {
      return attributes;
    }
    const out: Record<string, Object> = {};
    for (const key of Object.keys(attributes)) {
      out[key] = attributes[key];
    }
    out[SESSION_SAMPLED_ATTRIBUTE] = sampled;
    return out;
  }

  /**
   * An app launch vital (`type: vital`, `vital.type: app_launch`), as the
   * Android SDK writes it. `date` is when the launch started; `duration` is in
   * nanoseconds. The open view, when there is one, is the view it is reported on.
   */
  static appLaunch(
    context: FlashcatContext,
    applicationId: string,
    sessionId: string,
    view: LaunchView | null,
    metric: string,
    startupType: string,
    dateMs: number,
    durationNs: number,
    attributes: Record<string, Object>,
    draw: DrawnConfiguration | null = null,
    sampledForError: boolean = false
  ): Record<string, Object> {
    const event: Record<string, Object> = {};
    event['type'] = 'vital';
    event['date'] = dateMs;
    event['_dd'] = RumEventAssembler.dd(0, draw, sampledForError);
    event['application'] = RumEventAssembler.application(applicationId);
    event['session'] = RumEventAssembler.session(context, sessionId);
    if (view !== null) {
      const v: Record<string, Object> = {};
      v['id'] = view.id;
      v['url'] = view.url;
      v['name'] = view.name;
      event['view'] = v;
    }
    const vital: Record<string, Object> = {};
    vital['id'] = util.generateRandomUUID(true);
    vital['type'] = 'app_launch';
    vital['name'] = metric === APP_LAUNCH_TTID ? 'time_to_initial_display' : 'time_to_full_display';
    vital['app_launch_metric'] = metric;
    vital['duration'] = durationNs;
    vital['startup_type'] = startupType;
    event['vital'] = vital;

    RumEventAssembler.applyContext(event, context, attributes, true);
    return event;
  }

  /**
   * One step of a feature operation (`type: vital`, `vital.type:
   * operation_step`), as the Android SDK writes it. No duration: the backend
   * measures the operation from its start and end steps.
   */
  static operationStep(
    context: FlashcatContext,
    applicationId: string,
    sessionId: string,
    viewId: string,
    viewName: string,
    name: string,
    operationKey: string | undefined,
    stepType: string,
    failureReason: string | undefined,
    dateMs: number,
    attributes: Record<string, Object>,
    draw: DrawnConfiguration | null = null,
    sampledForError: boolean = false
  ): Record<string, Object> {
    const event: Record<string, Object> = {};
    event['type'] = 'vital';
    event['date'] = dateMs;
    event['_dd'] = RumEventAssembler.dd(0, draw, sampledForError);
    event['application'] = RumEventAssembler.application(applicationId);
    event['session'] = RumEventAssembler.session(context, sessionId);

    const view: Record<string, Object> = {};
    view['id'] = viewId;
    view['url'] = RumEventAssembler.viewUrl(viewName, attributes);
    view['name'] = viewName;
    event['view'] = view;

    const vital: Record<string, Object> = {};
    vital['id'] = util.generateRandomUUID(true);
    vital['type'] = 'operation_step';
    vital['name'] = name;
    if (operationKey !== undefined) {
      vital['operation_key'] = operationKey;
    }
    vital['step_type'] = stepType;
    if (failureReason !== undefined) {
      vital['failure_reason'] = failureReason;
    }
    event['vital'] = vital;

    RumEventAssembler.applyContext(event, context, attributes, false);
    return event;
  }

  /**
   * A long task, as the Android SDK writes it: `date` is when it started,
   * `duration` is in nanoseconds, and one over 700 ms is a frozen frame.
   */
  static longTask(
    context: FlashcatContext,
    applicationId: string,
    sessionId: string,
    viewId: string,
    viewName: string,
    dateMs: number,
    durationNs: number,
    attributes: Record<string, Object>
  ): Record<string, Object> {
    const event: Record<string, Object> = {};
    event['type'] = 'long_task';
    event['date'] = dateMs;
    event['_dd'] = RumEventAssembler.dd(0);
    event['application'] = RumEventAssembler.application(applicationId);
    event['session'] = RumEventAssembler.session(context, sessionId);

    const view: Record<string, Object> = {};
    view['id'] = viewId;
    view['url'] = RumEventAssembler.viewUrl(viewName, attributes);
    view['name'] = viewName;
    event['view'] = view;

    const longTask: Record<string, Object> = {};
    longTask['id'] = util.generateRandomUUID(true);
    longTask['duration'] = durationNs;
    longTask['is_frozen_frame'] = durationNs > LONG_TASK_FROZEN_ABOVE_NS;
    event['long_task'] = longTask;

    RumEventAssembler.applyContext(event, context, attributes, false);
    return event;
  }

  static action(
    context: FlashcatContext,
    applicationId: string,
    sessionId: string,
    viewId: string,
    viewName: string,
    actionId: string,
    actionType: string,
    targetName: string,
    dateMs: number,
    durationNs: number,
    attributes: Record<string, Object>
  ): Record<string, Object> {
    const event: Record<string, Object> = {};
    event['type'] = 'action';
    event['date'] = dateMs;
    event['_dd'] = RumEventAssembler.dd(0);
    event['application'] = RumEventAssembler.application(applicationId);
    event['session'] = RumEventAssembler.session(context, sessionId);

    const view: Record<string, Object> = {};
    view['id'] = viewId;
    view['url'] = RumEventAssembler.viewUrl(viewName, attributes);
    view['name'] = viewName;
    event['view'] = view;

    const action: Record<string, Object> = {};
    action['id'] = actionId;
    action['type'] = actionType;
    action['loading_time'] = durationNs; // ns; 0 for instantaneous custom actions
    const target: Record<string, Object> = {};
    target['name'] = targetName;
    action['target'] = target;
    event['action'] = action;

    RumEventAssembler.applyContext(event, context, attributes, false);
    return event;
  }

  static resource(
    context: FlashcatContext,
    applicationId: string,
    sessionId: string,
    viewId: string,
    viewName: string,
    resourceId: string,
    url: string,
    method: string,
    kind: string,
    statusCode: number,
    sizeBytes: number,
    dateMs: number,
    durationNs: number | undefined,
    traceId: string | undefined,
    spanId: string | undefined,
    firstPartyHost: string,
    phases: Record<string, Object>,
    attributes: Record<string, Object>
  ): Record<string, Object> {
    const event: Record<string, Object> = {};
    event['type'] = 'resource';
    event['date'] = dateMs; // resource START time
    // RUM↔APM correlation: the trace context that was injected into this exact
    // request (as `traceparent`) rides along in _dd.
    const dd: Record<string, Object> = {};
    dd['format_version'] = 2;
    dd['session'] = SESSION_PLAN;
    if (traceId !== undefined) {
      dd['trace_id'] = traceId;
    }
    if (spanId !== undefined) {
      dd['span_id'] = spanId;
    }
    event['_dd'] = dd;
    event['application'] = RumEventAssembler.application(applicationId);
    event['session'] = RumEventAssembler.session(context, sessionId);

    const view: Record<string, Object> = {};
    view['id'] = viewId;
    view['url'] = RumEventAssembler.viewUrl(viewName, attributes);
    view['name'] = viewName;
    event['view'] = view;

    const resource: Record<string, Object> = {};
    resource['id'] = resourceId;
    resource['type'] = kind;
    resource['url'] = url;
    resource['method'] = method;
    resource['status_code'] = statusCode;
    resource['size'] = sizeBytes;
    if (durationNs !== undefined) {
      resource['duration'] = durationNs; // absent when not measurable (optional in the schema)
    }
    for (const name of Object.keys(phases)) {
      resource[name] = phases[name]; // dns, connect, ssl, first_byte, download, redirect: see resourcePhases
    }
    RumEventAssembler.setProvider(resource, firstPartyHost);
    event['resource'] = resource;

    RumEventAssembler.applyContext(event, context, attributes, false);
    return event;
  }

  // ---- shared sub-objects ----

  /**
   * `provider` of a resource, or of the resource a network error is about. Only
   * the app's own hosts are named, as on Android; any other request carries no
   * provider. The schema spells the type with a space.
   */
  private static setProvider(resource: Record<string, Object>, firstPartyHost: string): void {
    if (firstPartyHost.length === 0) {
      return;
    }
    const provider: Record<string, Object> = {};
    provider['domain'] = firstPartyHost;
    provider['type'] = 'first party';
    resource['provider'] = provider;
  }

  private static dd(documentVersion: number, draw: DrawnConfiguration | null = null,
    sampledForError: boolean = false): Record<string, Object> {
    const dd: Record<string, Object> = {};
    dd['format_version'] = 2;
    dd['session'] = SESSION_PLAN;
    if (documentVersion > 0) {
      dd['document_version'] = documentVersion;
    }
    if (draw !== null) {
      // The rate the session was ACTUALLY drawn with, not the one passed to
      // init: server-side extrapolation multiplies by this, and reporting the
      // init value after the console moved the knob would scale the numbers by
      // a rate nobody drew with.
      //
      // A session kept only because it errored reports 0 whatever it was drawn
      // at: it stands for itself, and 0 is what the backend reads as "one
      // session, do not scale" — not for `100 / rate` sessions like a sampled one.
      const configuration: Record<string, Object> = {};
      configuration['session_sample_rate'] = sampledForError ? 0 : draw.sessionSampleRate;
      if (draw.version > 0) {
        configuration['rc_version'] = draw.version;
      }
      dd['configuration'] = configuration;
    }
    return dd;
  }

  /** `application`: the same object for every event of the application. */
  private static application(applicationId: string): Record<string, Object> {
    const shared: SharedParts = RumEventAssembler.shared;
    if (shared.application === null || shared.applicationId !== applicationId) {
      const o: Record<string, Object> = {};
      o['id'] = applicationId;
      shared.applicationId = applicationId;
      shared.application = o;
    }
    return shared.application as Record<string, Object>;
  }

  private static session(context: FlashcatContext, sessionId: string): Record<string, Object> {
    const s: Record<string, Object> = {};
    s['id'] = sessionId;
    s['type'] = 'user';
    // Session Replay says which session it records; an event of an earlier one is not concerned.
    if (context.featureContext[SESSION_REPLAY_FEATURE_NAME]?.['recorded_session_id'] === sessionId) {
      s['has_replay'] = true;
    }
    return s;
  }

  private static count(n: number): Record<string, Object> {
    const c: Record<string, Object> = {};
    c['count'] = n;
    return c;
  }

  private static viewUrl(fallback: string, attributes: Record<string, Object>): string {
    const value: Object | undefined = attributes[VIEW_URL_ATTRIBUTE];
    return typeof value === 'string' && value.length > 0 ? value : fallback;
  }

  /**
   * Adds source/service/version/build_version/os/device/connectivity/user/context. Android
   * parity: the battery level and power saving mode go on views, errors and app
   * launches only (`withPowerState`).
   *
   * os, device, connectivity and usr change only with the context, and are the
   * same objects in every event until it does (see SharedParts): nothing may
   * change them once assembled. The mapper gets copies (ownedByMapper).
   */
  private static applyContext(
    event: Record<string, Object>,
    context: FlashcatContext,
    attributes: Record<string, Object>,
    withPowerState: boolean
  ): void {
    event['source'] = context.source;
    event['service'] = context.service;
    event['version'] = context.version;
    if (context.buildVersion !== undefined && context.buildVersion.length > 0) {
      event['build_version'] = context.buildVersion;
    }

    const shared: SharedParts = RumEventAssembler.shared;
    if (shared.device !== context.device) {
      RumEventAssembler.buildDeviceParts(shared, context.device);
    }
    if (shared.network !== context.network) {
      RumEventAssembler.buildConnectivity(shared, context.network);
    }
    if (shared.user !== context.user || shared.anonymousId !== context.anonymousId) {
      RumEventAssembler.buildUsr(shared, context.user, context.anonymousId);
    }
    event['os'] = shared.os;
    event['device'] = withPowerState ? shared.devicePowered : shared.deviceUnpowered;
    event['connectivity'] = shared.connectivity;
    if (shared.usr !== null) {
      event['usr'] = shared.usr;
    }

    // Custom attributes. NOTE: RUM↔Trace correlation lives on ResourceEvents only
    // (_dd.trace_id / _dd.span_id, see resource()). Stamping "the last request's
    // trace id" onto a View/Error would be racy and meaningless — keep it out.
    const ctx: Record<string, Object> = {};
    for (const k of Object.keys(attributes)) {
      if (RumEventAssembler.isInternalAttribute(k)) {
        continue;
      }
      ctx[k] = attributes[k];
    }
    event['context'] = ctx;
  }

  private static buildDeviceParts(shared: SharedParts, info: DeviceInfo): void {
    // The backend overwrites its UA-derived os/device values with whatever the
    // event carries — so missing fields here blank real columns (version_major,
    // device name) rather than falling back. Send them all.
    const os: Record<string, Object> = {};
    os['name'] = info.osName;
    os['version'] = info.osVersion;
    const versionMajor: string = RumEventAssembler.majorVersion(info.osVersion);
    if (versionMajor.length > 0) {
      os['version_major'] = versionMajor;
    }

    const device: Record<string, Object> = {};
    // Backend vocabulary: mobile / desktop / tablet / tv / gaming_console / bot
    // / other. HarmonyOS deviceType words (phone, 2in1, wearable…) fell outside
    // it, so cross-platform filters (device_type = mobile) never matched.
    device['type'] = RumEventAssembler.deviceTypeFor(info.deviceType);
    device['brand'] = info.brand;
    device['model'] = info.model;
    device['name'] = info.model;
    // Android parity: the languages and the time zone go on every event.
    if (info.locale !== undefined) {
      device['locale'] = info.locale;
    }
    if (info.locales !== undefined) {
      device['locales'] = info.locales.slice(); // the context's own array stays the context's
    }
    if (info.timeZone !== undefined) {
      device['time_zone'] = info.timeZone;
    }
    const powered: Record<string, Object> = {};
    for (const k of Object.keys(device)) {
      powered[k] = device[k];
    }
    if (info.batteryLevel !== undefined) {
      powered['battery_level'] = info.batteryLevel;
    }
    if (info.powerSavingMode !== undefined) {
      powered['power_saving_mode'] = info.powerSavingMode;
    }
    shared.device = info;
    shared.os = os;
    shared.deviceUnpowered = device;
    shared.devicePowered = powered;
  }

  private static buildConnectivity(shared: SharedParts, network: NetworkInfo): void {
    const connectivity: Record<string, Object> = {};
    connectivity['status'] = network.status;
    if (network.interfaces.length > 0) {
      connectivity['interfaces'] = network.interfaces;
    }
    shared.network = network;
    shared.connectivity = connectivity;
  }

  private static buildUsr(shared: SharedParts, user: UserInfo, anonymousIdOrNone: string | undefined): void {
    const usr: Record<string, Object> = {};
    if (user.extraInfo !== undefined) {
      const extra: Record<string, Object> = user.extraInfo;
      for (const k of Object.keys(extra)) {
        usr[k] = extra[k];
      }
    }
    // Reserved identity keys are written AFTER extraInfo so a colliding extra
    // key can never replace the backend identity columns.
    if (user.id !== undefined) {
      usr['id'] = user.id;
    }
    if (user.name !== undefined) {
      usr['name'] = user.name;
    }
    if (user.email !== undefined) {
      usr['email'] = user.email;
    }
    // Always attach the persisted anonymous device id so a session has an
    // identity even before (or without) setUserInfo — the backend's session
    // record is derived from the session's earliest view event, which is
    // written at launch, before any login. Written last so an extraInfo key
    // cannot overwrite the device identity.
    const anonymousId: string = anonymousIdOrNone ?? '';
    if (anonymousId.length > 0) {
      usr['anonymous_id'] = anonymousId;
    }
    shared.user = user;
    shared.anonymousId = anonymousIdOrNone;
    shared.usr = Object.keys(usr).length > 0 ? usr : null;
  }

  /**
   * The event with copies of the parts it shares with other events, for the
   * mapper to edit: what it changes must not reach the events assembled after.
   */
  static ownedByMapper(event: Record<string, Object>): Record<string, Object> {
    const owned: Record<string, Object> = {};
    for (const key of Object.keys(event)) {
      owned[key] = event[key];
    }
    for (const key of SHARED_KEYS) {
      const part: Object | undefined = event[key];
      if (part !== undefined) {
        owned[key] = RumEventAssembler.copyRecord(part as Record<string, Object>);
      }
    }
    const dd: Object | undefined = event['_dd'];
    if (dd !== undefined) {
      const ownDd: Record<string, Object> = RumEventAssembler.copyRecord(dd as Record<string, Object>);
      if (ownDd['session'] !== undefined) {
        ownDd['session'] = RumEventAssembler.copyRecord(ownDd['session'] as Record<string, Object>);
      }
      owned['_dd'] = ownDd;
    }
    return owned;
  }

  /** One level, and the arrays the SDK put there (device.locales, connectivity.interfaces). */
  private static copyRecord(source: Record<string, Object>): Record<string, Object> {
    const copy: Record<string, Object> = {};
    for (const key of Object.keys(source)) {
      const value: Object = source[key];
      copy[key] = Array.isArray(value) ? (value as Object[]).slice() : value;
    }
    return copy;
  }

  private static isInternalAttribute(key: string): boolean {
    return key === VIEW_URL_ATTRIBUTE || key === BUILD_ID_ATTRIBUTE ||
      key === ERROR_BINARY_IMAGES_ATTRIBUTE || key === ERROR_CATEGORY_ATTRIBUTE || key === ERROR_TYPE_ATTRIBUTE ||
      key === ERROR_SOURCE_TYPE_ATTRIBUTE || key === ERROR_META_CODE_TYPE_ATTRIBUTE ||
      key === ERROR_THREADS_ATTRIBUTE || key === VIEW_IN_FOREGROUND_ATTRIBUTE || key === SESSION_SAMPLED_ATTRIBUTE;
  }

  private static asString(value: Object | undefined): string {
    return typeof value === 'string' ? value : '';
  }

  /**
   * The first run of digits: "5.0.0.102" → "5", and "OpenHarmony-6.1.1.125" — the form
   * deviceInfo.osFullName takes — → "6"; '' when the version has no number.
   */
  static majorVersion(version: string): string {
    let start: number = 0;
    while (start < version.length && !RumEventAssembler.isDigit(version.charCodeAt(start))) {
      start += 1;
    }
    let end: number = start;
    while (end < version.length && RumEventAssembler.isDigit(version.charCodeAt(end))) {
      end += 1;
    }
    return version.substring(start, end);
  }

  private static isDigit(code: number): boolean {
    return code >= 48 && code <= 57;
  }

  /** Maps HarmonyOS deviceInfo.deviceType to the RUM schema's device.type enum. */
  static deviceTypeFor(harmonyDeviceType: string): string {
    switch (harmonyDeviceType) {
      case 'phone':
      case 'default': // deviceInfo reports 'default' for phones on some builds
        return 'mobile';
      case 'tablet':
        return 'tablet';
      case 'tv':
        return 'tv';
      case '2in1':
        return 'desktop';
      default: // wearable / car / unknown
        return 'other';
    }
  }
}
