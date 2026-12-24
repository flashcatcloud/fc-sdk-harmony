import { FrameNode } from '@kit.ArkUI';

const UNKNOWN_TARGET: string = 'unknown_target';
// Ids the system gives its own controls: `__NavdestinationField__BackButton__Back__`.
const SYSTEM_ID_PREFIX: string = '__';
// The controls, with the tabs of a TabBar, whose text is a caption the app wrote. Text anywhere else (a list
// row, a card, a field) may be the user's data and is never read.
const CAPTIONED_TYPES: string[] = ['Button', 'MenuItem'];
const MAX_CAPTION_DEPTH: number = 3;

/** What a tapped control is called: its id, else its caption, else its type. */
export function tapTargetName(node: FrameNode | undefined): string {
  if (node === undefined || node === null) {
    return UNKNOWN_TARGET;
  }
  const id: string = (node.getId() ?? '').trim();
  if (id.length > 0 && !id.startsWith(SYSTEM_ID_PREFIX)) {
    return id;
  }
  const type: string = node.getNodeType();
  const captioned: boolean = CAPTIONED_TYPES.includes(type) || node.getParent()?.getNodeType() === 'TabBar';
  const caption: string = captioned ? captionOf(node) : '';
  if (caption.length > 0) {
    return caption;
  }
  return type.length > 0 ? type : UNKNOWN_TARGET;
}

/** The control's own label, or the text that is all it contains. A control that
 * lays out several things has no caption. */
function captionOf(control: FrameNode): string {
  const label: string = attribute(control, 'label');
  if (label.length > 0) {
    return label;
  }
  let node: FrameNode = control;
  for (let depth: number = 0; depth < MAX_CAPTION_DEPTH && node.getChildrenCount() === 1; depth++) {
    const child: FrameNode | null = node.getChild(0);
    if (child === null) {
      return '';
    }
    if (child.getNodeType() === 'Text') {
      return attribute(child, 'content');
    }
    node = child;
  }
  return '';
}

function attribute(node: FrameNode, name: string): string {
  try {
    const info: Record<string, Object> = node.getInspectorInfo() as Record<string, Object>;
    const value: Object | undefined = (info['$attrs'] as Record<string, Object>)[name];
    return typeof value === 'string' ? (value as string).trim() : '';
  } catch (_e) {
    return '';
  }
}
