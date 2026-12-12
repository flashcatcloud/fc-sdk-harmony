/*
 * Turns the ArkUI inspector tree (UIContext.getFilteredInspectorTree) into
 * Session Replay wireframes: a flat, back-to-front list of boxes and texts in
 * vp, the same records the Android and iOS SDKs produce.
 */

export enum TextAndInputPrivacy {
  MASK_SENSITIVE_INPUTS = 'mask_sensitive_inputs',
  MASK_ALL_INPUTS = 'mask_all_inputs',
  MASK_ALL = 'mask_all'
}

export interface ShapeStyle {
  backgroundColor?: string
  opacity?: number
  cornerRadius?: number
}

export interface ShapeBorder {
  color: string
  width: number
}

export interface TextStyle {
  family: string
  size: number
  color: string
}

export interface TextPosition {
  padding?: Record<string, number>
  alignment?: Record<string, string>
}

/** How much of a wireframe a clipping ancestor hides, from each side, in vp. */
export interface WireframeClip {
  top: number
  bottom: number
  left: number
  right: number
}

export interface Wireframe {
  id: number
  type: string
  x: number
  y: number
  width: number
  height: number
  clip?: WireframeClip
  shapeStyle?: ShapeStyle
  border?: ShapeBorder
  text?: string
  textStyle?: TextStyle
  textPosition?: TextPosition
  label?: string
}

export interface InspectorNode {
  $type?: string
  $ID?: number
  $rect?: string
  $attrs?: Record<string, Object>
  $children?: InspectorNode[]
  $resolution?: string
  width?: string
  height?: string
}

// Only these attributes are read; asking for fewer keeps the tree small.
export const INSPECTOR_FILTERS: string[] = [
  'backgroundColor', 'borderRadius', 'borderWidth', 'borderColor', 'opacity', 'visibility',
  'content', 'label', 'text', 'placeholder', 'type', 'fontColor', 'fontSize', 'fontFamily', 'textAlign', 'clip'
];

// Containers that clip their content whatever their `clip` attribute says.
const CLIPPING_TYPES = new Set<string>(['Scroll', 'List', 'Grid', 'WaterFlow', 'Swiper', 'Tabs', 'Refresh']);

/** [left, top, right, bottom] in vp. */
type Bounds = number[];

/** The part of `frame` ([x, y, width, height]) outside `bounds` (none outside a clipping container), or null when nothing of it is left. */
function clipOf(frame: number[], bounds: Bounds | undefined): WireframeClip | undefined | null {
  if (bounds === undefined) {
    return undefined;
  }
  const clip: WireframeClip = {
    top: Math.max(0, bounds[1] - frame[1]),
    bottom: Math.max(0, frame[1] + frame[3] - bounds[3]),
    left: Math.max(0, bounds[0] - frame[0]),
    right: Math.max(0, frame[0] + frame[2] - bounds[2])
  };
  if (clip.top + clip.bottom >= frame[3] || clip.left + clip.right >= frame[2]) {
    return null;
  }
  // Kept even when nothing is hidden: an update only carries the fields it sets,
  // so a row scrolled back into full view has to say its clip is gone.
  return clip;
}

const TEXT_TYPES = new Set<string>(['Text', 'Span', 'Button', 'TextInput', 'TextArea', 'Search', 'SymbolGlyph']);
const INPUT_TYPES = new Set<string>(['TextInput', 'TextArea', 'Search']);
const IMAGE_TYPES = new Set<string>(['Image', 'ImageSpan', 'ImageAnimator', 'XComponent', 'Canvas', 'Video', 'Web']);

/** "#AARRGGBB" (ArkUI) -> "#RRGGBBAA" (replay format); undefined when fully transparent. */
export function toRgba(argb: string | undefined): string | undefined {
  if (!argb || !argb.startsWith('#')) {
    return undefined;
  }
  const hex = argb.substring(1);
  if (hex.length === 6) {
    return `#${hex.toLowerCase()}ff`;
  }
  if (hex.length !== 8) {
    return undefined;
  }
  const alpha = hex.substring(0, 2).toLowerCase();
  return alpha === '00' ? undefined : `#${hex.substring(2).toLowerCase()}${alpha}`;
}

/** "12.00vp" / "16.00fp" / "3px" -> vp. Pixel values are divided by the screen density. */
export function toVp(value: Object | undefined, density: number): number {
  if (value === undefined || value === null) {
    return 0;
  }
  if (typeof value === 'number') {
    return value as number;
  }
  if (typeof value === 'object') {
    // borderRadius may be per corner; the replay format has one radius.
    const corners = value as Record<string, Object>;
    return toVp(corners['topLeft'], density);
  }
  const s = value as string;
  const n = parseFloat(s);
  if (isNaN(n)) {
    return 0;
  }
  return s.endsWith('px') && !s.endsWith('vp') ? n / density : n;
}

/** "[l, t],[r, b]" in px -> [x, y, width, height] in vp. */
function parseRect(rect: string | undefined, density: number): number[] | undefined {
  if (!rect) {
    return undefined;
  }
  const n = rect.match(/-?\d+(\.\d+)?/g);
  if (!n || n.length < 4) {
    return undefined;
  }
  const l = parseFloat(n[0]) / density;
  const t = parseFloat(n[1]) / density;
  const r = parseFloat(n[2]) / density;
  const b = parseFloat(n[3]) / density;
  return [Math.round(l), Math.round(t), Math.round(r - l), Math.round(b - t)];
}

function mask(text: string): string {
  return text.replace(/\S/g, 'x');
}

function textOf(type: string, attrs: Record<string, Object>, privacy: TextAndInputPrivacy): string | undefined {
  if (INPUT_TYPES.has(type)) {
    const value = (attrs['text'] as string) ?? '';
    // Passwords, e-mail addresses and phone numbers are what MASK_SENSITIVE_INPUTS hides.
    const inputType = `${attrs['type'] ?? ''}`;
    const isPassword = inputType.includes('Password') || inputType.includes('Email') || inputType.includes('Phone');
    if (value.length === 0) {
      // A hint is not user input.
      const hint = (attrs['placeholder'] as string) ?? '';
      return privacy === TextAndInputPrivacy.MASK_ALL ? mask(hint) : hint;
    }
    if (isPassword || privacy !== TextAndInputPrivacy.MASK_SENSITIVE_INPUTS) {
      return '***';
    }
    return value;
  }
  const text = (attrs['content'] as string) ?? (attrs['label'] as string) ?? '';
  if (text.length === 0) {
    return undefined;
  }
  return privacy === TextAndInputPrivacy.MASK_ALL ? mask(text) : text;
}

/** The app's font, then a generic one for players that do not have it (HarmonyOS Sans is not on the web). */
function fontFamily(family: string | undefined): string {
  return family && family.length > 0 ? `${family}, sans-serif` : 'HarmonyOS Sans, sans-serif';
}

function horizontalAlignment(textAlign: Object | undefined, type: string): string {
  const v = `${textAlign ?? ''}`;
  if (v.includes('Center') || type === 'Button') {
    return 'center';
  }
  if (v.includes('End') || v.includes('Right')) {
    return 'right';
  }
  return 'left';
}

/** One window as the player draws it: its size in vp and its wireframes. */
export interface Screen {
  width: number
  height: number
  wireframes: Wireframe[]
}

/**
 * Flattens the inspector tree into wireframes, parents before children (the
 * order they are drawn in). Invisible nodes and their subtrees are skipped.
 */
export function buildScreen(treeJson: string, privacy: TextAndInputPrivacy): Screen {
  const root = JSON.parse(treeJson) as InspectorNode;
  const density = parseFloat(root.$resolution ?? '1') || 1;
  const out: Wireframe[] = [];
  const visit = (node: InspectorNode, bounds: Bounds | undefined) => {
    const attrs = node.$attrs ?? {};
    const visibility = `${attrs['visibility'] ?? ''}`;
    const opacity = attrs['opacity'] === undefined ? 1 : Number(attrs['opacity']);
    if (visibility.includes('Hidden') || visibility.includes('None') || opacity === 0) {
      return;
    }
    const type = node.$type ?? '';
    const frame = parseRect(node.$rect, density);
    const clip = frame ? clipOf(frame, bounds) : undefined;
    if (clip === null) {
      // Scrolled out of its container: neither it nor anything inside it shows.
      return;
    }
    let childBounds: Bounds | undefined = bounds;
    if (frame && (CLIPPING_TYPES.has(type) || `${attrs['clip'] ?? ''}` === 'true')) {
      const own: Bounds = [frame[0], frame[1], frame[0] + frame[2], frame[1] + frame[3]];
      childBounds = bounds === undefined ? own : [Math.max(own[0], bounds[0]), Math.max(own[1], bounds[1]),
        Math.min(own[2], bounds[2]), Math.min(own[3], bounds[3])];
    }
    const before = out.length;
    if (frame && frame[2] > 0 && frame[3] > 0 && node.$ID !== undefined) {
      const id = node.$ID * 2;
      const background = toRgba(attrs['backgroundColor'] as string);
      const borderWidth = toVp(attrs['borderWidth'], density);
      const borderColor = toRgba(attrs['borderColor'] as string);
      const shapeStyle: ShapeStyle | undefined = background ? {
        backgroundColor: background,
        opacity: opacity,
        cornerRadius: toVp(attrs['borderRadius'], density)
      } : undefined;
      const border: ShapeBorder | undefined =
        borderWidth > 0 && borderColor ? { color: borderColor, width: borderWidth } : undefined;

      if (IMAGE_TYPES.has(type)) {
        out.push({ id, type: 'placeholder', x: frame[0], y: frame[1], width: frame[2], height: frame[3], label: type === 'Web' ? 'WebView' : 'Image' });
      } else if (shapeStyle || border) {
        out.push({ id, type: 'shape', x: frame[0], y: frame[1], width: frame[2], height: frame[3], shapeStyle, border });
      }

      // A Button built with a label carries it as `label`; one built around its
      // own children has no label and its texts come from those children.
      const text = TEXT_TYPES.has(type) ? textOf(type, attrs, privacy) : undefined;
      if (text !== undefined) {
        out.push({
          id: id + 1,
          type: 'text',
          x: frame[0], y: frame[1], width: frame[2], height: frame[3],
          text,
          textStyle: {
            family: fontFamily(attrs['fontFamily'] as string),
            size: toVp(attrs['fontSize'], density) || 16,
            color: toRgba(attrs['fontColor'] as string) ?? '#000000ff'
          },
          textPosition: {
            padding: INPUT_TYPES.has(type) ? { 'left': 12, 'right': 12 } as Record<string, number> : {} as Record<string, number>,
            alignment: { 'horizontal': horizontalAlignment(attrs['textAlign'], type), 'vertical': 'center' } as Record<string, string>
          }
        });
      }
    }
    if (clip !== undefined) {
      for (let i = before; i < out.length; i++) {
        out[i].clip = clip;
      }
    }
    for (const child of node.$children ?? []) {
      visit(child, childBounds);
    }
  };
  for (const child of root.$children ?? []) {
    visit(child, undefined);
  }
  return {
    width: Math.round(parseFloat(root.width ?? '0') / density),
    height: Math.round(parseFloat(root.height ?? '0') / density),
    wireframes: out
  };
}

export interface WireframeMutations {
  adds: Record<string, Object>[]
  removes: Record<string, number>[]
  updates: Record<string, Object>[]
}

function fieldsOf(w: Wireframe): Record<string, Object> {
  return w as Object as Record<string, Object>;
}

/** The fields a wireframe sets, so a field that went away can be told apart from one that changed. */
function shapeOf(w: Wireframe): string {
  return Object.keys(fieldsOf(w)).filter((k: string) => fieldsOf(w)[k] !== undefined).sort().join(',');
}

/**
 * What changed in a wireframe that kept its fields: its id and type (the
 * player needs the type to apply a text) and each top-level field whose value
 * changed, nested ones whole. Undefined when nothing changed.
 */
function updateOf(before: Wireframe, after: Wireframe): Record<string, Object> | undefined {
  const old: Record<string, Object> = fieldsOf(before);
  const now: Record<string, Object> = fieldsOf(after);
  const update: Record<string, Object> = { 'id': after.id, 'type': after.type };
  let changed: boolean = false;
  for (const key of Object.keys(now)) {
    const value: Object = now[key];
    if (key === 'id' || key === 'type' || value === undefined) {
      continue;
    }
    const same: boolean = typeof value === 'object' ? JSON.stringify(old[key]) === JSON.stringify(value) : old[key] === value;
    if (!same) {
      update[key] = value;
      changed = true;
    }
  }
  return changed ? update : undefined;
}

/**
 * The incremental change from one screen to the next, or undefined when
 * nothing changed. An update carries only what changed, so a wireframe that
 * lost a field (its border, clip or background) or changed type is removed and
 * added again, as is one that moved in the drawing order.
 */
export function diffWireframes(before: Wireframe[], after: Wireframe[]): WireframeMutations | undefined {
  const previous = new Map<number, Wireframe>();
  before.forEach((w) => previous.set(w.id, w));
  const kept = new Set<number>();
  // Wireframes present in both with the same fields, in the new order; drop those whose relative order changed.
  const beforeOrder = new Map<number, number>();
  before.forEach((w, i) => beforeOrder.set(w.id, i));
  let lastIndex = -1;
  for (const w of after) {
    const index = beforeOrder.get(w.id);
    const old = previous.get(w.id);
    if (index !== undefined && old !== undefined && index > lastIndex && old.type === w.type &&
      shapeOf(old) === shapeOf(w)) {
      kept.add(w.id);
      lastIndex = index;
    }
  }
  const removes = before.filter((w) => !kept.has(w.id)).map((w): Record<string, number> => {
    const remove: Record<string, number> = { 'id': w.id };
    return remove;
  });
  const adds: Record<string, Object>[] = [];
  const updates: Record<string, Object>[] = [];
  let previousId: number | undefined = undefined;
  for (const w of after) {
    if (!kept.has(w.id)) {
      const add: Record<string, Object> = { 'wireframe': w };
      if (previousId !== undefined) {
        add['previousId'] = previousId;
      }
      adds.push(add);
    } else {
      const update = updateOf(previous.get(w.id) as Wireframe, w);
      if (update !== undefined) {
        updates.push(update);
      }
    }
    previousId = w.id;
  }
  if (adds.length === 0 && removes.length === 0 && updates.length === 0) {
    return undefined;
  }
  return { adds, removes, updates };
}
