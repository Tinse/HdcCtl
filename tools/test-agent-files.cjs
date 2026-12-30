/* Local filesystem tests for the actual ArkTS AgentFileStore implementation.
 * Uses isolated temporary directories; no device or user workspace is touched.
 */
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const vm = require('node:vm');
const crypto = require('node:crypto');
const { pathToFileURL, fileURLToPath } = require('node:url');
const ts = require(process.argv[2] || 'D:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const repo = path.resolve(__dirname, '..');
const temporary = fs.mkdtempSync(path.join(os.tmpdir(), 'hdcctl-files-'));
const slash = p => p.replaceAll('\\', '/');
const local = p => p.startsWith('file://') ? fileURLToPath(p) : p;
const canonical = p => slash(fs.realpathSync(local(p)));
const fdPaths = new Map();
const hooks = { beforeRename: null, fdOverride: null, beforeRmdir: null, writeFailure: false, onRead: null, statOverride: null };
function remap(error) { if (error.code === 'ENOENT') error.code = 13900002; throw error; }
function stat(file, noFollow = false) {
  const x = (typeof file === 'number' ? fs.fstatSync(file) : (noFollow ? fs.lstatSync(local(file)) : fs.statSync(local(file))));
  const original = { dev: x.dev, ino: x.ino, size: x.size, mtime: Math.floor(x.mtimeMs / 1000), ctime: Math.floor(x.ctimeMs / 1000),
    mtimeNs: BigInt(Math.floor(x.mtimeMs * 1e6)), ctimeNs: BigInt(Math.floor(x.ctimeMs * 1e6)),
    isDirectory: () => x.isDirectory(), isFile: () => x.isFile(), isSymbolicLink: () => x.isSymbolicLink() };
  return hooks.statOverride ? hooks.statOverride(file, original) : original;
}
const fileApi = {
  OpenMode: { READ_ONLY: 0, READ_WRITE: 2, CREATE: 64, NOFOLLOW: 131072, NONBLOCK: 2048 },
  accessSync: p => fs.existsSync(local(p)), mkdirSync: p => fs.mkdirSync(local(p)),
  lstatSync(p) { try { return stat(p, true); } catch (e) { remap(e); } }, statSync: stat,
  listFileSync: p => fs.readdirSync(local(p)), renameSync: fs.renameSync, unlinkSync: fs.unlinkSync,
  openSync(p, mode) {
    const actual = local(p);
    if ((mode & 131072) && fs.existsSync(actual) && fs.lstatSync(actual).isSymbolicLink()) throw new Error('ELOOP');
    const fd = fs.openSync(actual, (mode & 64) ? 'wx+' : ((mode & 2) ? 'r+' : 'r'));
    fdPaths.set(fd, actual);
    return { fd, get name() { return path.basename(actual); } };
  },
  closeSync(file) { fs.closeSync(file.fd); fdPaths.delete(file.fd); },
  readSync(fd, buffer, options = {}) {
    hooks.onRead?.(fd);
    return fs.readSync(fd, Buffer.from(buffer), 0, buffer.byteLength, options.offset ?? null);
  },
  writeSync(fd, value, options = {}) {
    if (hooks.writeFailure) throw new Error('disk full');
    const bytes = Buffer.from(value);
    return fs.writeSync(fd, bytes, 0, bytes.length, options.offset ?? null);
  },
  fsyncSync: fs.fsyncSync, truncateSync: fs.ftruncateSync,
};
const native = {
  agentRealPathNative: canonical,
  agentFdRealPathNative: fd => hooks.fdOverride?.(fd) || canonical(fdPaths.get(fd)),
  agentRemoveEmptyDirectoryNative(p) { hooks.beforeRmdir?.(p); fs.rmdirSync(p); },
  agentRenameNoReplaceNative(source, dest) {
    hooks.beforeRename?.(source, dest);
    if (fs.existsSync(dest)) throw new Error('destination exists');
    fs.renameSync(source, dest);
  },
};
const source = fs.readFileSync(path.join(repo, 'entry/src/main/ets/agent/workspace/AgentFileStore.ets'), 'utf8');
const compiled = ts.transpileModule(source, { compilerOptions: { target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS }, reportDiagnostics: true });
assert.equal(compiled.diagnostics.length, 0);
const context = { exports: {}, require: name => ({
  '@kit.CoreFileKit': { fileIo: fileApi }, '@kit.BasicServicesKit': {},
  '@kit.ArkTS': { util: { TextEncoder: class { encodeInto(s) { return new TextEncoder().encode(s); } },
    TextDecoder: { create: (encoding, options) => ({ decodeToString: b => new TextDecoder(encoding, options).decode(b) }) },
    generateRandomUUID: crypto.randomUUID } }, '../native/AgentNative': native,
}[name] || {}), setTimeout, clearTimeout };
vm.runInNewContext(compiled.outputText, context);
const { AgentFileStore, AGENT_TEXT_LIMIT } = context.exports;
const tests = [];
const test = (name, run) => tests.push([name, run]);
function setup() {
  const filesDir = slash(fs.mkdtempSync(path.join(temporary, 'app-')));
  const root = filesDir + '/agent/workspaces/default';
  const store = new AgentFileStore(filesDir, root);
  return { filesDir, root, store, entry: name => store.list().find(e => e.name === name) };
}
function resetHooks() { for (const key of Object.keys(hooks)) hooks[key] = key === 'writeFailure' ? false : null; }

test('creates only the exact default workspace and rejects runtime/home/arbitrary roots', () => {
  const s = setup();
  for (const p of [s.filesDir, s.filesDir + '/agent/runtime', s.filesDir + '/agent/home', s.root + '/nested']) {
    assert.throws(() => new AgentFileStore(s.filesDir, p), /只能访问/);
  }
  assert.equal(fs.existsSync(s.filesDir + '/agent/runtime'), false);
});

test('UTF-8 including BOM and Chinese multiline content roundtrips without truncation', () => {
  const s = setup(); const text = '\ufeff# 中文\r\nline\n';
  const doc = s.store.createFile('', '笔记.md', text);
  assert.equal(doc.text, text);
  const saved = s.store.saveText(doc, text + 'next');
  assert.equal(saved.text, text + 'next');
  assert.deepEqual(fs.readFileSync(s.root + '/笔记.md'), Buffer.from(text + 'next'));
});

test('mtime and same-timestamp same-size content changes block save while preserving both versions', () => {
  const s = setup(); const doc = s.store.createFile('', 'note.md', 'before');
  const frozen = stat(s.root + '/note.md');
  fs.writeFileSync(s.root + '/note.md', 'after!');
  hooks.statOverride = (_file, actual) => ({ ...actual, ...frozen });
  try { assert.throws(() => s.store.saveText(doc, 'draft!'), /文件已被/); }
  finally { resetHooks(); }
  assert.equal(fs.readFileSync(s.root + '/note.md', 'utf8'), 'after!');
  assert.equal(doc.text, 'before');
});

test('deleted file is not recreated by a stale editor save', () => {
  const s = setup(); const doc = s.store.createFile('', 'gone.md', 'original'); fs.unlinkSync(s.root + '/gone.md');
  assert.throws(() => s.store.saveText(doc, 'draft'));
  assert.equal(fs.existsSync(s.root + '/gone.md'), false);
});

test('path traversal, absolute paths and reserved temporary names are rejected', () => {
  const s = setup();
  for (const name of ['..', '.', 'a/b', 'a\\b', '/escape', 'x:y', 'a\u0000b', '.hdcctl-write-evil']) {
    assert.throws(() => s.store.createFile('', name, 'x'));
  }
  for (const relative of ['../home', '/tmp', 'nested//file', 'nested/../file']) {
    assert.throws(() => s.store.readText(relative));
  }
});

test('outside directory junction cannot be traversed, renamed or deleted', () => {
  const s = setup(); const outside = fs.mkdtempSync(path.join(temporary, 'outside-'));
  fs.writeFileSync(path.join(outside, 'private.txt'), 'private');
  fs.symlinkSync(outside, s.root + '/escape', process.platform === 'win32' ? 'junction' : 'dir');
  const item = s.entry('escape'); assert.equal(item.blocked, true);
  assert.throws(() => s.store.readText('escape/private.txt'), /链接/);
  assert.throws(() => s.store.createFile('escape', 'new.txt', 'x'), /链接/);
  assert.throws(() => s.store.rename(item, 'renamed'), /链接/);
  assert.throws(() => s.store.delete(item), /链接/);
  assert.equal(fs.readFileSync(path.join(outside, 'private.txt'), 'utf8'), 'private');
});

test('a symlink replacing an ancestor before initialization is rejected before descendants are created', () => {
  const filesDir = slash(fs.mkdtempSync(path.join(temporary, 'app-')));
  const outside = fs.mkdtempSync(path.join(temporary, 'outside-'));
  fs.symlinkSync(outside, filesDir + '/agent', process.platform === 'win32' ? 'junction' : 'dir');
  assert.throws(() => new AgentFileStore(filesDir, filesDir + '/agent/workspaces/default'), /不能是链接/);
  assert.equal(fs.existsSync(path.join(outside, 'workspaces')), false);
});

test('opened descriptor escaping the canonical root is rejected before reading', () => {
  const s = setup(); s.store.createFile('', 'safe.txt', 'safe');
  let reads = 0; hooks.onRead = () => reads++; hooks.fdOverride = () => slash(temporary) + '/outside.txt';
  try { assert.throws(() => s.store.readText('safe.txt'), /不在工作目录/); }
  finally { resetHooks(); }
  assert.equal(reads, 0); assert.equal(fdPaths.size, 0);
});

test('binary, malformed UTF-8 and oversized text never become an editable truncated snapshot', () => {
  const s = setup();
  for (const [name, bytes] of [['binary', Buffer.from([0, 1, 2])], ['badutf8', Buffer.from([255, 254])],
    ['large', Buffer.alloc(AGENT_TEXT_LIMIT + 1, 97)]]) {
    fs.writeFileSync(s.root + '/' + name, bytes);
    assert.throws(() => s.store.readText(name));
    assert.deepEqual(fs.readFileSync(s.root + '/' + name), bytes);
  }
  assert.throws(() => s.store.createFile('', 'large.md', '中'.repeat(100000)), /256 KiB/);
});

test('write failure preserves the original file and removes only its own temporary file', () => {
  const s = setup(); const doc = s.store.createFile('', 'important.md', 'original'); hooks.writeFailure = true;
  try { assert.throws(() => s.store.saveText(doc, 'draft'), /disk full/); }
  finally { resetHooks(); }
  assert.equal(fs.readFileSync(s.root + '/important.md', 'utf8'), 'original');
  assert.deepEqual(fs.readdirSync(s.root), ['important.md']);
});

test('rename refuses stale entries and never overwrites existing destinations', () => {
  const s = setup(); s.store.createFile('', 'one.md', 'one'); s.store.createFile('', 'two.md', 'two');
  const stale = s.entry('one.md'); fs.writeFileSync(s.root + '/one.md', 'updated!');
  assert.throws(() => s.store.rename(stale, 'other.md'), /文件已变化/);
  assert.throws(() => s.store.rename(s.entry('one.md'), 'two.md'), /同名/);
  assert.equal(fs.readFileSync(s.root + '/two.md', 'utf8'), 'two');
  assert.equal(s.store.rename(s.entry('one.md'), 'new.md'), 'new.md');
});

test('concurrent creation at commit is rejected by no-replace rename', () => {
  const s = setup(); hooks.beforeRename = (_source, dest) => fs.writeFileSync(dest, 'DSH won');
  try { assert.throws(() => s.store.createFile('', 'race.md', 'UI draft'), /destination exists/); }
  finally { resetHooks(); }
  assert.equal(fs.readFileSync(s.root + '/race.md', 'utf8'), 'DSH won');
  assert.deepEqual(fs.readdirSync(s.root), ['race.md']);
});

test('only empty directories may be deleted, including a file created during confirmation race', () => {
  const s = setup(); s.store.createDirectory('', 'empty'); s.store.delete(s.entry('empty'));
  s.store.createDirectory('', 'nonempty'); s.store.createFile('nonempty', 'keep.md', 'keep');
  assert.throws(() => s.store.delete(s.entry('nonempty')), /目录不为空/);
  s.store.createDirectory('', 'racing'); hooks.beforeRmdir = dir => fs.writeFileSync(dir + '/new.md', 'new');
  try { assert.throws(() => s.store.delete(s.entry('racing'))); }
  finally { resetHooks(); }
  assert.equal(fs.readFileSync(s.root + '/racing/new.md', 'utf8'), 'new');
});

test('document import/export preserves binary bytes and never imports over an existing file', async () => {
  const s = setup(); const input = path.join(temporary, 'picked.bin'); const output = path.join(temporary, 'saved.bin');
  const bytes = crypto.randomBytes(131073); fs.writeFileSync(input, bytes); fs.writeFileSync(output, 'old');
  await s.store.importDocument(pathToFileURL(input).href, '', 'import.bin');
  assert.deepEqual(fs.readFileSync(s.root + '/import.bin'), bytes);
  await assert.rejects(s.store.importDocument(pathToFileURL(input).href, '', 'import.bin'), /同名/);
  await s.store.exportDocument(s.entry('import.bin'), pathToFileURL(output).href);
  assert.deepEqual(fs.readFileSync(output), bytes);
  await assert.rejects(s.store.exportDocument(s.entry('import.bin'), pathToFileURL(s.root + '/import.bin').href), /不能是源文件/);
  assert.deepEqual(fs.readFileSync(s.root + '/import.bin'), bytes);
});

test('failed picker URI open cannot leave the service stuck transferring', async () => {
  const s = setup(); const missing = pathToFileURL(path.join(temporary, 'missing.bin')).href;
  await assert.rejects(s.store.importDocument(missing, '', 'missing.bin'));
  assert.equal(s.store.createFile('', 'still-usable.md', 'ok').text, 'ok');
  await assert.rejects(s.store.importDocument('https://example.com/file', '', 'bad.bin'), /系统文档/);
});

(async () => {
  try {
    for (const [name, run] of tests) { await run(); resetHooks(); console.log('PASS ' + name); }
    console.log(`${tests.length} Agent file workspace scenarios passed.`);
  } finally {
    assert.equal(fdPaths.size, 0, 'all descriptors closed');
    assert.equal(path.dirname(path.resolve(temporary)), path.resolve(os.tmpdir()));
    assert.ok(path.basename(temporary).startsWith('hdcctl-files-'));
    fs.rmSync(temporary, { recursive: true, force: true });
  }
})().catch(error => { console.error(error); process.exitCode = 1; });
