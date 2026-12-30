/* Actual DSH profile boot, HTTP authentication and cooperative stop smoke test.
 * Uses an isolated home, local SSE model fixture and fake native bridge.
 * Does not contact an external model or modify real AI credentials. */
const fs = require('node:fs');
const path = require('node:path');
const os = require('node:os');
const http = require('node:http');
const { spawn, spawnSync } = require('node:child_process');
const crypto = require('node:crypto');
const assert = require('node:assert/strict');
const root = path.resolve(__dirname, '..');
const node = process.argv.slice(2).find(value => !value.startsWith('--')) || path.join(root, 'shots/toolchains/node-v26.13.1-win-x64/node.exe');
const verifyAttachments = process.argv.includes('--attachments');
const verifyArchive = process.argv.includes('--archive');
const toolName = verifyAttachments ? 'screenshot' : 'list_scripts';
const evidenceRoot = fs.mkdtempSync(path.join(root, 'shots/agent-host-'));
// WSL's default Windows mount cannot enforce chmod 600. Exercise real POSIX
// credentials and locks on Linux storage, keeping exported evidence in shots.
const temp = verifyArchive && process.platform !== 'win32'
  ? fs.mkdtempSync(path.join(os.tmpdir(), 'hdcctl-agent-test-')) : evidenceRoot;
// Keep 40,000 immutable dependency files off the slow WSL Windows mount too.
const runtimeRoot = verifyArchive && process.platform !== 'win32'
  ? fs.mkdtempSync(path.join(os.tmpdir(), 'hdcctl-agent-archive-')) : path.join(root, 'runtime/dsh');
if (verifyArchive) {
  assert.notEqual(process.platform, 'win32', 'Run --archive on Linux/WSL: the phone archive omits Windows-only Koffi, used by DSH Win32 session locks.');
  const python = process.platform === 'win32' ? 'python' : 'python3';
  const check = spawnSync(python, ['tools/build-agent-runtime.py', '--verify'], { cwd: root, encoding: 'utf8', windowsHide: true });
  assert.equal(check.status, 0, check.stdout + check.stderr);
  const extraction = spawnSync(python, ['-c',
    'import sys,zipfile; z=zipfile.ZipFile(sys.argv[1]); z.extractall(sys.argv[2])',
    path.join(root, 'entry/src/main/resources/rawfile/agent-runtime.zip'), runtimeRoot],
  { cwd: root, encoding: 'utf8', windowsHide: true });
  assert.equal(extraction.status, 0, extraction.stdout + extraction.stderr);
}
for (const dir of ['home', 'workspaces/default', 'bridge/results']) fs.mkdirSync(path.join(temp, dir), { recursive: true });
fs.writeFileSync(path.join(temp, 'bridge/mcp-tools.json'), JSON.stringify({
  version: 1, resultsRoot: path.join(temp, 'bridge/results'), tools: [{ type: 'function', function: {
    name: toolName, description: 'Local phone test tool', parameters: { type: 'object', properties: {} },
  } }],
}));
const secret = crypto.randomBytes(32).toString('hex');
let stopRequested = false, ready, failure, child, logs = '', resolveReady, rejectReady;
let modelCalls = 0, toolCalls = 0, imageRequests = 0, nativeLockRequests = 0;
const server = http.createServer(async (req, res) => {
  if (req.url.startsWith('/model/')) {
    let body = ''; for await (const data of req) body += data;
    if (!req.url.endsWith('/messages')) {
      // Exercise the real provider's supported inline-image fallback.
      res.writeHead(404, { 'Content-Type': 'application/json' }).end(JSON.stringify({ error: { message: 'Fixture has no Files API.' } }));
      return;
    }
    const request = JSON.parse(body);
    modelCalls++;
    const afterTool = JSON.stringify(request.messages).includes('tool_result');
    res.writeHead(200, { 'Content-Type': 'text/event-stream', 'Cache-Control': 'no-cache' });
    const send = event => res.write(`event: ${event.type}\ndata: ${JSON.stringify(event)}\n\n`);
    send({ type: 'message_start', message: { id: 'mock-message-' + modelCalls, type: 'message', role: 'assistant',
      model: 'deepseek-flash', content: [], stop_reason: null, stop_sequence: null,
      usage: { input_tokens: 20, output_tokens: 0 } } });
    if (!afterTool) {
      assert.ok(request.tools.some(tool => tool.name === 'hdc_' + toolName), 'model must receive real phone tool schema');
      send({ type: 'content_block_start', index: 0, content_block: { type: 'tool_use', id: 'mock-tool-1', name: 'hdc_' + toolName, input: {} } });
      send({ type: 'content_block_delta', index: 0, delta: { type: 'input_json_delta', partial_json: '{}' } });
    } else {
      if (verifyAttachments) {
        const images = [];
        const visit = value => {
          if (value?.type === 'image' && value.source?.type === 'base64') images.push(value.source);
          if (Array.isArray(value)) value.forEach(visit);
          else if (value && typeof value === 'object') Object.values(value).forEach(visit);
        };
        visit(request.messages);
        assert.equal(images.length, 1, 'the actual second LLM request must contain an image block, not a file path');
        const jpeg = require(path.join(runtimeRoot, 'node_modules/jpeg-js'));
        const image = jpeg.decode(Buffer.from(images[0].data, 'base64'), { useTArray: true, maxResolutionInMP: 8 });
        assert.ok(image.width > 0 && image.height > 0);
        assert.equal(images[0].media_type, 'image/jpeg'); imageRequests++;
        fs.writeFileSync(path.join(temp, 'llm-image-evidence.json'), JSON.stringify({ imageBlocks: images.length,
          mediaType: images[0].media_type, width: image.width, height: image.height,
          bytes: Buffer.byteLength(images[0].data, 'base64'), sha256: crypto.createHash('sha256').update(Buffer.from(images[0].data, 'base64')).digest('hex') }, null, 2));
      }
      send({ type: 'content_block_start', index: 0, content_block: { type: 'text', text: '' } });
      send({ type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: '已完成手机脚本列表读取。' } });
    }
    send({ type: 'content_block_stop', index: 0 });
    send({ type: 'message_delta', delta: { stop_reason: afterTool ? 'end_turn' : 'tool_use', stop_sequence: null }, usage: { output_tokens: 12 } });
    send({ type: 'message_stop' }); res.end(); return;
  }
  if (req.headers.authorization !== `Bearer ${secret}`) { res.writeHead(401).end(); return; }
  let body = ''; for await (const data of req) body += data;
  res.setHeader('Content-Type', 'application/json');
  if (req.url === '/v1/host/ready') { ready = JSON.parse(body); res.end('{"ok":true}'); resolveReady(ready); }
  else if (req.url === '/v1/host/error') { failure = JSON.parse(body); res.end('{"ok":true}'); rejectReady(new Error(failure.message)); }
  else if (req.url === '/v1/control') res.end(JSON.stringify({ stopRequested }));
  else if (req.url === '/v1/tool/execute') {
    const request = JSON.parse(body);
    if (request.tool === 'hdcctl_flock') {
      assert.equal(verifyArchive, true, 'only the production replacement calls the native lock bridge');
      assert.ok(Number.isInteger(request.args.fd) && request.args.fd >= 0);
      nativeLockRequests++;
      // This fixture verifies the production bridge integration only. Real
      // process-shared POSIX lock contention is covered by the native tests.
      res.end(JSON.stringify({ ok: true, output: JSON.stringify({ errno: 0 }) }));
    } else if (request.tool === 'hdcctl_mcp') {
      assert.equal(request.args.name, toolName); toolCalls++;
      assert.ok(request.deadlineMs - Date.now() <= 300000, 'must fit actual native queue deadline');
      const payload = { version: 1, isError: false, text: verifyAttachments ? '实际 JPEG 截图 fixture' : '[]' };
      if (verifyAttachments) {
        const jpeg = require(path.join(runtimeRoot, 'node_modules/jpeg-js'));
        const data = Buffer.alloc(320 * 240 * 4, 255);
        for (let i = 0; i < data.length; i += 4) { data[i] = 40; data[i + 1] = (i / 4) % 240; data[i + 2] = 180; }
        payload.imagePath = path.join(temp, 'bridge/results', 'hdc-' + Date.now() + '-' + crypto.randomUUID() + '.jpg');
        payload.imageMimeType = 'image/jpeg';
        fs.writeFileSync(payload.imagePath, jpeg.encode({ data, width: 320, height: 240 }, 85).data);
      }
      res.end(JSON.stringify({ ok: true, output: JSON.stringify(payload) }));
    } else res.end(JSON.stringify({ ok: true, output: '{}' }));
  }
  else res.writeHead(404).end('{}');
});
function get(url, headers = {}) {
  return new Promise((resolve, reject) => {
    http.get(url, { headers }, res => {
      let body = ''; res.setEncoding('utf8'); res.on('data', s => body += s);
      res.on('end', () => resolve({ status: res.statusCode, headers: res.headers, body }));
    }).on('error', reject);
  });
}
function rpc(origin, cookie, method, payload) {
  const args = method === 'session/list' ? { _request: payload } : { request: payload };
  const body = JSON.stringify({ type: 'client-request', rpcId: crypto.randomUUID(), method, payload: { args } });
  return new Promise((resolve, reject) => {
    const req = http.request(origin + '/api/' + method, { method: 'POST', headers: {
      Cookie: cookie, Origin: origin, 'Content-Type': 'application/json', 'Content-Length': Buffer.byteLength(body),
    } }, res => {
      let data = ''; res.setEncoding('utf8'); res.on('data', chunk => data += chunk);
      res.on('end', () => {
        try { const reply = JSON.parse(data); assert.equal(reply.result.ok, true, JSON.stringify(reply)); resolve(reply.result.value); }
        catch (error) { reject(error); }
      });
    }); req.on('error', reject); req.end(body);
  });
}
async function startHost() {
  ready = undefined; failure = undefined; stopRequested = false;
  const readyPromise = new Promise((resolve, reject) => { resolveReady = resolve; rejectReady = reject; });
  child = spawn(node, ['--jitless', '--expose-internals', ...(verifyArchive ? ['--no-addons'] : []),
    path.join(runtimeRoot, 'bridge/hdcctl-host.mjs')], {
    cwd: path.join(temp, 'workspaces/default'),
    env: { SystemRoot: process.env.SystemRoot, PATH: process.env.PATH,
      TMPDIR: path.join(temp, 'missing-system-temp'), TMP: path.join(temp, 'missing-system-temp'),
      TEMP: path.join(temp, 'missing-system-temp'),
      HOME: path.join(temp, 'home'), USERPROFILE: path.join(temp, 'home'), DSH_HOME: path.join(temp, 'home'),
      HDCCTL_AGENT_ROOT: temp, HDCCTL_WORKSPACE_ROOT: path.join(temp, 'workspaces/default'),
      HDCCTL_TOOL_BRIDGE_PORT: String(server.address().port), HDCCTL_TOOL_BRIDGE_TOKEN: secret,
      DEEPSEEK_API_KEY: 'sk-hdcctl-local-test-only',
      DEEPSEEK_BASE_URL: `http://127.0.0.1:${server.address().port}/model/`,
      ...(verifyAttachments ? { HDCCTL_TEST_RUNTIME_ROOT: runtimeRoot } : {}),
    }, windowsHide: true, stdio: ['ignore', 'pipe', 'pipe'],
  });
  for (const stream of [child.stdout, child.stderr]) stream.on('data', data => { logs += data.toString(); });
  const exitPromise = new Promise(resolve => child.on('exit', (code, signal) => { resolve({ code, signal });
    if (!ready && !failure) rejectReady(new Error(`DSH exited before readiness (${code}, ${signal})`)); }));
  child.on('error', rejectReady);
  const timeout = setTimeout(() => rejectReady(new Error('DSH startup exceeded 90 seconds')), 90000);
  try { await readyPromise; } finally { clearTimeout(timeout); }
  assert.match(ready.baseUrl, /^http:\/\/127\.0\.0\.1:\d+$/);
  assert.ok(!fs.existsSync(path.join(temp, 'missing-system-temp')), 'host must not depend on inherited system temp');
  const privateTempEntries = fs.readdirSync(path.join(temp, 'tmp'));
  assert.ok(privateTempEntries.some(name => name.startsWith('dsh-spill-')), 'real DSH spill service uses private phone temp');
  fs.writeFileSync(path.join(temp, 'temp-evidence.json'), JSON.stringify({
    inheritedTempMissing: true, privateSpillCreated: true, entries: privateTempEntries,
  }, null, 2));
  assert.ok(ready.token.length > 16);
  const anonymous = await get(ready.baseUrl + '/');
  assert.equal(anonymous.status, 401, 'DSH UI must require authentication');
  const login = await get(ready.baseUrl + '/?token=' + encodeURIComponent(ready.token));
  assert.ok([302, 303].includes(login.status), 'launch token must exchange for a session cookie');
  const cookies = login.headers['set-cookie'];
  assert.ok(cookies?.some(value => /httponly/i.test(value)));
  const authenticated = await get(ready.baseUrl + '/', { Cookie: cookies.map(value => value.split(';')[0]).join('; ') });
  assert.equal(authenticated.status, 200);
  assert.match(authenticated.body, /<html/i);
  if (verifyArchive) {
    assert.match(authenticated.body, /__DSH_DIRECTORY_PICKER_BACKEND__[\s\S]{0,120}browse/,
      'POSIX phone profile must use the directory browser without a desktop chooser');
  }
  return { cookie: cookies.map(value => value.split(';')[0]).join('; '), exitPromise };
}
async function stopHost(exitPromise) {
  assert.ok(!logs.includes(ready.token), 'authentication token must not be logged');
  stopRequested = true;
  let stopTimer;
  const exit = await Promise.race([exitPromise, new Promise((_, reject) => {
    stopTimer = setTimeout(() => reject(new Error('DSH failed to stop cooperatively within 20 seconds')), 20000);
  })]).finally(() => clearTimeout(stopTimer));
  assert.equal(exit.code, 0);
}
(async () => {
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  const patches = [
    { id: 'session-title-llm', disabled: true },
    { id: 'llm-deepseek', config: { baseURL: `http://127.0.0.1:${server.address().port}/model/`,
      thinking: 'disabled', reasoningEffort: 'off', apiKeyEnv: 'DEEPSEEK_API_KEY' } },
  ];
  if (verifyAttachments) patches.push({ insert: [{ id: 'attachment-test-fixture',
    name: path.join(root, 'tools/fixtures/agent-attachments-fixture.mjs') }] });
  fs.writeFileSync(path.join(temp, 'home/cordis.patch.yml'), JSON.stringify(patches));
  const { cookie, exitPromise } = await startHost();
  const created = await rpc(ready.baseUrl, cookie, 'session/create', {});
  assert.ok(created.sessionId);
  const renamed = await rpc(ready.baseUrl, cookie, 'session/rename', {
    sessionId: created.sessionId, title: '手机 Agent 会话持久化回归',
  });
  assert.equal(renamed.title, '手机 Agent 会话持久化回归');
  const listed = await rpc(ready.baseUrl, cookie, 'session/list', {});
  assert.ok(JSON.stringify(listed).includes(created.sessionId), 'created session must be listable');
  await rpc(ready.baseUrl, cookie, 'session/prompt', { sessionId: created.sessionId,
    requestId: crypto.randomUUID(), mode: 'queue', content: [{ type: 'text', text: '列出手机中保存的脚本。' }] });
  let completed;
  const turnDeadline = Date.now() + 60000;
  do {
    await new Promise(resolve => setTimeout(resolve, 100));
    completed = await rpc(ready.baseUrl, cookie, 'session/wait', { sessionId: created.sessionId, timeoutMs: 1000 });
  } while (Date.now() < turnDeadline && completed.reason !== 'idle' && completed.reason !== 'input-required');
  fs.writeFileSync(path.join(temp, 'session-result.json'), JSON.stringify(completed, null, 2));
  const events = await rpc(ready.baseUrl, cookie, 'session/events', {
    address: { kind: 'session', sessionId: created.sessionId }, maxMessages: 20,
  });
  fs.writeFileSync(path.join(temp, 'session-events.json'), JSON.stringify(events, null, 2));
  const turnFailure = events.records.find(record => record.event?.type === 'turn/end' &&
    record.event?.data?.reason?.kind === 'error');
  assert.ok(!turnFailure, turnFailure?.event.data.reason.error.message || 'DSH turn failed');
  assert.equal(completed.reason, 'idle');
  assert.equal(toolCalls, 1, 'one real DSH model tool must reach the host bridge');
  assert.equal(modelCalls, 2, 'DSH must feed the tool result back into the next model round');
  if (verifyAttachments) {
    assert.equal(imageRequests, 1);
    const attachments = JSON.parse(fs.readFileSync(path.join(temp, 'attachment-evidence.json'), 'utf8'));
    assert.equal(attachments.ok, true, attachments.error);
    assert.equal(attachments.sharpLoaded, false, 'production mobile store must never load sharp');
    fs.writeFileSync(path.join(temp, 'attachment-initial-evidence.json'), JSON.stringify(attachments, null, 2));
  }
  assert.ok(JSON.stringify(completed.output).includes('已完成手机脚本列表读取'));
  await stopHost(exitPromise);
  // Reopen the exact same persistent home in a fresh process, authenticate again,
  // and read actual persisted history before any new prompt can populate it.
  const restarted = await startHost();
  const restoredList = await rpc(ready.baseUrl, restarted.cookie, 'session/list', {});
  assert.ok(JSON.stringify(restoredList).includes(created.sessionId));
  assert.ok(JSON.stringify(restoredList).includes('手机 Agent 会话持久化回归'));
  const restoredEvents = await rpc(ready.baseUrl, restarted.cookie, 'session/events', {
    address: { kind: 'session', sessionId: created.sessionId }, maxMessages: 100,
  });
  assert.ok(restoredEvents.records.some(record => record.event?.type === 'tool/call' && record.event.data.name === 'hdc_' + toolName));
  assert.ok(restoredEvents.records.some(record => record.event?.type === 'tool/result'));
  assert.ok(JSON.stringify(restoredEvents).includes('已完成手机脚本列表读取'));
  assert.equal(modelCalls, 2, 'restoring history must not replay a model turn');
  assert.equal(toolCalls, 1, 'restoring history must not rerun a phone action');
  if (verifyAttachments) {
    const attachmentEvidence = JSON.parse(fs.readFileSync(path.join(temp, 'attachment-evidence.json'), 'utf8'));
    assert.equal(attachmentEvidence.reopenedStoredImage, true, 'fresh attachment service must read the previous process image');
    assert.equal(attachmentEvidence.ok, true, attachmentEvidence.error);
  }
  fs.writeFileSync(path.join(temp, 'restart-evidence.json'), JSON.stringify({ sessionId: created.sessionId,
    titleRestored: true, events: restoredEvents.records.length, toolHistoryRestored: true,
    noActionsReplayed: true, attachmentReopened: verifyAttachments }, null, 2));
  if (verifyArchive) {
    assert.ok(nativeLockRequests > 0, 'production must actually reach the native lock bridge replacement');
    fs.writeFileSync(path.join(temp, 'archive-evidence.json'), JSON.stringify({
      archiveSha256: crypto.createHash('sha256').update(fs.readFileSync(path.join(root,
        'entry/src/main/resources/rawfile/agent-runtime.zip'))).digest('hex'),
      nativeAddonsDisabled: true, nativeLockRequests, nativeLockSemanticsMocked: true,
      runtimeRoot, desktopOptionalDependenciesOmitted: true,
    }, null, 2));
  }
  await stopHost(restarted.exitPromise);
  console.log('PASS: real DSH boot/auth, session CRUD, streamed model → HDC tool → model' +
    (verifyAttachments ? ' with actual image bytes and durable attachments' : '') + ', fresh-process history recovery, cooperative shutdown.');
})().catch(error => { console.error(error.message); process.exitCode = 1; }).finally(() => {
  fs.writeFileSync(path.join(temp, 'host.log'), logs.replaceAll(secret, '[redacted]').replaceAll(ready?.token || secret, '[redacted]'));
  if (child && child.exitCode === null) child.kill();
  server.closeAllConnections(); server.close();
  if (temp !== evidenceRoot) {
    // Export only top-level test reports. In particular do not copy the
    // credential store, process-home internals, or the dependency tree.
    for (const entry of fs.readdirSync(temp, { withFileTypes: true })) {
      if (entry.isFile() && (entry.name.endsWith('-evidence.json') ||
          ['host.log', 'session-result.json', 'session-events.json'].includes(entry.name))) {
        fs.copyFileSync(path.join(temp, entry.name), path.join(evidenceRoot, entry.name));
      }
    }
  }
  console.log('Evidence:', evidenceRoot);
});
