// fileIo backed by node:fs so persistence logic (claims, rolls, atomic
// writes, quotas) runs against a REAL filesystem in unit tests.
const nodeFs = require('node:fs');
const nodePath = require('node:path');

const OpenMode = {
  READ_ONLY: 0o0,
  WRITE_ONLY: 0o1,
  READ_WRITE: 0o2,
  CREATE: 0o100,
  TRUNC: 0o1000,
  APPEND: 0o2000,
  SYNC: 0o4000000
};

function flagsFor(mode) {
  const m = mode ?? OpenMode.READ_ONLY;
  let flags = '';
  const append = (m & OpenMode.APPEND) !== 0;
  const trunc = (m & OpenMode.TRUNC) !== 0;
  const create = (m & OpenMode.CREATE) !== 0;
  const writable = (m & (OpenMode.WRITE_ONLY | OpenMode.READ_WRITE)) !== 0;
  if (append) flags = create ? 'a' : 'a';
  else if (trunc || (writable && create)) flags = 'w';
  else if (writable) flags = 'r+';
  else flags = 'r';
  return flags;
}

// Call counters, so tests can pin how much file-system work a path does.
const calls = { rmdirSync: 0, rmdirSyncNotEmpty: 0, openSync: 0, writeSync: 0, readSync: 0, accessSync: 0, listFileSync: 0, statSync: 0, readTextSync: 0, open: 0, write: 0 };

// Kernel pseudo files (/proc/...): content on read, but a size of 0 — and the
// device's readTextSync reads only as many bytes as the size says. Tests put
// path -> content here. A read continues where the previous one stopped, or
// starts at options.offset, and returns at most pseudoRead.limit bytes (0 = no
// limit), as a short read may. As procfs does, a read from offset 0 sees the
// file's content as it is now, not as it was when the file was opened. Every
// /proc path is one of these, whether a test has set it or not (then it reads
// empty): a descriptor the SDK keeps open across tests must not be the host's
// own /proc, which exists on Linux and not on macOS.
const pseudoFiles = new Map();
const pseudoFds = new Map();
const pseudoRead = { limit: 0 };
// Far above the descriptors node hands out, and not negative: a descriptor is >= 0.
let nextPseudoFd = 1 << 20;

const fileIo = {
  OpenMode,
  calls,
  pseudoFiles,
  pseudoRead,
  accessSync: (p) => { calls.accessSync += 1; return nodeFs.existsSync(p); },
  mkdirSync: (p, recursive) => nodeFs.mkdirSync(p, { recursive: recursive === true }),
  openSync: (p, mode) => {
    calls.openSync += 1;
    if (pseudoFiles.has(p) || p.startsWith('/proc/')) {
      const fd = nextPseudoFd++;
      pseudoFds.set(fd, { path: p, bytes: Buffer.from(pseudoFiles.get(p) ?? '', 'utf8'), pos: 0 });
      return { fd };
    }
    // Creating a file does not empty one that exists; only TRUNC does.
    const keep = ((mode ?? 0) & (OpenMode.CREATE | OpenMode.TRUNC | OpenMode.APPEND)) === OpenMode.CREATE;
    return { fd: nodeFs.openSync(p, keep ? nodeFs.constants.O_RDWR | nodeFs.constants.O_CREAT : flagsFor(mode)) };
  },
  readSync: (fd, buf, options) => {
    calls.readSync += 1;
    const o = options ?? {};
    if (pseudoFds.has(fd)) {
      const open = pseudoFds.get(fd);
      if (o.offset !== undefined) {
        if (o.offset === 0) {
          open.bytes = Buffer.from(pseudoFiles.get(open.path) ?? '', 'utf8');
        }
        open.pos = o.offset;
      }
      let n = Math.max(0, Math.min(open.bytes.length - open.pos, buf.byteLength, o.length ?? buf.byteLength));
      if (pseudoRead.limit > 0) {
        n = Math.min(n, pseudoRead.limit);
      }
      open.bytes.copy(Buffer.from(buf), 0, open.pos, open.pos + n);
      open.pos += n;
      return n;
    }
    return nodeFs.readSync(fd, new Uint8Array(buf), 0, o.length ?? buf.byteLength, o.offset ?? null);
  },
  writeSync: (fd, content, options) => {
    calls.writeSync += 1;
    const bytes = content instanceof ArrayBuffer ? new Uint8Array(content) : Buffer.from(content, 'utf8');
    return nodeFs.writeSync(fd, bytes, 0, bytes.byteLength, options?.offset ?? null);
  },
  // Promise API: settles on a later turn, as the device's does.
  open: (p, mode) => {
    calls.open += 1;
    return new Promise((resolve, reject) => setImmediate(() => {
      try { resolve({ fd: nodeFs.openSync(p, flagsFor(mode)) }); } catch (e) { reject(e); }
    }));
  },
  write: (fd, content) => {
    calls.write += 1;
    return new Promise((resolve, reject) => setImmediate(() => {
      try { resolve(nodeFs.writeSync(fd, content)); } catch (e) { reject(e); }
    }));
  },
  close: (file) => new Promise((resolve, reject) => setImmediate(() => {
    try { nodeFs.closeSync(typeof file === 'object' ? file.fd : file); resolve(); } catch (e) { reject(e); }
  })),
  truncateSync: (p, len) => nodeFs.truncateSync(p, len),
  fsyncSync: (fd) => nodeFs.fsyncSync(fd),
  closeSync: (file) => {
    const fd = typeof file === 'object' ? file.fd : file;
    if (pseudoFds.delete(fd)) {
      return;
    }
    nodeFs.closeSync(fd);
  },
  renameSync: (from, to) => nodeFs.renameSync(from, to),
  unlinkSync: (p) => nodeFs.unlinkSync(p),
  listFileSync: (dir) => { calls.listFileSync += 1; return nodeFs.readdirSync(dir); },
  readTextSync: (p) => { calls.readTextSync += 1; return pseudoFiles.has(p) ? '' : nodeFs.readFileSync(p, 'utf8'); },
  statSync: (p) => {
    calls.statSync += 1;
    if (pseudoFiles.has(p)) {
      return { size: 0, mtimeMs: 0, isDirectory: () => false };
    }
    const s = nodeFs.statSync(p);
    return { size: s.size, mtimeMs: s.mtimeMs, isDirectory: () => s.isDirectory() };
  },
  // The device's rmdir deletes a directory with what is in it. The SDK must not
  // count on that: calls on a directory that is not empty are counted.
  rmdirSync: (p) => {
    calls.rmdirSync += 1;
    try {
      if (nodeFs.readdirSync(p).length > 0) {
        calls.rmdirSyncNotEmpty += 1;
      }
    } catch (_e) { /* missing: rmSync below is a no-op */ }
    nodeFs.rmSync(p, { recursive: true, force: true });
  }
};

module.exports = { fileIo };
