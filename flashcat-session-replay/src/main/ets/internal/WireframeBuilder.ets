/*
 * Turns the ArkUI inspector tree (UIContext.getFilteredInspectorTree) into
 * Session Replay wireframes: a flat, back-to-front list of boxes and texts in
 * vp, the same records the Android and iOS SDKs produce.
 */
import { OverlayLayers } from './OverlayLayers';

/**
 * Give a component an id (`.id()`) that starts with this, and the replay shows
 * a grey "Hidden" box in its place: nothing inside it is recorded, whatever
 * the text and input privacy. For content that is sensitive without being an
 * input, such as a card or account number. Ids need not be unique, so a list
 * can use `${SESSION_REPLAY_HIDDEN}-card-${index}`.
 */
export const SESSION_REPLAY_HIDDEN: string = 'fc-sr-hidden';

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
  'id', 'backgroundColor', 'backgroundBlurStyle', 'borderRadius', 'borderWidth', 'borderColor', 'opacity', 'visibility',
  'zIndex', 'content', 'label', 'text', 'placeholder', 'type', 'fontColor', 'fontSize', 'fontFamily', 'textAlign', 'clip',
  // Controls that draw themselves from their state rather than from a background.
  'isOn', 'select', 'checked', 'shape', 'selectedColor', 'unselectedColor', 'switchPointColor', 'pointRadius',
  'radioStyle', 'value', 'total', 'color', 'constructor', 'trackThickness', 'trackColor',
  'blockColor', 'blockSize',
  // A marquee's text, a shape's fill and corners, a gradient background.
  'src', 'fill', 'radiusWidth', 'linearGradient'
];

// Wireframe ids per inspector node: its box, its text, and two more for controls drawn in parts.
const IDS_PER_NODE = 4;

// Containers that clip their content whatever their `clip` attribute says.
const CLIPPING_TYPES = new Set<string>(['Scroll', 'List', 'Grid', 'WaterFlow', 'Swiper', 'Tabs', 'Refresh']);

/** [left, top, right, bottom] in vp. */
type Bounds = number[];

/** The part of `frame` ([x, y, width, height]) outside `bounds` (none outside a clipping container), or null when nothing of it is left. */
function clipOf(frame: number[], bounds: Bounds | undefined): WireframeClip | undefined | null {
  if (bounds === undefined || frame[2] <= 0 || frame[3] <= 0) {
    // A zero-size wrapper is not culled: what it holds may still show.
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
  // Nothing hidden: no clip. A row scrolled back into full view loses the field,
  // which the diff sends as a remove and add.
  return clip.top + clip.bottom + clip.left + clip.right === 0 ? undefined : clip;
}

const TEXT_TYPES = new Set<string>(['Text', 'Span', 'Button', 'TextInput', 'TextArea', 'Search', 'Hyperlink', 'Select',
  'BarItem']);
// What an unset unselectedColor reads as; the switch then shows the theme's light grey track.
const UNSET_COLOR = '#FF000000';
const OFF_TRACK = '#0000001a';
const CHECK_MARK = '\u2713';
const INPUT_TYPES = new Set<string>(['TextInput', 'TextArea', 'Search']);
// SymbolGlyph is an icon drawn from a symbol font: its "text" is a code point no browser can show.
const IMAGE_TYPES = new Set<string>(['Image', 'ImageSpan', 'ImageAnimator', 'XComponent', 'Canvas', 'Video', 'Web',
  'SymbolGlyph',
  // Drawn by the component itself, with nothing inside to read: a box of the right size says something is there.
  'LoadingProgress', 'QRCode', 'Rating', 'PatternLock', 'Gauge', 'DataPanel', 'Path', 'Polygon', 'Polyline', 'Line']);
/** Shapes drawn from their fill: what the box is filled with is what shows. */
const FILLED_SHAPES = new Set<string>(['Circle', 'Ellipse', 'Rect']);

/** The window behind the app's own backgrounds, in dark mode (the player's page is white). */
const DARK_WINDOW = '#000000ff';

/** Its id: past every `$ID * IDS_PER_NODE + part`. */
const WINDOW_ID = 2147483647;

/**
 * The id a node's wireframes are numbered from. ArkUI gives the nodes it builds
 * inside a component (a swiper's indicator dots, a video's controls) the id -1,
 * all of them alike: such a node is numbered instead from where it sits under
 * the nearest node with an id of its own, so it keeps its number while its
 * siblings stay as they are. Those numbers are negative, clear of every real id.
 */
function nodeIdOf(node: InspectorNode, path: string): number | undefined {
  if (node.$ID === undefined || node.$ID >= 0) {
    return node.$ID;
  }
  let hash = 0x811c9dc5;
  for (let i = 0; i < path.length; i++) {
    hash = Math.imul(hash ^ path.charCodeAt(i), 0x01000193);
  }
  return -1 - ((hash >>> 0) & 0x0fffffff);
}

const SENSITIVE_INPUT = /password|email|phone|one_?time/i;

/** "#AARRGGBB" (ArkUI) -> "#RRGGBBAA" (replay format); undefined when fully transparent. */
/** One value of a per-edge or per-corner attribute (`{ top, ... }` / `{ topLeft, ... }`); the replay format has one. */
function oneEdge(value: Object): Object | undefined {
  const edges = value as Record<string, Object>;
  return edges['top'] ?? edges['topLeft'] ?? edges['left'];
}

export function toRgba(value: Object | undefined): string | undefined {
  if (value !== undefined && value !== null && typeof value === 'object') {
    const edge: Object | undefined = oneEdge(value);
    return edge === undefined || typeof edge === 'object' ? undefined : toRgba(edge);
  }
  if (typeof value !== 'string') {
    return undefined;
  }
  const argb: string = value as string;
  if (!argb.startsWith('#')) {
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
    // Per corner or per edge; the replay format has one value.
    const edge: Object | undefined = oneEdge(value);
    return edge === undefined || typeof edge === 'object' ? 0 : toVp(edge, density);
  }
  if (typeof value !== 'string') {
    return 0;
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

function textOf(type: string, attrs: Record<string, Object>, privacy: TextAndInputPrivacy,
  typedIn: boolean): string | undefined {
  if (typedIn && privacy !== TextAndInputPrivacy.MASK_SENSITIVE_INPUTS) {
    // The spans of a rich editor are what the user typed.
    return '***';
  }
  if (INPUT_TYPES.has(type)) {
    // A Search reports what was typed as `value`; TextInput and TextArea as `text`.
    const typed: Object | undefined = type === 'Search' ? attrs['value'] : attrs['text'];
    const value: string = typeof typed === 'string' ? typed : '';
    // Passwords, e-mail addresses and phone numbers are what MASK_SENSITIVE_INPUTS hides.
    const inputType = `${attrs['type'] ?? ''}`;
    const isPassword = SENSITIVE_INPUT.test(inputType);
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
  // A Marquee scrolls a copy of `src`; a Select shows the chosen option as `value`.
  const shown: Object | undefined = type === 'Marquee' ? attrs['src'] : type === 'Select' ? attrs['value'] :
    attrs['content'] ?? attrs['label'];
  const text: string = typeof shown === 'string' ? shown : '';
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

function attrString(attrs: Record<string, Object>, key: string): string {
  const v: Object | undefined = attrs[key];
  return v === undefined || v === null ? '' : `${v}`;
}

function attrObject(attrs: Record<string, Object>, key: string): Record<string, Object> {
  const v: Object | undefined = attrs[key];
  if (typeof v === 'object' && v !== null) {
    return v as Record<string, Object>;
  }
  const text: string = v === undefined || v === null ? '' : `${v}`;
  if (text.startsWith('{')) {
    try {
      return JSON.parse(text) as Record<string, Object>;
    } catch (_e) {
      return {};
    }
  }
  return {};
}

function box(id: number, x: number, y: number, width: number, height: number, color: string | undefined,
  radius: number, border?: ShapeBorder): Wireframe {
  const w: Wireframe = { id, type: 'shape', x: Math.round(x), y: Math.round(y), width: Math.round(width), height: Math.round(height) };
  if (color !== undefined) {
    w.shapeStyle = { backgroundColor: color, opacity: 1, cornerRadius: radius };
  } else if (radius > 0) {
    w.shapeStyle = { cornerRadius: radius };
  }
  if (border !== undefined) {
    w.border = border;
  }
  return w;
}

function mark(id: number, frame: number[], color: string): Wireframe {
  return {
    id, type: 'text', x: frame[0], y: frame[1], width: frame[2], height: frame[3], text: CHECK_MARK,
    textStyle: { family: 'sans-serif', size: Math.max(8, Math.round(frame[3] * 0.7)), color },
    textPosition: { padding: {} as Record<string, number>, alignment: { 'horizontal': 'center', 'vertical': 'center' } as Record<string, string> }
  };
}

/**
 * Controls whose look comes from their state and colours, not from a background
 * (switches, check boxes, radios, sliders, progress bars), as boxes. Undefined
 * for any other node. `base` is the node's first wireframe id.
 */
function controlWireframes(type: string, attrs: Record<string, Object>, frame: number[], base: number,
  density: number): Wireframe[] | undefined {
  const x: number = frame[0];
  const y: number = frame[1];
  const width: number = frame[2];
  const height: number = frame[3];
  const toggleType: string = attrString(attrs, 'type');
  if ((type === 'Toggle' && toggleType.includes('Switch'))) {
    const on: boolean = attrString(attrs, 'isOn') === 'true';
    const unselected: string = attrString(attrs, 'unselectedColor');
    const track: string | undefined = on ? toRgba(attrString(attrs, 'selectedColor')) :
      (unselected === UNSET_COLOR || unselected.length === 0 ? OFF_TRACK : toRgba(unselected));
    const radius: number = toVp(attrs['pointRadius'], density) || Math.max(1, height / 2 - 2);
    const inset: number = Math.max(0, height / 2 - radius);
    const thumbX: number = on ? x + width - inset - radius * 2 : x + inset;
    return [
      box(base, x, y, width, height, track, height / 2),
      box(base + 2, thumbX, y + inset, radius * 2, radius * 2, toRgba(attrString(attrs, 'switchPointColor')) ?? '#ffffffff', radius)
    ];
  }
  if (type === 'Checkbox' || type === 'Radio' || (type === 'Toggle' && toggleType.includes('Checkbox'))) {
    const radioStyle: Record<string, Object> = attrObject(attrs, 'radioStyle');
    const on: boolean = type === 'Radio' ? attrString(attrs, 'checked') === 'true' :
      (attrString(attrs, 'select') === 'true' || attrString(attrs, 'isOn') === 'true');
    const round: boolean = type === 'Radio' || attrString(attrs, 'shape') !== '1';
    const size: number = Math.min(width, height) - 2;
    const frameOf: number[] = [Math.round(x + (width - size) / 2), Math.round(y + (height - size) / 2), size, size];
    const radius: number = round ? size / 2 : 4;
    if (!on) {
      const borderColor: string = toRgba(type === 'Radio' ? `${radioStyle['uncheckedBorderColor'] ?? ''}` :
        attrString(attrs, 'unselectedColor')) ?? '#00000066';
      return [box(base, frameOf[0], frameOf[1], size, size, undefined, radius, { color: borderColor, width: 1.5 })];
    }
    const fill: string = toRgba(type === 'Radio' ? `${radioStyle['checkedBackgroundColor'] ?? ''}` :
      attrString(attrs, 'selectedColor')) ?? '#0a59f7ff';
    const tick: string = toRgba(type === 'Radio' ? `${radioStyle['indicatorColor'] ?? ''}` : '') ?? '#ffffffff';
    return [box(base, frameOf[0], frameOf[1], size, size, fill, radius), mark(base + 1, frameOf, tick)];
  }
  if (type === 'Slider') {
    const range: Record<string, Object> = attrObject(attrs, 'constructor');
    const min: number = Number(range['min'] ?? 0);
    const max: number = Number(range['max'] ?? 100);
    const fraction: number = max > min ? Math.min(1, Math.max(0, (Number(range['value'] ?? min) - min) / (max - min))) : 0;
    const blockSize: Record<string, Object> = attrObject(attrs, 'blockSize');
    const block: number = toVp(blockSize['width'], density) || 16;
    const thickness: number = toVp(attrs['trackThickness'], density) || 4;
    if (`${range['direction'] ?? ''}`.includes('Vertical')) {
      // Filled from the top, like the horizontal one from the left.
      const top: number = y + block / 2;
      const length: number = Math.max(0, height - block);
      const trackX: number = x + (width - thickness) / 2;
      return [
        box(base, trackX, top, thickness, length, toRgba(attrString(attrs, 'trackColor')) ?? OFF_TRACK, thickness / 2),
        box(base + 2, trackX, top, thickness, length * fraction, toRgba(attrString(attrs, 'selectedColor')) ?? '#0a59f7ff', thickness / 2),
        box(base + 3, x + (width - block) / 2, top + length * fraction - block / 2, block, block,
          toRgba(attrString(attrs, 'blockColor')) ?? '#ffffffff', block / 2, { color: OFF_TRACK, width: 1 })
      ];
    }
    const left: number = x + block / 2;
    const length: number = Math.max(0, width - block);
    const trackY: number = y + (height - thickness) / 2;
    return [
      box(base, left, trackY, length, thickness, toRgba(attrString(attrs, 'trackColor')) ?? OFF_TRACK, thickness / 2),
      box(base + 2, left, trackY, length * fraction, thickness, toRgba(attrString(attrs, 'selectedColor')) ?? '#0a59f7ff', thickness / 2),
      box(base + 3, left + length * fraction - block / 2, y + (height - block) / 2, block, block,
        toRgba(attrString(attrs, 'blockColor')) ?? '#ffffffff', block / 2, { color: OFF_TRACK, width: 1 })
    ];
  }
  if (type === 'Progress' && (toggleType.includes('Linear') || toggleType.includes('Capsule'))) {
    const total: number = Number(attrs['total'] ?? 100);
    const fraction: number = total > 0 ? Math.min(1, Math.max(0, Number(attrs['value'] ?? 0) / total)) : 0;
    return [
      box(base, x, y, width, height, toRgba(attrString(attrs, 'backgroundColor')) ?? OFF_TRACK, height / 2),
      box(base + 2, x, y, width * fraction, height, toRgba(attrString(attrs, 'color')) ?? '#007dffff', height / 2)
    ];
  }
  return undefined;
}

/** The first colour of a linear gradient: a flat stand-in the player can draw. */
function gradientStart(gradient: Object | undefined): string | undefined {
  let value: Object | undefined = gradient;
  if (typeof value === 'string') {
    try {
      value = JSON.parse(value) as Object;
    } catch (e) {
      return undefined;
    }
  }
  const colors: Object | undefined = typeof value === 'object' && value !== null ?
    (value as Record<string, Object>)['colors'] : undefined;
  if (!Array.isArray(colors) || colors.length === 0) {
    return undefined;
  }
  const first: Object = (colors as Object[])[0];
  return toRgba(Array.isArray(first) ? (first as Object[])[0] : first);
}

/**
 * The surface a background blur (the frosted material of dialogs, sheets and
 * popups) shows over: the player cannot blur, so it is drawn nearly opaque, in
 * the colour mode the material follows.
 */
function blurSurface(blur: Object | undefined, dark: boolean): string | undefined {
  const style: Record<string, Object> = typeof blur === 'object' && blur !== null ? blur as Record<string, Object> : {};
  const value: string = `${style['value'] ?? blur ?? ''}`;
  if (value.length === 0 || value.includes('NONE')) {
    return undefined;
  }
  const options: Record<string, Object> = typeof style['options'] === 'object' && style['options'] !== null ? style['options'] as Record<string, Object> : {};
  const mode: string = `${options['colorMode'] ?? ''}`;
  const isDark: boolean = mode.includes('Dark') || (dark && !mode.includes('Light'));
  const alpha: string = value.includes('THIN') ? 'cc' : 'f2';
  return isDark ? `#2b2b2b${alpha}` : `#ffffff${alpha}`;
}

/** One window as the player draws it: its size in vp and its wireframes. */
export interface Screen {
  width: number
  height: number
  wireframes: Wireframe[]
}

/**
 * The indexes of siblings in the order they are drawn: a higher zIndex comes later, and the tree's order
 * decides between equals. The system's own title bars and tab bars rely on it to stay over the content.
 */
function drawingOrder(siblings: InspectorNode[]): number[] {
  const zIndexes: number[] = siblings.map((s: InspectorNode) => Number(s.$attrs?.['zIndex'] ?? 0) || 0);
  return siblings.map((_s: InspectorNode, i: number) => i).sort((a: number, b: number) => zIndexes[a] - zIndexes[b]);
}

/**
 * Flattens the inspector tree into wireframes, parents before children (the
 * order they are drawn in). Invisible nodes and their subtrees are skipped.
 * `overlays` adds the ones the tree leaves out.
 */
export function buildScreen(treeJson: string, privacy: TextAndInputPrivacy, dark: boolean = false,
  overlays?: OverlayLayers): Screen {
  const root = JSON.parse(treeJson) as InspectorNode;
  const density = parseFloat(root.$resolution ?? '1') || 1;
  const out: Wireframe[] = [];
  const visit = (node: InspectorNode, bounds: Bounds | undefined, typedIn: boolean, path: string) => {
    const nodeId: number | undefined = nodeIdOf(node, path);
    const attrs = node.$attrs ?? {};
    const visibility = `${attrs['visibility'] ?? ''}`;
    const opacity = attrs['opacity'] === undefined ? 1 : Number(attrs['opacity']);
    if (visibility.includes('Hidden') || visibility.includes('None') || opacity === 0) {
      return;
    }
    const type = node.$type ?? '';
    const frame = parseRect(node.$rect, density);
    const found = frame ? clipOf(frame, bounds) : undefined;
    const clipsChildren: boolean = CLIPPING_TYPES.has(type) || `${attrs['clip'] ?? ''}` === 'true';
    if (found === null && clipsChildren) {
      // Scrolled out of its container, and it cuts off what it holds: nothing inside shows.
      return;
    }
    // Out of view but not clipping: it is not drawn, but a child may reach back into view.
    const offscreen: boolean = found === null;
    const clip: WireframeClip | undefined = found === null ? undefined : found;
    let childBounds: Bounds | undefined = bounds;
    if (frame && clipsChildren) {
      const own: Bounds = [frame[0], frame[1], frame[0] + frame[2], frame[1] + frame[3]];
      childBounds = bounds === undefined ? own : [Math.max(own[0], bounds[0]), Math.max(own[1], bounds[1]),
        Math.min(own[2], bounds[2]), Math.min(own[3], bounds[3])];
    }
    if (`${attrs['id'] ?? ''}`.startsWith(SESSION_REPLAY_HIDDEN)) {
      // Hidden by the app: a box where it is (when it says where), never anything from inside it.
      if (!offscreen && frame && frame[2] > 0 && frame[3] > 0 && nodeId !== undefined) {
        out.push({ id: nodeId * IDS_PER_NODE, type: 'placeholder', x: frame[0], y: frame[1], width: frame[2],
          height: frame[3], label: 'Hidden', clip });
      }
      return;
    }
    const before = out.length;
    // A control is drawn whole from its own state; its inner parts (a radio's tick image) are not.
    let drawsItself: boolean = false;
    if (!offscreen && frame && frame[2] > 0 && frame[3] > 0 && nodeId !== undefined) {
      const id = nodeId * IDS_PER_NODE;
      const background = toRgba(attrs['backgroundColor']) ?? gradientStart(attrs['linearGradient']) ??
        blurSurface(attrs['backgroundBlurStyle'], dark) ??
        (FILLED_SHAPES.has(type) ? toRgba(attrs['fill']) : type === 'Divider' ? toRgba(attrs['color']) : undefined);
      const borderWidth = toVp(attrs['borderWidth'], density);
      const borderColor = toRgba(attrs['borderColor']);
      const shapeStyle: ShapeStyle | undefined = background ? {
        backgroundColor: background,
        opacity: opacity,
        cornerRadius: type === 'Circle' || type === 'Ellipse' ? Math.min(frame[2], frame[3]) / 2 :
          toVp(type === 'Rect' ? `${attrs['radiusWidth'] ?? 0}px` : attrs['borderRadius'], density)
      } : undefined;
      const border: ShapeBorder | undefined =
        borderWidth > 0 && borderColor ? { color: borderColor, width: borderWidth } : undefined;

      const control: Wireframe[] | undefined = controlWireframes(type, attrs, frame, id, density);
      if (control !== undefined) {
        drawsItself = true;
        control.forEach((w: Wireframe) => out.push(w));
      } else if (IMAGE_TYPES.has(type)) {
        out.push({ id, type: 'placeholder', x: frame[0], y: frame[1], width: frame[2], height: frame[3], label: type === 'Web' ? 'WebView' : 'Image' });
      } else if (shapeStyle || border) {
        out.push({ id, type: 'shape', x: frame[0], y: frame[1], width: frame[2], height: frame[3], shapeStyle, border });
      }

      // A Button built with a label carries it as `label`; one built around its
      // own children has no label and its texts come from those children.
      const text = (TEXT_TYPES.has(type) || type === 'Marquee') && control === undefined ?
        textOf(type, attrs, privacy, typedIn) : undefined;
      if (text !== undefined) {
        out.push({
          id: id + 1,
          type: 'text',
          x: frame[0], y: frame[1], width: frame[2], height: frame[3],
          text,
          textStyle: {
            family: fontFamily(attrs['fontFamily'] as string),
            size: toVp(attrs['fontSize'], density) || 16,
            color: toRgba(attrs['fontColor']) ?? toRgba(attrs['color']) ?? '#000000ff'
          },
          textPosition: {
            padding: INPUT_TYPES.has(type) ? { 'left': 12, 'right': 12 } as Record<string, number> : {} as Record<string, number>,
            alignment: { 'horizontal': horizontalAlignment(attrs['textAlign'], type), 'vertical': 'center' } as Record<string, string>
          }
        });
      }
    }
    if (bounds !== undefined) {
      // Each part of a control is clipped on its own: a slider's thin track may show where its box is cut.
      for (let i = out.length - 1; i >= before; i--) {
        const w: Wireframe = out[i];
        const own: WireframeClip | undefined | null = clipOf([w.x, w.y, w.width, w.height], bounds);
        if (own === null) {
          out.splice(i, 1);
        } else {
          w.clip = own;
        }
      }
    }
    if (drawsItself || type === 'Marquee') {
      return;
    }
    let children: InspectorNode[] = node.$children ?? [];
    if (type === 'Text') {
      // A Text's content already holds its spans' texts, and its spans carry no place of their own.
      children = children.filter((c: InspectorNode) => c.$type !== 'Span');
    } else if (type === 'ListItemGroup') {
      // A sticky header (or footer) stays over the items scrolling under it.
      children = children.filter((c: InspectorNode) => c.$type === 'ListItem')
        .concat(children.filter((c: InspectorNode) => c.$type !== 'ListItem'));
    }
    const base: string = node.$ID !== undefined && node.$ID >= 0 ? `${node.$ID}` : path;
    drawingOrder(children).forEach((i: number) => {
      visit(children[i], childBounds, typedIn || type === 'RichEditor', `${base}/${i}`);
    });
  };
  const width: number = Math.round(parseFloat(root.width ?? '0') / density);
  const height: number = Math.round(parseFloat(root.height ?? '0') / density);
  // The window clips everything: what lies wholly outside it (the other pages
  // of a swiper, content below an unscrolled column) is not on screen.
  const windowBounds: Bounds | undefined = width > 0 && height > 0 ? [0, 0, width, height] : undefined;
  if (dark && windowBounds !== undefined) {
    out.push(box(WINDOW_ID, 0, 0, width, height, DARK_WINDOW, 0));
  }
  const tops: InspectorNode[] = root.$children ?? [];
  tops.forEach((child: InspectorNode, i: number) => {
    const start: number = out.length;
    visit(child, windowBounds, false, `/${i}`);
    if (overlays !== undefined && i === tops.length - 1 && child.$ID !== undefined) {
      const top: Wireframe[] = out.splice(start);
      const covered: Wireframe[] = overlays.below(child.$ID, top, `${width}x${height}`);
      // A node the app moved out of a covered overlay is drawn where it is now, once.
      const drawn: Set<number> = new Set([...out, ...top].map((w: Wireframe) => w.id));
      out.push(...covered.filter((w: Wireframe) => !drawn.has(w.id)), ...top);
    }
  });
  return {
    width,
    height,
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
