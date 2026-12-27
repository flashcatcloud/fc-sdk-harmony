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
      r.views.destinationShown('main', '0', 'A');
      r.views.destinationShown('main', '1', 'B');
      r.views.destinationShown('main', '0', 'A'); // popped back to
      r.views.destinationsLeft('main');
      expect(r.take()).assertEqual('+A +B +A +Index');
    });

    it('twoDestinationsOfOneNameAreTwoViews', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const r: Rig = new Rig().onIndex();
      r.views.destinationShown('main', '0', 'Item');
      r.views.destinationShown('main', '1', 'Item');
      expect(r.take()).assertEqual('+Item +Item');
    });

    it('theDestinationComesBackFromTheBackgroundAndFromAnotherPage', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const r: Rig = new Rig().onIndex();
      r.views.destinationShown('main', '0', 'A');
      r.views.pageHidden('1');
      r.views.pageShown('1', 'Index', 'pages/Index');
      expect(r.take()).assertEqual('+A - +A');
      r.views.pageHidden('1');
      r.views.pageShown('2', 'Second', 'pages/Second');
      r.views.destinationShown('', '5', 'S');
      r.views.pageHidden('2');
      r.views.pageShown('1', 'Index', 'pages/Index');
      expect(r.take()).assertEqual('- +Second +S - +A');
    });

    it('aNavigationInsideADestinationGivesWayToIt', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const r: Rig = new Rig().onIndex();
      r.views.destinationShown('main', '1', 'Outer');
      r.views.destinationShown('inner', '2', 'Y');
      r.views.destinationsLeft('inner');
      expect(r.take()).assertEqual('+Outer +Y +Outer');
      r.views.destinationShown('inner', '4', 'Y2');
      r.views.destinationsLeft('main'); // the inner one goes with it
      expect(r.take()).assertEqual('+Y2 +Index');
    });

    it('aChangeWhileHiddenOpensNoViewUntilThePageIsBack', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const r: Rig = new Rig().onIndex();
      r.views.pageHidden('1');
      r.views.destinationShown('main', '0', 'A');
      expect(r.take()).assertEqual('-');
      r.views.pageShown('1', 'Index', 'pages/Index');
      expect(r.take()).assertEqual('+A');
    });

    it('destinationsAreTrackedOnAPageShownBeforeTheSdkStarted', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const r: Rig = new Rig();
      r.views.destinationShown('main', '0', 'A');
      r.views.destinationsLeft('main'); // the page has no name yet: no view rather than an unnamed one
      r.views.destinationShown('main', '1', 'B');
      r.views.pageHidden('1');
      r.views.pageShown('1', 'Index', 'pages/Index');
      r.views.destinationsLeft('main');
      expect(r.take()).assertEqual('+A - +B - +B +Index');
    });

    it('aNewPageDoesNotTakeTheDestinationOfAPageShownBeforeTheSdkStarted', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const r: Rig = new Rig();
      r.views.destinationShown('main', '0', 'A');
      r.views.pageHidden('1');
      r.views.pageShown('2', 'Second', 'pages/Second');
      r.views.pageHidden('2');
      r.views.pageShown('1', 'Index', 'pages/Index');
      expect(r.take()).assertEqual('+A - +Second - +A');
    });

    it('aPageShownAgainAfterItWasDestroyedStartsAfresh', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      const r: Rig = new Rig().onIndex();
      r.views.destinationShown('main', '0', 'A');
      r.views.pageHidden('1');
      r.views.pageGone('1');
      r.views.pageShown('1', 'Index', 'pages/Index');
      expect(r.take()).assertEqual('+A - +Index');
    });

    it('aDestinationNamedByAResourceHasAPlaceholderName', TestType.FUNCTION | Size.SMALLTEST | Level.LEVEL0, (): void => {
      expect(RumNavigationTracker.destinationName('Detail')).assertEqual('Detail');
      expect(RumNavigationTracker.destinationName('')).assertEqual('NavDestination');
      expect(RumNavigationTracker.destinationName({ id: 1, type: 10003, moduleName: 'entry', bundleName: 'b' }))
        .assertEqual('NavDestination');
    });
  });
}
