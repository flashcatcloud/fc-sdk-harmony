/** Where the views of the app's pages start and stop. */
export interface PageViewSink {
  start: (key: string, name: string, url: string) => void
  stop: (key: string) => void
}

/** A `router` page or a `NavDestination`: what one view is about. */
interface Page {
  key: string
  name: string
  url: string
}

/**
 * Turns page events into views, one open at a time: the destination a
 * `Navigation` showed last and still shows, else the `router` page.
 *
 * The system says a destination is hidden before it says what replaces it, and
 * shows a `Navigation` nested in a destination after that destination. So what
 * is on screen is only noted as it changes (`destinationShown`, `-Hidden`), and
 * the view follows once the navigation is over (`navigated`, `pageShown`).
 *
 * Until the first page event the page is unknown (RUM enabled once the app is
 * on screen): destinations are tracked all the same.
 */
export class PageViews {
  private readonly sink: PageViewSink;
  private page: Page | null = null;
  private pageVisible: boolean = true;
  // On screen, the last shown last: a dialog over a page, or a Navigation nested in a destination.
  private destinations: Page[] = [];
  private open: Page | null = null;

  constructor(sink: PageViewSink) {
    this.sink = sink;
  }

  pageShown(key: string, name: string, path: string): void {
    this.page = { key: key, name: name, url: path };
    this.pageVisible = true;
    this.follow();
  }

  pageHidden(key: string): void {
    if (this.page !== null && this.page.key !== key) {
      return; // another page is already shown, and its view is the open one
    }
    this.pageVisible = false;
    this.follow();
  }

  destinationShown(id: string, name: string): void {
    const key: string = PageViews.destinationKey(id);
    if (!this.destinations.some((d: Page) => d.key === key)) {
      this.destinations.push({ key: key, name: name, url: name });
    }
  }

  destinationHidden(id: string): void {
    const key: string = PageViews.destinationKey(id);
    this.destinations = this.destinations.filter((d: Page) => d.key !== key);
  }

  /** Destroyed: the only word there is when its `Navigation` leaves the page with it. */
  destinationGone(id: string): void {
    const before: number = this.destinations.length;
    this.destinationHidden(id);
    if (this.destinations.length < before) {
      this.follow();
    }
  }

  /** A `Navigation` finished going to another destination, or back to its own content. */
  navigated(): void {
    this.follow();
  }

  private static destinationKey(id: string): string {
    return `nav-destination-${id}`;
  }

  /** A view supersedes the open one: only having none to show stops it. */
  private follow(): void {
    let shown: Page | null = null;
    if (this.pageVisible) {
      shown = this.destinations.length > 0 ? this.destinations[this.destinations.length - 1] : this.page;
    }
    const open: Page | null = this.open;
    this.open = shown;
    if (shown !== null && (open === null || shown.key !== open.key)) {
      this.sink.start(shown.key, shown.name, shown.url);
    } else if (shown === null && open !== null) {
      this.sink.stop(open.key);
    }
  }
}
