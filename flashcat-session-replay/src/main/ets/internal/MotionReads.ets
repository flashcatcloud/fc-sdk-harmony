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
const STATEFUL_TYPES = new Set<string>(['Checkbox', 'Radio', 'Slider', 'Toggle', 'Progress']);
// The texts a motion read does not give: a button's, a select's or search's, an input's and its hint.
const CONTROL_TEXTS = new Set<string>(['label', 'value', 'text', 'placeholder']);
// Containers that give the nodes of an item scrolled out to the next one scrolled in.
const RECYCLING_TYPES = new Set<string>(['List', 'Grid', 'WaterFlow', 'Swiper']);

/**
 * Completes the trees read with MOTION_FILTERS while the screen moves: a node
 * seen in the last full read looks as it did then, at the place and with the text
 * it has now. One that was not has only its place and text until the next full read.
 * So has a control (a button, a check box, an input) that moved inside a list: its
 * node may be another item's by now, whose label or state must not be shown for this one.
 *
 * Whether a node shows is asked anew for every node: a text the app has hidden
 * must not be recorded because it was visible a second ago, or because it is new.
 */
export class MotionReads {
  private readonly showingOf: ShowingOf;
  // The nodes of the last full read, by id.
  private nodes: Map<number, InspectorNode> = new Map<number, InspectorNode>();

  constructor(showingOf: ShowingOf) {
    this.showingOf = showingOf;
  }

  /** Whether there is a full read to complete from. */
  isReady(): boolean {
    return this.nodes.size > 0;
  }

  /** Keeps the nodes of a full read, in place of the earlier ones. */
  remember(root: InspectorNode): void {
    this.clear();
    const visit = (node: InspectorNode): void => {
      if (node.$ID !== undefined && node.$ID >= 0) {
        this.nodes.set(node.$ID, node);
      }
      node.$children?.forEach(visit);
    };
    visit(root);
  }

  /** Forgets the last full read: the screen may change unseen from here on. */
  clear(): void {
    this.nodes = new Map<number, InspectorNode>();
  }

  /** Completes a tree read with MOTION_FILTERS, in place. */
  complete(root: InspectorNode): void {
    root.$children?.forEach((node: InspectorNode) => this.completeNode(node, false));
  }

  /** `recycled`: whether it is inside a container that recycles its items' nodes. */
  private completeNode(node: InspectorNode, recycled: boolean): void {
    const known: InspectorNode | undefined = node.$ID === undefined ? undefined : this.nodes.get(node.$ID);
    const type: string = node.$type ?? '';
    const sameItem: boolean = known !== undefined && (!recycled || known.$rect === node.$rect);
    const showing: Showing | undefined = node.$ID === undefined || node.$ID < 0 ? undefined : this.showingOf(node.$ID);
    if (showing === undefined || !showing.visible || showing.opacity === 0 ||
      (!sameItem && STATEFUL_TYPES.has(type))) {
      // Not shown, or not known to be: left out with all it holds.
      node.$attrs = { 'visibility': 'Visibility.Hidden' } as Record<string, Object>;
      node.$children = undefined;
      return;
    }
    const all: Record<string, Object> = {};
    const before: Record<string, Object> = known?.$attrs ?? {};
    Object.keys(before).forEach((key: string) => {
      if (sameItem || !CONTROL_TEXTS.has(key)) {
        all[key] = before[key];
      }
    });
    const now: Record<string, Object> = node.$attrs ?? {};
    Object.keys(now).forEach((key: string) => {
      all[key] = now[key];
    });
    all['visibility'] = 'Visibility.Visible';
    // A frame node gives a float: 0.3 comes back as 0.30000001.
    all['opacity'] = Math.round(showing.opacity * 1000) / 1000;
    all['clip'] = showing.clips;
    node.$attrs = all;
    node.$children?.forEach((child: InspectorNode) => this.completeNode(child, recycled || RECYCLING_TYPES.has(type)));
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
