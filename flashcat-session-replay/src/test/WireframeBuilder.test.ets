import { describe, expect, it, Level, Size, TestType } from '@ohos/hypium';
import {
  buildScreen, diffWireframes, Screen, TextAndInputPrivacy, toRgba, toVp, Wireframe, WireframeMutations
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

function byId(screen: Screen, id: number): Wireframe | undefined {
  return screen.wireframes.find((w: Wireframe) => w.id === id);
}

function shape(id: number, color: string): Wireframe {
  return { id: id, type: 'shape', x: 0, y: id, width: 10, height: 10, shapeStyle: { backgroundColor: color } };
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
      const screen: Screen = buildScreen(TREE, TextAndInputPrivacy.MASK_SENSITIVE_INPUTS);
      expect(screen.width).assertEqual(377);
      expect(screen.height).assertEqual(816);
      const background: Wireframe | undefined = byId(screen, 20);
      expect(background?.type).assertEqual('shape');
      expect(background?.shapeStyle?.backgroundColor).assertEqual('#fafafaff');
      const title: Wireframe | undefined = byId(screen, 23);
      expect(title?.text).assertEqual('Order #1001');
      expect(title?.x).assertEqual(16);
      expect(title?.y).assertEqual(40);
      expect(title?.textStyle?.family).assertEqual('HarmonyOS Sans, sans-serif');
    });

    it('drawsButtonLabels', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const screen: Screen = buildScreen(TREE, TextAndInputPrivacy.MASK_SENSITIVE_INPUTS);
      expect(byId(screen, 24)?.shapeStyle?.cornerRadius).assertEqual(20);
      const label: Wireframe | undefined = byId(screen, 25);
      expect(label?.text).assertEqual('Tap me');
      expect(label?.textPosition?.alignment?.['horizontal']).assertEqual('center');
    });

    it('masksPasswordsAndSkipsHiddenSubtrees', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const screen: Screen = buildScreen(TREE, TextAndInputPrivacy.MASK_SENSITIVE_INPUTS);
      expect(byId(screen, 27)?.text).assertEqual('***');
      expect(byId(screen, 28)).assertUndefined();
      expect(byId(screen, 30)).assertUndefined();
      expect(byId(screen, 32)?.type).assertEqual('placeholder');
    });

    it('masksAllTextWhenAsked', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const screen: Screen = buildScreen(TREE, TextAndInputPrivacy.MASK_ALL);
      expect(byId(screen, 23)?.text).assertEqual('xxxxx xxxxx');
      expect(byId(screen, 25)?.text).assertEqual('xxx xx');
    });

    it('clipsToScrollContainers', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const screen: Screen = buildScreen(SCROLLED, TextAndInputPrivacy.MASK_ALL);
      const partly: Wireframe | undefined = byId(screen, 4);
      expect(partly?.clip?.top).assertEqual(50);
      expect(partly?.clip?.bottom).assertEqual(0);
      expect(byId(screen, 6)).assertUndefined();
      // The Scroll itself is not clipped; outside any clipping container nothing carries a clip.
      expect(byId(screen, 2)?.clip).assertUndefined();
      expect(byId(buildScreen(TREE, TextAndInputPrivacy.MASK_ALL), 23)?.clip).assertUndefined();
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
  });
}