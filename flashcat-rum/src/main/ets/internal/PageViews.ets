/** Where the views of one ability's pages start and stop. */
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

/** A `router` page, and the destination each `Navigation` in it shows. */
interface HostPage {
  /** Null for the page already on screen when tracking started, until it is shown again. */
  page: Page | null
  // By navigation id (empty when the app gave none), the last one changed last.
  destinations: Map<string, Page>
}

/**
 * Turns the page events of one ability into views, one open at a time: the
 * destination its `Navigation` shows, else the `router` page itself.
 *
 * A `Navigation` says so each time it goes from one destination to another, or
 * back to its own content, but says nothing when the page around it is hidden
 * and shown again (another `router` page, the background): the destination is
 * remembered, and gets a new view when its page comes back.
 *
 * RUM enabled once the app is on screen has not been told its page: the
 * destinations are tracked all the same, and the page itself from its next show.
 */
export class PageViews {
  private readonly sink: PageViewSink;
  private readonly hosts: Map<string, HostPage> = new Map<string, HostPage>();
  // The page last shown, kept while hidden: a Navigation can still change in the background.
  private host: HostPage | null = null;
  private visible: boolean = true;
  private open: string | null = null;

  constructor(sink: PageViewSink) {
    this.sink = sink;
  }

  pageShown(key: string, name: string, path: string): void {
    let host: HostPage | undefined = this.hosts.get(key);
    if (host === undefined) {
      host = { page: null, destinations: new Map<string, Page>() };
      this.hosts.set(key, host);
    }
    host.page = { key: key, name: name, url: path };
    this.host = host;
    this.visible = true;
    this.show(this.top(host));
  }

  pageHidden(key: string): void {
    const page: Page | null = this.host !== null ? this.host.page : null;
    if (page !== null && page.key !== key) {
      return; // another page is already shown, and its view is the open one
    }
    if (this.host !== null) {
      this.hosts.set(key, this.host); // the page already on screen when tracking started: now it has a key
    }
    this.visible = false;
    this.show(null);
  }

  pageGone(key: string): void {
    this.hosts.delete(key);
  }

  /** The `Navigation` `navigationId` now shows the destination `id`, named `name`. */
  destinationShown(navigationId: string, id: string, name: string): void {
    const host: HostPage = this.currentHost();
    this.forget(host, navigationId);
    host.destinations.set(navigationId, { key: `nav-destination-${id}`, name: name, url: name });
    this.showTop(host);
  }

  /** The `Navigation` `navigationId` went back to its own content. */
  destinationsLeft(navigationId: string): void {
    const host: HostPage = this.currentHost();
    this.forget(host, navigationId);
    this.showTop(host);
  }

  private currentHost(): HostPage {
    if (this.host === null) {
      this.host = { page: null, destinations: new Map<string, Page>() };
    }
    return this.host;
  }

  /** Also forgets what changed after it: a Navigation inside the destination it left. */
  private forget(host: HostPage, navigationId: string): void {
    let found: boolean = false;
    for (const id of Array.from(host.destinations.keys())) {
      found = found || id === navigationId;
      if (found) {
        host.destinations.delete(id);
      }
    }
  }

  private top(host: HostPage): Page | null {
    const shown: Page[] = Array.from(host.destinations.values());
    return shown.length > 0 ? shown[shown.length - 1] : host.page;
  }

  private showTop(host: HostPage): void {
    if (this.visible) {
      this.show(this.top(host));
    }
  }

  /** A view supersedes the open one: only having none to show stops it. */
  private show(page: Page | null): void {
    const open: string | null = this.open;
    this.open = page !== null ? page.key : null;
    if (page !== null && page.key !== open) {
      this.sink.start(page.key, page.name, page.url);
    } else if (page === null && open !== null) {
      this.sink.stop(open);
    }
  }
}
