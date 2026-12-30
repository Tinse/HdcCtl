/* Real loopback SSH protocol + native credential-store regressions. No user remote is contacted. */
'use strict';
const fs = require('node:fs');
const path = require('node:path');
const assert = require('node:assert/strict');
const { pathToFileURL } = require('node:url');
const { createHash } = require('node:crypto');
const { spawn } = require('node:child_process');
const vm = require('node:vm');
const http = require('node:http');
const repo = path.resolve(__dirname, '..');
const runtime = path.join(repo, 'runtime/dsh');
const pluginDir = fs.mkdtempSync(path.join(runtime, '.test-agent-ssh-'));
for (const name of ['ssh-tools.mjs', 'ssh-worker.mjs', 'ssh-runtime.mjs', 'ssh-poly1305.cjs', 'bridge-client.mjs']) {
  fs.copyFileSync(path.join(repo, 'entry/src/main/resources/rawfile/agent_bridge', name), path.join(pluginDir, name));
}
const ts = require('D:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const password = 'fixture-password-never-log-123';
const passphrase = 'fixture-key-passphrase-456';
let Server, utils, hostKeys, userKeys, userKey, pinned;
const connections = new Set(); const children = new Set();
const seen = { authentication: 0, commands: [], signals: 0 };
let executeSsh, registerSshTools, server, port;
function profile(extra = {}) {
  return { enabled: true, host: '127.0.0.1', port, username: 'fixture', fingerprint: pinned,
    defaultCwd: '', password, privateKey: '', passphrase: '', ...extra };
}
async function until(predicate, limit = 5000) {
  const start = Date.now(); while (!predicate()) { if (Date.now() - start > limit) throw new Error('fixture condition timed out'); await new Promise(resolve => setTimeout(resolve, 10)); }
}
const cases = []; const test = (name, run) => cases.push([name, run]);
async function setupServer() {
  server = new Server({ hostKeys: [hostKeys.private], algorithms: { cipher: ['chacha20-poly1305@openssh.com'] } }, client => {
    connections.add(client); client.on('error', () => {});
    client.on('close', () => connections.delete(client));
    client.on('authentication', auth => {
      seen.authentication++;
      if (auth.username !== 'fixture') return auth.reject();
      if (auth.method === 'password' && auth.password === password) return auth.accept();
      if (auth.method === 'publickey' && auth.key.data.equals(userKey.getPublicSSH()) &&
        (!auth.signature || userKey.verify(auth.blob, auth.signature, auth.hashAlgo) === true)) return auth.accept();
      auth.reject(['password', 'publickey']);
    });
    client.on('ready', () => client.on('session', accept => {
      const session = accept(); let child;
      session.on('signal', (_accept, _reject, info) => { seen.signals++; if (info.name === 'TERM') child?.kill(); });
      session.on('exec', (acceptExec, _reject, info) => {
        seen.commands.push(info.command); const stream = acceptExec();
        let code = 'process.stdout.write("remote 中文\\n"); process.stderr.write("diagnostic\\n")';
        if (info.command === 'fixture-nonzero') code = 'process.stderr.write("remote failed"); process.exitCode=7';
        if (info.command === 'fixture-secrets') code = `process.stdout.write(${JSON.stringify(password)}); process.stderr.write(${JSON.stringify(password)});`;
        if (info.command === 'fixture-large') code = 'process.stdout.write("中".repeat(70000));setInterval(()=>{},1000)';
        if (info.command === 'fixture-wait') code = 'process.stdout.write("started\\n");setInterval(()=>{},1000)';
        child = spawn(process.execPath, ['-e', code], { windowsHide: true, stdio: ['ignore', 'pipe', 'pipe'] }); children.add(child);
        child.stdout.on('data', bytes => { if (!stream.destroyed) stream.write(bytes); });
        child.stderr.on('data', bytes => { if (!stream.destroyed) stream.stderr.write(bytes); });
        child.on('close', (exitCode, signal) => {
          children.delete(child);
          try { stream.exit(exitCode ?? 143); stream.end(); } catch {}
        });
        stream.on('error', () => {});
        stream.on('close', () => child?.kill());
        client.once('close', () => child?.kill());
      });
    }));
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve)); port = server.address().port;
}

test('pure JavaScript ssh2 has no compiled crypto binding and forced ChaCha20-Poly1305 password auth executes a child command', async () => {
  assert.equal(require(path.join(runtime, 'node_modules/ssh2/lib/protocol/crypto.js')).bindingAvailable, false);
  if (process.execArgv.includes('--jitless')) assert.equal(typeof WebAssembly, 'undefined');
  assert.equal(require.cache[require.resolve(path.join(runtime, 'node_modules/ssh2/lib/protocol/crypto/poly1305.js'))], undefined,
    'the WASM implementation must never load; only the exact fixed-version adapter is redirected');
  const result = await executeSsh(profile(), { command: 'fixture-output' });
  assert.equal(result.ok, true); assert.equal(result.exitCode, 0);
  assert.equal(result.stdout, 'remote 中文\n'); assert.equal(result.stderr, 'diagnostic\n');
});
test('TweetNaCl adapter matches the RFC 7539 Poly1305 known-answer vector', () => {
  const module = require(path.join(pluginDir, 'ssh-poly1305.cjs'))(); const out = module._malloc(16);
  const auth = module.cwrap('poly1305_auth', null, ['number', 'array', 'number', 'array', 'number', 'array']);
  const input = Buffer.from('Cryptographic Forum Research Group');
  const key = Buffer.from('85d6be7857556d337f4452fe42d506a80103808afb0db2fd4abff6af4149f51b', 'hex');
  auth(out, input.subarray(0, 4), 4, input.subarray(4), input.length - 4, key);
  assert.equal(Buffer.from(module.HEAPU8).toString('hex'), 'a8061dc1305136c6c22b8baf0c0127a9');
  assert.throws(() => module._malloc(32), /contract/);
});
test('host-key mismatch is rejected before any authentication or command', async () => {
  const auth = seen.authentication, commands = seen.commands.length;
  const result = await executeSsh(profile({ fingerprint: 'SHA256:' + 'A'.repeat(43) }), { command: 'fixture-output' });
  assert.equal(result.ok, false); assert.match(result.error, /host key rejected/);
  assert.equal(seen.authentication, auth); assert.equal(seen.commands.length, commands);
});
test('unknown fingerprint is never accepted and missing credentials fail before connecting', async () => {
  const auth = seen.authentication;
  await assert.rejects(executeSsh(profile({ fingerprint: '' }), { command: 'fixture-output' }), /verified SHA256/);
  await assert.rejects(executeSsh(profile({ password: '' }), { command: 'fixture-output' }), /credentials are not set/);
  assert.equal(seen.authentication, auth);
});
test('bad password fails authentication without leaking credentials', async () => {
  const wrong = 'wrong-password-do-not-log';
  const result = await executeSsh(profile({ password: wrong }), { command: 'fixture-output' });
  assert.equal(result.ok, false); assert.match(result.error, /authentication|configured/);
  assert.equal(JSON.stringify(result).includes(wrong), false);
});
test('encrypted OpenSSH private-key authentication works without native addons', async () => {
  const result = await executeSsh(profile({ password: '', privateKey: userKeys.private, passphrase }), { command: 'fixture-output' });
  assert.equal(result.ok, true); assert.match(result.stdout, /remote 中文/);
  assert.equal(JSON.stringify(result).includes(passphrase), false);
});
test('remote nonzero status remains an explicit failure and preserves bounded stderr', async () => {
  const result = await executeSsh(profile(), { command: 'fixture-nonzero' });
  assert.equal(result.ok, false); assert.equal(result.exitCode, 7); assert.equal(result.stderr, 'remote failed');
});
test('credentials echoed by the server are scrubbed from stdout and stderr', async () => {
  const result = await executeSsh(profile(), { command: 'fixture-secrets' });
  assert.equal(result.ok, true); assert.equal(result.stdout, '[REDACTED]'); assert.equal(result.stderr, '[REDACTED]');
});
test('output is bounded by UTF-8 bytes and overflow closes the active command honestly', async () => {
  const result = await executeSsh(profile(), { command: 'fixture-large', timeoutMs: 5000 });
  assert.equal(result.ok, false); assert.equal(result.truncated, true); assert.equal(result.remoteMayStillRun, true);
  assert.ok(Buffer.byteLength(result.stdout) + Buffer.byteLength(result.stderr) <= 65536);
  assert.equal(result.stdout.includes('\ufffd'), false);
  await until(() => children.size === 0);
});
test('active command cancellation closes the SSH session and permits a subsequent connection', async () => {
  const abort = new AbortController(); const before = seen.commands.length;
  const pending = executeSsh(profile(), { command: 'fixture-wait', timeoutMs: 10000 }, { signal: abort.signal });
  await until(() => seen.commands.length > before); abort.abort(); const result = await pending;
  assert.equal(result.cancelled, true); assert.equal(result.ok, false); assert.equal(result.remoteMayStillRun, true);
  await until(() => children.size === 0);
  assert.equal((await executeSsh(profile(), { command: 'fixture-output' })).ok, true);
});
test('deadline stops a long command and cwd quoting stays in the remote command', async () => {
  const result = await executeSsh(profile(), { command: 'fixture-wait', timeoutMs: 1000 });
  assert.equal(result.timedOut, true); assert.equal(result.ok, false);
  await executeSsh(profile(), { command: 'fixture-output', cwd: "/srv/a'b" });
  assert.equal(seen.commands.at(-1), "cd -- '/srv/a'\\''b' && fixture-output");
});

function nativeService(initial, unavailable = false) {
  const saved = new Map(initial === undefined ? [] : [['config', initial]]), appStorage = new Map(); let fail = false;
  const preferences = { getPreferencesSync: () => { if (unavailable) throw new Error('prefs unavailable'); return ({
    getSync: (key, fallback) => saved.get(key) ?? fallback, putSync: (key, value) => saved.set(key, value),
    flush: async () => { if (fail) throw new Error('storage unavailable'); },
  }); } };
  class Encoder { encodeInto(value) { return Buffer.from(value); } }
  const source = fs.readFileSync(path.join(repo, 'entry/src/main/ets/agent/AgentSshService.ets'), 'utf8');
  const compiled = ts.transpileModule(source, { compilerOptions: { target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS }, reportDiagnostics: true });
  assert.equal(compiled.diagnostics.length, 0);
  const context = { exports: {}, AppStorage: { setOrCreate: (key, value) => appStorage.set(key, value) },
    require: name => name === '@kit.ArkData' ? { preferences } : name === '@kit.ArkTS' ? { util: { TextEncoder: Encoder } } : {} };
  vm.runInNewContext(compiled.outputText, context);
  const service = context.exports.AgentSshService.getInstance(); service.init({});
  return { service, saved, appStorage, setFailure: value => { fail = value; } };
}
test('native settings save metadata only, clear credentials on destination changes and bind credentials to this process', async () => {
  const { service, saved, appStorage } = nativeService();
  const config = profile(); delete config.password; delete config.privateKey; delete config.passphrase;
  await service.save(config); service.setCredentials(password, '', '');
  assert.equal(JSON.parse(service.profileJson()).password, password);
  assert.equal(JSON.stringify([...saved]).includes(password), false); assert.equal(JSON.stringify([...appStorage]).includes(password), false);
  await service.save({ ...config, host: 'localhost' }); assert.equal(service.hasCredentials(), false);
  assert.throws(() => service.profileJson(), /凭据/);
  service.setCredentials(password, '', ''); service.clearCredentials(); assert.equal(service.hasCredentials(), false);
});
test('invalid native fingerprints and credentials fail before publication; save failure retains prior destination', async () => {
  const { service, setFailure } = nativeService(); const config = profile();
  await assert.rejects(service.save({ ...config, fingerprint: '' }), /指纹/);
  await service.save(config); service.setCredentials(password, '', '');
  assert.throws(() => service.setCredentials(password, userKeys.private, ''), /一种/);
  setFailure(true); await assert.rejects(service.save({ ...config, host: 'other-host' }), /storage/);
  assert.equal(service.getConfig().host, '127.0.0.1'); assert.equal(service.hasCredentials(), true);
});
test('corrupt or unavailable optional SSH preferences never block the Agent and preserve the prior stored value', async () => {
  const original = '{invalid old settings';
  const { service, saved, appStorage } = nativeService(original);
  assert.equal(service.getConfig().enabled, false); assert.equal(service.hasCredentials(), false);
  assert.match(service.getLastError(), /损坏/); assert.equal(saved.get('config'), original);
  assert.match(appStorage.get('agentSshError'), /损坏/);
  await service.save(profile()); assert.equal(service.getLastError(), '');
  const missing = nativeService(undefined, true); assert.equal(missing.service.getConfig().enabled, false);
  assert.match(missing.service.getLastError(), /不可用/); assert.throws(() => missing.service.profileJson(), /尚未就绪/);
});
test('real DSH definition exposes no host, password, private-key or trust bypass arguments', () => {
  let tool; registerSshTools({ tools: { register: value => { tool = value; } }, on() {} });
  assert.equal(tool.name, 'phone_ssh'); assert.deepEqual(Object.keys(tool.parameters.properties).sort(), ['command', 'cwd', 'timeout_ms']);
});

test('real DSH phone_ssh execution fetches only an authenticated native profile then runs the SSH command', async () => {
  let tool; registerSshTools({ tools: { register: value => { tool = value; } }, on() {} });
  const token = 'fixture-bridge-token'; let calls = 0;
  const bridge = http.createServer((req, res) => {
    assert.equal(req.headers.authorization, `Bearer ${token}`); assert.equal(req.url, '/v1/tool/execute');
    req.setEncoding('utf8'); let body = ''; req.on('data', chunk => { body += chunk; });
    req.on('end', () => {
      const request = JSON.parse(body); assert.equal(request.tool, 'hdcctl_ssh_profile'); assert.deepEqual(request.args, {}); calls++;
      res.setHeader('Content-Type', 'application/json'); res.end(JSON.stringify({ ok: true, output: JSON.stringify(profile()) }));
    });
  });
  await new Promise(resolve => bridge.listen(0, '127.0.0.1', resolve));
  process.env.HDCCTL_TOOL_BRIDGE_PORT = String(bridge.address().port); process.env.HDCCTL_TOOL_BRIDGE_TOKEN = token;
  try {
    const value = await tool.execute({ command: 'fixture-output' }, { signal: new AbortController().signal });
    assert.equal(calls, 1); assert.equal(value.exitCode, 0); assert.match(value.text, /remote 中文/);
    assert.equal(value.text.includes(password), false);
  } finally { bridge.closeAllConnections(); await new Promise(resolve => bridge.close(resolve)); }
});

(async () => {
  try {
    ({ Server, utils } = await import(pathToFileURL(path.join(pluginDir, 'ssh-runtime.mjs'))));
    hostKeys = utils.generateKeyPairSync('ed25519');
    userKeys = utils.generateKeyPairSync('ed25519', { cipher: 'aes256-cbc', passphrase, rounds: 1 });
    userKey = utils.parseKey(userKeys.public);
    const hostKey = utils.parseKey(hostKeys.private);
    const hostPublic = (Array.isArray(hostKey) ? hostKey[0] : hostKey).getPublicSSH();
    pinned = 'SHA256:' + createHash('sha256').update(hostPublic).digest('base64').replace(/=+$/, '');
    ({ executeSsh, registerSshTools } = await import(pathToFileURL(path.join(pluginDir, 'ssh-tools.mjs'))));
    await setupServer();
    for (const [name, run] of cases) { await run(); console.log('PASS ' + name); }
    console.log(`${cases.length} real local SSH / native session credential scenarios passed.`);
  } finally {
    for (const client of connections) client.end();
    for (const child of children) child.kill();
    if (server) await new Promise(resolve => server.close(resolve));
    assert.equal(path.dirname(path.resolve(pluginDir)), runtime); assert.ok(path.basename(pluginDir).startsWith('.test-agent-ssh-'));
    fs.rmSync(pluginDir, { recursive: true, force: true });
  }
})().catch(error => { console.error(error); process.exitCode = 1; });
