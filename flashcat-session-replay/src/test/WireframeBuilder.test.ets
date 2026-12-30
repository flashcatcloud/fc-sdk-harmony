import { describe, expect, it, Level, Size, TestType } from '@ohos/hypium';
import {
  SESSION_REPLAY_HIDDEN,
  buildScreen, diffWireframes, INSPECTOR_FILTERS, InspectorNode, Screen, TextAndInputPrivacy, toRgba, toVp, Wireframe,
  WireframeMutations
} from '../main/ets/internal/WireframeBuilder';

// A trimmed inspector tree as UIContext.getFilteredInspectorTree returns it
// (density 3.5: physical pixels, vp = px / 3.5).
const TREE: string = JSON.stringify({
  '$type': 'root', 'width': '1320.000000', 'height': '2856.000000', '$resolution': '3.500000',
  '$children': [{
    '$type': 'Column', '$ID': 10, '$rect': '[0.00, 0.00],[1320.00,2856.00]',
    '$attrs': { 'backgroundColor': '#FFFAFAFA', 'opacity': 1, 'visibility': 'Visibility.Visible' },
    '$children': [
      {
        '$type': 'Text', '$ID': 11, '$rect': '[56.00, 140.00],[1264.00,210.00]',
        '$attrs': { 'content': 'Order #1001', 'fontColor': '#FF111111', 'fontSize': '20.00fp',
          'fontFamily': 'HarmonyOS Sans', 'backgroundColor': '#00000000', 'textAlign': 'TextAlign.Start' }
      },
      {
        '$type': 'Button', '$ID': 12, '$rect': '[56.00, 280.00],[1264.00,420.00]',
        '$attrs': { 'label': 'Tap me', 'fontColor': '#FFFFFFFF', 'fontSize': '16.00fp',
          'backgroundColor': '#FF0A59F7', 'borderRadius': { 'topLeft': '70.00px' } }
      },
      {
        '$type': 'TextInput', '$ID': 13, '$rect': '[56.00, 490.00],[1264.00,630.00]',
        '$attrs': { 'text': 'hunter2', 'placeholder': 'Password', 'type': 'InputType.Password',
          'backgroundColor': '#0C000000' }
      },
      {
        '$type': 'Row', '$ID': 14, '$rect': '[56.00, 700.00],[1264.00,980.00]',
        '$attrs': { 'backgroundColor': '#FF2563EB', 'visibility': 'Visibility.Hidden' },
        '$children': [{ '$type': 'Text', '$ID': 15, '$rect': '[60.00, 710.00],[900.00,770.00]',
          '$attrs': { 'content': 'hidden with its parent' } }]
      },
      {
        '$type': 'Image', '$ID': 16, '$rect': '[56.00, 1050.00],[224.00,1218.00]', '$attrs': {}
      }
    ]
  }]
});

// A Scroll (y 100..300 vp at density 1) with one child half hidden above it and one entirely below it.
const SCROLLED: string = JSON.stringify({
  '$type': 'root', 'width': '400', 'height': '800', '$resolution': '1',
  '$children': [{
    '$type': 'Scroll', '$ID': 1, '$rect': '[0.00, 100.00],[400.00,300.00]', '$attrs': {},
    '$children': [
      { '$type': 'Row', '$ID': 2, '$rect': '[0.00, 50.00],[400.00,150.00]', '$attrs': { 'backgroundColor': '#FF2563EB' } },
      { '$type': 'Row', '$ID': 3, '$rect': '[0.00, 320.00],[400.00,420.00]', '$attrs': { 'backgroundColor': '#FF16A34A' } }
    ]
  }]
});

// Nodes ArkUI builds inside a component (here a swiper's two indicator dots and
// the mark inside one) all carry the id -1.
const INTERNAL_NODES: string = JSON.stringify({
  '$type': 'root', 'width': '400', 'height': '800', '$resolution': '1',
  '$children': [{
    '$type': 'Swiper', '$ID': 20, '$rect': '[0.00, 0.00],[400.00,200.00]', '$attrs': {},
    '$children': [
      { '$type': 'Row', '$ID': 21, '$rect': '[0.00, 0.00],[400.00,200.00]', '$attrs': { 'backgroundColor': '#FF2563EB' } },
      {
        '$type': 'Column', '$ID': -1, '$rect': '[150.00, 180.00],[160.00,190.00]', '$attrs': { 'backgroundColor': '#FFFFFFFF' },
        '$children': [{ '$type': 'Row', '$ID': -1, '$rect': '[152.00, 182.00],[158.00,188.00]', '$attrs': { 'backgroundColor': '#FF000000' } }]
      },
      { '$type': 'Column', '$ID': -1, '$rect': '[170.00, 180.00],[180.00,190.00]', '$attrs': { 'backgroundColor': '#FFFFFFFF' } }
    ]
  }]
});

function byId(screen: Screen, id: number): Wireframe | undefined {
  return screen.wireframes.find((w: Wireframe) => w.id === id);
}

function shape(id: number, color: string): Wireframe {
  return { id: id, type: 'shape', x: 0, y: id, width: 10, height: 10, shapeStyle: { backgroundColor: color } };
}

function screenOf(treeJson: string, privacy: TextAndInputPrivacy, dark: boolean = false): Screen {
  return buildScreen(JSON.parse(treeJson) as InspectorNode, privacy, dark);
}

export default function wireframeBuilderTests(): void {
  describe('WireframeBuilder', (): void => {
    it('convertsColorsAndUnits', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      expect(toRgba('#FF2563EB')).assertEqual('#2563ebff');
      expect(toRgba('#0C000000')).assertEqual('#0000000c');
      expect(toRgba('#00000000')).assertUndefined();
      expect(toVp('12.00vp', 3.5)).assertEqual(12);
      expect(toVp('70.00px', 3.5)).assertEqual(20);
    });

    it('buildsScreenInVp', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const screen: Screen = screenOf(TREE, TextAndInputPrivacy.MASK_SENSITIVE_INPUTS);
      expect(screen.width).assertEqual(377);
      expect(screen.height).assertEqual(816);
      const background: Wireframe | undefined = byId(screen, 40);
      expect(background?.type).assertEqual('shape');
      expect(background?.shapeStyle?.backgroundColor).assertEqual('#fafafaff');
      const title: Wireframe | undefined = byId(screen, 45);
      expect(title?.text).assertEqual('Order #1001');
      expect(title?.x).assertEqual(16);
      expect(title?.y).assertEqual(40);
      expect(title?.textStyle?.family).assertEqual('HarmonyOS Sans, sans-serif');
    });

    it('drawsButtonLabels', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const screen: Screen = screenOf(TREE, TextAndInputPrivacy.MASK_SENSITIVE_INPUTS);
      expect(byId(screen, 48)?.shapeStyle?.cornerRadius).assertEqual(20);
      const label: Wireframe | undefined = byId(screen, 49);
      expect(label?.text).assertEqual('Tap me');
      expect(label?.textPosition?.alignment?.['horizontal']).assertEqual('center');
    });

    it('masksPasswordsAndSkipsHiddenSubtrees', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const screen: Screen = screenOf(TREE, TextAndInputPrivacy.MASK_SENSITIVE_INPUTS);
      expect(byId(screen, 53)?.text).assertEqual('***');
      expect(byId(screen, 56)).assertUndefined();
      expect(byId(screen, 60)).assertUndefined();
      expect(byId(screen, 64)?.type).assertEqual('placeholder');
    });

    it('masksAllTextWhenAsked', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const screen: Screen = screenOf(TREE, TextAndInputPrivacy.MASK_ALL);
      expect(byId(screen, 45)?.text).assertEqual('xxxxx xxxxx');
      expect(byId(screen, 49)?.text).assertEqual('xxx xx');
    });

    it('clipsToScrollContainers', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const screen: Screen = screenOf(SCROLLED, TextAndInputPrivacy.MASK_ALL);
      const partly: Wireframe | undefined = byId(screen, 8);
      expect(partly?.clip?.top).assertEqual(50);
      expect(partly?.clip?.bottom).assertEqual(0);
      expect(byId(screen, 12)).assertUndefined();
      // The Scroll itself is not clipped; outside any clipping container nothing carries a clip.
      expect(byId(screen, 4)?.clip).assertUndefined();
      expect(byId(screenOf(TREE, TextAndInputPrivacy.MASK_ALL), 45)?.clip).assertUndefined();
    });

    it('diffsScreens', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const before: Wireframe[] = [shape(1, '#aa'), shape(2, '#bb'), shape(3, '#cc')];
      expect(diffWireframes(before, before)).assertUndefined();
      // 2 changes colour, 3 goes, 4 comes after 1.
      const after: Wireframe[] = [shape(1, '#aa'), shape(4, '#dd'), shape(2, '#ee')];
      const m: WireframeMutations | undefined = diffWireframes(before, after);
      expect(m?.removes.length).assertEqual(1);
      expect(m?.removes[0]['id']).assertEqual(3);
      expect(m?.adds.length).assertEqual(1);
      expect(m?.adds[0]['previousId']).assertEqual(1);
      expect(m?.updates.length).assertEqual(1);
      expect(m?.updates[0]['id']).assertEqual(2);
      // Only what changed, plus the id and type.
      expect(Object.keys(m?.updates[0] ?? {}).sort().join(',')).assertEqual('id,shapeStyle,type');
    });

    it('readdsWireframesThatChangedOrder', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const before: Wireframe[] = [shape(1, '#aa'), shape(2, '#bb')];
      const m: WireframeMutations | undefined = diffWireframes(before, [shape(2, '#bb'), shape(1, '#aa')]);
      expect(m?.removes.length).assertEqual(1);
      expect(m?.adds.length).assertEqual(1);
      expect(m?.adds[0]['previousId']).assertEqual(2);
    });

    it('updatesOnlyTheFieldsThatChanged', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const text: Wireframe = {
        id: 5, type: 'text', x: 0, y: 100, width: 50, height: 20, text: 'a',
        textStyle: { family: 'sans-serif', size: 14, color: '#000000ff' }
      };
      const scrolled: Wireframe = {
        id: 5, type: 'text', x: 0, y: 60, width: 50, height: 20, text: 'b',
        textStyle: { family: 'sans-serif', size: 14, color: '#000000ff' }
      };
      const m: WireframeMutations | undefined = diffWireframes([text], [scrolled]);
      expect(m?.adds.length).assertEqual(0);
      expect(JSON.stringify(m?.updates)).assertEqual('[{"id":5,"type":"text","y":60,"text":"b"}]');
    });

    it('readdsAWireframeThatLostAField', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const bordered: Wireframe = { id: 1, type: 'shape', x: 0, y: 0, width: 10, height: 10, border: { color: '#000000ff', width: 1 } };
      const plain: Wireframe = { id: 1, type: 'shape', x: 0, y: 0, width: 10, height: 10, shapeStyle: { backgroundColor: '#ffffffff' } };
      const m: WireframeMutations | undefined = diffWireframes([bordered, shape(2, '#bb')], [plain, shape(2, '#bb')]);
      expect(m?.removes[0]['id']).assertEqual(1);
      expect(m?.adds.length).assertEqual(1);
      expect(m?.adds[0]['previousId']).assertUndefined();
      expect(m?.updates.length).assertEqual(0);
    });

    it('drawsControlsFromTheirState', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      // Attributes as the inspector reports them (density 3.25).
      const tree: string = JSON.stringify({
        '$resolution': '3.250000', 'width': '1320.000000', 'height': '2856.000000', '$children': [{
          '$type': 'Column', '$ID': 1, '$rect': '[0.00, 0.00],[1320.00,2856.00]', '$attrs': {}, '$children': [
            { '$type': 'Toggle', '$ID': 2, '$rect': '[195.00, 650.00],[325.00,715.00]', '$attrs': {
              'type': 'ToggleType.Switch', 'isOn': 'true', 'selectedColor': '#FF0A59F7', 'switchPointColor': '#FFFFFFFF',
              'pointRadius': '8.00vp', 'unselectedColor': '#FF000000' } },
            { '$type': 'Toggle', '$ID': 3, '$rect': '[195.00, 780.00],[325.00,845.00]', '$attrs': {
              'type': 'ToggleType.Switch', 'isOn': 'false', 'pointRadius': '8.00vp', 'unselectedColor': '#FF000000' } },
            { '$type': 'Checkbox', '$ID': 4, '$rect': '[0.00, 0.00],[65.00,65.00]', '$attrs': {
              'select': 'true', 'selectedColor': '#FF0A59F7', 'shape': '0' } },
            { '$type': 'Radio', '$ID': 5, '$rect': '[0.00, 130.00],[65.00,195.00]', '$attrs': { 'checked': 'false',
              'radioStyle': '{"checkedBackgroundColor":"#FF0A59F7","uncheckedBorderColor":"#66000000","indicatorColor":"#FFFFFFFF"}' },
              '$children': [{ '$type': 'Image', '$ID': 9, '$rect': '[10.00, 140.00],[55.00,185.00]', '$attrs': {} }] },
            { '$type': 'Slider', '$ID': 6, '$rect': '[0.00, 260.00],[650.00,390.00]', '$attrs': {
              'constructor': { 'value': '25.000000', 'min': '0.000000', 'max': '100.000000' }, 'trackThickness': '4.00vp',
              'blockSize': { 'width': '16.00vp', 'height': '16.00vp' }, 'trackColor': '#19000000',
              'selectedColor': '#FF0A59F7', 'blockColor': '#FFFFFFFF' } },
            { '$type': 'Progress', '$ID': 7, '$rect': '[0.00, 455.00],[650.00,468.00]', '$attrs': {
              'type': 'ProgressStyle.Linear', 'value': '50.000000', 'total': '100.000000', 'color': '#FF007DFF',
              'backgroundColor': '#19000000' } },
            { '$type': 'Column', '$ID': 8, '$rect': '[0.00, 1300.00],[1300.00,1950.00]', '$attrs': {
              'backgroundColor': '#00FFFFFF', 'borderRadius': '32.00vp', 'backgroundBlurStyle': {
                'value': 'BlurStyle.COMPONENT_ULTRA_THICK', 'options': { 'colorMode': 'ThemeColorMode.System' } } } }
          ]
        }]
      });
      const screen: Screen = screenOf(tree, TextAndInputPrivacy.MASK_ALL);
      // Switch on: blue track, white thumb at the right end.
      expect(byId(screen, 8)?.shapeStyle?.backgroundColor).assertEqual('#0a59f7ff');
      expect(byId(screen, 10)?.x).assertEqual(82);
      expect(byId(screen, 10)?.width).assertEqual(16);
      // Switch off (no colour set): the light grey track, thumb at the left end.
      expect(byId(screen, 12)?.shapeStyle?.backgroundColor).assertEqual('#0000001a');
      expect(byId(screen, 14)?.x).assertEqual(62);
      // Checked box: filled, with a tick that is never masked.
      expect(byId(screen, 16)?.shapeStyle?.backgroundColor).assertEqual('#0a59f7ff');
      expect(byId(screen, 17)?.text).assertEqual('\u2713');
      // Unchecked radio: a ring.
      expect(byId(screen, 20)?.border?.color).assertEqual('#00000066');
      expect(byId(screen, 20)?.shapeStyle?.backgroundColor).assertUndefined();
      // Its inner tick image is part of the control, not an image of the app.
      expect(byId(screen, 36)).assertUndefined();
      // Slider at a quarter: track, filled part, thumb.
      expect(byId(screen, 24)?.width).assertEqual(184);
      expect(byId(screen, 26)?.width).assertEqual(46);
      expect(byId(screen, 27)?.x).assertEqual(46);
      // Progress at half.
      expect(byId(screen, 30)?.width).assertEqual(100);
      // A blurred dialog surface is drawn nearly opaque; dark mode draws it dark.
      expect(byId(screen, 32)?.shapeStyle?.backgroundColor).assertEqual('#fffffff2');
      expect(byId(screen, 32)?.shapeStyle?.cornerRadius).assertEqual(32);
      expect(byId(screenOf(tree, TextAndInputPrivacy.MASK_ALL, true), 32)?.shapeStyle?.backgroundColor).assertEqual('#2b2b2bf2');
    });

    it('hidesWhatTheAppMarksHidden', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const tree: string = JSON.stringify({
        '$resolution': '2.000000', 'width': '800.000000', 'height': '1600.000000', '$children': [{
          '$type': 'Column', '$ID': 1, '$rect': '[0.00, 0.00],[800.00,1600.00]', '$attrs': {}, '$children': [
            { '$type': 'Row', '$ID': 2, '$rect': '[0.00, 100.00],[800.00,200.00]',
              '$attrs': { 'id': `${SESSION_REPLAY_HIDDEN}-card-0`, 'backgroundColor': '#FFFFFFFF' },
              '$children': [{ '$type': 'Text', '$ID': 3, '$rect': '[0.00, 100.00],[800.00,200.00]',
                '$attrs': { 'content': '6222 0000 1111 2222' } }] },
            { '$type': 'TextInput', '$ID': 4, '$rect': '[0.00, 300.00],[800.00,400.00]',
              '$attrs': { 'text': '123456', 'type': 'InputType.NUMBER_PASSWORD' } },
            { '$type': 'SymbolGlyph', '$ID': 5, '$rect': '[0.00, 500.00],[48.00,548.00]', '$attrs': { 'content': '\uf0001' } },
            { '$type': 'Text', '$ID': 6, '$rect': '[0.00, 600.00],[800.00,700.00]', '$attrs': { 'id': 'card-title', 'content': 'Card' } }
          ]
        }]
      });
      const screen: Screen = screenOf(tree, TextAndInputPrivacy.MASK_SENSITIVE_INPUTS);
      expect(byId(screen, 8)?.type).assertEqual('placeholder');
      expect(byId(screen, 8)?.label).assertEqual('Hidden');
      expect(byId(screen, 8)?.y).assertEqual(50);
      // Nothing from inside it: not its background, not its text.
      expect(byId(screen, 13)).assertUndefined();
      expect(JSON.stringify(screen.wireframes).includes('6222')).assertFalse();
      // A numeric password is a password.
      expect(byId(screen, 17)?.text).assertEqual('***');
      // An icon glyph is an image, not text.
      expect(byId(screen, 20)?.type).assertEqual('placeholder');
      expect(byId(screen, 21)).assertUndefined();
      // Other ids change nothing.
      expect(byId(screen, 25)?.text).assertEqual('Card');
    });

    it('readsWhatWasTypedIntoASearch', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const tree: string = JSON.stringify({
        '$type': 'root', 'width': '400', 'height': '800', '$resolution': '1', '$children': [{
          '$type': 'Column', '$ID': 1, '$rect': '[0.00, 0.00],[400.00,800.00]', '$attrs': {}, '$children': [
            { '$type': 'Search', '$ID': 2, '$rect': '[0.00, 100.00],[400.00,140.00]',
              '$attrs': { 'value': 'shoes', 'placeholder': 'Search', 'type': 'SearchType.NORMAL' } },
            { '$type': 'Search', '$ID': 3, '$rect': '[0.00, 200.00],[400.00,240.00]',
              '$attrs': { 'value': '', 'placeholder': 'Search', 'type': 'SearchType.NORMAL' } }
          ]
        }]
      });
      const texts = (privacy: TextAndInputPrivacy): string[] => screenOf(tree, privacy).wireframes
        .filter((w: Wireframe) => w.text !== undefined).map((w: Wireframe) => w.text as string);
      expect(texts(TextAndInputPrivacy.MASK_SENSITIVE_INPUTS).join('|')).assertEqual('shoes|Search');
      expect(texts(TextAndInputPrivacy.MASK_ALL_INPUTS).join('|')).assertEqual('***|Search');
    });

    it('leavesOutWhatIsOutsideTheWindowAndHidesWithoutAFrame', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const tree: string = JSON.stringify({
        '$type': 'root', 'width': '400', 'height': '800', '$resolution': '1', '$children': [{
          '$type': 'Column', '$ID': 1, '$rect': '[0.00, 0.00],[400.00,2000.00]', '$attrs': {}, '$children': [
            { '$type': 'Row', '$ID': 2, '$rect': '[0.00, 700.00],[400.00,900.00]', '$attrs': { 'backgroundColor': '#FF2563EB' } },
            { '$type': 'Row', '$ID': 3, '$rect': '[0.00, 1200.00],[400.00,1300.00]', '$attrs': { 'backgroundColor': '#FF16A34A' } },
            { '$type': 'Row', '$ID': 4, '$attrs': { 'id': SESSION_REPLAY_HIDDEN }, '$children': [
              { '$type': 'Text', '$ID': 5, '$rect': '[0.00, 10.00],[400.00,50.00]', '$attrs': { 'content': 'secret' } }] }
          ]
        }]
      });
      const screen: Screen = screenOf(tree, TextAndInputPrivacy.MASK_SENSITIVE_INPUTS);
      // Half below the window: clipped; wholly below: gone.
      expect(byId(screen, 8)?.clip?.bottom).assertEqual(100);
      expect(byId(screen, 12)).assertUndefined();
      // Hidden with no frame of its own: still nothing from inside it.
      expect(JSON.stringify(screen.wireframes).includes('secret')).assertFalse();
    });

    it('readsPerEdgeBordersAndMasksRichEditorsAndClipsControlParts', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const tree: string = JSON.stringify({
        '$type': 'root', 'width': '400', 'height': '800', '$resolution': '1', '$children': [
          { '$type': 'Row', '$ID': 1, '$rect': '[0.00, 0.00],[400.00,40.00]', '$attrs': {
            'backgroundColor': '#FFFFFFFF', 'borderWidth': { 'top': '2.00vp', 'left': '2.00vp' },
            'borderColor': { 'top': '#FFFF0000', 'left': '#FFFF0000' } } },
          { '$type': 'RichEditor', '$ID': 2, '$rect': '[0.00, 40.00],[400.00,100.00]', '$attrs': {}, '$children': [
            { '$type': 'Span', '$ID': 3, '$rect': '[0.00, 40.00],[200.00,100.00]', '$attrs': { 'content': 'typed by me' } }] },
          { '$type': 'Scroll', '$ID': 4, '$rect': '[0.00, 190.00],[400.00,400.00]', '$attrs': {}, '$children': [
            { '$type': 'Slider', '$ID': 5, '$rect': '[0.00, 180.00],[400.00,220.00]', '$attrs': { 'value': '50', 'min': '0', 'max': '100' } }] }
        ]
      });
      const screen: Screen = screenOf(tree, TextAndInputPrivacy.MASK_ALL_INPUTS);
      expect(byId(screen, 4)?.border?.color).assertEqual('#ff0000ff');
      expect(byId(screen, 4)?.border?.width).assertEqual(2);
      expect(byId(screen, 13)?.text).assertEqual('***');
      // The slider box is cut 10 vp at the top; its 4 vp track lower down shows whole.
      const track: Wireframe | undefined = byId(screen, 20);
      expect(track !== undefined).assertTrue();
      expect(track?.clip).assertUndefined();
    });

    it('keepsAChildThatReachesBackIntoView', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const tree: string = JSON.stringify({
        '$type': 'root', 'width': '400', 'height': '800', '$resolution': '1', '$children': [{
          '$type': 'Stack', '$ID': 1, '$rect': '[0.00, -300.00],[400.00,-100.00]', '$attrs': { 'backgroundColor': '#FF000000' },
          '$children': [{ '$type': 'Row', '$ID': 2, '$rect': '[0.00, 100.00],[400.00,200.00]', '$attrs': { 'backgroundColor': '#FF2563EB' } }]
        }]
      });
      const screen: Screen = screenOf(tree, TextAndInputPrivacy.MASK_ALL);
      expect(byId(screen, 4)).assertUndefined();
      expect(byId(screen, 8)?.shapeStyle?.backgroundColor).assertEqual('#2563ebff');
    });
    it('drawsComponentsWithoutTheirOwnTextOrBackground', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const tree: string = JSON.stringify({
        '$type': 'root', 'width': '400', 'height': '800', '$resolution': '1', '$children': [
          { '$type': 'Text', '$ID': 1, '$rect': '[0.00, 0.00],[400.00,20.00]', '$attrs': { 'content': 'plain blue' }, '$children': [
            { '$type': 'Span', '$ID': 2, '$rect': '[0.00, 0.00],[400.00,20.00]', '$attrs': { 'content': 'plain ' } },
            { '$type': 'Span', '$ID': 3, '$rect': '[0.00, 0.00],[400.00,20.00]', '$attrs': { 'content': 'blue' } }] },
          { '$type': 'Hyperlink', '$ID': 4, '$rect': '[0.00, 20.00],[400.00,40.00]', '$attrs': { 'content': 'a link', 'color': '#FF0A59F7' } },
          { '$type': 'Select', '$ID': 5, '$rect': '[0.00, 40.00],[400.00,60.00]', '$attrs': { 'value': 'Option two' } },
          { '$type': 'BarItem', '$ID': 6, '$rect': '[0.00, 60.00],[400.00,80.00]', '$attrs': { 'label': 'Tool A' } },
          { '$type': 'Marquee', '$ID': 7, '$rect': '[0.00, 80.00],[400.00,100.00]', '$attrs': { 'src': 'news' }, '$children': [
            { '$type': 'Text', '$ID': 8, '$rect': '[-300.00, 80.00],[100.00,100.00]', '$attrs': { 'content': 'news' } }] },
          { '$type': 'Circle', '$ID': 9, '$rect': '[0.00, 100.00],[40.00,140.00]', '$attrs': { 'fill': '#FFFF0000' } },
          { '$type': 'Rect', '$ID': 10, '$rect': '[0.00, 140.00],[60.00,170.00]', '$attrs': { 'fill': '#FF0000FF', 'radiusWidth': 8 } },
          { '$type': 'Divider', '$ID': 11, '$rect': '[0.00, 170.00],[400.00,172.00]', '$attrs': { 'color': '#FF9E9E9E' } },
          { '$type': 'QRCode', '$ID': 12, '$rect': '[0.00, 180.00],[64.00,244.00]', '$attrs': { 'value': 'secret link' } },
          { '$type': 'Row', '$ID': 13, '$rect': '[0.00, 250.00],[400.00,290.00]', '$attrs': {
            'linearGradient': { 'angle': '90.00px', 'colors': [['#FFFF0000', '0.000000'], ['#FF0000FF', '1.000000']] } } }
        ]
      });
      const screen: Screen = screenOf(tree, TextAndInputPrivacy.MASK_SENSITIVE_INPUTS);
      // The spans are in the text once, not again on top of it.
      expect(byId(screen, 1 * 4 + 1)?.text).assertEqual('plain blue');
      expect(byId(screen, 2 * 4 + 1)).assertUndefined();
      expect(byId(screen, 3 * 4 + 1)).assertUndefined();
      expect(byId(screen, 4 * 4 + 1)?.text).assertEqual('a link');
      expect(byId(screen, 4 * 4 + 1)?.textStyle?.color).assertEqual('#0a59f7ff');
      expect(byId(screen, 5 * 4 + 1)?.text).assertEqual('Option two');
      expect(byId(screen, 6 * 4 + 1)?.text).assertEqual('Tool A');
      // A marquee shows its text in its own frame, not the scrolling copy.
      expect(byId(screen, 7 * 4 + 1)?.text).assertEqual('news');
      expect(byId(screen, 8 * 4 + 1)).assertUndefined();
      expect(byId(screen, 9 * 4)?.shapeStyle?.backgroundColor).assertEqual('#ff0000ff');
      expect(byId(screen, 9 * 4)?.shapeStyle?.cornerRadius).assertEqual(20);
      expect(byId(screen, 10 * 4)?.shapeStyle?.cornerRadius).assertEqual(8);
      expect(byId(screen, 11 * 4)?.shapeStyle?.backgroundColor).assertEqual('#9e9e9eff');
      expect(byId(screen, 12 * 4)?.type).assertEqual('placeholder');
      expect(byId(screen, 13 * 4)?.shapeStyle?.backgroundColor).assertEqual('#ff0000ff');
      // The recorder asks the inspector only for INSPECTOR_FILTERS: what is read here must be in it.
      ['zIndex', 'src', 'fill', 'radiusWidth', 'linearGradient', 'value', 'label', 'color', 'constructor'].forEach((k: string) => {
        expect(INSPECTOR_FILTERS.includes(k)).assertTrue();
      });
      const masked: Screen = screenOf(tree, TextAndInputPrivacy.MASK_ALL);
      expect(byId(masked, 5 * 4 + 1)?.text).assertEqual('xxxxxx xxx');
      expect(byId(masked, 7 * 4 + 1)?.text).assertEqual('xxxx');
    });

    it('keepsStickyHeadersOnTopAndDrawsVerticalSlidersAndDarkWindows', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const tree: string = JSON.stringify({
        '$type': 'root', 'width': '400', 'height': '800', '$resolution': '1', '$children': [
          { '$type': 'ListItemGroup', '$ID': 1, '$rect': '[0.00, 0.00],[400.00,400.00]', '$attrs': {}, '$children': [
            { '$type': 'Text', '$ID': 2, '$rect': '[0.00, 0.00],[400.00,40.00]', '$attrs': { 'content': 'Group 1', 'backgroundColor': '#FFBBDEFB' } },
            { '$type': 'ListItem', '$ID': 3, '$rect': '[0.00, -10.00],[400.00,40.00]', '$attrs': { 'backgroundColor': '#FFF5F5F5' } }] },
          { '$type': 'Slider', '$ID': 4, '$rect': '[0.00, 400.00],[40.00,500.00]', '$attrs': {
            'constructor': { 'value': '25', 'min': '0', 'max': '100', 'direction': 'Axis.Vertical' }, 'trackThickness': '4.00vp' } }
        ]
      });
      const screen: Screen = screenOf(tree, TextAndInputPrivacy.MASK_SENSITIVE_INPUTS, true);
      const ids: number[] = screen.wireframes.map((w: Wireframe) => w.id);
      // The window first, the header after the item it stays over.
      expect(ids[0]).assertEqual(2147483647);
      expect(screen.wireframes[0].shapeStyle?.backgroundColor).assertEqual('#000000ff');
      expect(ids.indexOf(2 * 4) > ids.indexOf(3 * 4)).assertTrue();
      // Upright track, filled a quarter of the way down.
      const track: Wireframe | undefined = byId(screen, 4 * 4);
      expect(track?.width).assertEqual(4);
      expect(track?.height).assertEqual(84);
      expect(byId(screen, 4 * 4 + 2)?.height).assertEqual(21);
      expect(screenOf(tree, TextAndInputPrivacy.MASK_SENSITIVE_INPUTS).wireframes[0].id).assertEqual(3 * 4);
    });
    it('drawsSiblingsInZIndexOrder', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const text = (content: string, zIndex?: number): Record<string, Object> => {
        const attrs: Record<string, Object> = { 'content': content };
        if (zIndex !== undefined) {
          attrs['zIndex'] = zIndex;
        }
        return { '$type': 'Text', '$ID': -1, '$rect': '[0.00, 0.00],[400.00,100.00]', '$attrs': attrs };
      };
      const texts = (children: Record<string, Object>[]): Wireframe[] => screenOf(JSON.stringify({
        '$type': 'root', 'width': '1000.0', 'height': '2000.0', '$resolution': '1.0',
        '$children': [{ '$type': 'Stack', '$ID': 1, '$rect': '[0.00, 0.00],[1000.00,2000.00]', '$children': children }]
      }), TextAndInputPrivacy.MASK_SENSITIVE_INPUTS).wireframes;
      const drawn: Wireframe[] = texts([text('title', 2), text('content', 0), text('more content'), text('below', -1)]);
      expect(drawn.map((w: Wireframe) => w.text).join(',')).assertEqual('below,content,more content,title');
      // Raising a node changes the order, not which node is which.
      const raised: Wireframe[] = texts([text('title', 2), text('content', 3), text('more content'), text('below', -1)]);
      expect(raised.map((w: Wireframe) => w.text).join(',')).assertEqual('below,more content,title,content');
      const idOf = (list: Wireframe[], content: string): number | undefined =>
        list.find((w: Wireframe) => w.text === content)?.id;
      expect(idOf(raised, 'content')).assertEqual(idOf(drawn, 'content'));
    });

    it('numbersNodesWithoutIdsApart', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const first: Screen = screenOf(INTERNAL_NODES, TextAndInputPrivacy.MASK_ALL);
      const ids: number[] = first.wireframes.map((w: Wireframe) => w.id);
      expect(ids.length).assertEqual(4);
      expect(new Set<number>(ids).size).assertEqual(ids.length);
      expect(ids.filter((id: number) => id < 0).length).assertEqual(3);
      // The same tree numbers them the same way again, so later snapshots diff against this one.
      const again: Screen = screenOf(INTERNAL_NODES, TextAndInputPrivacy.MASK_ALL);
      expect(JSON.stringify(again.wireframes.map((w: Wireframe) => w.id))).assertEqual(JSON.stringify(ids));
    });
  });
}
