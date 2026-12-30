import { FrameNode, UIContext } from '@kit.ArkUI';
import { InspectorNode } from './WireframeBuilder';

/**
 * What the inspector gives cheaply: asked for nothing else, ArkUI skips computing
 * every other attribute of every node, which is most of the time a read takes.
 */
export const MOTION_FILTERS: string[] = ['id', 'content', 'src'];

/** What decides whether a node shows. The inspector gives it only in a full read. */
export interface Showing {
  visible: boolean
  opacity: number
  /** Whether it cuts off what it holds. */
  clips: boolean
}

/** How the node of this id shows now; undefined when that cannot be told. */
export type ShowingOf = (nodeId: number) => Showing | undefined;

// Drawn from their state: without it they would show unchecked, or at zero.
const STATEFUL_TYPES = new Set<string>(['Checkbox', 'Radio', 'Slider']);

/**
 * Completes the trees read with MOTION_FILTERS while the screen moves: a node
 * seen in the last full read looks as it did then, at the place and with the text
 * it has now. One that was not has only its place and text until the next full read.
 *
 * Whether a node shows is asked anew for every node: a text the app has hidden
 * must not be recorded because it was visible a second ago, or because it is new.
 */
export class MotionReads {
  private readonly showingOf: ShowingOf;
  private attributes: Map<number, Record<string, Object>> = new Map<number, Record<string, Object>>();

  constructor(showingOf: ShowingOf) {
    this.showingOf = showingOf;
  }

  /** Whether there is a full read to complete from. */
  isReady(): boolean {
    return this.attributes.size > 0;
  }

  /** Keeps the attributes of a full read, in place of the earlier ones. */
  remember(root: InspectorNode): void {
    this.clear();
    const visit = (node: InspectorNode): void => {
      if (node.$ID !== undefined && node.$ID >= 0 && node.$attrs !== undefined) {
        this.attributes.set(node.$ID, node.$attrs);
      }
      node.$children?.forEach(visit);
    };
    visit(root);
  }

  /** Forgets the last full read: the screen may change unseen from here on. */
  clear(): void {
    this.attributes = new Map<number, Record<string, Object>>();
  }

  /** Completes a tree read with MOTION_FILTERS, in place. */
  complete(root: InspectorNode): void {
    root.$children?.forEach((node: InspectorNode) => this.completeNode(node));
  }

  private completeNode(node: InspectorNode): void {
    const known: Record<string, Object> | undefined = node.$ID === undefined ? undefined : this.attributes.get(node.$ID);
    const showing: Showing | undefined = node.$ID === undefined || node.$ID < 0 ? undefined : this.showingOf(node.$ID);
    if (showing === undefined || !showing.visible || showing.opacity === 0 ||
      (known === undefined && STATEFUL_TYPES.has(node.$type ?? ''))) {
      // Not shown, or not known to be: left out with all it holds.
      node.$attrs = { 'visibility': 'Visibility.Hidden' } as Record<string, Object>;
      node.$children = undefined;
      return;
    }
    const all: Record<string, Object> = {};
    [known, node.$attrs].forEach((from: Record<string, Object> | undefined) => {
      if (from !== undefined) {
        Object.keys(from).forEach((key: string) => {
          all[key] = from[key];
        });
      }
    });
    all['visibility'] = 'Visibility.Visible';
    // A frame node gives a float: 0.3 comes back as 0.30000001.
    all['opacity'] = Math.round(showing.opacity * 1000) / 1000;
    all['clip'] = showing.clips;
    node.$attrs = all;
    node.$children?.forEach((child: InspectorNode) => this.completeNode(child));
  }
}

/** Asks the window's own nodes. */
export function showingIn(ui: UIContext): ShowingOf {
  return (nodeId: number): Showing | undefined => {
    const node: FrameNode | null = ui.getFrameNodeByUniqueId(nodeId);
    return node === null ? undefined :
      { visible: node.isVisible(), opacity: node.getOpacity(), clips: node.isClipToFrame() };
  };
}
