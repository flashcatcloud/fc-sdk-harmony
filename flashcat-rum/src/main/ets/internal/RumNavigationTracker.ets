import { uiObserver, UIContext } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { FlashcatLog } from '@flashcatcloud/core';
import { GlobalRumMonitor } from '../RumMonitor';
import { PageViews, PageViewSink } from './PageViews';
import { RumAutoInstrumentation } from './RumAutoInstrumentation';
import { AppLaunchTracker } from './startup/AppLaunchTracker';

/** Context the navigation observer can be scoped to (ability or UI context). */
export type NavContext = common.UIAbilityContext | UIContext;

/** The listeners of one tracked context. */
interface Attached {
  onPage: (info: uiObserver.RouterPageInfo) => void
  onDestination: (info: uiObserver.NavDestinationSwitchInfo) => void
}

/**
 * Automatic views for `router` pages and `Navigation` destinations, so an app
 * using either needs no manual `startView`/`stopView`. Reads the UI observer's
 * `routerPageUpdate` and `navDestinationSwitch`; which view that makes is
 * PageViews' business.
 *
 * - A page: key = its `pageId`, name = its `name` (else the last path segment),
 *   `view.url` = its path.
 * - A destination: name and `view.url` = its route name, never its parameters.
 *
 * A second attach is ignored, and nothing thrown here reaches the host app.
 * Inert unless RUM is enabled with `setTrackNavigation(true)`.
 */
export class RumNavigationTracker {
  // The observers are scoped to a context, and an app has one per ability.
  private static readonly attached: Map<NavContext, Attached> = new Map<NavContext, Attached>();
  // The enabled RUM's launch timer: every tracked context hooks its frames
  // into it, router tracking or not. Null before enable and after stop.
  private static launch: AppLaunchTracker | null = null;

  /** @internal set by FlashcatRum.enable. */
  static configureLaunch(launch: AppLaunchTracker | null): void {
    RumNavigationTracker.launch = launch;
  }

  /**
   * Attach the observers scoped to `context` (a UIAbilityContext or a
   * UIContext obtained in UI land). Call once per context after RUM is enabled.
   */
  static attach(context: NavContext): void {
    // Frames first, and whatever the navigation flag says: app launch timing
    // ends at a frame, and this call is where the app hands over its UI.
    if (RumNavigationTracker.launch !== null) {
      RumNavigationTracker.launch.attachContext(context);
    }
    if (!RumAutoInstrumentation.isNavigationTrackingEnabled()) {
      FlashcatLog.d('rum.nav: trackNavigation disabled — observer not attached');
      return;
    }
    if (RumNavigationTracker.attached.has(context)) {
      FlashcatLog.d('rum.nav: observer already attached to this context — ignoring');
      return; // idempotent per context
    }
    const views: PageViews = new PageViews(RumNavigationTracker.sink);
    const listeners: Attached = {
      onPage: (info: uiObserver.RouterPageInfo): void =>
        RumNavigationTracker.guarded((): void => RumNavigationTracker.onPage(views, info)),
      onDestination: (info: uiObserver.NavDestinationSwitchInfo): void =>
        RumNavigationTracker.guarded((): void => RumNavigationTracker.onDestination(views, info))
    };
    RumNavigationTracker.attached.set(context, listeners);
    // Each on its own: one the system refuses must not cost the other.
    RumNavigationTracker.guarded((): void => uiObserver.on('routerPageUpdate', context, listeners.onPage));
    RumNavigationTracker.guarded((): void => uiObserver.on('navDestinationSwitch', context, listeners.onDestination));
    FlashcatLog.d(`rum.nav: observers attached (contexts=${RumNavigationTracker.attached.size})`);
  }

  /** Detach all observers. Called on SDK stop so they don't leak across re-enable. */
  static detach(): void {
    for (const context of Array.from(RumNavigationTracker.attached.keys())) {
      RumNavigationTracker.release(context);
    }
    // Launch timing stays: a later startViewTracking hands it contexts again.
    if (RumNavigationTracker.launch !== null) {
      RumNavigationTracker.launch.detachAllContexts();
    }
  }

  /** Detach the observer bound to one context (e.g. before that ability is destroyed). */
  static detachContext(context: NavContext): void {
    if (RumNavigationTracker.launch !== null) {
      RumNavigationTracker.launch.detachContext(context);
    }
    RumNavigationTracker.release(context);
  }

  private static release(context: NavContext): void {
    const listeners: Attached | undefined = RumNavigationTracker.attached.get(context);
    if (listeners === undefined) {
      return;
    }
    RumNavigationTracker.attached.delete(context);
    // Either throws once the context is torn down, its observers with it.
    RumNavigationTracker.guarded((): void => uiObserver.off('routerPageUpdate', context, listeners.onPage));
    RumNavigationTracker.guarded((): void => uiObserver.off('navDestinationSwitch', context, listeners.onDestination));
  }

  private static guarded(work: () => void): void {
    try {
      work();
    } catch (e) {
      FlashcatLog.d(`rum.nav: ${e instanceof Error ? e.message : 'error'}`);
    }
  }

  private static readonly sink: PageViewSink = {
    start: (key: string, name: string, url: string): void => {
      const attributes: Record<string, Object> = { 'view.url': url };
      GlobalRumMonitor.get().startView(key, name, attributes);
      if (RumNavigationTracker.launch !== null) {
        RumNavigationTracker.launch.expectViewLoad(key);
      }
      FlashcatLog.d(`rum.nav: auto startView key="${key}" name="${name}"`);
    },
    stop: (key: string): void => {
      if (RumNavigationTracker.launch !== null) {
        RumNavigationTracker.launch.cancelViewLoad(key);
      }
      GlobalRumMonitor.get().stopView(key);
      FlashcatLog.d(`rum.nav: auto stopView key="${key}"`);
    }
  };

  private static onPage(views: PageViews, info: uiObserver.RouterPageInfo): void {
    const key: string = RumNavigationTracker.viewKey(info);
    if (info.state === uiObserver.RouterPageState.ON_PAGE_SHOW) {
      views.pageShown(key, RumNavigationTracker.viewName(info), info.path);
    } else if (info.state === uiObserver.RouterPageState.ON_PAGE_HIDE) {
      views.pageHidden(key);
    } else if (info.state === uiObserver.RouterPageState.ABOUT_TO_DISAPPEAR) {
      views.pageGone(key);
    }
  }

  private static onDestination(views: PageViews, info: uiObserver.NavDestinationSwitchInfo): void {
    // Either end is the string 'navBar' when it is the Navigation's own content.
    if (typeof info.to !== 'string') {
      const to: uiObserver.NavDestinationInfo = info.to as uiObserver.NavDestinationInfo;
      views.destinationShown(RumNavigationTracker.text(to.navigationId), to.navDestinationId,
        RumNavigationTracker.destinationName(to.name));
    } else if (typeof info.from !== 'string') {
      const from: uiObserver.NavDestinationInfo = info.from as uiObserver.NavDestinationInfo;
      views.destinationsLeft(RumNavigationTracker.text(from.navigationId));
    }
  }

  /** Pure (testable): a destination's route name; one given as a resource has no name to read. */
  static destinationName(name: ResourceStr): string {
    const text: string = RumNavigationTracker.text(name);
    return text.length > 0 ? text : 'NavDestination';
  }

  private static text(value: ResourceStr): string {
    return typeof value === 'string' ? value : '';
  }

  /** Stable per-page key: prefer pageId, fall back to path. */
  static viewKey(info: uiObserver.RouterPageInfo): string {
    return RumNavigationTracker.viewKeyFor(info.pageId, info.path, info.index);
  }

  /** Human view name: prefer the route name, fall back to the last path segment. */
  static viewName(info: uiObserver.RouterPageInfo): string {
    return RumNavigationTracker.viewNameFor(info.name, info.path);
  }

  /** Pure (testable): stable per-page key from raw fields. */
  static viewKeyFor(pageId: string, path: string, index: number): string {
    if (pageId.length > 0) {
      return pageId;
    }
    return path.length > 0 ? path : `page-${index}`;
  }

  /** Pure (testable): human view name from raw fields. */
  static viewNameFor(name: string, path: string): string {
    if (name.length > 0) {
      return name;
    }
    return RumNavigationTracker.lastSegment(path);
  }

  private static lastSegment(path: string): string {
    if (path.length === 0) {
      return 'unknown';
    }
    const trimmed: string = path.endsWith('.ets') ? path.substring(0, path.length - 4) : path;
    const idx: number = trimmed.lastIndexOf('/');
    return idx >= 0 ? trimmed.substring(idx + 1) : trimmed;
  }
}
