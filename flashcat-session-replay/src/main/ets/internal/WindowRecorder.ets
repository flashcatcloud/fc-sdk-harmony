import { UIContext, UIObserver, window } from '@kit.ArkUI';
import { common, ConfigurationConstant } from '@kit.AbilityKit';
import { FlashcatLog } from '@flashcatcloud/core';
import { buildScreen, INSPECTOR_FILTERS, Screen, TextAndInputPrivacy } from './WireframeBuilder';

/** Where a window's screens and taps go. */
export interface ScreenSink {
  onScreen(screen: Screen): void
  onTap(x: number, y: number): void
  /** False while nothing would be recorded (session not sampled, no view, consent refused): no capture then. */
  isRecording(): boolean
}

// Reading the inspector tree takes a few milliseconds on the main thread; at
// most this often, however busy the screen is.
const CAPTURE_INTERVAL_MS = 100;
// A capture is followed by at least this many times its own duration without
// one, so recording never takes more than about a tenth of the main thread.
const CAPTURE_COST_FACTOR = 10;

/** The UIContext of an ability's window (what the core reports as a window context). */
export function uiContextOf(context: Object): Promise<UIContext> {
  if (context instanceof UIContext) {
    return Promise.resolve(context);
  }
  try {
    return window.getLastWindow(context as common.BaseContext).then((win: window.Window) => win.getUIContext());
  } catch (e) {
    return Promise.reject(e instanceof Error ? e : new Error('no window'));
  }
}

/**
 * Watches one window: after it draws, reads its inspector tree into a screen
 * of wireframes; on every click, reports the tap.
 */
export class WindowRecorder {
  private readonly ui: UIContext;
  private readonly observer: UIObserver;
  private readonly privacy: TextAndInputPrivacy;
  private readonly sink: ScreenSink;
  private timer: number = -1;
  private lastCaptureMs: number = 0;
  // The quiet time owed after the last capture.
  private gapMs: number = CAPTURE_INTERVAL_MS;

  constructor(ui: UIContext, privacy: TextAndInputPrivacy, sink: ScreenSink) {
    this.ui = ui;
    this.observer = ui.getUIObserver();
    this.privacy = privacy;
    this.sink = sink;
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

  /** A redraw is coming: read the screen once it has settled, at most every CAPTURE_INTERVAL_MS. */
  private onDraw = (): void => {
    if (this.timer !== -1) {
      return;
    }
    // Bounded by the gap, so a clock set back does not hold captures off.
    const wait: number = Math.min(this.gapMs, Math.max(0, this.lastCaptureMs + this.gapMs - Date.now()));
    this.timer = setTimeout(() => {
      this.timer = -1;
      this.capture();
    }, Math.max(wait, 16));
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
        this.lastCaptureMs = started;
        return;
      }
      this.sink.onScreen(buildScreen(this.ui.getFilteredInspectorTree(INSPECTOR_FILTERS), this.privacy, this.isDark()));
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
