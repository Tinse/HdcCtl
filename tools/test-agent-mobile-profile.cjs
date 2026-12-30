/* Actual DSH sessions with their shipped presets, model SSE requests and real
 * phone-search workers. No root-registry mock can hide preset scope shadowing. */
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const http = require('node:http');
const crypto = require('node:crypto');
const { spawn } = require('node:child_process');
const repo = path.resolve(__dirname, '..');
const node = process.argv[2] || path.join(repo, 'shots/toolchains/node-v26.13.1-win-x64/node.exe');
const temporary = fs.mkdtempSync(path.join(repo, 'shots/agent-mobile-profile-'));
const workspace = path.join(temporary, 'workspaces/default');
for (const dir of ['home', 'workspaces/default', 'bridge/results']) fs.mkdirSync(path.join(temporary, dir), { recursive: true });
fs.writeFileSync(path.join(workspace, '.phone-hidden.txt'), 'PHONE_PROFILE_PROOF\n');
fs.writeFileSync(path.join(temporary, 'bridge/mcp-tools.json'), JSON.stringify({ version: 1,
  resultsRoot: path.join(temporary, 'bridge/results'), tools: [{ type: 'function', function: {
    name: 'list_scripts', description: 'Unused native manifest fixture', parameters: { type: 'object', properties: {} },
  } }, { type: 'function', function: { name: 'shell', description: 'Explicit HDC shell identity, requires device connection.',
    parameters: { type: 'object', properties: { command: { type: 'string' } }, required: ['command'] } } }] }));
const secret = crypto.randomBytes(32).toString('hex');
let child, ready, resolveReady, rejectReady, stopped = false, logs = '', activePreset = '', phase = 0, serverFailure;
const evidence = [];
const forbiddenTools = new Set(['run_code', 'workflow', 'bash', 'pwsh', 'terminal',
  'document_render', 'document_convert', 'document_recalculate']);
const readyPromise = new Promise((resolve, reject) => { resolveReady = resolve; rejectReady = reject; });
const server = http.createServer(async (req, res) => {
  try {
    let text = ''; for await (const data of req) text += data;
    const body = text ? JSON.parse(text) : {};
    if (req.url.startsWith('/model/')) {
      assert.ok(req.url.endsWith('/messages'));
      const glob = body.tools.find(tool => tool.name === 'glob');
      const grep = body.tools.find(tool => tool.name === 'grep');
      assert.match(glob?.description || '', /private phone workspace/);
      assert.match(grep?.description || '', /JavaScript Unicode regex/);
      assert.ok(body.tools.some(tool => tool.name === 'phone_javascript'));
      assert.ok(body.tools.some(tool => tool.name === 'hdc_shell'));
      if (activePreset === 'minimal') {
        for (const name of ['read', 'write', 'edit']) {
          assert.ok(body.tools.some(tool => tool.name === name), 'minimal must retain usable workspace tool: ' + name);
        }
      }
      assert.match(JSON.stringify(body.system), /计划任务依赖引擎持续运行/);
      if (activePreset !== 'minimal') {
        assert.ok(body.tools.some(tool => tool.name === 'subagent'), 'mobile adaptation must preserve native multi-Agent tools');
        for (const name of ['schedule_create', 'schedule_list', 'schedule_view', 'schedule_edit']) {
          assert.ok(body.tools.some(tool => tool.name === name), 'mobile adaptation must preserve ' + name);
        }
      }
      assert.deepEqual(body.tools.filter(tool => forbiddenTools.has(tool.name)).map(tool => tool.name), []);
      const manager = body.tools.find(tool => tool.name === 'plugin_manager');
      assert.match(manager?.description || '', /Read-only phone plugin inventory/);
      assert.deepEqual(manager.input_schema.properties.action.enum,
        ['list_plugins', 'list_bundles', 'list_version_exemptions']);
      if (phase >= 1) {
        assert.match(JSON.stringify(body.messages), /glob: 1 result\(s\)/);
        assert.match(JSON.stringify(body.messages), /\.phone-hidden\.txt/);
      }
      if (phase >= 2) {
        assert.match(JSON.stringify(body.messages), /grep: 1 result\(s\)/);
        assert.match(JSON.stringify(body.messages), /PHONE_PROFILE_PROOF/);
      }
      if (phase === 3) {
        assert.match(JSON.stringify(body.messages), /readOnly/);
        assert.match(JSON.stringify(body.messages), /@deepseek-ai\/dsh/);
      }
      res.writeHead(200, { 'Content-Type': 'text/event-stream' });
      const send = event => res.write(`event: ${event.type}\ndata: ${JSON.stringify(event)}\n\n`);
      send({ type: 'message_start', message: { id: activePreset + '-' + phase, type: 'message', role: 'assistant',
        model: 'deepseek-flash', content: [], usage: { input_tokens: 20, output_tokens: 0 } } });
      if (phase < 3) {
        const name = ['glob', 'grep', 'plugin_manager'][phase];
        const args = [{ pattern: '*.txt' }, { pattern: 'PHONE_PROFILE_PROOF', include: '*.txt' },
          { action: 'list_bundles', limit: 2 }][phase];
        send({ type: 'content_block_start', index: 0, content_block: { type: 'tool_use', id: activePreset + '-' + name, name, input: {} } });
        send({ type: 'content_block_delta', index: 0, delta: { type: 'input_json_delta', partial_json: JSON.stringify(args) } });
      } else {
        send({ type: 'content_block_start', index: 0, content_block: { type: 'text', text: '' } });
        send({ type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: 'PHONE_SEARCH_COMPLETE ' + activePreset } });
        evidence.push({ preset: activePreset, phoneGlob: true, phoneGrep: true, nativeRegistry: true,
          subagentPreserved: activePreset === 'minimal' ? 'not in upstream minimal' : true,
          schedulePreserved: activePreset === 'minimal' ? 'not in upstream minimal' : true,
          desktopToolsHidden: true, pluginInventoryExecuted: true, pluginManagerReadOnly: true,
          minimalFileDeclarations: activePreset === 'minimal', scheduleLifecycleGuidance: true });
      }
      send({ type: 'content_block_stop', index: 0 });
      send({ type: 'message_delta', delta: { stop_reason: phase < 3 ? 'tool_use' : 'end_turn' }, usage: { output_tokens: 12 } });
      send({ type: 'message_stop' }); phase++; res.end(); return;
    }
    assert.equal(req.headers.authorization, 'Bearer ' + secret);
    res.setHeader('Content-Type', 'application/json');
    if (req.url === '/v1/host/ready') { ready = body; resolveReady(body); res.end('{"ok":true}'); }
    else if (req.url === '/v1/host/error') { rejectReady(new Error(body.message)); res.end('{"ok":true}'); }
    else if (req.url === '/v1/control') res.end(JSON.stringify({ stopRequested: stopped, cancelGeneration: 0, cancelAcknowledgedGeneration: 0 }));
    else if (req.url === '/v1/tool/execute') {
      assert.equal(body.tool, 'hdcctl_activity', 'search must execute its real worker rather than any native mock');
      res.end('{"ok":true,"output":"{}"}');
    } else if (req.url === '/v1/tool/cancel') res.end('{"ok":true}');
    else res.writeHead(404).end('{}');
  } catch (error) { serverFailure = error; if (!res.headersSent) res.writeHead(500); res.end(String(error)); }
});
function request(url, options = {}, body) {
  return new Promise((resolve, reject) => {
    const req = http.request(url, options, res => {
      let text = ''; res.setEncoding('utf8'); res.on('data', data => text += data);
      res.on('end', () => resolve({ status: res.statusCode, headers: res.headers, text }));
    }); req.on('error', reject); req.end(body);
  });
}
async function rpc(cookie, method, payload) {
  const reply = await directRpc(cookie, method, { request: payload });
  assert.equal(reply.ok, true, JSON.stringify(reply)); return reply.value;
}
async function directRpc(cookie, method, args = {}) {
  const body = JSON.stringify({ type: 'client-request', rpcId: crypto.randomUUID(), method, payload: { args } });
  const response = await request(ready.baseUrl + '/api/' + method, { method: 'POST', headers: {
    Cookie: cookie, Origin: ready.baseUrl, 'Content-Type': 'application/json', 'Content-Length': Buffer.byteLength(body),
  } }, body);
  return JSON.parse(response.text).result;
}
(async () => {
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  fs.writeFileSync(path.join(temporary, 'home/cordis.patch.yml'), JSON.stringify([
    { id: 'session-title-llm', disabled: true },
    { id: 'llm-deepseek', config: { baseURL: `http://127.0.0.1:${server.address().port}/model/`,
      thinking: 'disabled', reasoningEffort: 'off', apiKeyEnv: 'DEEPSEEK_API_KEY' } },
  ]));
  child = spawn(node, ['--jitless', '--expose-internals', path.join(repo, 'runtime/dsh/bridge/hdcctl-host.mjs')], {
    cwd: workspace, windowsHide: true, stdio: ['ignore', 'pipe', 'pipe'],
    env: { SystemRoot: process.env.SystemRoot, PATH: process.env.PATH,
      TEMP: path.join(temporary, 'missing-system-tmp'), TMP: path.join(temporary, 'missing-system-tmp'),
      HOME: path.join(temporary, 'home'), USERPROFILE: path.join(temporary, 'home'), DSH_HOME: path.join(temporary, 'home'),
      HDCCTL_AGENT_ROOT: temporary, HDCCTL_WORKSPACE_ROOT: workspace, HDCCTL_TOOL_BRIDGE_TOKEN: secret,
      HDCCTL_TOOL_BRIDGE_PORT: String(server.address().port), DEEPSEEK_API_KEY: 'sk-local-test-only',
    },
  });
  child.stdout.on('data', data => logs += data); child.stderr.on('data', data => logs += data);
  child.on('error', rejectReady);
  const exited = new Promise(resolve => child.on('exit', code => { if (!ready) rejectReady(new Error('Host exited before ready: ' + code)); resolve(code); }));
  let timer = setTimeout(() => rejectReady(new Error('Host startup timeout')), 90000);
  try { await readyPromise; } finally { clearTimeout(timer); }
  const login = await request(ready.baseUrl + '/?token=' + encodeURIComponent(ready.token));
  assert.ok([302, 303].includes(login.status));
  const cookie = login.headers['set-cookie'].map(value => value.split(';')[0]).join('; ');
  const profileBefore = fs.readFileSync(path.join(temporary, 'home/cordis.patch.yml'), 'utf8');
  const inventory = await directRpc(cookie, 'pluginManager/listPlugins');
  assert.equal(inventory.ok, true, JSON.stringify(inventory)); assert.ok(inventory.value.length > 0);
  const mutationChecks = [
    ['installBundle', { spec: 'not-a-real-mobile-package' }], ['removeBundle', { name: 'not-a-real-mobile-package' }],
    ['updateBundle', { name: 'not-a-real-mobile-package', version: '1.0.0' }],
    ['inspect', { spec: 'not-a-real-mobile-package' }], ['listVersions', { name: 'not-a-real-mobile-package' }],
    ['registries', {}], ['setPluginEnabled', { id: 'tool-bash', enabled: true }],
    ['setBundleEnabled', { name: 'not-a-real-mobile-package', enabled: true }],
    ['setVersionExemption', { packageVersion: 'example@1.0.0', runtimeVersion: '0.2.3-alpha.4', enabled: true, acceptRisk: true }],
  ];
  for (const [method, args] of mutationChecks) {
    const result = await directRpc(cookie, 'pluginManager/' + method, args);
    assert.equal(result.ok, false, method + ' must be blocked');
    assert.match(result.error.message, /手机插件管理当前为只读/, JSON.stringify(result));
  }
  assert.equal(fs.readFileSync(path.join(temporary, 'home/cordis.patch.yml'), 'utf8'), profileBefore);
  for (const preset of ['standard', 'cordis', 'ptc', 'minimal']) {
    activePreset = preset; phase = 0;
    const session = await rpc(cookie, 'session/create', { agentPreset: preset });
    await rpc(cookie, 'session/prompt', { sessionId: session.sessionId, requestId: crypto.randomUUID(),
      mode: 'queue', content: [{ type: 'text', text: 'Use glob then grep to find PHONE_PROFILE_PROOF, then list the local plugin bundles.' }] });
    const deadline = Date.now() + 35000;
    let result;
    do {
      result = await rpc(cookie, 'session/wait', { sessionId: session.sessionId, timeoutMs: 1000 });
      if (serverFailure) throw serverFailure;
    } while (Date.now() < deadline && result.reason !== 'idle');
    fs.writeFileSync(path.join(temporary, preset + '-result.json'), JSON.stringify(result, null, 2));
    assert.equal(result.reason, 'idle'); assert.equal(phase, 4);
    assert.match(JSON.stringify(result), new RegExp('PHONE_SEARCH_COMPLETE ' + preset));
  }
  assert.equal(evidence.length, 4);
  stopped = true;
  try { assert.equal(await Promise.race([exited, new Promise((_, reject) => { timer = setTimeout(() => reject(Error('Host did not stop')), 20000); })]), 0); }
  finally { clearTimeout(timer); }
  fs.writeFileSync(path.join(temporary, 'mobile-profile-evidence.json'), JSON.stringify(evidence, null, 2));
  console.log('PASS: 4 real DSH presets × model glob → grep → read-only plugin query → answer; desktop tools hidden, 9 Web manager operations explicitly blocked.');
})().catch(error => { console.error(error.stack || error); process.exitCode = 1; }).finally(() => {
  fs.writeFileSync(path.join(temporary, 'host.log'), logs.replaceAll(secret, '[redacted]').replaceAll(ready?.token || secret, '[redacted]'));
  if (child?.exitCode === null) child.kill(); server.closeAllConnections(); server.close();
  console.log('Evidence:', temporary);
});
