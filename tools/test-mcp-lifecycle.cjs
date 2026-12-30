/* Real McpServer source with mocked native sockets/background services.
 * No emulator, network listener, or permission request is used.
 * node tools/test-mcp-lifecycle.cjs [path/to/typescript.js]
 */
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.argv[2] || 'D:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const registry = { exports: {} };
vm.runInNewContext(ts.transpileModule(fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/hdc/McpRegistry.ets'), 'utf8'),
  { compilerOptions: { target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS } }).outputText, registry);
const source = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/hdc/McpServer.ets'), 'utf8');
const result = ts.transpileModule(source, {
  compilerOptions: { target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS },
  reportDiagnostics: true,
});
assert.equal(result.diagnostics.length, 0);
function deferred() { let resolve; const promise = new Promise(r => { resolve = r; }); return { promise, resolve }; }
async function until(predicate) {
  for (let i = 0; i < 100 && !predicate(); i++) await new Promise(setImmediate);
  assert.equal(predicate(), true, 'expected lifecycle stage reached');
}
function setup(options = {}) {
  const s = { config: options, sockets: [], logs: [], bgOwners: new Set(), capsuleOwners: new Set(),
    bgAcquires: [], capsuleAcquires: [], bgReleases: [], capsuleReleases: [] };
  const background = {
    async acquire(owner) { s.bgOwners.add(owner); s.bgAcquires.push(owner); if (s.config.bgGate) await s.config.bgGate; if (s.config.bgError) throw Error('background failed'); },
    async release(owner) { s.bgOwners.delete(owner); s.bgReleases.push(owner); },
    isRunning: () => s.bgOwners.size > 0,
    statusText: () => 'test',
  };
  const capsule = {
    async acquire(owner) { s.capsuleOwners.add(owner); s.capsuleAcquires.push(owner); if (s.config.capsuleGate) await s.config.capsuleGate; },
    async release(owner) { s.capsuleOwners.delete(owner); s.capsuleReleases.push(owner); if (s.config.capsuleReleaseError) throw Error('capsule failed'); },
  };
  const socket = { constructTCPSocketServerInstance() {
    const server = { closed: false, closeCount: 0, events: {},
      async listen(addr) { this.port = addr.port; this.listening = true; if (s.config.listenGate) await s.config.listenGate; if (s.config.listenError) throw Error('listen failed'); },
      on(name, cb) { this.events[name] = cb; },
      async close() { this.closed = true; this.closeCount++; },
    };
    s.sockets.push(server); return server;
  } };
  const modules = {
    './McpRegistry': registry.exports,
    '../runtime/RunService': { RunService: { get: () => ({}) } },
    './McpAccess': { McpAccess: class {} },
    '@kit.NetworkKit': { socket },
    '@kit.ArkTS': { util: { TextEncoder, TextDecoder: { create: () => ({ decodeToString: buffer => new TextDecoder().decode(buffer) }) } } },
    '../runtime/BackgroundGuard': { BackgroundGuard: { getInstance: () => background } },
    '../runtime/ExecutionCapsule': { ExecutionCapsule: { getInstance: () => capsule } },
    '@kit.ConnectivityKit': { wifiManager: { getIpInfo: () => ({ ipAddress: 0 }) } },
    './HdcClient': { errText: error => error.message },
  };
  const context = { exports: {}, require: name => modules[name] || {}, console, setTimeout, clearTimeout };
  vm.runInNewContext(result.outputText, context, { filename: 'McpServer.js' });
  s.newServer = () => { const server = new context.exports.McpServer({}, {}); server.onLog = line => s.logs.push(line); return server; };
  s.server = s.newServer();
  s.clean = () => {
    assert.equal(s.server.running, false);
    assert.equal(s.bgOwners.size, 0);
    assert.equal(s.capsuleOwners.size, 0);
    assert.equal(s.sockets.every(socket => socket.closed), true);
  };
  return s;
}
const cases = [];
const test = (name, run) => cases.push([name, run]);

test('stop during listen closes the late local socket without reviving service', async () => {
  const gate = deferred(); const s = setup({ listenGate: gate.promise });
  const starting = s.server.start(8899); await until(() => s.sockets.length === 1);
  const stopping = s.server.stop(); gate.resolve(); await Promise.all([starting, stopping]);
  s.clean(); assert.equal(s.bgAcquires.length, 0);
  assert.equal(s.logs.some(line => line.includes('已启动')), false);
});

test('stop during BackgroundGuard acquire cannot acquire capsule late', async () => {
  const gate = deferred(); const s = setup({ bgGate: gate.promise });
  const starting = s.server.start(8899); await until(() => s.bgAcquires.length === 1);
  const stopping = s.server.stop(); assert.equal(s.server.running, false);
  gate.resolve(); await Promise.all([starting, stopping]); s.clean();
  assert.equal(s.capsuleAcquires.length, 0);
  assert.equal(s.logs.some(line => line.includes('已启动')), false);
});

test('stop during capsule acquire releases both owners after late completion', async () => {
  const gate = deferred(); const s = setup({ capsuleGate: gate.promise });
  const starting = s.server.start(8899); await until(() => s.capsuleAcquires.length === 1);
  const stopping = s.server.stop(); gate.resolve(); await Promise.all([starting, stopping]); s.clean();
});

test('restart supersedes pending start and keeps only the new socket/owner', async () => {
  const gate = deferred(); const s = setup({ bgGate: gate.promise });
  const first = s.server.start(8899); await until(() => s.bgAcquires.length === 1);
  const second = s.server.start(8900); gate.resolve(); await Promise.all([first, second]);
  assert.equal(s.sockets[0].closed, true); assert.equal(s.sockets[1].closed, false);
  assert.equal(s.server.port, 8900); assert.equal(s.server.running, true);
  assert.equal(s.bgOwners.size, 1); assert.equal(s.capsuleOwners.size, 1);
  assert.notEqual(s.bgAcquires[0], s.bgAcquires[1]);
  assert.equal(s.logs.filter(line => line.includes('已启动')).length, 1);
  await s.server.stop(); s.clean();
});

test('queued start stop start obeys final intent without concurrent listeners', async () => {
  const s = setup();
  await Promise.all([s.server.start(8899), s.server.stop(), s.server.start(8900)]);
  assert.equal(s.sockets.length, 1); assert.equal(s.server.port, 8900);
  assert.equal(s.server.running, true); await s.server.stop(); s.clean();
});

test('failed listen closes socket and does not poison later lifecycle calls', async () => {
  const s = setup({ listenError: true }); await assert.rejects(s.server.start(8899), /listen failed/);
  s.clean(); s.config.listenError = false;
  await s.server.start(8899); assert.equal(s.server.running, true);
  await s.server.stop(); s.clean();
});

test('background acquire failure rolls back listener and all owners', async () => {
  const s = setup({ bgError: true }); await assert.rejects(s.server.start(8899), /background failed/);
  s.clean(); assert.equal(s.bgReleases.length, 1);
});

test('capsule release failure still releases background owner and permits restart', async () => {
  const s = setup(); await s.server.start(8899); s.config.capsuleReleaseError = true;
  await assert.rejects(s.server.stop(), /capsule failed/); s.clean();
  s.config.capsuleReleaseError = false; await s.server.start(8899);
  await s.server.stop(); s.clean();
});

test('fragmented UTF-8 bodies reuse one parsed header and preserve pipelined requests', async () => {
  const s = setup(); await s.server.start(8899);
  const conn = { handlers: {}, on(name, cb) { this.handlers[name] = cb; }, async close() {} };
  s.sockets[0].events.connect(conn);
  const seen = [], buffers = new Set();
  const parse = s.server.parseHeader.bind(s.server);
  let parsed = 0;
  s.server.parseHeader = bytes => { parsed++; return parse(bytes); };
  s.server.handle = async request => { seen.push(request.body); return ''; };
  s.server.send = async () => {};
  const feed = bytes => {
    conn.handlers.message({ message: Uint8Array.from(bytes).buffer });
    buffers.add(s.server.conns[0].buf.buffer);
  };
  const body = '中文'.repeat(50000);
  const header = Buffer.from('POST /mcp HTTP/1.1\r\nX-Test: 汉字\r\nContent-Length: ' + Buffer.byteLength(body) + '\r\n\r\n');
  for (const byte of header) feed([byte]);
  const bytes = Buffer.from(body);
  for (let i = 0; i < bytes.length - 1; i += 1000) feed(bytes.subarray(i, Math.min(i + 1000, bytes.length - 1)));
  assert.equal(parsed, 1); assert.equal(seen.length, 0);
  feed(Buffer.concat([bytes.subarray(-1), Buffer.from('POST /mcp HTTP/1.1\r\nContent-Length: 2\r\n\r\n{}')]));
  await until(() => seen.length === 2);
  assert.deepEqual(seen, [body, '{}']); assert.equal(parsed, 2);
  assert.ok(buffers.size < 12); assert.ok(s.server.conns[0].buf.length <= 65536);
  await s.server.stop(); s.clean();
});

test('late connects and messages from a stopped generation are rejected immediately', async () => {
  const s = setup(); await s.server.start(8899);
  const conn = { closed: false, handlers: {}, on(name, cb) { this.handlers[name] = cb; }, async close() { this.closed = true; } };
  s.sockets[0].events.connect(conn);
  let processed = 0; s.server.tryProcess = async () => { processed++; };
  const stopping = s.server.stop();
  conn.handlers.message({ message: new ArrayBuffer(0) });
  const late = { closed: false, async close() { this.closed = true; } };
  s.sockets[0].events.connect(late);
  assert.equal(processed, 0); assert.equal(late.closed, true);
  await stopping; assert.equal(conn.closed, true); s.clean();
});

test('MCP release leaves an independent AI owner intact; instances use distinct owners', async () => {
  const s = setup(); s.bgOwners.add('ai-1'); s.capsuleOwners.add('ai-1');
  const second = s.newServer();
  await Promise.all([s.server.start(8899), second.start(8900)]);
  assert.notEqual(s.bgAcquires[0], s.bgAcquires[1]);
  await s.server.stop(); assert.equal(s.bgOwners.size, 2); assert.equal(s.capsuleOwners.size, 2);
  await second.stop(); assert.deepEqual([...s.bgOwners], ['ai-1']); assert.deepEqual([...s.capsuleOwners], ['ai-1']);
});

(async () => {
  for (const [name, run] of cases) { await run(); console.log('PASS ' + name); }
  console.log(`${cases.length} MCP lifecycle scenarios passed.`);
})().catch(error => { console.error(error); process.exitCode = 1; });
