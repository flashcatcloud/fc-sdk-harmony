const crypto = require('node:crypto');
const util = {
  generateRandomUUID: () => crypto.randomUUID(),
  TextEncoder: class { encodeInto(s) { return new TextEncoder().encode(s); } },
  TextDecoder: { create: (encoding) => ({ decodeToString: (bytes) => new TextDecoder(encoding).decode(bytes) }) }
};
class ProcessManager {
  // Never exit the test runner; count the requests so tests can assert them.
  exit() { processShim.exitRequests += 1; }
  kill() {}
}
// uptimeSeconds / startRealtimeMs / pastCpuMs: what the process clock answers; tests set them.
const processShim = {
  ProcessManager, exitRequests: 0, pid: process.pid,
  uptimeSeconds: 0, startRealtimeMs: 0, pastCpuMs: 0,
  uptime() { return processShim.uptimeSeconds; },
  getPastCpuTime() { return processShim.pastCpuMs; },
  getStartRealtime() { return processShim.startRealtimeMs; }
};
// Runs the task in-thread, on copies of its arguments and with a copied result, as between
// two threads: what cannot be copied rejects.
// Counts executions so tests can tell the path.
const taskpool = {
  executed: 0,
  async execute(fn, ...args) {
    taskpool.executed += 1;
    const copies = structuredClone(args);
    await null;
    return structuredClone(await fn(...copies));
  }
};
// @ohos.buffer subset: byteLength over node's Buffer, which encodes a lone
// surrogate as the 3-byte replacement character as the device does.
const buffer = { byteLength: (s, encoding) => Buffer.byteLength(s, encoding) };
module.exports = { util, process: processShim, taskpool, buffer };
