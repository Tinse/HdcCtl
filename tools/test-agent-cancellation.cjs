/* Real DSH session cancellation -> real phone plugin -> authenticated HTTP
 * cancellation of an already claimed tool. Native/device operations are a
 * local fixture; no model credentials or real device actions are used. */
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const http = require('node:http');
const crypto = require('node:crypto');
const { spawn } = require('node:child_process');
const root = path.resolve(__dirname, '..');
const node = process.argv.slice(2).find(value => !value.startsWith('--')) || path.join(root, 'shots/toolchains/node-v26.13.1-win-x64/node.exe');
const useHostControl = process.argv.includes('--host-control');
const temp = fs.mkdtempSync(path.join(root, 'shots/agent-cancel-'));
for (const part of ['home', 'workspace', 'bridge/results']) fs.mkdirSync(path.join(temp, part), { recursive: true });
fs.writeFileSync(path.join(temp, 'bridge/mcp-tools.json'), JSON.stringify({ version: 1,
  resultsRoot: path.join(temp, 'bridge/results'), tools: [{ type: 'function', function: {
    name: 'wait', description: 'Cancellable phone wait fixture', parameters: { type: 'object', properties: {} },
  } }],
}));
const secret = crypto.randomBytes(32).toString('hex');
const activity = [];
let child, ready, bootError, logs = '', fixtureError;
let diagnosticCookie, diagnosticSession;
let stopRequested = false, recovery = false, claimed, claimedResponse, cancelled;
let cancelGeneration = 0, cancelAcknowledgedGeneration = 0;
let modelCalls = 0, toolCalls = 0;
const server = http.createServer((req, res) => { void handle(req, res).catch(error => {
  fixtureError = error; res.writeHead(500).end('{}');
}); });
async function handle(req, res) {
  let data = ''; for await (const part of req) data += part;
  if (req.url.startsWith('/model/')) {
    const request = JSON.parse(data); modelCalls++;
    assert.ok(request.tools.some(tool => tool.name === 'hdc_wait'));
    res.writeHead(200, { 'Content-Type': 'text/event-stream' });
    if (useHostControl && cancelGeneration > cancelAcknowledgedGeneration) {
      // Native cancellation can arrive before the 250 ms control poll. An
      // additional model stream, if started, must be aborted by Agent.cancel.
      res.flushHeaders(); return;
    }
    const send = event => res.write(`event: ${event.type}\ndata: ${JSON.stringify(event)}\n\n`);
    send({ type: 'message_start', message: { id: `cancel-fixture-${modelCalls}`, type: 'message', role: 'assistant',
      model: 'deepseek-flash', content: [], stop_reason: null, stop_sequence: null,
      usage: { input_tokens: 20, output_tokens: 0 } } });
    if (recovery) {
      send({ type: 'content_block_start', index: 0, content_block: { type: 'text', text: '' } });
      send({ type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: '取消后会话恢复正常。' } });
    } else {
      send({ type: 'content_block_start', index: 0,
        content_block: { type: 'tool_use', id: 'claimed-wait', name: 'hdc_wait', input: {} } });
      send({ type: 'content_block_delta', index: 0, delta: { type: 'input_json_delta', partial_json: '{}' } });
    }
    send({ type: 'content_block_stop', index: 0 });
    send({ type: 'message_delta', delta: { stop_reason: recovery ? 'end_turn' : 'tool_use', stop_sequence: null },
      usage: { output_tokens: 12 } });
    send({ type: 'message_stop' }); res.end(); return;
  }
  assert.equal(req.headers.authorization, `Bearer ${secret}`, 'all host routes require the private token');
  res.setHeader('Content-Type', 'application/json');
  const body = data ? JSON.parse(data) : {};
  if (req.url === '/v1/host/ready') { ready = body; res.end('{"ok":true}'); }
  else if (req.url === '/v1/host/error') { bootError = body; res.end('{"ok":true}'); }
  else if (req.url === '/v1/control') res.end(JSON.stringify({ stopRequested, cancelGeneration, cancelAcknowledgedGeneration }));
  else if (req.url === '/v1/control/cancel-ack') {
    assert.equal(body.cancelGeneration, cancelGeneration);
    cancelAcknowledgedGeneration = body.cancelGeneration;
    res.end('{"ok":true}');
  }
  else if (req.url === '/v1/tool/execute') {
    if (body.tool === 'hdcctl_mcp') {
      if (cancelGeneration > cancelAcknowledgedGeneration) {
        res.writeHead(409).end('{"ok":false,"error":"task cancellation awaiting acknowledgement"}'); return;
      }
      assert.equal(body.args.name, 'wait'); toolCalls++; claimed = body.requestId; claimedResponse = res;
      // A claimed operation remains pending until an explicit cancel arrives.
    } else {
      if (body.tool === 'hdcctl_activity') activity.push(body.args);
      res.end('{"ok":true,"output":"{}"}');
    }
  } else if (req.url === '/v1/tool/cancel') {
    assert.equal(body.requestId, claimed, 'cancellation targets the claimed operation');
    cancelled = body.requestId;
    claimedResponse?.end('{"ok":false,"error":"fixture observed claimed cancellation"}');
    res.end('{"ok":true}');
  } else res.writeHead(404).end('{}');
}
async function until(predicate, label, timeoutMs = 30000) {
  const deadline = Date.now() + timeoutMs;
  while (!predicate()) {
    if (fixtureError) throw fixtureError;
    if (bootError) throw new Error(bootError.message);
    if (child && child.exitCode !== null) throw new Error(`DSH exited: ${child.exitCode}`);
    if (Date.now() > deadline) throw new Error(`Timed out: ${label}`);
    await new Promise(resolve => setTimeout(resolve, 50));
  }
}
function httpRequest(url, headers = {}, body) {
  return new Promise((resolve, reject) => {
    const req = http.request(url, { method: body ? 'POST' : 'GET', headers, timeout: 15000 }, res => {
      let text = ''; res.setEncoding('utf8'); res.on('data', chunk => text += chunk);
      res.on('end', () => resolve({ status: res.statusCode, headers: res.headers, text }));
    });
    req.on('error', reject); req.on('timeout', () => req.destroy(new Error('Fixture HTTP timeout'))); req.end(body);
  });
}
async function rpc(cookie, method, request) {
  const body = JSON.stringify({ type: 'client-request', rpcId: crypto.randomUUID(), method, payload: { args: { request } } });
  const reply = await httpRequest(ready.baseUrl + '/api/' + method, { Cookie: cookie, Origin: ready.baseUrl,
    'Content-Type': 'application/json', 'Content-Length': Buffer.byteLength(body) }, body);
  assert.equal(reply.status, 200); const result = JSON.parse(reply.text).result;
  assert.equal(result.ok, true, JSON.stringify(result)); return result.value;
}
(async () => {
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  fs.writeFileSync(path.join(temp, 'home/cordis.patch.yml'), JSON.stringify([
    { id: 'session-title-llm', disabled: true },
    { id: 'llm-deepseek', config: { baseURL: `http://127.0.0.1:${server.address().port}/model/`,
      thinking: 'disabled', reasoningEffort: 'off', apiKeyEnv: 'DEEPSEEK_API_KEY' } },
  ]));
  child = spawn(node, ['--jitless', '--expose-internals', path.join(root, 'runtime/dsh/bridge/hdcctl-host.mjs')], {
    cwd: path.join(temp, 'workspace'), windowsHide: true, stdio: ['ignore', 'pipe', 'pipe'],
    env: { SystemRoot: process.env.SystemRoot, PATH: process.env.PATH, TEMP: process.env.TEMP,
      HOME: path.join(temp, 'home'), USERPROFILE: path.join(temp, 'home'), DSH_HOME: path.join(temp, 'home'),
      HDCCTL_AGENT_ROOT: temp, HDCCTL_WORKSPACE_ROOT: path.join(temp, 'workspace'),
      HDCCTL_TOOL_BRIDGE_PORT: String(server.address().port), HDCCTL_TOOL_BRIDGE_TOKEN: secret,
      DEEPSEEK_API_KEY: 'sk-hdcctl-local-test-only', DEEPSEEK_BASE_URL: `http://127.0.0.1:${server.address().port}/model/`,
    },
  });
  for (const stream of [child.stdout, child.stderr]) stream.on('data', data => logs += data.toString());
  child.on('error', error => fixtureError = error);
  await until(() => ready, 'engine startup', 90000);
  const login = await httpRequest(ready.baseUrl + '/?token=' + encodeURIComponent(ready.token));
  assert.ok([302, 303].includes(login.status));
  const cookie = login.headers['set-cookie'].map(value => value.split(';')[0]).join('; ');
  diagnosticCookie = cookie;
  const session = await rpc(cookie, 'session/create', {});
  diagnosticSession = session.sessionId;
  await rpc(cookie, 'session/prompt', { sessionId: session.sessionId, requestId: crypto.randomUUID(), mode: 'queue',
    content: [{ type: 'text', text: '等待手机操作完成。' }] });
  await until(() => claimed, 'phone tool claimed');
  await until(() => activity.some(event => event.event === 'start'), 'background run started');
  const start = Date.now();
  if (useHostControl) {
    cancelGeneration++;
    // Mirror immediate native cancellation of existing claimed work while
    // the business-tool admission gate remains closed until Node acknowledges.
    claimedResponse.end('{"ok":false,"error":"tool cancelled by task stop"}');
    await until(() => cancelAcknowledgedGeneration === cancelGeneration, 'task stop acknowledged without engine shutdown', 5000);
  } else {
    await rpc(cookie, 'session/cancel', { sessionId: session.sessionId });
    await until(() => cancelled, 'claimed tool cancellation reached host', 5000);
  }
  const elapsedMs = Date.now() - start;
  const settled = await rpc(cookie, 'session/wait', { sessionId: session.sessionId, timeoutMs: 5000 });
  assert.equal(settled.reason, 'idle');
  await until(() => activity.some(event => event.event === 'end'), 'background run released', 5000);
  if (!useHostControl) assert.equal(modelCalls, 1, 'cancelled tool must not cause another model request');
  assert.equal(toolCalls, 1);
  const callsAfterCancel = modelCalls;
  recovery = true;
  await rpc(cookie, 'session/prompt', { sessionId: session.sessionId, requestId: crypto.randomUUID(), mode: 'queue',
    content: [{ type: 'text', text: '继续回答一句话。' }] });
  await until(() => modelCalls === callsAfterCancel + 1, 'next prompt starts');
  const resumed = await rpc(cookie, 'session/wait', { sessionId: session.sessionId, timeoutMs: 5000 });
  assert.equal(resumed.reason, 'idle');
  assert.ok(JSON.stringify(resumed.output).includes('取消后会话恢复正常'));
  assert.equal(toolCalls, 1, 'recovery must not repeat the cancelled device action');
  assert.ok(!logs.includes(ready.token));
  stopRequested = true;
  await new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error('Engine shutdown timed out')), 20000);
    child.once('exit', code => { clearTimeout(timer); code === 0 ? resolve() : reject(new Error(`Exit ${code}`)); });
  });
  fs.writeFileSync(path.join(temp, 'result.json'), JSON.stringify({ ok: true, useHostControl, elapsedMs, modelCalls, toolCalls,
    cancelGeneration, cancelAcknowledgedGeneration, claimedCancellation: cancelled === claimed, activity, recovery: resumed }, null, 2));
  console.log(`PASS: actual DSH ${useHostControl ? 'host task stop' : 'session/cancel'} stops claimed work (${elapsedMs} ms), releases activity, and recovers without replay.`);
})().catch(async error => {
  console.error(error.stack); console.error(JSON.stringify({ modelCalls, toolCalls, activity })); process.exitCode = 1;
  if (ready && diagnosticCookie && diagnosticSession) {
    try {
      const events = await rpc(diagnosticCookie, 'session/events', {
        address: { kind: 'session', sessionId: diagnosticSession }, maxMessages: 30,
      });
      fs.writeFileSync(path.join(temp, 'failure-events.json'), JSON.stringify(events, null, 2));
    } catch (_) {}
  }
}).finally(() => {
  fs.writeFileSync(path.join(temp, 'host.log'), logs.replaceAll(secret, '[redacted]').replaceAll(ready?.token || secret, '[redacted]'));
  if (child && child.exitCode === null) child.kill();
  server.closeAllConnections(); server.close(); console.log('Evidence:', temp);
});
