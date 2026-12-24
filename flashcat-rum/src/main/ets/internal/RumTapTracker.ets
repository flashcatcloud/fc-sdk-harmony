import { common } from '@kit.AbilityKit';
import { FrameNode, uiObserver, window } from '@kit.ArkUI';
import { FlashcatLog } from '@flashcatcloud/core';
import { tapTargetName } from './TapTargetName';

/**
 * Reports taps on every control that has a click handler, in the main window
 * and the sub-windows of each attached ability, through the UI observer's
 * `willClick`: it fires just before the app's own handler, once per tap, for the
 * control that answers it.
 *
 * A window can be listened to only once it has a page, and one that loads a new
 * page tree forgets its listeners. So the windows are gone through again each
 * time a page is shown, always with the same callback, taken off first: no
 * window ends up listened to twice.
 */
export class RumTapTracker {
  private readonly onTap: (name: string) => void;
  private readonly attached: Map<Object, () => void> = new Map<Object, () => void>();
  private readonly onClick = (_event: ClickEvent, node?: FrameNode): void => {
    // Off is best effort, so an ability let go may still report.
    if (this.attached.size === 0) {
      return;
    }
    try {
      this.onTap(tapTargetName(node));
    } catch (e) {
      // never into the host's click
      FlashcatLog.d(`rum.tap: not recorded (${RumTapTracker.reason(e)})`);
    }
  };

  constructor(onTap: (name: string) => void) {
    this.onTap = onTap;
  }

  /** `ability`: the UIAbilityContext. Anything else has no window stage, and its taps are not seen. */
  attach(ability: Object): void {
    const stage: window.WindowStage | undefined = (ability as common.UIAbilityContext).windowStage;
    if (this.attached.has(ability) || stage === undefined) {
      return;
    }
    const onPage = (info: uiObserver.RouterPageInfo): void => {
      if (info.state === uiObserver.RouterPageState.ON_PAGE_SHOW) {
        this.listen(ability, stage);
      }
    };
    try {
      uiObserver.on('routerPageUpdate', ability as common.UIAbilityContext, onPage);
    } catch (e) {
      FlashcatLog.d(`rum.tap: pages not observed (${RumTapTracker.reason(e)})`);
    }
    this.attached.set(ability, (): void => {
      try {
        uiObserver.off('routerPageUpdate', ability as common.UIAbilityContext, onPage);
      } catch (_e) {
        // the ability is gone, and its observers with it
      }
      RumTapTracker.eachWindow(stage, (win: window.Window): void => this.off(win));
    });
    this.listen(ability, stage);
  }

  detach(ability: Object): void {
    const release: (() => void) | undefined = this.attached.get(ability);
    if (release !== undefined) {
      this.attached.delete(ability);
      release();
    }
  }

  detachAll(): void {
    for (const ability of Array.from(this.attached.keys())) {
      this.detach(ability);
    }
  }

  private listen(ability: Object, stage: window.WindowStage): void {
    RumTapTracker.eachWindow(stage, (win: window.Window): void => {
      if (this.attached.has(ability)) { // the sub-windows come later
        this.off(win);
        win.getUIContext().getUIObserver().on('willClick', this.onClick);
      }
    });
  }

  private off(win: window.Window): void {
    win.getUIContext().getUIObserver().off('willClick', this.onClick);
  }

  /** The main window at once, the sub-windows when the system hands them over. A
   * window without a page yet, or already gone, throws and is passed over. */
  private static eachWindow(stage: window.WindowStage, use: (win: window.Window) => void): void {
    const visit = (win: window.Window): void => {
      try {
        use(win);
      } catch (e) {
        FlashcatLog.d(`rum.tap: window passed over (${RumTapTracker.reason(e)})`);
      }
    };
    try {
      visit(stage.getMainWindowSync());
      stage.getSubWindow()
        .then((windows: Array<window.Window>): void => windows.forEach(visit))
        .catch((e: Object): void => FlashcatLog.d(`rum.tap: no sub-windows (${RumTapTracker.reason(e)})`));
    } catch (e) {
      FlashcatLog.d(`rum.tap: windows not found (${RumTapTracker.reason(e)})`);
    }
  }

  private static reason(e: Object): string {
    return e instanceof Error ? e.message : 'error';
  }
}
