import { describe, expect, it, Level, Size, TestType } from '@ohos/hypium';
import { OverlayLayers } from '../main/ets/internal/OverlayLayers';
import { buildScreen, InspectorNode, Screen, TextAndInputPrivacy, Wireframe } from '../main/ets/internal/WireframeBuilder';

const PAGE = 14;
const COVER = 41;
const SHEET = 42;
const DIALOG = 58;

function textNode(id: number, text: string): InspectorNode {
  return { $type: 'Text', $ID: id, $rect: '[0.00, 0.00],[400.00,100.00]', $attrs: { 'content': text } };
}

/** The tree as the system returns it: the page, then the topmost overlay alone. */
function tree(top?: InspectorNode, width: string = '1000.0'): string {
  const root: InspectorNode = { $type: 'root', width, height: '2000.0', $resolution: '1.0',
    $children: [textNode(PAGE, 'page')] };
  if (top !== undefined) {
    root.$children?.push(top);
  }
  return JSON.stringify(root);
}

/** A window whose open overlays are `open`, bottom first. */
class FakeWindow {
  open: number[] = [];
  readonly overlays: OverlayLayers = new OverlayLayers((id: number) => this.open.includes(id) ? this.open : []);

  texts(treeJson: string, privacy: TextAndInputPrivacy = TextAndInputPrivacy.MASK_SENSITIVE_INPUTS): string {
    const screen: Screen = buildScreen(JSON.parse(treeJson) as InspectorNode, privacy, false, this.overlays);
    return screen.wireframes.map((w: Wireframe) => w.text ?? '').join(',');
  }
}

export default function overlayLayersTests(): void {
  describe('OverlayLayers', () => {
    it('drawsACoveredOverlayBelowTheOneOverIt', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const w: FakeWindow = new FakeWindow();
      w.open = [COVER];
      expect(w.texts(tree(textNode(COVER, 'cover')))).assertEqual('page,cover');
      w.open = [COVER, SHEET];
      expect(w.texts(tree(textNode(SHEET, 'sheet')))).assertEqual('page,cover,sheet');
      w.open = [COVER, SHEET, DIALOG];
      expect(w.texts(tree(textNode(DIALOG, 'dialog')))).assertEqual('page,cover,sheet,dialog');
      // Read again while nothing changed: still there.
      expect(w.texts(tree(textNode(DIALOG, 'dialog')))).assertEqual('page,cover,sheet,dialog');
    });

    it('dropsAnOverlayOnceItCloses', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const w: FakeWindow = new FakeWindow();
      w.open = [COVER];
      w.texts(tree(textNode(COVER, 'cover')));
      w.open = [COVER, DIALOG];
      w.texts(tree(textNode(DIALOG, 'dialog')));
      // The covered one closes first.
      w.open = [DIALOG];
      expect(w.texts(tree(textNode(DIALOG, 'dialog')))).assertEqual('page,dialog');
      w.open = [];
      expect(w.texts(tree())).assertEqual('page');
    });

    it('takesAnOverlayAsItIsOnceBackOnTop', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const w: FakeWindow = new FakeWindow();
      w.open = [COVER];
      w.texts(tree(textNode(COVER, 'cover')));
      w.open = [COVER, DIALOG];
      w.texts(tree(textNode(DIALOG, 'dialog')));
      w.open = [COVER];
      expect(w.texts(tree(textNode(COVER, 'cover changed')))).assertEqual('page,cover changed');
      w.open = [COVER, DIALOG];
      expect(w.texts(tree(textNode(DIALOG, 'dialog')))).assertEqual('page,cover changed,dialog');
    });

    it('forgetsOverlaysReadAtAnotherWindowSize', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const w: FakeWindow = new FakeWindow();
      w.open = [COVER];
      w.texts(tree(textNode(COVER, 'cover')));
      w.open = [COVER, DIALOG];
      expect(w.texts(tree(textNode(DIALOG, 'dialog'), '2000.0'))).assertEqual('page,dialog');
      // Nor back at the first size: it may have changed since.
      expect(w.texts(tree(textNode(DIALOG, 'dialog')))).assertEqual('page,dialog');
    });

    it('forgetsOverlaysWhenCleared', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const w: FakeWindow = new FakeWindow();
      w.open = [COVER];
      w.texts(tree(textNode(COVER, 'cover')));
      w.overlays.clear();
      w.open = [COVER, DIALOG];
      expect(w.texts(tree(textNode(DIALOG, 'dialog')))).assertEqual('page,dialog');
    });

    it('drawsANodeMovedOutOfACoveredOverlayOnce', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const w: FakeWindow = new FakeWindow();
      const player: InspectorNode = textNode(77, 'player');
      w.open = [COVER];
      w.texts(tree({ $type: 'Column', $ID: COVER, $children: [textNode(43, 'cover'), player] }));
      w.open = [COVER, DIALOG];
      expect(w.texts(tree({ $type: 'Column', $ID: DIALOG, $children: [player] }))).assertEqual('page,cover,player');
    });

    it('masksACoveredOverlay', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const w: FakeWindow = new FakeWindow();
      w.open = [COVER];
      w.texts(tree(textNode(COVER, 'cover')), TextAndInputPrivacy.MASK_ALL);
      // What is kept is already masked.
      w.open = [COVER, DIALOG];
      expect(w.texts(tree(textNode(DIALOG, 'dialog')))).assertEqual('page,xxxxx,dialog');
    });
  });
}
