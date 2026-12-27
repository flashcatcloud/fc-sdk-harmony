import { describe, expect, it, Level, Size, TestType } from '@ohos/hypium';
import { PageViews } from '../main/ets/internal/PageViews';
import { RumNavigationTracker } from '../main/ets/internal/RumNavigationTracker';

/** The event orders below are the ones the system sends. */
class Rig {
  readonly log: string[] = [];
  readonly views: PageViews = new PageViews({
    start: (_key: string, name: string, _url: string): void => { this.log.push(`+${name}`); },
    stop: (_key: string): void => { this.log.push('-'); }
  });

  onIndex(): Rig {
    this.views.pageShown('1', 'Index', 'pages/Index');
    this.log.length = 0;
    return this;
  }

  /** What a navigation says, in order; '' is the Navigation's own content. */
  go(from: string, to: string): void {
    if (from.length > 0) {
      this.views.destinationHidden(from);
    }
    if (to.length > 0) {
      this.views.destinationShown(to.split(':')[0], to.split(':')[1]);
      this.views.navigatedTo(to.split(':')[0], to.split(':')[1]);
    } else {
      this.views.navigatedBack();
    }
  }

  take(): string {
    const said: string = this.log.join(' ');
    this.log.length = 0;
    return said;
  }
}

export default function pageViewsTests(): void {
  describe('PageViews', (): void => {
    it('aRouterPageIsAViewWhileShown', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const r: Rig = new Rig();
      r.views.pageShown('1', 'Index', 'pages/Index');
      r.views.pageHidden('1');
      r.views.pageShown('2', 'Second', 'pages/Second');
      r.views.pageHidden('2');
      r.views.pageShown('1', 'Index', 'pages/Index');
      expect(r.take()).assertEqual('+Index - +Second - +Index');
    });

    it('eachDestinationIsAViewAndItsPageComesBack', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const r: Rig = new Rig().onIndex();
      r.go('', '0:A');
      r.go('0', '1:B');
      r.go('1', '0:A'); // popped back to
      r.go('0', '');
      expect(r.take()).assertEqual('+A +B +A +Index');
    });

    it('twoDestinationsOfOneNameAreTwoViews', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const r: Rig = new Rig().onIndex();
      r.go('', '0:Item');
      r.go('0', '1:Item');
      expect(r.take()).assertEqual('+Item +Item');
    });

    it('aDialogGivesWayToTheDestinationUnderIt', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const r: Rig = new Rig().onIndex();
      r.go('', '0:A');
      r.go('', '1:Dialog'); // A is not hidden
      r.views.destinationHidden('1');
      r.views.navigatedTo('0', 'A');
      expect(r.take()).assertEqual('+A +Dialog +A');
    });

    it('theDestinationComesBackFromTheBackgroundAndFromAnotherPage', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const r: Rig = new Rig().onIndex();
      r.go('', '0:A');
      r.views.destinationHidden('0');
      r.views.pageHidden('1');
      r.views.destinationShown('0', 'A');
      r.views.pageShown('1', 'Index', 'pages/Index');
      expect(r.take()).assertEqual('+A - +A');
      r.views.destinationHidden('0');
      r.views.pageHidden('1');
      r.views.pageShown('2', 'Second', 'pages/Second');
      r.go('', '5:S');
      r.views.destinationHidden('5');
      r.views.pageHidden('2');
      r.views.destinationShown('0', 'A');
      r.views.pageShown('1', 'Index', 'pages/Index');
      expect(r.take()).assertEqual('- +Second +S - +A');
    });

    it('goingBackToADestinationShowsTheNavigationInsideIt', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const r: Rig = new Rig().onIndex();
      r.go('', '1:Outer');
      r.go('', '2:Y');
      r.views.destinationHidden('2');
      r.go('1', '3:Z');
      r.views.destinationHidden('3');
      r.views.destinationShown('1', 'Outer');
      r.views.destinationShown('2', 'Y');
      r.views.navigatedTo('1', 'Outer');
      expect(r.take()).assertEqual('+Outer +Y +Z +Y');
      r.go('2', '');
      expect(r.take()).assertEqual('+Outer');
    });

    it('withoutAnAnimationToo', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const r: Rig = new Rig().onIndex();
      r.go('', '3:Z');
      r.views.destinationHidden('3');
      r.views.navigatedTo('1', 'Outer'); // said before what is shown
      r.views.destinationShown('1', 'Outer');
      r.views.destinationShown('2', 'Y');
      expect(r.take()).assertEqual('+Z +Outer +Y');
    });

    it('aNavigationRemovedFromThePageGivesItBack', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const r: Rig = new Rig().onIndex();
      r.go('', '1:Outer');
      r.go('', '2:Y');
      r.views.destinationGone('1');
      r.views.destinationGone('2');
      expect(r.take()).assertEqual('+Outer +Y +Index');
      r.views.destinationGone('2'); // a hidden one is destroyed later: nothing new
      expect(r.take()).assertEqual('');
    });

    it('aChangeWhileHiddenOpensNoViewUntilThePageIsBack', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const r: Rig = new Rig().onIndex();
      r.views.pageHidden('1');
      r.go('', '0:A');
      expect(r.take()).assertEqual('-');
      r.views.pageShown('1', 'Index', 'pages/Index');
      expect(r.take()).assertEqual('+A');
    });

    it('destinationsAreTrackedOnAPageShownBeforeTheSdkStarted', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const r: Rig = new Rig();
      r.go('', '0:A');
      r.go('0', ''); // the page has no name yet: no view rather than an unnamed one
      r.go('', '1:B');
      r.views.destinationHidden('1');
      r.views.pageHidden('1');
      r.views.pageShown('2', 'Second', 'pages/Second');
      expect(r.take()).assertEqual('+A - +B - +Second');
    });

    it('aPageShownBeforeTrackingRestartedIsStoppedWhenHidden', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const r: Rig = new Rig();
      r.views.pageHidden('1');
      expect(r.take()).assertEqual('-');
    });

    it('aDestinationShownBeforeTrackingRestartedIsStoppedWhenHidden', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const r: Rig = new Rig();
      r.go('1', '');
      expect(r.take()).assertEqual('-');
    });

    it('aDestinationNamedByAResourceHasAPlaceholderName', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      expect(RumNavigationTracker.destinationName('Detail')).assertEqual('Detail');
      expect(RumNavigationTracker.destinationName('')).assertEqual('NavDestination');
      expect(RumNavigationTracker.destinationName({ id: 1, type: 10003, moduleName: 'entry', bundleName: 'b' }))
        .assertEqual('NavDestination');
    });
  });
}
