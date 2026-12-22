import { common } from '@kit.AbilityKit';
import { uiObserver, window, UIContext } from '@kit.ArkUI';
import { process } from '@kit.ArkTS';
import { systemDateTime } from '@kit.BasicServicesKit';
import { FlashcatLog } from '@flashcatcloud/core';
import { FrameHookFactory } from './AppLaunchTracker';
import {
  FramePath, framePathFor, Subscription, WindowFrameMetrics, ObserverDraw, windowOf, uiContextOf
} from '../vitals/SystemFrameSources';

/**
 * How long ago this process started, in milliseconds: the launch clock minus
 * the process start time, which is read on that same clock. Not
 * `process.uptime()`: that is whole seconds, rounded up. Null when either is
 * unavailable or the two do not make a process age (negative, not finite).
 */
export function systemProcessAgeMs(): number | null {
  try {
    const ageMs: number = systemElapsedMs() - process.getStartRealtime();
    return Number.isFinite(ageMs) && ageMs >= 0 ? ageMs : null;
  } catch (_e) {
    return null;
  }
}

/** Milliseconds since boot, deep sleep excluded: the clock launch durations and
 * the process age are measured on, because `process.getStartRealtime()` is on
 * it. Against the clock with deep sleep a process a tenth of a second old
 * measured as old as all the device's sleep since boot (18 h on a phone), and
 * every cold start was taken for a warm one. NaN when the clock cannot be read:
 * it is read inside lifecycle and frame callbacks, where nothing may throw, and
 * NaN measures nothing. */
export function systemElapsedMs(): number {
  try {
    return systemDateTime.getUptime(systemDateTime.TimeType.ACTIVE, false);
  } catch (_e) {
    return NaN;
  }
}

/**
 * Frame hooks for launch timing on a device on `apiVersion`, over the same
 * window lookup and system events as the per-view frame observer. They differ
 * from it in when they listen: from `startViewTracking` until the SDK stops,
 * whatever the vitals frequency, the foreground or the open views say — a
 * launch's first frame comes before any of those is known. On API 22+ every
 * redraw counts and the system names the window's first frame, and the
 * window's first `willDraw` is passed on as a draw when the window reports no
 * frame metrics (a warm launch's re-created window); on API 12–21 every `willDraw` counts as a
 * frame, scrolling or not, and none is named. A window whose page is not loaded yet
 * refuses to be listened to: it is asked again when a page appears, before that page draws.
 */
// How long a draw waits for the frame metrics of the same window before it counts as
// a draw of a window that reports none (they come in the same frame when it does).
const DRAW_WITHOUT_METRICS_MS: number = 100;

export function systemFrameHooks(apiVersion: number): FrameHookFactory {
  const path: FramePath = framePathFor(apiVersion);
  return (context: Object, onFrame: (firstDrawFrame: boolean | null) => void,
    onDraw: (atElapsedMs: number) => void): (() => void) | null => {
    try {
      switch (path) {
        case FramePath.FRAME_METRICS: {
          // A window re-created in a cached process (a warm launch) reports no frame
          // metrics; its draws are still announced to the UI observer. A draw is passed
          // on, with the time it happened, only for a window that has reported no frame
          // metrics, not even for that draw: a window that reports them keeps its frames'
          // answer whether a frame was its first. Only the window's first draw is of use:
          // the draws are no longer listened to once it is settled.
          let metricsSeen: boolean = false;
          let drawSeen: boolean = false;
          let drawTimer: number = -1;
          let drawsOff: boolean = false;
          let offDraws: () => void = (): void => {};
          const stopDraws = (): void => {
            if (!drawsOff) {
              drawsOff = true;
              offDraws();
            }
          };
          const cancelDraw = (): void => {
            if (drawTimer !== -1) {
              clearTimeout(drawTimer);
              drawTimer = -1;
            }
          };
          const offFrames: () => void = hook<(m: window.FrameMetrics) => void>(context,
            windowOf(context).then((win: window.Window) => new WindowFrameMetrics(win)),
            (win: window.Window) => new WindowFrameMetrics(win),
            (m: window.FrameMetrics): void => {
              metricsSeen = true;
              cancelDraw();
              stopDraws();
              let first: boolean;
              try {
                first = m.firstDrawFrame === true;
              } catch (_e) {
                return; // a malformed report is no frame, and never a throw into the system's callback
              }
              onFrame(first);
            });
          offDraws = hook<() => void>(context,
            uiContextOf(context).then((ui: UIContext) => new ObserverDraw(ui.getUIObserver())),
            (win: window.Window) => new ObserverDraw(win.getUIContext().getUIObserver()),
            (): void => {
              if (metricsSeen || drawSeen) {
                return;
              }
              drawSeen = true;
              const atElapsedMs: number = systemElapsedMs();
              drawTimer = setTimeout((): void => {
                drawTimer = -1;
                stopDraws();
                if (!metricsSeen) {
                  onDraw(atElapsedMs);
                }
              }, DRAW_WITHOUT_METRICS_MS);
            });
          return (): void => {
            cancelDraw();
            try {
              offFrames();
            } finally {
              stopDraws();
            }
          };
        }
        case FramePath.SCROLL_DRAW:
          return hook<() => void>(context,
            uiContextOf(context).then((ui: UIContext) => new ObserverDraw(ui.getUIObserver())),
            (win: window.Window) => new ObserverDraw(win.getUIContext().getUIObserver()),
            (): void => onFrame(null));
        default:
          return null;
      }
    } catch (e) {
      // findWindow throws for a window that is gone
      FlashcatLog.d(`rum.launch: frames not hooked (${e instanceof Error ? e.message : 'error'})`);
      return null;
    }
  };
}

// BusinessError code: the device does not report these frames, whatever the page.
const NOT_SUPPORTED: number = 801;
// Where a window's first page is in the router's stack, which counts from 1.
const FIRST_PAGE: number = 1;

/** Subscribe `callback` once the subscription resolves, unless unhooked first.
 * When that fails, `ofWindow` makes the subscription again, from the ability's
 * main window, each time a page appears, until one succeeds: a window has
 * nothing to listen to until the app calls `loadContent`, which may come long
 * after the window is created. The page event comes before the page's first
 * frame, so that frame is still seen.
 * Neither the lookup nor the system's `on` or `off` may throw into the host: the
 * unhook also runs inside the system's callbacks and timers. */
function hook<C>(context: Object, subscription: Promise<Subscription<C>>,
  ofWindow: (win: window.Window) => Subscription<C>, callback: C): () => void {
  let hooked: Subscription<C> | null = null;
  let unhooked: boolean = false;
  let stopWaiting: () => void = (): void => {};
  const listen = (s: Subscription<C>): void => {
    s.on(callback);
    hooked = s;
  };
  subscription.then((s: Subscription<C>) => {
    if (!unhooked) {
      listen(s);
    }
  }).catch((e: Object) => {
    FlashcatLog.d(`rum.launch: frames not hooked (${e instanceof Error ? e.message : 'error'})`);
    // A UIContext comes from a page: there is none to wait for.
    if (unhooked || context instanceof UIContext || (e as Record<string, Object>)['code'] === NOT_SUPPORTED) {
      return;
    }
    stopWaiting = whenPageAppears(context as common.UIAbilityContext, (win: window.Window): void => {
      listen(ofWindow(win));
      FlashcatLog.d('rum.launch: frames hooked once the page appeared');
    });
  });
  return (): void => {
    unhooked = true;
    stopWaiting();
    if (hooked !== null) {
      const s: Subscription<C> = hooked;
      hooked = null;
      try {
        s.off(callback);
      } catch (e) {
        // A window already torn down: nothing is left to unsubscribe from.
        FlashcatLog.d(`rum.launch: frames not unhooked (${e instanceof Error ? e.message : 'error'})`);
      }
    }
  };
}

/** Calls `use` with the ability's main window each time a first page appears or is
 * shown, until it returns without throwing (the page may be another window's, a
 * consent prompt's for one). A page pushed on top of another is no first page: the
 * window has drawn by then. Returns how to stop waiting. */
function whenPageAppears(context: common.UIAbilityContext, use: (win: window.Window) => void): () => void {
  let waiting: boolean = true;
  const stop = (): void => {
    if (!waiting) {
      return;
    }
    waiting = false;
    try {
      uiObserver.off('routerPageUpdate', context, onPage);
    } catch (_e) {
      // the ability is gone, and its observers with it
    }
  };
  const onPage = (info: uiObserver.RouterPageInfo): void => {
    if (!waiting || info.index > FIRST_PAGE) {
      return;
    }
    try {
      use(context.windowStage.getMainWindowSync());
      stop();
    } catch (_e) {
      // still nothing to listen to in the main window: the next page event asks again
    }
  };
  try {
    uiObserver.on('routerPageUpdate', context, onPage);
  } catch (e) {
    waiting = false;
    FlashcatLog.d(`rum.launch: pages not observed (${e instanceof Error ? e.message : 'error'})`);
  }
  return stop;
}
