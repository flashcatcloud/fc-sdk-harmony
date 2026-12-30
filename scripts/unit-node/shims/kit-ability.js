// Minimal runtime shapes; types are erased by transpilation.
// Observers are kept so a test can fire the OS callbacks (uncaught exception,
// unhandled rejection) the way the runtime would.
const lastObservers = {};
const errorManager = {
  // 'loopObserver' takes its threshold before the observer.
  on: (type, ...args) => {
    errorManager.calls.push({ call: 'on', type, args });
    lastObservers[type] = args[args.length - 1];
    return 1;
  },
  off: (type) => { errorManager.calls.push({ call: 'off', type }); },
  calls: [],
  lastObservers
};
const bundleManager = {
  BundleFlag: { GET_BUNDLE_INFO_WITH_APPLICATION: 1 },
  getBundleInfoForSelfSync: () => ({
    name: 'com.test.bundle',
    versionName: '1.0.0-test',
    versionCode: 1
  })
};
const common = {};
const appManager = {
  ProcessState: { STATE_CREATE: 0, STATE_FOREGROUND: 1, STATE_ACTIVE: 2, STATE_BACKGROUND: 3, STATE_DESTROY: 4 }
};
const ConfigurationConstant = { ColorMode: { COLOR_MODE_NOT_SET: -1, COLOR_MODE_DARK: 0, COLOR_MODE_LIGHT: 1 } };
module.exports = { errorManager, bundleManager, common, appManager, ConfigurationConstant, ApplicationStateChangeCallback: undefined };
