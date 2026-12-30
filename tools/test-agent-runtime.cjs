/* Tests the production AgentRuntime with actual temporary filesystem and SHA256
 * operations. Harmony resource/decompression, native Node and tool bridge APIs
 * are controlled doubles. No device, network or real AI configuration is used.
 * node tools/test-agent-runtime.cjs [path/to/typescript.js]
 * This does not replace SDK compilation or arm64 runtime/device validation.
 */
'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const vm = require('node:vm');
const crypto = require('node:crypto');
const ts = require(process.argv[2] ||
  'D:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const source = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/agent/AgentRuntime.ets'), 'utf8');
const compiled = ts.transpileModule(source, {
  compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2020 },
  reportDiagnostics: true,
});
assert.equal(compiled.diagnostics.length, 0, 'production service transpiles');

const fixtureRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'hdcctl-agent-runtime-'));
function insideFixture(target) {
  const resolved = path.resolve(target);
  assert.ok(resolved === fixtureRoot || resolved.startsWith(fixtureRoot + path.sep), 'cleanup stays within fixture');
  return resolved;
}
function deferred() {
  let resolve;
  const promise = new Promise(done => { resolve = done; });
  return { promise, resolve };
}
const entries = {
  'bridge/hdcctl-host.mjs': 'export const fixture = true;',
  'node_modules/@deepseek-ai/dsh/lib/bin.js': 'console.log("fixture");',
  'node_modules/@deepseek-ai/dsh-web-frontend/dist/index.html': '<main>fixture</main>',
};
const archiveData = Buffer.alloc(256 * 1024 + 317);
for (let i = 0; i < archiveData.length; i++) archiveData[i] = i % 251;
const archiveSha256 = crypto.createHash('sha256').update(archiveData).digest('hex');
const validManifest = {
  schemaVersion: 1, runtimeVersion: 'test-1', archiveSha256, dshVersion: 'fixture',
  files: Object.keys(entries).length,
  uncompressedBytes: Object.values(entries).reduce((total, text) => total + Buffer.byteLength(text), 0),
};
let fixtureNumber = 0;

function setup(options = {}) {
  const folder = options.folder || path.join(fixtureRoot, String(++fixtureNumber));
  fs.mkdirSync(folder, { recursive: true });
  const filesDir = folder.replaceAll('\\', '/');
  const rawFile = path.join(folder, 'resource.bin');
  const prefix = Buffer.from('raw-resource-prefix');
  fs.writeFileSync(rawFile, Buffer.concat([prefix, archiveData, Buffer.from('suffix') ]));
  const state = {
    storage: new Map(), events: [], monitors: new Map(), nextTimer: 1,
    rawCalls: 0, rawCloses: 0, unzipCalls: 0, nativeStarts: 0,
    readCalls: 0, writeCalls: 0, nativeOptions: null, rawFd: null,
    ready: deferred(), options,
    snapshot: {
      phase: 'idle', port: 0, bridgePort: 0, baseUrl: '', token: '', exitCode: 0,
      errorCode: '', errorMessage: '', pendingTools: 0, claimedTools: 0,
      stopRequested: false, restartRequired: false,
    },
  };
  const positions = new Map();
  const nodeAsync = (fn, ...args) => new Promise((resolve, reject) => fn(...args,
    (error, value) => error ? reject(error) : resolve(value)));
  const fileIo = {
    OpenMode: { READ_WRITE: fs.constants.O_RDWR, CREATE: fs.constants.O_CREAT, TRUNC: fs.constants.O_TRUNC },
    WhenceType: { SEEK_SET: 0 },
    accessSync: fs.existsSync,
    lstatSync: fs.lstatSync,
    lstat: target => fs.promises.lstat(target),
    mkdirSync: (target, recursive) => fs.mkdirSync(target, { recursive }),
    listFile: target => fs.promises.readdir(target),
    renameSync: fs.renameSync,
    readTextSync: target => fs.readFileSync(target, 'utf8'),
    async open(target, flags) {
      const fd = await nodeAsync(fs.open, target, flags);
      positions.set(fd, 0);
      return { fd };
    },
    lseek(fd, offset, whence) {
      assert.equal(whence, 0);
      positions.set(fd, offset);
      return offset;
    },
    async read(fd, buffer, readOptions = {}) {
      state.readCalls++;
      const position = (positions.get(fd) || 0) + (readOptions.offset || 0);
      const length = Math.min(readOptions.length || buffer.byteLength, 70001);
      const count = await nodeAsync(fs.read, fd, Buffer.from(buffer), 0, length, position);
      positions.set(fd, position + count);
      return count;
    },
    async write(fd, data, writeOptions = {}) {
      state.writeCalls++;
      const buffer = Buffer.from(data);
      const position = (positions.get(fd) || 0) + (writeOptions.offset || 0);
      const count = await nodeAsync(fs.write, fd, buffer, 0, Math.min(buffer.length, 50003), position);
      positions.set(fd, position + count);
      return count;
    },
    fsync: fd => nodeAsync(fs.fsync, fd),
    async close(file) { positions.delete(file.fd); await nodeAsync(fs.close, file.fd); },
    rmdir: target => fs.promises.rm(insideFixture(target), { recursive: true }),
    unlink: target => fs.promises.unlink(insideFixture(target)),
  };
  const bridge = {
    async init() {
      state.events.push('bridge:init');
      fs.mkdirSync(filesDir + '/agent/bridge', { recursive: true });
      fs.writeFileSync(this.manifestPath(), '{"tools":[]}');
    },
    manifestPath: () => filesDir + '/agent/bridge/mcp-tools.json',
    start() { state.events.push('bridge:start'); },
    async stop() { state.events.push('bridge:stop'); },
  };
  const modules = {
    '@kit.AbilityKit': {},
    '@kit.ArkTS': {
      url: { URL }, util: {
        TextDecoder: { create: () => ({ decodeToString: bytes => new TextDecoder('utf-8', { fatal: true }).decode(bytes) }) },
        TextEncoder: class { encodeInto(text) { return new TextEncoder().encode(text); } },
      },
    },
    '@kit.BasicServicesKit': {
      deviceInfo: { abiList: options.abi || 'arm64-v8a', sdkApiVersion: options.api || 26 },
      zlib: { async decompressFile(archive, stage) {
        state.unzipCalls++;
        assert.deepEqual(fs.readFileSync(archive), archiveData, 'copied exact resource slice');
        state.ready.resolve();
        if (options.decompressGate) await options.decompressGate.promise;
        for (const [relative, text] of Object.entries(entries)) {
          const target = path.join(stage, relative);
          fs.mkdirSync(path.dirname(target), { recursive: true });
          fs.writeFileSync(target, text);
        }
        if (options.extraFile) fs.writeFileSync(path.join(stage, 'extra'), 'extra');
      } },
    },
    '@kit.CoreFileKit': { fileIo, statfs: { getFreeSize: async () => options.freeBytes ?? 2 ** 40 } },
    '@kit.LocalizationKit': {},
    '@kit.CryptoArchitectureKit': { cryptoFramework: { createMd(name) {
      assert.equal(name, 'SHA256');
      const hash = crypto.createHash('sha256');
      return { update: async blob => { hash.update(blob.data); }, digest: async () => ({ data: hash.digest() }) };
    } } },
    '../hdc/McpServer': {},
    './bridge/AgentToolBridge': { AgentToolBridge: { getInstance: () => bridge } },
    './native/AgentNative': {
      dshHostGetSnapshotNative: () => ({ ...state.snapshot }),
      dshHostCancelTasksNative() { state.events.push('native:cancel-tasks'); return 1; },
      dshHostStartNative(opts) {
        state.events.push('native:start');
        state.nativeStarts++;
        state.nativeOptions = opts;
        state.snapshot = { ...state.snapshot, phase: 'running', port: 18991,
          baseUrl: 'http://127.0.0.1:18991/', token: 'private-fixture-token', ...options.startedSnapshot };
        return options.startResult || { ok: true };
      },
      async dshHostStopNative() {
        state.events.push('native:stop');
        state.snapshot = { ...state.snapshot, phase: 'exited', restartRequired: true, stopRequested: true };
        return true;
      },
    },
  };
  const sandbox = {
    exports: {}, require(name) { assert.ok(name in modules, name); return modules[name]; },
    AppStorage: { setOrCreate: (key, value) => state.storage.set(key, value) },
    setTimeout(callback, ms) {
      if (ms === 1000) { const id = state.nextTimer++; state.monitors.set(id, callback); return id; }
      return setTimeout(callback, ms);
    },
    clearTimeout(id) { if (!state.monitors.delete(id)) clearTimeout(id); },
  };
  vm.runInNewContext(compiled.outputText, sandbox, { filename: 'AgentRuntime.js' });
  const runtime = sandbox.exports.AgentRuntime.getInstance();
  const context = { filesDir,
    abilityInfo: { bundleName: 'com.example.fixture', name: 'EntryAbility', moduleName: 'entry' },
    async restartApp(want) { state.events.push('app:restart'); state.restartWant = want; },
    resourceManager: {
    async getRawFileContent(name) {
      assert.equal(name, 'agent-runtime-manifest.json');
      return new TextEncoder().encode(JSON.stringify({ ...validManifest, ...options.manifest }));
    },
    async getRawFd(name) {
      assert.equal(name, 'agent-runtime.zip');
      state.rawCalls++;
      state.rawFd = fs.openSync(rawFile, 'r');
      positions.set(state.rawFd, 0);
      return { fd: state.rawFd, offset: prefix.length, length: archiveData.length };
    },
    async closeRawFd() {
      state.rawCloses++;
      positions.delete(state.rawFd);
      fs.closeSync(state.rawFd);
      state.rawFd = null;
    },
  } };
  return { runtime, context, state, folder, filesDir,
    initialize: () => runtime.init(context, {}),
    status: () => state.storage.get('agentRuntimeState'),
    error: () => state.storage.get('agentRuntimeError'),
    noTemps() {
      assert.ok(fs.readdirSync(filesDir + '/agent/runtime').every(name => !/^\.(stage|archive)-/.test(name)));
      assert.equal(state.rawCalls, state.rawCloses, 'all resource descriptors closed');
    },
  };
}

const cases = [];
function test(name, body) { cases.push({ name, body }); }

test('verified install handles raw offset, short reads/writes and starts bridge before Node', async () => {
  const t = setup();
  await t.initialize();
  fs.writeFileSync(t.runtime.workspacePath() + '/keep.txt', 'user workspace');
  fs.writeFileSync(t.filesDir + '/agent/home/keep.txt', 'user config');
  await t.runtime.start();
  assert.equal(t.status(), 'running');
  assert.ok(t.state.readCalls > 2 && t.state.writeCalls > 4);
  assert.ok(t.state.events.indexOf('bridge:start') < t.state.events.indexOf('native:start'));
  assert.equal(t.state.nativeOptions.env.HDCCTL_TOOL_MANIFEST, t.filesDir + '/agent/bridge/mcp-tools.json');
  assert.equal(t.state.nativeOptions.env.DSH_HOME, t.filesDir + '/agent/home');
  assert.equal(t.state.nativeOptions.workspaceRoot, t.runtime.workspacePath());
  assert.equal(new URL(t.state.storage.get('agentRuntimeUrl')).searchParams.get('token'), 'private-fixture-token');
  assert.ok(fs.existsSync(t.state.nativeOptions.runtimeRoot + '/.hdcctl-installed.json'));
  assert.equal(fs.readFileSync(t.runtime.workspacePath() + '/keep.txt', 'utf8'), 'user workspace');
  assert.equal(fs.readFileSync(t.filesDir + '/agent/home/keep.txt', 'utf8'), 'user config');
  t.noTemps();
  const cache = setup({ folder: t.folder });
  await cache.initialize();
  await cache.runtime.start();
  assert.equal(cache.status(), 'running');
  assert.equal(cache.state.rawCalls, 0, 'valid installed cache skips archive copy');
  assert.equal(cache.state.unzipCalls, 0);
});

test('bad SHA256 is rejected before decompression and leaves no installation', async () => {
  const t = setup({ manifest: { archiveSha256: '0'.repeat(64) } });
  await t.initialize(); await t.runtime.start();
  assert.equal(t.status(), 'error'); assert.match(t.error(), /SHA-256/);
  assert.equal(t.state.unzipCalls, 0); assert.equal(t.state.nativeStarts, 0); t.noTemps();
});

test('extracted tree must match the embedded count and bytes', async () => {
  const t = setup({ extraFile: true });
  await t.initialize(); await t.runtime.start();
  assert.equal(t.status(), 'error'); assert.match(t.error(), /清单范围|数量/);
  assert.equal(t.state.nativeStarts, 0); t.noTemps();
});

test('stop during extraction cancels launch and preserves persistent state', async () => {
  const gate = deferred(); const t = setup({ decompressGate: gate });
  await t.initialize();
  fs.writeFileSync(t.runtime.workspacePath() + '/keep.txt', 'keep');
  const starting = t.runtime.start(); await t.state.ready.promise;
  const stopping = t.runtime.stop(); gate.resolve();
  await Promise.all([starting, stopping]);
  assert.equal(t.status(), 'idle'); assert.equal(t.state.nativeStarts, 0);
  assert.equal(fs.readFileSync(t.runtime.workspacePath() + '/keep.txt', 'utf8'), 'keep'); t.noTemps();
});

test('x86 reports unsupported while still initializing the real tool schema path', async () => {
  const t = setup({ abi: 'x86_64' });
  await t.initialize(); await t.runtime.start();
  assert.equal(t.status(), 'unsupported'); assert.equal(t.state.rawCalls, 0);
  assert.equal(t.state.nativeStarts, 0); assert.ok(t.state.events.includes('bridge:init'));
});

test('bootstrap failures remain failures and redact credentials', async () => {
  const t = setup({ startedSnapshot: { phase: 'error', restartRequired: true, errorCode: 'node_version',
    errorMessage: 'Node 24.2 cannot satisfy DSH engine; token=private-fixture-token api_key=sk-fixtureSecret123' } });
  await t.initialize(); await t.runtime.start();
  assert.equal(t.status(), 'error'); assert.match(t.error(), /Node 24.2/);
  assert.ok(!t.error().includes('private-fixture-token') && !t.error().includes('fixtureSecret123'));
  assert.equal(t.state.storage.get('agentRuntimeUrl'), '');
  assert.ok(t.state.events.indexOf('native:stop') < t.state.events.lastIndexOf('bridge:stop'));
});

test('ready snapshot must contain matching loopback port and authentication', async () => {
  for (const startedSnapshot of [
    { baseUrl: 'https://example.com:18991/' }, { baseUrl: 'http://127.0.0.1:18992/' },
    { baseUrl: 'http://127.0.0.1:18991/?token=wrong' }, { token: '' },
  ]) {
    const t = setup({ startedSnapshot });
    await t.initialize(); await t.runtime.start();
    assert.equal(t.status(), 'error'); assert.equal(t.state.storage.get('agentRuntimeUrl'), '');
    assert.ok(t.state.events.includes('native:stop'));
  }
});

test('post-start native exit clears private URL and stops bridge', async () => {
  const t = setup(); await t.initialize(); await t.runtime.start();
  t.state.snapshot = { ...t.state.snapshot, phase: 'exited', exitCode: 3, restartRequired: true };
  const callback = [...t.state.monitors.values()][0];
  callback(); await Promise.resolve();
  assert.equal(t.status(), 'error'); assert.match(t.error(), /3/);
  assert.equal(t.state.storage.get('agentRuntimeUrl'), '');
  assert.equal(t.state.events.at(-1), 'bridge:stop');
});

test('concurrent starts share preparation and explicit stop reports process restart requirement', async () => {
  const gate = deferred(); const t = setup({ decompressGate: gate });
  await t.initialize(); const first = t.runtime.start(); const second = t.runtime.start();
  await t.state.ready.promise; gate.resolve(); await Promise.all([first, second]);
  assert.equal(t.state.nativeStarts, 1); assert.equal(t.state.unzipCalls, 1);
  await t.runtime.stop();
  assert.equal(t.status(), 'error'); assert.match(t.error(), /重新打开应用/);
  await t.runtime.start(); assert.equal(t.state.nativeStarts, 1, 'embedded Node cannot restart in one process');
});

test('insufficient disk space closes resource and never extracts or launches', async () => {
  const t = setup({ freeBytes: 1 }); await t.initialize(); await t.runtime.start();
  assert.equal(t.status(), 'error'); assert.match(t.error(), /存储空间不足/);
  assert.equal(t.state.unzipCalls, 0); assert.equal(t.state.nativeStarts, 0); t.noTemps();
});

test('task cancellation keeps the engine, URL and bridge usable; explicit restart waits for shutdown', async () => {
  const t = setup(); await t.initialize(); await t.runtime.start();
  const url = t.state.storage.get('agentRuntimeUrl');
  t.runtime.cancelTasks();
  assert.equal(t.state.events.at(-1), 'native:cancel-tasks');
  assert.equal(t.status(), 'running'); assert.equal(t.state.storage.get('agentRuntimeUrl'), url);
  assert.ok(!t.state.events.includes('native:stop') && !t.state.events.includes('bridge:stop'));
  await t.runtime.start(); assert.equal(t.state.nativeStarts, 1);
  await t.runtime.restartApp();
  assert.ok(t.state.events.indexOf('native:stop') < t.state.events.indexOf('app:restart'));
  assert.equal(t.state.storage.get('agentRuntimeRestartRequired'), true);
  assert.deepEqual(JSON.parse(JSON.stringify(t.state.restartWant)),
    { bundleName: 'com.example.fixture', abilityName: 'EntryAbility', moduleName: 'entry' });
  const old = setup({ api: 21 }); await old.initialize();
  await assert.rejects(old.runtime.restartApp(), /最近任务/);
  assert.ok(!old.state.events.includes('app:restart'));
});

(async () => {
  let passed = 0;
  try {
    for (const { name, body } of cases) {
      await body(); passed++;
      console.log('PASS ' + name);
    }
    console.log(`${passed}/${cases.length} AgentRuntime tests passed.`);
  } finally {
    fs.rmSync(insideFixture(fixtureRoot), { recursive: true, force: true });
  }
})().catch(error => { console.error(error); process.exitCode = 1; });
