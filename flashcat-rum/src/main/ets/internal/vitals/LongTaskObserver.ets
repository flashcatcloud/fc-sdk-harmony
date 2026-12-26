import { errorManager } from '@kit.AbilityKit';
import { FlashcatLog } from '@flashcatcloud/core';
import { ViewVitals } from './ViewVitals';
import { VitalsCollector } from './VitalsCollector';

/**
 * Hands every main-thread task longer than the threshold to `onLongTask`,
 * while the app is in the foreground. The system times each task the main
 * thread runs and tells the observer once a slow one has ended, as Android's
 * looper printer does, so a task that delays no frame is seen as well.
 *
 * The process has one loop observer: a later `on`, by the host or another SDK,
 * replaces the earlier one along with its threshold, and `off` removes
 * whichever is there. So this one registers again on every return to the
 * foreground, to recover after being replaced, and never calls `off`, which
 * could remove somebody else's: stopped, it ignores what it is told.
 */
export class LongTaskObserver implements VitalsCollector {
  private readonly thresholdMs: number;
  private readonly onLongTask: (durationNs: number) => void;
  private readonly observer: errorManager.LoopObserver;
  private foreground: boolean = false;
  private stopped: boolean = false;

  /** `thresholdMs` 0: long tasks are off, nothing is registered. */
  constructor(thresholdMs: number, onLongTask: (durationNs: number) => void) {
    this.thresholdMs = thresholdMs;
    this.onLongTask = onLongTask;
    this.observer = {
      onLoopTimeOut: (durationMs: number): void => this.deliver(durationMs)
    };
  }

  setForeground(foreground: boolean): void {
    this.foreground = foreground;
    if (!foreground || this.stopped || this.thresholdMs <= 0) {
      return;
    }
    try {
      // Whole milliseconds; `deliver` compares with the exact threshold.
      errorManager.on('loopObserver', Math.max(1, Math.floor(this.thresholdMs)), this.observer);
    } catch (e) {
      LongTaskObserver.log('loop observer not registered', e);
    }
  }

  stop(): void {
    this.stopped = true;
  }

  // The scope tree drops a long task when no view is open, and tasks have no sampling period.
  register(_view: ViewVitals): void {}

  unregister(_view: ViewVitals): void {}

  refreshPeriod(): void {}

  private deliver(durationMs: number): void {
    if (this.stopped || !this.foreground || !(durationMs > this.thresholdMs)) {
      return;
    }
    try {
      this.onLongTask(durationMs * 1e6);
    } catch (e) {
      LongTaskObserver.log('long task not reported', e);
    }
  }

  private static log(what: string, e: Object): void {
    FlashcatLog.d(`rum.vitals: ${what} (${e instanceof Error ? e.message : 'error'})`);
  }
}
