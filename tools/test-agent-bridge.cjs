/* Native/ArkTS adapter + real DSH 0.2.3-alpha.4 defineTool integration tests.
 * Uses temporary local files and an authenticated loopback test server only.
 * No device, model API, existing script library, or user account is touched.
 * node tools/test-agent-bridge.cjs [path/to/typescript.js]
 */
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const vm = require('node:vm');
const http = require('node:http');
const crypto = require('node:crypto');
const { pathToFileURL } = require('node:url');
const repo = path.resolve(__dirname, '..');
const ts = require(process.argv[2] || 'D:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const temporary = fs.mkdtempSync(path.join(os.tmpdir(), 'hdcctl-agent-bridge-'));
const cases = [];
const test = (name, run) => cases.push([name, run]);
function gate() { let resolve; const promise = new Promise(r => { resolve = r; }); return { promise, resolve }; }
async function until(predicate) {
  for (let i = 0; i < 300 && !predicate(); i++) await new Promise(setImmediate);
  assert.equal(predicate(), true, 'expected async stage reached');
}
class Encoder { encodeInto(text) { return new TextEncoder().encode(text); } }
const util = {
  TextEncoder: Encoder,
  TextDecoder: { create: () => ({ decodeToString: b => new TextDecoder().decode(b) }) },
  generateRandomUUID: () => crypto.randomUUID(),
  Base64Helper: class { decodeSync(text) { return Buffer.from(text, 'base64'); } },
};
function compile(relative, modules) {
  const result = ts.transpileModule(fs.readFileSync(path.join(repo, relative), 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS }, reportDiagnostics: true,
  });
  assert.equal(result.diagnostics.length, 0, relative);
  const context = { exports: {}, require: name => modules[name] || {}, console: { info() {} }, setTimeout, clearTimeout };
  vm.runInNewContext(result.outputText, context, { filename: relative });
  return context.exports;
}
const jsonModule = compile('entry/src/main/ets/hdc/Json.ets', {});
const mcpModule = compile('entry/src/main/ets/hdc/McpServer.ets', { '@kit.ArkTS': { util } });
const nativeMcp = new mcpModule.McpServer({}, {});
const sourceDefinitions = nativeMcp.toolsJsonForLlm();
assert.equal(JSON.parse(sourceDefinitions).length, 43, 'real MCP registry includes screen OCR among 43 tools');
const fileApi = {
  OpenMode: { CREATE: 1, READ_WRITE: 2, TRUNC: 4 },
  mkdirSync: (p, recursive) => fs.mkdirSync(p, { recursive }),
  openSync: p => ({ fd: fs.openSync(p, 'w+') }),
  writeSync: (fd, value) => fs.writeSync(fd, Buffer.from(value)),
  closeSync: file => fs.closeSync(file.fd),
  renameSync: fs.renameSync, unlinkSync: fs.unlinkSync,
  listFileSync: fs.readdirSync,
};
async function nativeSetup(config = {}) {
  const s = { config, calls: [], bg: new Set(), capsule: new Set(), capsuleAcquires: [],
    cancelled: new Set(), finishes: new Map(), waiters: new Map() };
  s.filesDir = path.join(temporary, crypto.randomUUID()); fs.mkdirSync(s.filesDir);
  const guard = {
    async acquire(owner) { s.bg.add(owner); if (s.config.bgGate) await s.config.bgGate; },
    async release(owner) { s.bg.delete(owner); },
  };
  const capsule = {
    async acquire(owner) { s.capsule.add(owner); s.capsuleAcquires.push(owner); },
    async release(owner) { s.capsule.delete(owner); }, updateStatus() {},
  };
  s.mcp = { toolsJsonForLlm: () => sourceDefinitions,
    async callToolPublic(name, args, stopFlag) {
      s.calls.push({ name, args, stopFlag });
      if (s.config.execute) return s.config.execute(name, args, stopFlag);
      return { text: 'ok', imageB64: '', isError: false };
    },
  };
  const native = {
    async dshHostClaimNative() { return null; },
    dshHostIsCancelled: id => s.cancelled.has(id),
    dshHostFinishNative(result) {
      s.finishes.set(result.requestId, result); s.waiters.get(result.requestId)?.(result);
      return !s.config.rejectFinish;
    },
  };
  const module = compile('entry/src/main/ets/agent/bridge/AgentToolBridge.ets', {
    '@kit.ArkTS': { util }, '@kit.CoreFileKit': { fileIo: fileApi },
    '../../hdc/McpServer': mcpModule, '../../hdc/Json': jsonModule,
    '../../runtime/BackgroundGuard': { BackgroundGuard: { getInstance: () => guard } },
    '../../runtime/ExecutionCapsule': { ExecutionCapsule: { getInstance: () => capsule } },
    '../native/AgentNative': native,
    '../AgentSshService': { AgentSshService: { getInstance: () => ({ init() {}, profileJson: () => s.config.sshProfile || '{"enabled":false}' }) } },
    '../PhoneCalendar': { PhoneCalendar: { getInstance: () => ({ init() {},
      execute: (...args) => s.config.calendarExecute(...args),
    }) } },
    '../runtime/PythonRuntime': { PythonRuntime: { getInstance: () => ({ init() {},
      execute: (...args) => s.config.pythonExecute(...args),
    }) } },
  });
  s.bridge = new module.AgentToolBridge();
  await s.bridge.init({ filesDir: s.filesDir }, s.mcp);
  s.bridge.running = true; s.bridge.epoch = 1;
  s.send = (tool, args, overrides = {}) => {
    const claim = { requestId: crypto.randomUUID(), tool, argsJson: JSON.stringify(args), deadlineMs: Date.now() + 60000, ...overrides };
    const completed = new Promise(resolve => s.waiters.set(claim.requestId, resolve));
    s.bridge.dispatch(claim, s.bridge.epoch);
    return { claim, completed };
  };
  s.invoke = (name, args = {}, overrides = {}) => s.send('hdcctl_mcp', { name, arguments: args }, overrides);
  s.settled = () => until(() => s.bridge.inFlight.size === 0 && s.bg.size === 0 && s.capsule.size === 0);
  return s;
}

test('manifest uses the real 43-tool registry and preserves revision requirements', async () => {
  const s = await nativeSetup();
  const manifest = JSON.parse(fs.readFileSync(s.bridge.manifestPath(), 'utf8'));
  assert.deepEqual(manifest.tools, JSON.parse(sourceDefinitions));
  assert.ok(manifest.tools.find(t => t.function.name === 'update_script').function.parameters.required.includes('expected_updated_at'));
  const ocr = manifest.tools.find(t => t.function.name === 'screen_ocr').function.parameters;
  assert.deepEqual(ocr.properties.roi.required, ['x', 'y', 'width', 'height']);
  assert.equal(ocr.additionalProperties, false);
  assert.equal(ocr.properties.max_lines.maximum, 200);
});

test('screen OCR receives ROI and the native cancellation flag', async () => {
  const pending = gate();
  const s = await nativeSetup({ execute: async (name, args, stop) => {
    assert.equal(name, 'screen_ocr');
    assert.equal(args.get('roi').get('x').num, 120);
    await pending.promise;
    assert.equal(stop(), true, 'OCR sees cancellation while native recognition may still be finishing');
    return { text: 'OCR cancelled', imageB64: '', isError: true };
  } });
  const request = s.invoke('screen_ocr', { roi: { x: 120, y: 200, width: 320, height: 640 } });
  await until(() => s.calls.length === 1);
  s.cancelled.add(request.claim.requestId); pending.resolve();
  const result = await request.completed;
  assert.equal(result.success, false);
  await s.settled();
});

test('script CRUD routes directly without starting external MCP or requiring HDC', async () => {
  const s = await nativeSetup();
  const response = await s.invoke('update_script', { id: 'saved', content: '中文\ndelay 3', expected_updated_at: 42 }).completed;
  assert.equal(response.success, true);
  assert.equal(s.calls[0].args.get('expected_updated_at').num, 42);
  assert.equal(s.calls[0].args.getStr('content'), '中文\ndelay 3'); await s.settled();
});

test('SSH credentials use only the internal authenticated route and never become manifest tools or result files', async () => {
  const profile = JSON.stringify({ enabled: true, password: 'fixture-secret-only-internal' });
  const s = await nativeSetup({ sshProfile: profile });
  const result = await s.send('hdcctl_ssh_profile', {}).completed;
  assert.equal(result.success, true); assert.ok(result.output === profile);
  const manifest = JSON.parse(fs.readFileSync(s.bridge.manifestPath(), 'utf8'));
  assert.equal(manifest.tools.some(tool => /ssh_profile/.test(tool.function.name)), false);
  assert.deepEqual(fs.readdirSync(path.join(s.filesDir, 'agent/bridge/results')), []);
  assert.equal(s.calls.length, 0); await s.settled();
});

test('calendar service routes without HDC and receives native cancellation while releasing owners', async () => {
  const pending = gate(); let entered = false;
  const s = await nativeSetup({ calendarExecute: async (args, stop) => {
    assert.equal(args.getStr('action'), 'update');
    assert.equal(args.getStr('expected_version'), 'a'.repeat(64));
    entered = true; await pending.promise;
    assert.equal(stop(), true); throw new Error('[CALENDAR_CANCELLED] cancelled');
  } });
  const request = s.send('hdcctl_calendar', { action: 'update', event_id: 41,
    expected_version: 'a'.repeat(64), event: { title: '新标题' } });
  await until(() => entered); s.cancelled.add(request.claim.requestId); pending.resolve();
  const result = await request.completed;
  assert.equal(result.success, false); assert.match(result.error, /CALENDAR_CANCELLED/);
  assert.equal(s.calls.length, 0, 'calendar must not fall back to HDC UI control'); await s.settled();
});

test('large Chinese script result is lossless and never crosses the inline buffer limit', async () => {
  const body = '# 完整正文\n'.repeat(12000);
  const s = await nativeSetup({ execute: async () => ({ text: body, imageB64: '', isError: false }) });
  const response = await s.invoke('get_script', { id: 'test' }).completed;
  assert.ok(Buffer.byteLength(response.output) < 40960);
  const envelope = JSON.parse(response.output);
  assert.equal(JSON.parse(fs.readFileSync(envelope.payloadPath, 'utf8')).text, body); await s.settled();
});

test('image byte views are written exactly, without pooled-buffer prefix/suffix bytes', async () => {
  const bytes = Buffer.from([255, 216, 1, 2, 3, 255, 217]);
  const s = await nativeSetup({ execute: async () => ({ text: 'screen', imageB64: bytes.toString('base64'), isError: false }) });
  const response = await s.invoke('screenshot').completed;
  const payload = JSON.parse(response.output);
  assert.deepEqual(fs.readFileSync(payload.imagePath), bytes); await s.settled();
});

test('UI calls serialize, queued cancellation prevents action, non-UI calls stay concurrent', async () => {
  const blocked = gate();
  const s = await nativeSetup({ execute: async name => {
    if (name === 'tap') await blocked.promise;
    return { text: name, imageB64: '', isError: false };
  } });
  const first = s.invoke('tap', { x: 1, y: 2 }); await until(() => s.calls.length === 1);
  const second = s.invoke('swipe', { x1: 1, y1: 2, x2: 3, y2: 4 });
  s.cancelled.add(second.claim.requestId);
  const independent = await s.invoke('list_scripts').completed;
  assert.equal(independent.success, true); assert.equal(s.calls.some(c => c.name === 'swipe'), false);
  blocked.resolve(); await first.completed;
  assert.equal((await second.completed).success, false); await s.settled();
});

test('claimed cancellation reaches run_script stopFlag and suppresses a stale success', async () => {
  const blocked = gate(); let observed = false;
  const s = await nativeSetup({ execute: async (_name, _args, stopFlag) => {
    await blocked.promise; observed = stopFlag();
    return { text: 'partial', imageB64: '', isError: false };
  } });
  const request = s.invoke('run_script', { script: 'delay 3000\ntap 1 2' }); await until(() => s.calls.length === 1);
  s.cancelled.add(request.claim.requestId); blocked.resolve();
  assert.equal((await request.completed).success, false); assert.equal(observed, true); await s.settled();
});

test('stop during guard acquisition does not acquire capsule late or leak ownership', async () => {
  const blocked = gate(); const s = await nativeSetup({ bgGate: blocked.promise });
  const request = s.invoke('tap', { x: 1, y: 2 }); await until(() => s.bg.size === 1);
  await s.bridge.stop(); blocked.resolve();
  assert.equal((await request.completed).success, false); await s.settled();
  assert.equal(s.calls.length, 0); assert.equal(s.capsuleAcquires.length, 0);
});

test('fast turn end while start awaits permissions releases run owners', async () => {
  const blocked = gate(); const s = await nativeSetup({ bgGate: blocked.promise });
  await s.send('hdcctl_activity', { event: 'start', runId: 'run-1', text: 'thinking' }).completed;
  await s.send('hdcctl_activity', { event: 'end', runId: 'run-1' }).completed;
  blocked.resolve(); await s.settled();
  assert.equal(s.bridge.activeRuns.size, 0); assert.equal(s.capsuleAcquires.length, 0);
});

test('malformed JSON, non-object args, unknown tools and expired requests never execute', async () => {
  const s = await nativeSetup();
  for (const response of [
    s.invoke('tap', {}, { argsJson: '{broken' }), s.invoke('tap', {}, { argsJson: '[]' }),
    s.invoke('unregistered'), s.invoke('tap', {}, { deadlineMs: Date.now() - 1 }),
  ]) assert.equal((await response.completed).success, false);
  assert.equal(s.calls.length, 0); await s.settled();
});

test('rejected native finish cleans newly written images and payloads', async () => {
  const s = await nativeSetup({ rejectFinish: true, execute: async () => ({ text: '字'.repeat(50000), imageB64: 'YWJj', isError: false }) });
  await s.invoke('screenshot').completed; await s.settled();
  assert.equal(fs.readdirSync(s.bridge.resultsRoot).length, 0);
});

test('Python parent does not hold the UI queue required by its own phone tool child', async () => {
  const s = await nativeSetup();
  s.config.pythonExecute = async () => {
    const child = await s.invoke('tap', { x: 1, y: 2 }).completed;
    assert.equal(child.success, true);
    return '{"ok":true,"stdout":"child completed","stderr":""}';
  };
  const parent = await s.send('hdcctl_python', { code: 'import hdc' }).completed;
  assert.equal(JSON.parse(parent.output).stdout, 'child completed'); await s.settled();
});

test('Python runtime observes parent cancellation and all tool owners are released', async () => {
  const blocked = gate(); let stop;
  const s = await nativeSetup({ pythonExecute: async (_id, _args, cancelled) => {
    stop = cancelled; await blocked.promise;
    assert.equal(cancelled(), true); return '{"ok":true,"stdout":"stale","stderr":""}';
  } });
  const parent = s.send('hdcctl_python', { code: 'while True: pass' });
  await until(() => stop !== undefined); s.cancelled.add(parent.claim.requestId); blocked.resolve();
  assert.equal((await parent.completed).success, false); await s.settled();
});

let server;
let pluginDir;
let plugin;
let client;
let contextSymbol;
const wire = { requests: [], mode: 'success', result: { version: 1, text: 'ok', isError: false }, stopRequested: false };
async function setupPlugin() {
  const runtime = path.join(repo, 'runtime/dsh');
  assert.ok(fs.existsSync(path.join(runtime, 'node_modules/@deepseek-ai/dsh-tools/lib/index.js')), 'install fixed DSH runtime first');
  pluginDir = fs.mkdtempSync(path.join(runtime, '.test-agent-bridge-'));
  for (const name of fs.readdirSync(path.join(repo, 'entry/src/main/resources/rawfile/agent_bridge')).filter(name => name.endsWith('.mjs'))) {
    fs.copyFileSync(path.join(repo, 'entry/src/main/resources/rawfile/agent_bridge', name), path.join(pluginDir, name));
  }
  const token = crypto.randomBytes(24).toString('hex');
  server = http.createServer((req, res) => {
    assert.equal(req.headers.authorization, `Bearer ${token}`, 'all bridge routes require bearer token');
    req.setEncoding('utf8'); // Decode multibyte characters across TCP chunk boundaries.
    let data = ''; req.on('data', chunk => { data += chunk; });
    req.on('end', () => {
      const body = data ? JSON.parse(data) : null;
      wire.requests.push({ route: req.url, body });
      if (req.url === '/v1/tool/execute') {
        const stateHeader = fs.readFileSync(path.join(repo, 'entry/src/main/cpp/agent/agent_state.h'), 'utf8');
        const nativeDeadline = Number(stateHeader.match(/MAX_DEADLINE_MS\s*=\s*(\d+)/)[1]);
        assert.ok(body.deadlineMs > Date.now() && body.deadlineMs - Date.now() <= nativeDeadline,
          'submitted deadline must satisfy the actual native AgentState contract');
      }
      res.setHeader('Content-Type', 'application/json');
      if (req.url === '/v1/control') { res.end(JSON.stringify({ stopRequested: wire.stopRequested })); return; }
      if (req.url === '/v1/tool/cancel') { res.end('{"ok":true}'); return; }
      if (wire.mode === 'hang' && body.tool === 'hdcctl_mcp') return;
      if (wire.mode === 'http-error') { res.statusCode = 401; res.end('{}'); return; }
      res.end(JSON.stringify({ ok: true, output: JSON.stringify(wire.result), exitCode: 0 }));
    });
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  process.env.HDCCTL_TOOL_BRIDGE_PORT = String(server.address().port);
  process.env.HDCCTL_TOOL_BRIDGE_TOKEN = token;
  const s = await nativeSetup(); process.env.HDCCTL_TOOL_MANIFEST = s.bridge.manifestPath();
  plugin = await import(pathToFileURL(path.join(pluginDir, 'hdcctl-tools.mjs')));
  client = await import(pathToFileURL(path.join(pluginDir, 'bridge-client.mjs')));
  const cordis = await import(pathToFileURL(path.join(runtime, 'node_modules/@deepseek-ai/cordis/lib/index.js')));
  contextSymbol = cordis.Context.root;
}
function fakeContext(services = {}) {
  const tools = new Map(); const listeners = new Map();
  const ctx = { tools: { register: tool => tools.set(tool.name, tool) },
    systemPrompt: { section() {} }, on: (event, handler) => listeners.set(event, handler),
    get: key => services[key], [contextSymbol]: { fiber: { async dispose() { ctx.rootDisposed = true; } } },
  };
  return { ctx, tools, listeners };
}

test('real DSH defineTool registers all 43 prefixed tools with original required fields', async () => {
  await setupPlugin(); const { ctx, tools } = fakeContext(); const dispose = plugin.apply(ctx);
  try {
    assert.equal([...tools.keys()].filter(name => name.startsWith('hdc_')).length, 43);
    assert.equal([...tools.keys()].filter(name => name.startsWith('browser_')).length, 7);
    assert.ok(tools.has('phone_python'));
    assert.ok(tools.has('phone_calendar'));
    for (const entry of JSON.parse(sourceDefinitions)) {
      const tool = tools.get('hdc_' + entry.function.name);
      assert.deepEqual(tool.parameters.required || [], entry.function.parameters.required || []);
      if (entry.function.name !== 'screen_ocr') {
        assert.deepEqual(tool.parameters.properties, entry.function.parameters.properties);
      }
    }
    const ocr = tools.get('hdc_screen_ocr').parameters.properties;
    assert.deepEqual(ocr.roi.required, ['x', 'y', 'width', 'height']);
    assert.equal(ocr.roi.additionalProperties, false);
    assert.equal(ocr.max_dimension.minimum, undefined);
    assert.equal(ocr.max_dimension.default, 1600);
    assert.match(ocr.max_dimension.description, />= 320, <= 4096/);
    assert.match(ocr.roi.properties.width.description, />= 1, <= 32768/);
    await assert.rejects(tools.get('hdc_update_script').execute({ id: 'x' }, {}));
  } finally { dispose(); }
});

test('real DSH calendar schema and transport preserve observed IDs, version and partial patch', async () => {
  const { ctx, tools } = fakeContext(); const dispose = plugin.apply(ctx);
  try {
    const tool = tools.get('phone_calendar');
    assert.deepEqual(tool.parameters.required, ['action']);
    assert.equal(tool.parameters.properties.event.additionalProperties, false);
    const before = wire.requests.length;
    await assert.rejects(tool.execute({ action: 'delete_calendar' }, {}));
    assert.equal(wire.requests.length, before);
    wire.mode = 'success'; wire.result = { status: 'updated', calendar_id: 7, event_id: 41 };
    const args = { action: 'update', calendar_id: 7, event_id: 41,
      expected_version: 'c'.repeat(64), event: { title: '日程标题', reminder_minutes: [] } };
    const output = await tool.execute(args, {});
    assert.equal(JSON.parse(output.text).event_id, 41);
    const sent = wire.requests.findLast(request => request.body?.tool === 'hdcctl_calendar');
    assert.deepEqual(sent.body.args, args);
    assert.ok(sent.body.deadlineMs - Date.now() <= 90000);
    const abort = new AbortController(); abort.abort();
    await assert.rejects(tool.execute({ action: 'list_calendars' }, { signal: abort.signal }), /abort/i);
  } finally { dispose(); }
});

test('real DSH OCR tool rejects out-of-range input before dispatch and preserves valid ROI', async () => {
  const { ctx, tools } = fakeContext(); const dispose = plugin.apply(ctx);
  try {
    const before = wire.requests.length;
    for (const args of [{ max_lines: 201 }, { max_dimension: 319 },
      { roi: { x: 0, y: 0, width: 0, height: 10 } }]) {
      await assert.rejects(tools.get('hdc_screen_ocr').execute(args, {}), /numeric constraints/);
    }
    assert.equal(wire.requests.length, before, 'invalid OCR inputs never reach host transport');
    wire.mode = 'success'; wire.result = { version: 1, text: '{"lines":[]}', isError: false };
    const args = { max_lines: 20, roi: { x: 100, y: 200, width: 500, height: 600 } };
    await tools.get('hdc_screen_ocr').execute(args, {});
    const sent = wire.requests.findLast(r => r.body?.tool === 'hdcctl_mcp');
    assert.deepEqual(sent.body.args, { name: 'screen_ocr', arguments: args });
  } finally { dispose(); }
});

test('real DSH tool passes script content and expected_updated_at unchanged over authenticated HTTP', async () => {
  const { ctx, tools } = fakeContext(); const dispose = plugin.apply(ctx);
  try {
    wire.mode = 'success'; wire.result = { version: 1, text: '完整结果', isError: false };
    const args = { id: 'saved', content: '# 中文\ndelay 3', expected_updated_at: 123456 };
    const result = await tools.get('hdc_update_script').execute(args, {});
    assert.equal(result.text, '完整结果');
    const sent = wire.requests.findLast(r => r.body?.tool === 'hdcctl_mcp');
    assert.deepEqual(sent.body.args, { name: 'update_script', arguments: args });
  } finally { dispose(); }
});

test('file-backed response is read fully and only its own payload file is removed', async () => {
  const manifest = plugin.loadManifest();
  const file = path.join(manifest.resultsRoot, `hdc-${Date.now()}-${crypto.randomUUID()}.json`);
  const text = '长中文结果\n'.repeat(18000);
  fs.writeFileSync(file, JSON.stringify({ version: 1, isError: false, text }));
  const result = plugin.readPayload(JSON.stringify({ version: 1, payloadPath: file }), manifest.resultsRoot);
  assert.equal(result.text, text); assert.equal(fs.existsSync(file), false);
  const outside = path.join(temporary, 'private.json'); fs.writeFileSync(outside, '{}');
  assert.throws(() => plugin.readPayload(JSON.stringify({ version: 1, payloadPath: outside }), manifest.resultsRoot), /outside/);
  assert.equal(fs.existsSync(outside), true);
});

test('screenshot becomes a real DSH image attachment with unchanged bytes', async () => {
  const manifest = plugin.loadManifest(); const bytes = Buffer.from([255, 216, 1, 2, 255, 217]);
  const file = path.join(manifest.resultsRoot, `hdc-${Date.now()}-${crypto.randomUUID()}.jpg`); fs.writeFileSync(file, bytes);
  const { ctx, tools } = fakeContext({
    llm: { async resolveModelInfo() { return { inputModalities: ['text', 'image'] }; } },
    attachments: { async saveImage(input) {
      assert.deepEqual(input.data, bytes);
      return { attachmentId: 'image-1', mediaType: 'image/jpeg', bytes: bytes.length, width: 1, height: 1 };
    } },
  });
  const dispose = plugin.apply(ctx);
  try {
    wire.result = { version: 1, isError: false, text: 'screen', imagePath: file, imageMimeType: 'image/jpeg' };
    const tool = tools.get('hdc_screenshot');
    const output = await tool.execute({}, { agent: { options: { provider: 'test', model: 'vision' } } });
    assert.equal(output.image.attachmentId, 'image-1');
    assert.equal(tool.output.render({}, output)[1].type, 'image'); assert.equal(fs.existsSync(file), false);
  } finally { dispose(); }
});

test('tool failure is propagated as DSH failure rather than a successful-looking text', async () => {
  const { ctx, tools } = fakeContext(); const dispose = plugin.apply(ctx);
  try {
    wire.result = { version: 1, isError: true, text: '版本冲突' };
    await assert.rejects(tools.get('hdc_get_script').execute({ id: 'x' }, {}), /版本冲突/);
  } finally { dispose(); }
});

test('image metadata/storage failures preserve the captured file and provide an honest fallback', async () => {
  const manifest = plugin.loadManifest();
  for (const failure of ['model', 'storage', 'invalid-reference']) {
    const file = path.join(manifest.resultsRoot, `hdc-${Date.now()}-${crypto.randomUUID()}.jpg`);
    const bytes = Buffer.from([255, 216, 9, 8, 255, 217]); fs.writeFileSync(file, bytes);
    const { ctx, tools } = fakeContext({
      llm: { async resolveModelInfo() {
        if (failure === 'model') throw new Error('metadata unavailable');
        return { inputModalities: ['image'] };
      } },
      attachments: { async saveImage() {
        if (failure === 'storage') throw new Error('storage unavailable');
        return { attachmentId: 'invalid-reference' };
      } },
    });
    const dispose = plugin.apply(ctx);
    try {
      wire.result = { version: 1, isError: false, text: 'screen', imagePath: file };
      const output = await tools.get('hdc_screenshot').execute({}, { agent: { options: { provider: 'test', model: 'vision' } } });
      assert.equal(output.path, fs.realpathSync(file)); assert.equal(output.image, undefined);
      assert.match(output.text, /附件暂不可用/); assert.deepEqual(fs.readFileSync(file), bytes);
    } finally { dispose(); }
  }
});

test('AbortSignal sends an authenticated cancellation for the same claimed request', async () => {
  wire.mode = 'hang'; const abort = new AbortController(); const before = wire.requests.length;
  const pending = client.dispatchAgentTool('hdcctl_mcp', { name: 'wait', arguments: { ms: 10000 } }, 60000, { signal: abort.signal });
  await until(() => wire.requests.length > before);
  const sent = wire.requests[before]; abort.abort(); await assert.rejects(pending, /aborted/);
  await until(() => wire.requests.some(r => r.route === '/v1/tool/cancel' && r.body.requestId === sent.body.requestId));
  wire.mode = 'success';
});

test('missing transport configuration fails closed without a default anonymous port', async () => {
  const token = process.env.HDCCTL_TOOL_BRIDGE_TOKEN; delete process.env.HDCCTL_TOOL_BRIDGE_TOKEN;
  try { await assert.rejects(client.dispatchAgentTool('hdcctl_mcp', {}), /missing or invalid/); }
  finally { process.env.HDCCTL_TOOL_BRIDGE_TOKEN = token; }
});

test('actual native body/argument byte limits reject oversized requests before HTTP and accept the exact boundary', async () => {
  const state = fs.readFileSync(path.join(repo, 'entry/src/main/cpp/agent/agent_state.h'), 'utf8');
  const host = fs.readFileSync(path.join(repo, 'entry/src/main/cpp/agent/agent_host.cpp'), 'utf8');
  const argsLimit = Number(state.match(/MAX_ARGS_BYTES\s*=\s*(\d+)\s*\*\s*1024/)[1]) * 1024;
  const bodyLimit = Number(host.match(/MAX_BODY\s*=\s*(\d+)\s*\*\s*1024/)[1]) * 1024;
  assert.equal(argsLimit, 256 * 1024); assert.equal(bodyLimit, 512 * 1024);
  wire.mode = 'success'; wire.result = { version: 1, text: 'boundary', isError: false };
  const overhead = Buffer.byteLength(JSON.stringify({ data: '' }));
  const data = '中'.repeat(Math.floor((argsLimit - overhead) / 3)) + 'x'.repeat((argsLimit - overhead) % 3);
  assert.equal(Buffer.byteLength(JSON.stringify({ data })), argsLimit);
  await client.dispatchAgentTool('hdcctl_mcp', { data });
  assert.ok(wire.requests.at(-1).body.args.data === data, 'exact-boundary UTF-8 arguments arrive unchanged');
  const before = wire.requests.length;
  await assert.rejects(client.dispatchAgentTool('hdcctl_mcp', { data: data + 'x' }), /arguments exceed 256 KiB/);
  await assert.rejects(client.dispatchAgentTool('hdcctl_mcp', { data: '中'.repeat(100000) }), /arguments exceed 256 KiB/);
  await assert.rejects(client.dispatchAgentTool('hdcctl_mcp', { data: 'x'.repeat(bodyLimit) }), /body exceeds 512 KiB/);
  await assert.rejects(client.dispatchAgentTool('hdcctl_mcp', []), /JSON object/);
  await new Promise(resolve => setTimeout(resolve, 25));
  assert.equal(wire.requests.length, before, 'oversized / invalid requests must not create an HTTP request');
});

test('DSH run start/end telemetry retains identity and ordering', async () => {
  const { ctx, listeners } = fakeContext(); const dispose = plugin.apply(ctx); const before = wire.requests.length;
  try {
    wire.result = { accepted: true };
    listeners.get('agent/status')({ agent: { id: 'agent-a' }, status: 'running' });
    listeners.get('agent/status')({ agent: { id: 'agent-a' }, status: 'idle' });
    await until(() => wire.requests.slice(before).filter(r => r.body?.tool === 'hdcctl_activity').length === 2);
    const events = wire.requests.slice(before).filter(r => r.body?.tool === 'hdcctl_activity').map(r => r.body.args);
    assert.deepEqual(events.map(e => e.event), ['start', 'end']); assert.equal(events[0].runId, events[1].runId);
  } finally { dispose(); }
});

test('host stop disposes the application root fiber without exiting the process', async () => {
  const { ctx } = fakeContext(); wire.stopRequested = true;
  assert.equal(await plugin.pollHostControl(ctx), true); assert.equal(ctx.rootDisposed, true); wire.stopRequested = false;
});

test('real DSH Python tool forwards code/input/deadline and renders bounded output', async () => {
  const { ctx, tools } = fakeContext(); const dispose = plugin.apply(ctx);
  try {
    wire.result = { ok: true, stdout: '中文结果', stderr: '', elapsedMs: 12, truncated: true };
    const args = { code: 'print(__input__)', input_json: '{"中文":true}', timeout_ms: 2000 };
    const result = await tools.get('phone_python').execute(args, {});
    assert.match(result.text, /中文结果/); assert.match(result.text, /32 KiB/); assert.equal(result.elapsedMs, 12);
    const sent = wire.requests.findLast(r => r.body?.tool === 'hdcctl_python'); assert.deepEqual(sent.body.args, args);
    await assert.rejects(tools.get('phone_python').execute({ code: 'pass', path: 'x.py' }, {}), /exactly one/);
    await assert.rejects(tools.get('phone_python').execute({ code: 'pass', timeout_ms: 1 }, {}), /between/);
  } finally { dispose(); }
});

test('Python failure preserves stdout/error and never reports a stuck native call as finished', async () => {
  const { ctx, tools } = fakeContext(); const dispose = plugin.apply(ctx);
  try {
    wire.result = { ok: false, stdout: 'partial', stderr: 'timeout', elapsedMs: 12, truncated: false, pendingNativeCall: true };
    await assert.rejects(tools.get('phone_python').execute({ code: 'pass' }, {}), /partial[\s\S]*timeout[\s\S]*still running/);
  } finally { dispose(); }
});

(async () => {
  try {
    for (const [name, run] of cases) { await run(); console.log('PASS ' + name); }
    console.log(`${cases.length} Agent bridge / real DSH contract scenarios passed.`);
  } finally {
    server?.closeAllConnections();
    if (server) await new Promise(resolve => server.close(resolve));
    if (pluginDir) {
      assert.equal(path.dirname(path.resolve(pluginDir)), path.join(repo, 'runtime/dsh'));
      assert.ok(path.basename(pluginDir).startsWith('.test-agent-bridge-'));
      fs.rmSync(pluginDir, { recursive: true, force: true });
    }
    assert.equal(path.dirname(path.resolve(temporary)), path.resolve(os.tmpdir()));
    assert.ok(path.basename(temporary).startsWith('hdcctl-agent-bridge-'));
    fs.rmSync(temporary, { recursive: true, force: true });
  }
})().catch(error => { console.error(error); process.exitCode = 1; });
