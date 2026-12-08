// libflashcat_storage.so: the Node addon built from the same C. A test can make
// the import read as undefined, as on a device whose HAP left the library out:
// set `unitTestMissing` on the module it imported, and clear it again after.
const addon = require(process.env.FLASHCAT_TEST_STORAGE_ADDON);
let missing = false;
Object.defineProperty(addon, 'unitTestMissing', {
  get: () => missing,
  set: (value) => { missing = value === true; },
  enumerable: false
});
module.exports = {
  __esModule: true,
  get default() {
    return missing ? undefined : addon;
  }
};
