import { FrameNode, UIContext } from '@kit.ArkUI';
import { FlashcatLog } from '@flashcatcloud/core';
import { Wireframe } from './WireframeBuilder';

/** The node of this id and the visible layers stacked with it, bottom first; empty when it is not in a stack. */
export type LayersOf = (nodeId: number) => number[];

/**
 * Puts back the overlays the inspector tree leaves out.
 *
 * The tree ends with the topmost overlay alone (a dialog, a sheet, a full-screen cover): once a dialog
 * opens over a cover, the cover is no longer in it, though it is still on screen. So every overlay is
 * kept as it was last drawn on top (its texts already masked), and drawn again below the ones over it
 * for as long as it stays open.
 */
export class OverlayLayers {
  private readonly layersOf: LayersOf;
  private kept: Map<number, Wireframe[]> = new Map();
  // The window size the kept overlays were drawn at: their places mean nothing at another one.
  private size: string = '';

  constructor(layersOf: LayersOf) {
    this.layersOf = layersOf;
  }

  /** The wireframes of the overlays still open below the topmost node, bottom first. `size` is the window's. */
  below(topId: number, top: Wireframe[], size: string): Wireframe[] {
    const before: Map<number, Wireframe[]> = size === this.size ? this.kept : new Map<number, Wireframe[]>();
    this.size = size;
    this.kept = new Map();
    const layers: number[] = this.layersOf(topId);
    const covered: Wireframe[] = [];
    layers.slice(0, Math.max(0, layers.indexOf(topId))).forEach((id: number) => {
      const layer: Wireframe[] | undefined = before.get(id);
      if (layer !== undefined) {
        this.kept.set(id, layer);
        covered.push(...layer);
      }
    });
    if (layers.length > 0) {
      this.kept.set(topId, top);
    }
    return covered;
  }

  /** Forgets the overlays: the screen may change unseen from here on. */
  clear(): void {
    this.kept = new Map();
  }
}

/** Reads the layers from the window's node tree, where the overlays are siblings under its root. */
export function layersIn(ui: UIContext): LayersOf {
  return (nodeId: number): number[] => {
    const layers: number[] = [];
    try {
      const parent: FrameNode | null | undefined = ui.getFrameNodeByUniqueId(nodeId)?.getParent();
      const count: number = parent?.getChildrenCount() ?? 0;
      for (let i = 0; i < count; i++) {
        const layer: FrameNode | null | undefined = parent?.getChild(i);
        const id: number | undefined = layer?.getUniqueId();
        if (id !== undefined && (id === nodeId || layer?.isVisible())) {
          layers.push(id);
        }
      }
    } catch (e) {
      // The screen is still worth recording without the overlays below the topmost one.
      FlashcatLog.d(`replay: overlays not read: ${e instanceof Error ? e.message : 'error'}`);
      return [];
    }
    return layers;
  };
}
