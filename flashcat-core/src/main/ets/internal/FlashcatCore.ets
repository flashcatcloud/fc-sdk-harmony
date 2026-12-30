import { common, bundleManager, appManager, ApplicationStateChangeCallback, AbilityLifecycleCallback,
  UIAbility } from '@kit.AbilityKit';
import { window, display } from '@kit.ArkUI';
import { deviceInfo } from '@kit.BasicServicesKit';
import { process } from '@kit.ArkTS';
import { fileIo as fs } from '@kit.CoreFileKit';
import { preferences } from '@kit.ArkData';
import { Configuration } from '../config/Configuration';
import { intakeEndpoint } from '../FlashcatSite';
import { TrackingConsent } from '../privacy/TrackingConsent';
import { SdkCore, IntakeTarget } from '../api/SdkCore';
import { Feature, FeatureScope, FeatureEventReceiver, EventWriter, RUM_FEATURE_NAME,
  SESSION_REPLAY_FEATURE_NAME } from '../api/feature/Feature';
import { FlashcatContext, UserInfo } from '../api/context/FlashcatContext';
import { ContextProvider } from './context/ContextProvider';
import { MessageBus } from './bus/MessageBus';
import { FilePersistenceStrategy } from './persistence/FilePersistenceStrategy';
import { CrashPendingStore, CRASH_STORAGE_TARGET } from './persistence/CrashPendingStore';
import { BatchUploader, DataUploader, FeatureBatchUploader } from './upload/DataUploader';
import { UploadScheduler } from './upload/UploadScheduler';
import { DeferredUploadWorkRegistrar, DeferredUploadWorkOptions } from './upload/DeferredUploadWorkRegistrar';
import { FlashcatLog } from './FlashcatLog';

const PREFERENCES_NAME: string = 'flashcat_sdk';
const CONSENT_KEY: string = 'tracking_consent';
// Namespace for feature settings, so a feature key can never collide with a
// core-owned entry in the shared Preferences file.
const SETTING_PREFIX: string = 'setting.';

/**
 * Default SdkCore implementation. Owns the context provider, message bus, and the
 * per-feature storage → upload pipelines. Equivalent to Android's DatadogCore.
 */
/** `window.getWindowsByCoordinate`, the lookup of a window already up without its ability's context. */
const WINDOWS_BY_DISPLAY_API: number = 14;
// How long the abilities alone must say the same before they decide the app's state:
// an app moving from one of its abilities to another backgrounds the first before the
// second comes up, and a system that reports the application's state does so sooner.
const ABILITY_GRACE_MS: number = 500;
// The last API level the abilities stand in for the application's state on: where the
// system was seen not to report it (an API 13 emulator). Later systems report it, and
// there the abilities, which cannot tell what was in front before the SDK started,
// would only add their own mistakes.
const ABILITY_STATE_MAX_API: number = 13;

export class FlashcatCore implements SdkCore {
  readonly name: string;
  private readonly context: common.Context;
  private readonly configuration: Configuration;
  private consent: TrackingConsent;

  private readonly contextProvider: ContextProvider;
  private readonly bus: MessageBus = new MessageBus();
  private readonly crashPendingStore: CrashPendingStore;
  private readonly features: Map<string, RegisteredFeature> = new Map<string, RegisteredFeature>();
  private readonly deferredUploadRegistrar: DeferredUploadWorkRegistrar = new DeferredUploadWorkRegistrar();
  private appStateCallback: ApplicationStateChangeCallback | null = null;
  private abilityLifecycleId: number = -1;
  // The context of every ability whose window stage is alive, in creation order:
  // RUM enabled after the windows came up still learns of them.
  private readonly windowContexts: Set<Object> = new Set<Object>();
  // Every ability seen entering the foreground and not seen leaving it since.
  private readonly foregroundAbilities: Set<Object> = new Set<Object>();
  private abilityTimer: number = -1;
  // Set once an ability is seen entering or leaving the foreground: the startup probe,
  // asked before, may answer with an older state.
  private abilitiesMoved: boolean = false;
  // Set once a background is announced and flushed; a later signal for it flushes no more.
  private backgroundFlushed: boolean = false;
  // False until the app is known to be in front of the user: a launch the
  // system started in the background (an extension, a wake-up) stays false.
  private appForeground: boolean = false;
  // Set by the first state callback, which then outranks the startup probe.
  private appStateObserved: boolean = false;
  // Whether the system has said foreground or background yet (a callback, or a
  // probe answer of either): until then `appForeground` false means unknown.
  private appStateKnown: boolean = false;
  private active: boolean = true;
  private readonly backgroundProcess: boolean;
  // Extension-process upload-only pipelines (no Feature object): built by
  // scanning the feature dirs the MAIN process left on disk, because no
  // feature is ever enabled in the extension — without these, flushAndWait
  // iterated an empty features map and deferred upload shipped nothing, ever.
  private readonly uploadPipelines: Array<UploadPipeline> = [];

  constructor(
    name: string,
    context: common.Context,
    configuration: Configuration,
    consent: TrackingConsent,
    backgroundProcess: boolean = false
  ) {
    this.name = name;
    this.context = context;
    this.configuration = configuration;
    this.backgroundProcess = backgroundProcess;
    const persisted: TrackingConsent | null = FlashcatCore.readPersistedConsent(context);
    if (backgroundProcess) {
      // Deferred-upload extension process: consent is READ-ONLY here. The
      // extension has no user in front of it, so it must act on the main
      // process's last persisted decision — never on its own literal, and
      // never write consent back (Preferences are per-process whole-file
      // caches: a write from this process could clobber a concurrent main-
      // process revocation). No persisted value means the main app never
      // initialized — do nothing.
      this.consent = persisted ?? TrackingConsent.NOT_GRANTED;
    } else {
      // Main process: the app is the consent authority, so the constructor
      // literal always wins — same contract as the Android and iOS SDKs, where
      // consent is in-memory only and the app replays its stored decision at
      // init. The persisted value exists solely for the deferred-upload
      // extension above, which has no app in front of it to ask.
      //
      // Deliberately NOT sticky: an earlier revision let a persisted
      // NOT_GRANTED override the literal, which silently discarded a legitimate
      // re-grant from an app that manages consent only at init (no
      // setTrackingConsent call) — collection stayed off with nothing but a
      // debug log to explain it. Apps that hardcode GRANTED must reflect
      // revocation through setTrackingConsent, exactly as on Android/iOS.
      this.consent = consent;
    }
    // Under NOT_GRANTED no durable device identifier may be written; the
    // background process never writes identity either (read-only rule above).
    this.contextProvider = new ContextProvider(
      context, configuration,
      this.consent !== TrackingConsent.NOT_GRANTED && !backgroundProcess);
    this.crashPendingStore = new CrashPendingStore(context, !backgroundProcess);
  }

  /** Called by Flashcat.initialize. Seals and uploads the written events when the app backgrounds. */
  initialize(): void {
    FlashcatLog.setEnabled(this.configuration.verbose);
    this.bus.setReceiver(CRASH_STORAGE_TARGET, this.crashPendingStore);
    FlashcatLog.d(`initialize: instance="${this.name}" site=${this.configuration.site} `
      + `consent=${this.consent} background=${this.backgroundProcess}`);
    if (this.backgroundProcess) {
      // The extension is a consumer only: it never persists consent, never
      // (de)registers the deferred job, and needs no lifecycle observer.
      // It DOES need upload pipelines for the batches the main process wrote.
      this.discoverUploadPipelines();
      return;
    }
    FlashcatCore.persistConsent(this.context, this.consent);
    // Arm background delivery only under GRANTED: under PENDING/NOT_GRANTED there
    // is nothing uploadable, and the persisted job would keep waking the extension
    // process (across reboots) for a user who has not consented. The GRANTED
    // transition in setTrackingConsent re-arms it. The deregister is real even
    // when THIS process never registered (job persisted by an earlier launch).
    if (this.consent === TrackingConsent.GRANTED) {
      this.registerDeferredUploadWork();
    } else {
      this.deferredUploadRegistrar.deregister(this.deferredWorkOptions());
    }
    try {
      this.appStateCallback = {
        onApplicationForeground: () => this.enterForeground(),
        onApplicationBackground: () => this.enterBackground()
      };
      this.context.getApplicationContext().on('applicationStateChange', this.appStateCallback);
    } catch (_e) {
      this.appStateCallback = null;
      // Lifecycle hook unavailable — uploads still drain on the normal cadence.
    }
    this.observeAbilities();
    this.findWindowAlreadyUp();
    this.probeForeground();
  }

  /**
   * The app came to the foreground. Where the abilities stand in for the system (up to
   * ABILITY_STATE_MAX_API), once per change, whichever of the two signals says it first:
   * a second signal for a change already announced is dropped, so a foreground that
   * follows a background no signal reported starts no return from the background (no
   * remote-configuration refresh, no hot start). Elsewhere every report is announced.
   */
  private enterForeground(): void {
    this.appStateObserved = true;
    if (FlashcatCore.abilitiesStandInForTheSystem() && this.appStateKnown && this.appForeground) {
      return;
    }
    this.appStateKnown = true;
    this.appForeground = true;
    this.backgroundFlushed = false;
    // The only moment a feature can trust that time has passed: an
    // in-process timer may not have run for hours while backgrounded.
    // RUM decides whether this is worth a request (see the console's
    // refresh_on_foreground) — the core just says when.
    this.bus.send(RUM_FEATURE_NAME, { 'type': 'app_foreground' } as Record<string, Object>);
    this.bus.send(SESSION_REPLAY_FEATURE_NAME, { 'type': 'app_foreground' } as Record<string, Object>);
  }

  /** The app went to the background: as {@link enterForeground}, once per change where two signals report it. */
  private enterBackground(): void {
    this.appStateObserved = true;
    this.cancelAbilityTimer();
    if (FlashcatCore.abilitiesStandInForTheSystem() && this.appStateKnown && !this.appForeground) {
      // Already known. A launch in the background: nothing to announce, but what is
      // written so far still goes out before the process can be frozen. A background
      // already announced (by the other signal) has been flushed.
      if (!this.backgroundFlushed) {
        this.backgroundFlushed = true;
        this.flushAll();
      }
      return;
    }
    this.appStateKnown = true;
    this.appForeground = false;
    this.backgroundFlushed = true;
    // Before the flush: what stops sampling in the background has to stop
    // before the flush writes the view documents that close this stretch. From
    // here the process may be frozen at any moment: whatever RUM is timing now
    // may not be completed until the app is brought back.
    this.bus.send(RUM_FEATURE_NAME, { 'type': 'app_background' } as Record<string, Object>);
    // Session Replay writes the segment it is recording, so the flush seals it.
    this.bus.send(SESSION_REPLAY_FEATURE_NAME, { 'type': 'app_background' } as Record<string, Object>);
    this.flushAll();
  }

  /**
   * The abilities' own foreground and background, a second signal for the app's state:
   * some systems (seen on an API 13 emulator) do not report the application's state
   * change when the user leaves the app. The abilities decide only what no other signal
   * said for ABILITY_GRACE_MS: the app is in the background once no ability is back in
   * front for that long, and in the foreground once an ability stayed in front that long
   * while the state was unknown (a launch the system did not report, not a return from
   * the background). On such a system the background is announced and the flush runs
   * that much after the user left: a process frozen sooner sends them only once it runs
   * again, unless it comes back to the foreground first.
   *
   * Only an ability seen entering the foreground counts. One already in front when the
   * SDK started is not known to be the only one: the first background after such a
   * start is missed, and the app's state follows its abilities from the next time one
   * comes to the foreground. Two abilities in front at once (split screen) with one of
   * them already there when the SDK started can still be taken for a background.
   * Only up to ABILITY_STATE_MAX_API.
   */
  private static abilitiesStandInForTheSystem(): boolean {
    return deviceInfo.sdkApiVersion <= ABILITY_STATE_MAX_API;
  }

  private abilityEnteredForeground(ability: Object): void {
    if (!FlashcatCore.abilitiesStandInForTheSystem()) {
      return;
    }
    this.foregroundAbilities.add(ability);
    this.abilitiesMoved = true;
    this.cancelAbilityTimer();
    if (!this.appStateKnown) {
      this.decideFromAbilitiesLater();
    } else if (!this.appForeground) {
      this.enterForeground();
    }
  }

  /** `wentToBackground`: the system says so (not a destruction). */
  private abilityLeftForeground(ability: Object, wentToBackground: boolean): void {
    if (!FlashcatCore.abilitiesStandInForTheSystem()) {
      return;
    }
    if (wentToBackground) {
      // Even one never seen in front: the startup probe's answer may predate it.
      this.abilitiesMoved = true;
    }
    if (!this.foregroundAbilities.delete(ability)) {
      return;
    }
    this.abilitiesMoved = true;
    if (this.foregroundAbilities.size === 0 && this.appStateKnown && this.appForeground) {
      this.decideFromAbilitiesLater();
    }
  }

  private decideFromAbilitiesLater(): void {
    if (this.abilityTimer !== -1) {
      return;
    }
    this.abilityTimer = setTimeout((): void => {
      this.abilityTimer = -1;
      if (!this.active) {
        return;
      }
      if (this.foregroundAbilities.size === 0) {
        if (this.appStateKnown && this.appForeground) {
          this.enterBackground();
        }
      } else if (!this.appStateKnown) {
        this.foregroundDetected();
      }
    }, ABILITY_GRACE_MS);
  }

  private cancelAbilityTimer(): void {
    if (this.abilityTimer !== -1) {
      clearTimeout(this.abilityTimer);
      this.abilityTimer = -1;
    }
  }

  /** The app is found in the foreground without having come back to it. */
  private foregroundDetected(): void {
    this.appStateKnown = true;
    this.appForeground = true;
    // Not app_foreground: this is no return from the background, and
    // nothing that reacts to one (a configuration refresh) should run.
    this.bus.send(RUM_FEATURE_NAME, { 'type': 'app_foreground_detected' } as Record<string, Object>);
  }

  /**
   * RUM times app launches from ability creation, and features receive no
   * context of their own to subscribe with. Creation and destruction are
   * forwarded: whether that makes a launch is RUM's to decide. So is each
   * ability's window stage, with the ability's context: RUM hooks the frames
   * of that window itself, before its first one is drawn (the system calls
   * this after the ability's own onWindowStageCreate, whose loadContent draws
   * nothing until that call returns).
   */
  private observeAbilities(): void {
    const ignore = (): void => {};
    const callback: AbilityLifecycleCallback = {
      onAbilityCreate: (_ability: UIAbility): void => {
        this.bus.send(RUM_FEATURE_NAME, { 'type': 'ability_created' } as Record<string, Object>);
      },
      onAbilityDestroy: (ability: UIAbility): void => {
        // A window stage the system tore down without telling goes with its ability.
        this.windowStageGone(ability);
        this.abilityLeftForeground(ability, false);
        this.bus.send(RUM_FEATURE_NAME, { 'type': 'ability_destroyed' } as Record<string, Object>);
      },
      onWindowStageCreate: (ability: UIAbility, _stage: window.WindowStage): void =>
        this.windowStageUp(ability.context as Object | undefined),
      onWindowStageActive: (_ability: UIAbility, _stage: window.WindowStage): void => ignore(),
      onWindowStageInactive: (_ability: UIAbility, _stage: window.WindowStage): void => ignore(),
      onWindowStageDestroy: (ability: UIAbility, _stage: window.WindowStage): void => this.windowStageGone(ability),
      onAbilityForeground: (ability: UIAbility): void => this.abilityEnteredForeground(ability),
      onAbilityBackground: (ability: UIAbility): void => this.abilityLeftForeground(ability, true),
      onAbilityContinue: (_ability: UIAbility): void => ignore()
    };
    try {
      this.abilityLifecycleId = this.context.getApplicationContext().on('abilityLifecycle', callback);
    } catch (_e) {
      this.abilityLifecycleId = -1;
      // Lifecycle hook unavailable — launches are not measured.
    }
  }

  /**
   * The state callback reports changes only. An SDK initialized after the app
   * already reached the foreground (e.g. behind a consent dialog) would
   * otherwise consider itself in the background until the next round trip.
   */
  private probeForeground(): void {
    try {
      this.context.getApplicationContext().getRunningProcessInformation()
        .then((infos: Array<appManager.ProcessInformation>) => {
          if (this.appStateObserved || this.abilitiesMoved || !this.active) {
            return; // a callback or an ability has spoken since; it is newer than this answer
          }
          for (const info of infos) {
            if (info.pid !== process.pid) {
              continue;
            }
            if (info.state === appManager.ProcessState.STATE_FOREGROUND
              || info.state === appManager.ProcessState.STATE_ACTIVE) {
              this.foregroundDetected();
            } else if (info.state === appManager.ProcessState.STATE_BACKGROUND) {
              this.appStateKnown = true;
              // Launched in the background: it can be frozen like a backgrounded app.
              this.bus.send(RUM_FEATURE_NAME, { 'type': 'app_background' } as Record<string, Object>);
              this.bus.send(SESSION_REPLAY_FEATURE_NAME, { 'type': 'app_background' } as Record<string, Object>);
            }
            return;
          }
        })
        .catch((_e: Object) => {
          // Unknown state: stay "not foreground" until the callback says otherwise.
        });
    } catch (_e) {
      // API unavailable — the state callback alone decides.
    }
  }

  registerFeature(feature: Feature): void {
    if (!this.isActive()) {
      // A host holding on to a stopped core must not revive it: the feature's
      // timers and writes would run with no upload scheduler behind them.
      FlashcatLog.usage(`registerFeature ignored: ${feature.name} — the SDK instance is stopped`);
      return;
    }
    if (this.features.has(feature.name)) {
      return; // already enabled — ignore the duplicate (avoids leaking a 2nd hook)
    }
    if (!FilePersistenceStrategy.nativeLibraryLoaded()) {
      return; // nothing could be stored: the feature is not started
    }
    const persistence: FilePersistenceStrategy =
      new FilePersistenceStrategy(this.context, feature.name, this.configuration.batchSize);
    // Settle a pre-consent buffer left by an EARLIER launch. Without this, an
    // app that persisted the user's consent itself (init with GRANTED on launch
    // 2) leaves the launch-1 buffer orphaned forever — and under NOT_GRANTED
    // the denied data would be retained indefinitely.
    if (this.consent === TrackingConsent.GRANTED) {
      persistence.migratePending();
    } else if (this.consent === TrackingConsent.NOT_GRANTED) {
      persistence.wipeAll(); // sticky revocation: leftover batches are refused data
    }
    const uploader: BatchUploader = feature.sendBatch !== undefined
      ? new FeatureBatchUploader(feature.sendBatch)
      : new DataUploader(this.configuration, FlashcatCore.trackPathFor(feature.name),
        () => this.contextProvider.snapshot());
    const scheduler: UploadScheduler =
      new UploadScheduler(persistence, uploader, this.configuration.uploadFrequency,
        this.configuration.batchProcessingLevel);
    const scope: CoreFeatureScope = new CoreFeatureScope(
      this.contextProvider, this.bus, feature.name, persistence,
      () => this.consent, () => scheduler.triggerNow(), () => scheduler.isBackingOff());

    this.features.set(feature.name, { feature, scope, scheduler, persistence });
    FlashcatLog.d(`registerFeature: ${feature.name}`);
    try {
      feature.onInitialize();
    } catch (error) {
      // Contain, don't unwind: what the feature set up before failing (a
      // published crash policy, recovery, receivers) stays consistent with it
      // remaining registered, exactly as before this guard — only the throw
      // into the host's enable call is gone.
      FlashcatLog.usage(`registerFeature: ${feature.name} failed to initialize: ${error instanceof Error ? error.message : 'error'}`);
    }
    if (feature.name === SESSION_REPLAY_FEATURE_NAME && this.appStateKnown && !this.appForeground) {
      // Enabled while the app is in the background: it records nothing until the app comes back.
      this.bus.send(SESSION_REPLAY_FEATURE_NAME, { 'type': 'app_background' } as Record<string, Object>);
    }
    if (this.consent === TrackingConsent.GRANTED) {
      scheduler.start();
    }
  }

  getFeature(featureName: string): FeatureScope | null {
    const registered: RegisteredFeature | undefined = this.features.get(featureName);
    return registered !== undefined ? registered.scope : null;
  }

  setEventReceiver(featureName: string, receiver: FeatureEventReceiver): void {
    this.bus.setReceiver(featureName, receiver);
  }

  removeEventReceiver(featureName: string): void {
    this.bus.removeReceiver(featureName);
  }

  updateFeatureContext(featureName: string, update: Record<string, Object>): void {
    this.contextProvider.updateFeatureContext(featureName, update);
  }

  getContext(): FlashcatContext {
    return this.contextProvider.snapshot();
  }

  getTrackingConsent(): TrackingConsent {
    return this.consent;
  }

  isActive(): boolean {
    return this.active;
  }

  isAppInForeground(): boolean {
    return this.appForeground;
  }

  liveWindowContexts(): Array<Object> {
    return Array.from(this.windowContexts);
  }

  /** The window stage of the ability whose context this is is up: RUM and Session Replay hook its window. Once per stage. */
  private windowStageUp(context: Object | undefined): void {
    if (context === undefined || this.windowContexts.has(context)) {
      return;
    }
    this.windowContexts.add(context);
    this.notifyWindowStage('window_stage_created', context);
  }

  /**
   * A core initialized after the app's window came up (once a consent prompt
   * was answered, say) heard of no window stage. The app's window on top is
   * looked up once, and its ability counts as one whose window stage is up:
   * that launch is over, its frames and pages are not. A core initialized
   * before any window finds none, and hears of each from the system.
   *
   * By display, not by context: the context the app initializes with is often
   * the application's or the ability stage's, which own no window
   * (`getLastWindow` finds none for them). The lookup needs API 14; on API
   * 12–13 such a window is not hooked.
   */
  private findWindowAlreadyUp(): void {
    if (deviceInfo.sdkApiVersion < WINDOWS_BY_DISPLAY_API) {
      return;
    }
    try {
      window.getWindowsByCoordinate(display.getDefaultDisplaySync().id)
        .then((windows: Array<window.Window>) => {
          if (!this.active || windows.length === 0) {
            return;
          }
          // Topmost first. Its ability: the same object as UIAbility.context,
          // so a window the system reports as well is hooked once.
          this.windowStageUp(windows[0].getUIContext().getHostContext() as Object | undefined);
        })
        .catch((_e: Object) => {
          // No window: the system reports it when it comes.
        });
    } catch (_e) {
      // 801 on a device without the API: windows are hooked as the system reports them.
    }
  }

  /** `ability`'s window stage is gone: RUM and Session Replay let go of its window. Once per stage. */
  private windowStageGone(ability: UIAbility): void {
    const context: Object | undefined = ability.context as Object | undefined;
    if (context === undefined || !this.windowContexts.delete(context)) {
      return;
    }
    this.notifyWindowStage('window_stage_destroyed', context);
  }

  private notifyWindowStage(type: string, context: Object): void {
    for (const feature of [RUM_FEATURE_NAME, SESSION_REPLAY_FEATURE_NAME]) {
      this.bus.send(feature, { 'type': type, 'context': context } as Record<string, Object>);
    }
  }

  isAppStateKnown(): boolean {
    return this.appStateKnown;
  }

  /**
   * RUM may hold events the host called before this change but that are still
   * queued (it spreads bursts over later turns): they are written now, with the
   * user and consent of their call, before either changes.
   */
  private drainPendingRum(): void {
    this.bus.send(RUM_FEATURE_NAME, { 'type': 'drain_pending' } as Record<string, Object>);
  }

  setUserInfo(user: UserInfo): void {
    this.drainPendingRum();
    this.contextProvider.setUser(user);
    this.bus.send(RUM_FEATURE_NAME, { 'type': 'user_changed' } as Record<string, Object>);
  }

  clearUserInfo(): void {
    this.drainPendingRum();
    this.contextProvider.setUser({});
    this.bus.send(RUM_FEATURE_NAME, { 'type': 'user_changed' } as Record<string, Object>);
  }

  setTrackingConsent(consent: TrackingConsent): void {
    if (this.backgroundProcess) {
      FlashcatLog.e('setTrackingConsent ignored in the deferred-upload process (consent is read-only there)');
      return;
    }
    const previous: TrackingConsent = this.consent;
    if (previous === consent) {
      return;
    }
    this.drainPendingRum();
    this.consent = consent;
    FlashcatCore.persistConsent(this.context, consent);
    if (consent === TrackingConsent.GRANTED) {
      // Durable writes are now allowed: persist the in-memory anonymous id so the
      // device keeps one identity across launches instead of splitting on the
      // NOT_GRANTED -> GRANTED transition.
      this.contextProvider.persistIdentityNow();
      // Flush the pre-consent buffer into the upload dir, then start uploading.
      this.features.forEach((r: RegisteredFeature) => {
        r.persistence.migratePending();
        r.scheduler.start();
      });
      this.registerDeferredUploadWork(); // re-arm background delivery
      this.bus.send(RUM_FEATURE_NAME, { 'type': 'consent_granted' } as Record<string, Object>);
    } else if (consent === TrackingConsent.NOT_GRANTED) {
      // Discard the pre-consent buffer AND the already-collected batches, stop
      // uploading, and cancel the persisted background job. Keeping collected
      // batches was pointless retention: revocation stops every drain, so the
      // refused user's data would sit on disk indefinitely.
      this.features.forEach((r: RegisteredFeature) => {
        r.persistence.wipeAll();
        r.scheduler.stop();
      });
      // The RUM view snapshot and pending crash incidents live outside the
      // feature batches but are just as personal — a whole ViewEvent, and a
      // crash's stack plus session/view ids. Revocation has to take them too.
      this.bus.send(CRASH_STORAGE_TARGET, { 'type': 'crash_storage_wipe' } as Record<string, Object>);
      // RUM may still hold events in memory that have not reached a batch;
      // those are the refused user's data as much as the batches are.
      this.bus.send(RUM_FEATURE_NAME, { 'type': 'consent_revoked' } as Record<string, Object>);
      this.bus.send(SESSION_REPLAY_FEATURE_NAME, { 'type': 'consent_revoked' } as Record<string, Object>);
      this.deferredUploadRegistrar.deregister(this.deferredWorkOptions());
    } else {
      // → PENDING: stop uploading; new events buffer separately until a decision.
      // The persisted background job is cancelled too — an extension wake-up has
      // nothing uploadable until the user decides.
      this.features.forEach((r: RegisteredFeature) => r.scheduler.stop());
      this.deferredUploadRegistrar.deregister(this.deferredWorkOptions());
    }
  }

  /**
   * Android's `clearAllData`: delete every event collected and not uploaded yet
   * — each feature's batches and pre-consent buffer, the pending crash
   * incidents and the RUM view snapshot — and the stored anonymous id (the next
   * launch is a new device) without stopping anything. Uploads,
   * consent and the running session carry on; what is recorded next is kept.
   */
  clearAllData(): void {
    if (this.backgroundProcess) {
      FlashcatLog.e('clearAllData ignored in the deferred-upload process');
      return;
    }
    // Events the host called before this one are written first, so they go too.
    this.drainPendingRum();
    this.features.forEach((r: RegisteredFeature) => r.persistence.wipeAll());
    this.bus.send(CRASH_STORAGE_TARGET, { 'type': 'crash_storage_wipe' } as Record<string, Object>);
    this.contextProvider.forgetPersistedIdentity();
    this.bus.send(RUM_FEATURE_NAME, { 'type': 'data_cleared' } as Record<string, Object>);
    this.bus.send(SESSION_REPLAY_FEATURE_NAME, { 'type': 'data_cleared' } as Record<string, Object>);
  }

  getIntakeTarget(): IntakeTarget {
    const host: string = this.configuration.customEndpoint.length > 0
      ? this.configuration.customEndpoint
      : intakeEndpoint(this.configuration.site);
    return { host: host, clientToken: this.configuration.clientToken };
  }

  readSetting(key: string): string | null {
    try {
      const prefs: preferences.Preferences =
        preferences.getPreferencesSync(this.context, { name: PREFERENCES_NAME });
      const value: preferences.ValueType = prefs.getSync(SETTING_PREFIX + key, '');
      // An empty string reads as "never written": callers store JSON, which is
      // never empty, and this keeps the absent case a single value.
      return typeof value === 'string' && value.length > 0 ? value : null;
    } catch (_e) {
      // Storage unavailable — the caller must behave as if nothing was stored.
      return null;
    }
  }

  writeSetting(key: string, value: string | null): void {
    try {
      const prefs: preferences.Preferences =
        preferences.getPreferencesSync(this.context, { name: PREFERENCES_NAME });
      if (value === null) {
        prefs.deleteSync(SETTING_PREFIX + key);
      } else {
        prefs.putSync(SETTING_PREFIX + key, value);
      }
      prefs.flush((_err) => {
        // best-effort durability, exactly like the consent record above
      });
    } catch (_e) {
      // best-effort: a settings write must never surface into the host app
    }
  }

  stop(): void {
    this.active = false;
    // Final view refresh before shutdown — without it the last view keeps the
    // time_spent of its last incidental write (0 for a quiet session). Skipped
    // under NOT_GRANTED where every write is dropped anyway.
    if (this.consent !== TrackingConsent.NOT_GRANTED) {
      this.bus.send(RUM_FEATURE_NAME, { 'type': 'keep_alive' } as Record<string, Object>);
    }
    // Session Replay stores the segment it is recording while storage still takes writes.
    this.bus.send(SESSION_REPLAY_FEATURE_NAME, { 'type': 'sdk_stopping' } as Record<string, Object>);
    this.features.forEach((r: RegisteredFeature) => {
      // One feature failing to stop must not leave the others (and the rest of
      // this teardown) running, nor throw out of the host's stopInstance.
      // Each step on its own: a failing one must not skip the next (onStop
      // releases the feature's own timers and subscriptions).
      try {
        // What was written becomes uploadable batches; the native stores are released.
        r.persistence.close();
      } catch (error) {
        FlashcatLog.e(`stop: ${r.feature.name} close failed: ${error instanceof Error ? error.message : 'error'}`);
      }
      try {
        r.scheduler.stop();
      } catch (error) {
        FlashcatLog.e(`stop: ${r.feature.name} scheduler failed: ${error instanceof Error ? error.message : 'error'}`);
      }
      try {
        r.feature.onStop();
      } catch (error) {
        FlashcatLog.e(`stop: ${r.feature.name} failed: ${error instanceof Error ? error.message : 'error'}`);
      }
    });
    this.features.clear();
    this.bus.removeReceiver(CRASH_STORAGE_TARGET);
    this.crashPendingStore.close();
    if (!this.backgroundProcess) {
      // persisted job must not outlive the SDK (no-op in the extension process)
      this.deferredUploadRegistrar.deregister(this.deferredWorkOptions());
    }
    // Tear down system subscriptions — a stop/re-initialize cycle must not
    // accumulate NetConnection registrations or keep flushing a dead core.
    this.contextProvider.stop();
    if (this.appStateCallback !== null) {
      try {
        this.context.getApplicationContext().off('applicationStateChange', this.appStateCallback);
      } catch (_e) {
        // Already gone.
      }
      this.appStateCallback = null;
    }
    if (this.abilityLifecycleId !== -1) {
      try {
        // Callback overload: the promise one's rejection would escape this try.
        this.context.getApplicationContext().off('abilityLifecycle', this.abilityLifecycleId, (_err) => {
          // best-effort removal
        });
      } catch (_e) {
        // Already gone.
      }
      this.abilityLifecycleId = -1;
    }
    this.windowContexts.clear();
    this.foregroundAbilities.clear();
    this.cancelAbilityTimer();
  }

  flush(): void {
    if (this.consent === TrackingConsent.NOT_GRANTED) {
      return; // every write is dropped — nothing to refresh or upload
    }
    // Let RUM emit a final view update (current time_spent) before we roll + upload,
    // so the session/view duration reflects real dwell time at backgrounding.
    // Sent under PENDING consent too: those writes land in the pending buffer
    // and migrate on GRANTED — they must carry the final time_spent as well.
    this.bus.send(RUM_FEATURE_NAME, { 'type': 'keep_alive' } as Record<string, Object>);
    // Session Replay stores the segment it is recording (the last seconds before a crash, too).
    this.bus.send(SESSION_REPLAY_FEATURE_NAME, { 'type': 'flush' } as Record<string, Object>);
    if (this.consent !== TrackingConsent.GRANTED) {
      return;
    }
    this.features.forEach((r: RegisteredFeature) => {
      r.persistence.rollActive();
      // Waive the cycle budget. On backgrounding there is no foreground request
      // left to share the uplink with, and once the process is frozen the timer
      // the budget would impose never fires — at LOW that loses the session's
      // last batch on nearly every background transition. A manual
      // Flashcat.flush() takes the same path: the app explicitly asked to ship
      // now, so it is opting out of its own protection. The retry backoff is
      // NOT waived on either path.
      r.scheduler.triggerNow(true);
    });
  }

  /**
   * @param maxBatchesPerFeature defaults to the configured BatchProcessingLevel.
   *   Hard-coding a bound here broke it in both directions: LOW could not damp a
   *   burst, and HIGH could not drain one — a backlog bigger than the constant
   *   never caught up between background windows and aged out of retention.
   */
  async flushAndWait(maxBatchesPerFeature?: number): Promise<void> {
    if (this.consent === TrackingConsent.NOT_GRANTED) {
      return;
    }
    this.bus.send(RUM_FEATURE_NAME, { 'type': 'keep_alive' } as Record<string, Object>);
    // Session Replay stores the segment it is recording (the last seconds before a crash, too).
    this.bus.send(SESSION_REPLAY_FEATURE_NAME, { 'type': 'flush' } as Record<string, Object>);
    if (this.consent !== TrackingConsent.GRANTED) {
      return;
    }
    // Omitted → each scheduler falls back to its configured BatchProcessingLevel,
    // so the default lives in one place rather than being restated here.
    const drains: Array<Promise<void>> = [];
    this.features.forEach((r: RegisteredFeature) => {
      r.persistence.rollActive();
      drains.push(r.scheduler.flushForWork(maxBatchesPerFeature));
    });
    for (const pipeline of this.uploadPipelines) {
      drains.push(pipeline.scheduler.flushForWork(maxBatchesPerFeature));
    }
    for (const drain of drains) {
      await drain;
    }
  }

  /**
   * Extension process only: build an upload-only pipeline per feature dir the
   * main process left under files/flashcat/. Runs only under persisted GRANTED.
   */
  private discoverUploadPipelines(): void {
    if (this.consent !== TrackingConsent.GRANTED || !FilePersistenceStrategy.nativeLibraryLoaded()) {
      return;
    }
    try {
      const base: string = `${this.context.filesDir}/flashcat`;
      const names: string[] = fs.listFileSync(base);
      for (const name of names) {
        if (name === 'crash-pending') {
          continue; // not an upload dir (incident sidecars)
        }
        if (name === SESSION_REPLAY_FEATURE_NAME) {
          // Its batches need the feature's own request, which this process does
          // not load: they wait for the app's next launch.
          continue;
        }
        let isDir: boolean = false;
        try {
          isDir = fs.statSync(`${base}/${name}`).isDirectory();
        } catch (_e) {
          isDir = false;
        }
        if (!isDir) {
          continue;
        }
        // Upload only: this process writes no events, so it opens no segment
        // of its own. The segments a dead main process left are sealed off
        // this thread from construction on, and its drains wait for that;
        // those of a live (even frozen) one are left alone.
        const persistence: FilePersistenceStrategy =
          new FilePersistenceStrategy(this.context, name, this.configuration.batchSize);
        const uploader: DataUploader = new DataUploader(
          this.configuration,
          FlashcatCore.trackPathFor(name),
          () => this.contextProvider.snapshot());
        const scheduler: UploadScheduler =
          new UploadScheduler(persistence, uploader, this.configuration.uploadFrequency,
            this.configuration.batchProcessingLevel);
        this.uploadPipelines.push({ persistence, scheduler });
        FlashcatLog.d(`deferred: upload pipeline for feature dir "${name}"`);
      }
    } catch (_e) {
      // No feature dirs yet — nothing to deliver.
    }
  }

  private flushAll(): void {
    this.flush();
  }

  private static trackPathFor(featureName: string): string {
    // Phase 1: RUM (views + errors) goes to the rum track. Other features map 1:1.
    return featureName === RUM_FEATURE_NAME ? '/api/v2/rum' : `/api/v2/${featureName}`;
  }

  private registerDeferredUploadWork(): void {
    if (this.configuration.deferredUploadAbilityName.length === 0) {
      return;
    }
    this.deferredUploadRegistrar.register(this.deferredWorkOptions());
  }

  private deferredWorkOptions(): DeferredUploadWorkOptions {
    return {
      workId: this.configuration.deferredUploadWorkId,
      bundleName: this.bundleName(),
      abilityName: this.configuration.deferredUploadAbilityName,
      uploadOnWifiOnly: this.configuration.uploadOnWifiOnly,
      requiresCharging: this.configuration.deferredUploadRequiresCharging
    };
  }

  private static readPersistedConsent(context: common.Context): TrackingConsent | null {
    try {
      const prefs: preferences.Preferences =
        preferences.getPreferencesSync(context, { name: PREFERENCES_NAME });
      const value: preferences.ValueType = prefs.getSync(CONSENT_KEY, '');
      if (value === TrackingConsent.GRANTED as string) {
        return TrackingConsent.GRANTED;
      }
      if (value === TrackingConsent.NOT_GRANTED as string) {
        return TrackingConsent.NOT_GRANTED;
      }
      if (value === TrackingConsent.PENDING as string) {
        return TrackingConsent.PENDING;
      }
      return null;
    } catch (_e) {
      return null;
    }
  }

  private static persistConsent(context: common.Context, consent: TrackingConsent): void {
    try {
      const prefs: preferences.Preferences =
        preferences.getPreferencesSync(context, { name: PREFERENCES_NAME });
      prefs.putSync(CONSENT_KEY, consent as string);
      prefs.flush((_err) => {
        // best-effort durability; worst case the next launch re-reads the old value
      });
    } catch (_e) {
      // best-effort
    }
  }

  private bundleName(): string {
    const flags: number = bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION;
    try {
      const info: bundleManager.BundleInfo = bundleManager.getBundleInfoForSelfSync(flags);
      return info.name;
    } catch (_err) {
      return '';
    }
  }
}

interface UploadPipeline {
  persistence: FilePersistenceStrategy;
  scheduler: UploadScheduler;
}

interface RegisteredFeature {
  feature: Feature;
  scope: CoreFeatureScope;
  scheduler: UploadScheduler;
  persistence: FilePersistenceStrategy;
}

/** FeatureScope bound to one feature's context + persistence + bus. */
class CoreFeatureScope implements FeatureScope {
  private readonly contextProvider: ContextProvider;
  private readonly bus: MessageBus;
  private readonly featureName: string;
  private readonly writer: EventWriter;

  constructor(
    contextProvider: ContextProvider,
    bus: MessageBus,
    featureName: string,
    persistence: FilePersistenceStrategy,
    consentSupplier: () => TrackingConsent,
    flushTrigger: () => void,
    backingOff: () => boolean
  ) {
    this.contextProvider = contextProvider;
    this.bus = bus;
    this.featureName = featureName;
    this.writer = new PersistenceEventWriter(persistence, consentSupplier, flushTrigger, backingOff);
  }

  withWriteContext(callback: (context: FlashcatContext, writer: EventWriter) => void): void {
    callback(this.contextProvider.snapshot(), this.writer);
  }

  sendEvent(event: Record<string, Object>): void {
    const target: Object | undefined = event['target'];
    this.bus.send(typeof target === 'string' ? target : this.featureName, event);
  }
}

/**
 * EventWriter that serializes to NDJSON and persists, gated by tracking consent:
 *   GRANTED → main dir (+ optional force-flush); PENDING → pending buffer; NOT_GRANTED → drop.
 */
class PersistenceEventWriter implements EventWriter {
  private readonly persistence: FilePersistenceStrategy;
  private readonly consentSupplier: () => TrackingConsent;
  private readonly flushTrigger: () => void;
  private readonly backingOff: () => boolean;

  constructor(
    persistence: FilePersistenceStrategy,
    consentSupplier: () => TrackingConsent,
    flushTrigger: () => void,
    backingOff: () => boolean
  ) {
    this.persistence = persistence;
    this.consentSupplier = consentSupplier;
    this.flushTrigger = flushTrigger;
    this.backingOff = backingOff;
  }

  write(event: Record<string, Object>, forceFlush?: boolean): boolean {
    const consent: TrackingConsent = this.consentSupplier();
    const eventType: Object | undefined = event['type'];
    if (FlashcatLog.isEnabled()) { // every event passes here: no message is built unless it is logged
      FlashcatLog.d(`write: type=${typeof eventType === 'string' ? eventType : '?'} consent=${consent} forceFlush=${forceFlush === true}`);
    }
    if (consent === TrackingConsent.NOT_GRANTED) {
      return false;
    }
    // Every event passes through here, often on the host's own call stack: an
    // event that cannot be serialized (a circular or BigInt attribute the host
    // passed in) or stored is dropped, never thrown into the host.
    try {
      const line: string = JSON.stringify(event);
      if (consent === TrackingConsent.PENDING) {
        return this.persistence.writePending(line);
      }
      // A force-flush asks for an immediate upload. While the intake is failing
      // none can happen, so the event joins the active batch (which still rolls
      // on age) instead of closing it: offline, every failed request would
      // otherwise open a new batch file and trigger a doomed upload. Either way
      // the event survives the process: a force-flushed event (an error, a
      // crash) may be the last thing the process does.
      const force: boolean = forceFlush === true && !this.backingOff();
      const ok: boolean = this.persistence.write(line, force);
      if (ok && force) {
        this.flushTrigger();
      }
      return ok;
    } catch (error) {
      FlashcatLog.e(`write: dropped type=${typeof eventType === 'string' ? eventType : '?'}: ${error instanceof Error ? error.message : 'error'}`);
      return false;
    }
  }
}
