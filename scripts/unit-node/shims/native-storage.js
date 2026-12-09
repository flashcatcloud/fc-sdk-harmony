// libflashcat_storage.so: the Node addon built from the same C. A test can make
// the import read as undefined, as on a device whose HAP left the library out:
// set `unitTestMissing` on the module it imported, and clear it again after.
// The addon's own functions are read-only: the module is a copy of them, so
// that a test can stand in for one (and put it back after).
const addon = require(process.env.FLASHCAT_TEST_STORAGE_ADDON);
const storage = {};
for (const name of Object.getOwnPropertyNames(addon)) {
  storage[name] = addon[name];
}
let missing = false;
Object.defineProperty(storage, 'unitTestMissing', {
  get: () => missing,
  set: (value) => { missing = value === true; },
  enumerable: false
});
module.exports = {
  __esModule: true,
  get default() {
    return missing ? undefined : storage;
  }
};
