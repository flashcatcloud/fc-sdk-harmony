import { UIContext, UIObserver, window } from '@kit.ArkUI';
import { common, ConfigurationConstant } from '@kit.AbilityKit';
import { FlashcatLog } from '@flashcatcloud/core';
import { layersIn, OverlayLayers } from './OverlayLayers';
import { MOTION_FILTERS, MotionReads, showingIn } from './MotionReads';
import { buildScreen, INSPECTOR_FILTERS, InspectorNode, Screen, TextAndInputPrivacy } from './WireframeBuilder';

/** Where a window's screens and taps go. */
export interface ScreenSink {
  onScreen(screen: Screen): void
  onTap(x: number, y: number): void
  /** False while nothing would be recorded (session not sampled, no view, consent refused): no capture then. */
  isRecording(): boolean
  /** Whether the current view has no screen yet. */
  needsScreen(): boolean
}

// Reading the inspector tree blocks the main thread for tens of milliseconds on
// a real device, more while the screen is animating. A screen is read once it
// has settled: after this long without a redraw.
export const SETTLE_MS = 120;
// A screen that keeps redrawing (a long animation, a scroll held in motion) is
// still read this long after the first redraw not yet read.
export const MAX_WAIT_MS = 1000;
// At most this often, however cheap a capture is.
const CAPTURE_INTERVAL_MS = 100;
// A capture is followed by at least this many times its own duration without
// one, so recording never takes more than about a tenth of the main thread.
const CAPTURE_COST_FACTOR = 10;
// How many reads in a row may be motion reads: a screen that never settles (an
// animation that loops) is still read in full this often.
export const MAX_MOTION_READS = 4;

/**
 * How long to wait before reading the screen, 0 to read it now: until it has
 * gone SETTLE_MS without a redraw (but not past MAX_WAIT_MS since the first
 * redraw not yet read), and no sooner than gapMs after the last capture. A
 * clock set back counts as nothing left to wait for.
 */
export function captureDelay(now: number, lastDrawMs: number, pendingSinceMs: number,
  lastCaptureMs: number, gapMs: number): number {
  const quiet: number = now - lastDrawMs;
  const waited: number = now - pendingSinceMs;
  const settling: number = quiet >= 0 && quiet < SETTLE_MS && waited >= 0 && waited < MAX_WAIT_MS
    ? Math.min(SETTLE_MS - quiet, MAX_WAIT_MS - waited) : 0;
  const owed: number = Math.min(gapMs, Math.max(0, lastCaptureMs + gapMs - now));
  return Math.max(settling, owed);
}

/**
 * Whether a read made now is a motion read (see MotionReads): the screen is still being drawn, and
 * no full read is due after `motionReads` motion reads in a row.
 */
export function isMotionRead(now: number, lastDrawMs: number, motionReads: number): boolean {
  const quiet: number = now - lastDrawMs;
  return quiet >= 0 && quiet < SETTLE_MS && motionReads < MAX_MOTION_READS;
}

// How soon to look again at a window the app has not put a page in yet: twice as long each time, up to the maximum.
const CONTENT_RETRY_MS = 200;
const CONTENT_RETRY_MAX_MS = 1000;

/**
 * The UIContext of an ability's window, once it has one: a window has none until the app calls
 * loadContent, which may come long after the window is created (settings read first, a login checked).
 * Null once `wanted` says the window is no longer of interest; throws for a context that has no windows.
 */
export async function uiContextOnceLoaded(context: Object, wanted: () => boolean,
  retryMs: number = CONTENT_RETRY_MS): Promise<UIContext | null> {
  const stage: window.WindowStage | undefined = (context as common.UIAbilityContext).windowStage;
  if (stage === undefined || stage === null) {
    throw new Error('the context has no window stage');
  }
  let delay: number = retryMs;
  while (wanted()) {
    try {
      // Not getLastWindow: that is whatever window is on top, a consent prompt's for one.
      return stage.getMainWindowSync().getUIContext();
    } catch (e) {
      if (delay === retryMs) {
        FlashcatLog.d(`replay: window not readable yet, looking again: ${e instanceof Error ? e.message : 'error'}`);
      }
    }
    const pause: number = delay;
    await new Promise<void>((resolve: () => void) => setTimeout(resolve, pause));
    delay = Math.min(delay * 2, CONTENT_RETRY_MAX_MS);
  }
  return null;
}

/**
 * Watches one window: once it has settled after drawing, reads its inspector tree into a screen
 * of wireframes; on every click, reports the tap.
 */
export class WindowRecorder {
  private readonly ui: UIContext;
  private readonly observer: UIObserver;
  private readonly privacy: TextAndInputPrivacy;
  private readonly sink: ScreenSink;
  private readonly overlays: OverlayLayers;
  private readonly motion: MotionReads;
  // Motion reads since the last full one.
  private motionReads: number = 0;
  private timer: number = -1;
  private lastCaptureMs: number = 0;
  private lastDrawMs: number = 0;
  // The first redraw since the last capture.
  private pendingSinceMs: number = 0;
  // The quiet time owed after the last capture.
  private gapMs: number = CAPTURE_INTERVAL_MS;

  constructor(ui: UIContext, privacy: TextAndInputPrivacy, sink: ScreenSink) {
    this.ui = ui;
    this.observer = ui.getUIObserver();
    this.privacy = privacy;
    this.sink = sink;
    this.overlays = new OverlayLayers(layersIn(ui));
    this.motion = new MotionReads(showingIn(ui));
  }

  start(): void {
    this.observer.on('willDraw', this.onDraw);
    this.observer.on('didLayout', this.onDraw);
    this.observer.on('willClick', this.onClick);
    this.onDraw();
  }

  /** Reads the screen again soon, drawn or not (a view that changed without a redraw). */
  refresh(): void {
    this.onDraw();
  }

  stop(): void {
    if (this.timer !== -1) {
      clearTimeout(this.timer);
      this.timer = -1;
    }
    try {
      this.observer.off('willDraw', this.onDraw);
      this.observer.off('didLayout', this.onDraw);
      this.observer.off('willClick', this.onClick);
    } catch (e) {
      // The window is already gone, and its observer with it.
      FlashcatLog.d(`replay: window observer not released: ${e instanceof Error ? e.message : 'error'}`);
    }
  }

  /** A redraw is coming: read the screen once it has settled (see captureDelay). */
  private onDraw = (): void => {
    this.lastDrawMs = Date.now();
    if (this.timer === -1) {
      this.pendingSinceMs = this.lastDrawMs;
      this.wait(SETTLE_MS);
    }
  };

  private wait(delay: number): void {
    this.timer = setTimeout(this.onTimer, Math.max(delay, 16));
  }

  // One timer per pending capture: a redraw only moves lastDrawMs, and the timer
  // waits again for what is left.
  private onTimer = (): void => {
    this.timer = -1;
    const delay: number = captureDelay(Date.now(), this.lastDrawMs, this.pendingSinceMs, this.lastCaptureMs, this.gapMs);
    if (delay > 0) {
      this.wait(delay);
    } else {
      this.capture();
      if (this.motionReads > 0 && this.timer === -1) {
        // Read in full once it has settled, whether it is drawn again or not.
        this.pendingSinceMs = Date.now();
        this.wait(SETTLE_MS);
      }
    }
  };

  /** Whether the window shows in dark mode, which the materials of dialogs and sheets follow. */
  private isDark(): boolean {
    const host: Context | undefined = this.ui.getHostContext();
    const mode: ConfigurationConstant.ColorMode | undefined = (host as common.UIAbilityContext | undefined)?.config?.colorMode;
    return mode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
  }

  // Runs inside the app's click handling: whatever happens here stays here.
  private onClick = (event: ClickEvent): void => {
    try {
      this.sink.onTap(event.windowX, event.windowY);
    } catch (e) {
      FlashcatLog.e(`replay: tap not recorded: ${e instanceof Error ? e.message : 'error'}`);
    }
  };

  private capture(): void {
    const started: number = Date.now();
    try {
      if (!this.sink.isRecording()) {
        // Sampled out, between views or refused: reading the screen would only be thrown away.
        this.overlays.clear();
        this.motion.clear();
        this.motionReads = 0;
        this.lastCaptureMs = started;
        return;
      }
      // A view's first screen is read in full.
      const moving: boolean = isMotionRead(started, this.lastDrawMs, this.motionReads) && this.motion.isReady() &&
        !this.sink.needsScreen();
      this.motionReads = moving ? this.motionReads + 1 : 0;
      const root = JSON.parse(this.ui.getFilteredInspectorTree(moving ? MOTION_FILTERS : INSPECTOR_FILTERS)) as InspectorNode;
      if (moving) {
        this.motion.complete(root);
      } else {
        this.motion.remember(root);
      }
      const screen: Screen = buildScreen(root, this.privacy, this.isDark(), this.overlays);
      // Nothing at all on screen: the window is between two pages. The next page
      // redraws it, and is read then; a view must not open on an empty screen.
      // A window that stays empty keeps the last screen read until it draws again.
      if (screen.wireframes.length > 0) {
        this.sink.onScreen(screen);
      }
    } catch (e) {
      FlashcatLog.e(`replay: capture failed: ${e instanceof Error ? e.message : 'error'}`);
    }
    this.lastCaptureMs = Date.now();
    const cost: number = this.lastCaptureMs - started;
    this.gapMs = Math.max(CAPTURE_INTERVAL_MS, cost * CAPTURE_COST_FACTOR);
    if (cost > 16) {
      FlashcatLog.d(`replay: capture took ${cost} ms, next in ${this.gapMs} ms at the earliest`);
    }
  }
}
