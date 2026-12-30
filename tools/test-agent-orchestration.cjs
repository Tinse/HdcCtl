/* Real DSH orchestration acceptance: an in-process child writes a workspace
 * file and delivers its answer to its parent; a one-shot schedule survives a
 * clean Host restart and executes through the real wall-clock scheduler.
 * Only the model and native activity endpoint are fixtures. No provider,
 * subagent, storage, timer, or schedule service is replaced. */
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const http = require('node:http');
const crypto = require('node:crypto');
const { spawn } = require('node:child_process');

const repo = path.resolve(__dirname, '..');
const node = process.argv[2] || path.join(repo, 'shots/toolchains/node-v26.13.1-win-x64/node.exe');
const temporary = fs.mkdtempSync(path.join(repo, 'shots/agent-orchestration-'));
const workspace = path.join(temporary, 'workspaces/default');
const home = path.join(temporary, 'home');
for (const directory of [home, workspace, path.join(temporary, 'bridge/results')]) fs.mkdirSync(directory, { recursive: true });
fs.writeFileSync(path.join(temporary, 'bridge/mcp-tools.json'), JSON.stringify({ version: 1,
  resultsRoot: path.join(temporary, 'bridge/results'), tools: [{ type: 'function', function: {
    name: 'list_scripts', description: 'Unused native manifest fixture', parameters: { type: 'object', properties: {} },
  } }] }));
const secret = crypto.randomBytes(32).toString('hex');
const nonce = crypto.randomBytes(8).toString('hex');
const parentPrompt = 'ORCHESTRATION_PARENT_' + nonce;
const childPrompt = 'ORCHESTRATION_CHILD_' + nonce;
const childAnswer = 'CHILD_EXECUTION_COMPLETE_' + nonce;
const parentAnswer = 'PARENT_RECEIVED_CHILD_' + nonce;
const setupPrompt = 'ORCHESTRATION_SCHEDULE_SETUP_' + nonce;
const firePrompt = 'ORCHESTRATION_SCHEDULE_FIRE_' + nonce;
const setupAnswer = 'SCHEDULE_SAVED_' + nonce;
const fireAnswer = 'SCHEDULE_EXECUTION_COMPLETE_' + nonce;
const childFile = path.join(workspace, 'subagent-proof.txt');
const scheduleFile = path.join(workspace, 'schedule-proof.txt');
const childContent = 'Written by the real DSH child: ' + nonce + '\n';
const scheduleContent = 'Written by the real scheduled DSH turn: ' + nonce + '\n';
const modelEvidence = [], activity = [];
let child, ready, resolveReady, rejectReady, exitPromise, stopRequested = false, logs = '', serverFailure;
let scheduleRecord, firstScheduledAt, parentComplete = false, scheduleComplete = false;
let childTurns = 0, parentTurns = 0, setupTurns = 0, scheduledTurns = 0, starts = 0;
let lastCookie, parentSessionId, scheduleSessionId;

function save(name, value) {
  fs.writeFileSync(path.join(temporary, name), JSON.stringify(value, null, 2));
}
function directUserText(messages) {
  return messages.filter(message => message.role === 'user').flatMap(message =>
    typeof message.content === 'string' ? [message.content]
      : (message.content || []).filter(block => block.type === 'text').map(block => block.text || '')).join('\n');
}
function resultFor(messages, id) {
  for (const message of messages) {
    for (const block of Array.isArray(message.content) ? message.content : []) {
      if (block.type === 'tool_result' && block.tool_use_id === id) {
        assert.ok(!block.is_error, JSON.stringify(block));
        return typeof block.content === 'string' ? block.content
          : (block.content || []).filter(part => part.type === 'text').map(part => part.text).join('\n');
      }
    }
  }
  return undefined;
}
function requireTool(body, name, parameters) {
  const tool = body.tools.find(tool => tool.name === name);
  assert.ok(tool, 'Actual model request must declare ' + name);
  const schema = tool.input_schema || tool.parameters;
  for (const parameter of parameters) assert.ok(schema?.properties?.[parameter], name + ' schema missing ' + parameter);
}
function modelReply(res, answer) {
  res.writeHead(200, { 'Content-Type': 'text/event-stream', 'Cache-Control': 'no-cache' });
  const send = event => res.write(`event: ${event.type}\ndata: ${JSON.stringify(event)}\n\n`);
  send({ type: 'message_start', message: { id: 'orchestration-' + modelEvidence.length, type: 'message', role: 'assistant',
    model: 'deepseek-flash', content: [], usage: { input_tokens: 30, output_tokens: 0 } } });
  if (answer.tool) {
    send({ type: 'content_block_start', index: 0,
      content_block: { type: 'tool_use', id: answer.id, name: answer.tool, input: {} } });
    send({ type: 'content_block_delta', index: 0,
      delta: { type: 'input_json_delta', partial_json: JSON.stringify(answer.args) } });
  } else {
    send({ type: 'content_block_start', index: 0, content_block: { type: 'text', text: '' } });
    send({ type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: answer.text } });
  }
  send({ type: 'content_block_stop', index: 0 });
  send({ type: 'message_delta', delta: { stop_reason: answer.tool ? 'tool_use' : 'end_turn' }, usage: { output_tokens: 16 } });
  send({ type: 'message_stop' }); res.end();
}
function handleModel(body, res) {
  const users = directUserText(body.messages);
  let scenario, answer;
  if (users.includes(parentPrompt)) {
    scenario = 'parent'; parentTurns++;
    assert.ok(parentTurns <= 8, 'parent must receive the real child completion within a bounded number of steps');
    if (users.includes(childAnswer)) {
      assert.equal(fs.readFileSync(childFile, 'utf8'), childContent);
      parentComplete = true;
      answer = { text: parentAnswer };
    } else if (resultFor(body.messages, 'start-child') !== undefined) {
      assert.match(resultFor(body.messages, 'start-child'), /started subagent proof-child/);
      requireTool(body, 'wait_agent', ['timeout_ms']);
      answer = { tool: 'wait_agent', id: 'wait-child-' + parentTurns, args: { timeout_ms: 10000 } };
    } else {
      requireTool(body, 'subagent', ['description', 'name', 'prompt']);
      answer = { tool: 'subagent', id: 'start-child', args: { description: 'Verify child file execution', name: 'proof-child',
        prompt: childPrompt + ': Write the requested proof file, then report that your work is complete.' } };
    }
  } else if (users.includes(childPrompt)) {
    scenario = 'child'; childTurns++;
    assert.ok(childTurns <= 2, 'child should execute one real file tool and finish');
    if (resultFor(body.messages, 'child-write') === undefined) {
      requireTool(body, 'write', ['file_path', 'content']);
      answer = { tool: 'write', id: 'child-write', args: { file_path: childFile, content: childContent } };
    } else {
      assert.match(resultFor(body.messages, 'child-write'), /Created file/);
      assert.equal(fs.readFileSync(childFile, 'utf8'), childContent);
      answer = { text: childAnswer };
    }
  } else if (users.includes(firePrompt)) {
    scenario = 'scheduled'; scheduledTurns++;
    assert.equal(starts, 2, 'scheduled execution must occur after the real Host restart');
    assert.ok(Date.now() >= firstScheduledAt, 'no early or manually forced schedule execution');
    assert.ok(scheduledTurns <= 2, 'one-shot schedule must execute exactly one two-step model turn');
    if (resultFor(body.messages, 'schedule-write') === undefined) {
      requireTool(body, 'write', ['file_path', 'content']);
      answer = { tool: 'write', id: 'schedule-write', args: { file_path: scheduleFile, content: scheduleContent } };
    } else {
      assert.match(resultFor(body.messages, 'schedule-write'), /Created file/);
      assert.equal(fs.readFileSync(scheduleFile, 'utf8'), scheduleContent);
      scheduleComplete = true;
      answer = { text: fireAnswer };
    }
  } else if (users.includes(setupPrompt)) {
    scenario = 'schedule-setup'; setupTurns++;
    assert.ok(setupTurns <= 2, 'setup should create one schedule');
    const result = resultFor(body.messages, 'create-schedule');
    if (result === undefined) {
      requireTool(body, 'schedule_create', ['title', 'prompt', 'rrule', 'target']);
      firstScheduledAt = Math.ceil((Date.now() + 60000) / 1000) * 1000;
      const date = new Date(firstScheduledAt).toISOString().replace(/[-:]/g, '').replace('.000', '');
      answer = { tool: 'schedule_create', id: 'create-schedule', args: {
        title: 'Verify scheduled file execution', prompt: firePrompt + ': Write the scheduled proof file and report completion.',
        rrule: 'DTSTART:' + date + '\nRRULE:FREQ=DAILY;COUNT=1', target: 'this_session',
      } };
    } else {
      scheduleRecord = JSON.parse(result);
      assert.match(scheduleRecord.id, /^schedule-/);
      assert.equal(scheduleRecord.status, 'active');
      assert.equal(Date.parse(scheduleRecord.scheduledAt), firstScheduledAt);
      answer = { text: setupAnswer };
    }
  } else throw new Error('Unexpected model request: ' + users.slice(0, 1000));
  modelEvidence.push({ scenario, hostStart: starts, receivedAt: new Date().toISOString(),
    tools: body.tools.map(tool => tool.name), messages: body.messages, response: answer });
  modelReply(res, answer);
}
const server = http.createServer(async (req, res) => {
  try {
    const chunks = []; let size = 0;
    for await (const bytes of req) { size += bytes.length; assert.ok(size < 4 * 1024 * 1024); chunks.push(bytes); }
    const body = size ? JSON.parse(Buffer.concat(chunks).toString('utf8')) : {};
    if (req.url.startsWith('/model/')) {
      assert.ok(req.url.endsWith('/messages')); handleModel(body, res); return;
    }
    assert.equal(req.headers.authorization, 'Bearer ' + secret);
    res.setHeader('Content-Type', 'application/json');
    if (req.url === '/v1/host/ready') { ready = body; resolveReady(body); res.end('{"ok":true}'); }
    else if (req.url === '/v1/host/error') { rejectReady(new Error(body.message)); res.end('{"ok":true}'); }
    else if (req.url === '/v1/control') res.end(JSON.stringify({ stopRequested, cancelGeneration: 0, cancelAcknowledgedGeneration: 0 }));
    else if (req.url === '/v1/tool/execute') {
      assert.equal(body.tool, 'hdcctl_activity', 'orchestration and files must execute in real DSH, not through native mocks');
      activity.push(body.args); res.end('{"ok":true,"output":"{}"}');
    } else if (req.url === '/v1/tool/cancel') res.end('{"ok":true}');
    else res.writeHead(404).end('{}');
  } catch (error) {
    serverFailure = error;
    if (!res.headersSent) res.writeHead(500);
    res.end(String(error));
  }
});
function request(url, options = {}, body) {
  return new Promise((resolve, reject) => {
    const req = http.request(url, options, res => {
      let text = ''; res.setEncoding('utf8'); res.on('data', data => text += data);
      res.on('end', () => resolve({ status: res.statusCode, headers: res.headers, text }));
    });
    req.setTimeout(15000, () => req.destroy(new Error('HTTP fixture request timed out')));
    req.on('error', reject); req.end(body);
  });
}
async function rpc(cookie, method, payload) {
  const body = JSON.stringify({ type: 'client-request', rpcId: crypto.randomUUID(), method, payload: { args: { request: payload } } });
  const response = await request(ready.baseUrl + '/api/' + method, { method: 'POST', headers: {
    Cookie: cookie, Origin: ready.baseUrl, 'Content-Type': 'application/json', 'Content-Length': Buffer.byteLength(body),
  } }, body);
  assert.equal(response.status, 200, response.text);
  const reply = JSON.parse(response.text); assert.equal(reply.result.ok, true, response.text); return reply.result.value;
}
async function startHost() {
  assert.ok(!child || child.exitCode !== null, 'only one real DSH Host may be running');
  starts++; ready = undefined; stopRequested = false;
  const readyPromise = new Promise((resolve, reject) => { resolveReady = resolve; rejectReady = reject; });
  child = spawn(node, ['--jitless', '--expose-internals', path.join(repo, 'runtime/dsh/bridge/hdcctl-host.mjs')], {
    cwd: workspace, windowsHide: true, stdio: ['ignore', 'pipe', 'pipe'],
    env: { SystemRoot: process.env.SystemRoot, PATH: process.env.PATH,
      TEMP: path.join(temporary, 'missing-system-tmp'), TMP: path.join(temporary, 'missing-system-tmp'),
      HOME: home, USERPROFILE: home, DSH_HOME: home, HDCCTL_AGENT_ROOT: temporary, HDCCTL_WORKSPACE_ROOT: workspace,
      HDCCTL_TOOL_BRIDGE_TOKEN: secret, HDCCTL_TOOL_BRIDGE_PORT: String(server.address().port), DEEPSEEK_API_KEY: 'sk-local-test-only' },
  });
  child.stdout.on('data', data => logs += data); child.stderr.on('data', data => logs += data);
  child.on('error', rejectReady);
  exitPromise = new Promise(resolve => child.on('exit', (code, signal) => {
    if (!ready) rejectReady(new Error('Host exited before ready: ' + code)); resolve({ code, signal });
  }));
  const timer = setTimeout(() => rejectReady(new Error('Host startup exceeded 90 seconds')), 90000);
  try { await readyPromise; } finally { clearTimeout(timer); }
  const login = await request(ready.baseUrl + '/?token=' + encodeURIComponent(ready.token));
  assert.ok([302, 303].includes(login.status));
  lastCookie = login.headers['set-cookie'].map(value => value.split(';')[0]).join('; ');
  return lastCookie;
}
async function stopHost() {
  stopRequested = true;
  let timer;
  const exit = await Promise.race([exitPromise, new Promise((_, reject) => {
    timer = setTimeout(() => reject(new Error('Host failed to stop cooperatively')), 20000);
  })]).finally(() => clearTimeout(timer));
  assert.equal(exit.code, 0, 'Host should dispose, flush, and exit normally');
}
async function waitForAnswer(cookie, sessionId, marker, completed, timeoutMs = 45000) {
  const until = Date.now() + timeoutMs;
  while (Date.now() < until) {
    if (serverFailure) throw serverFailure;
    const result = await rpc(cookie, 'session/wait', { sessionId, timeoutMs: 1000 });
    if (completed() && result.reason === 'idle') {
      const events = await rpc(cookie, 'session/events', { address: { kind: 'session', sessionId }, maxMessages: 100 });
      save(marker + '-events.json', events);
      const failure = events.records.find(record => record.event?.type === 'turn/end' && record.event.data.reason?.kind === 'error');
      assert.ok(!failure, JSON.stringify(failure));
      assert.match(JSON.stringify(events), new RegExp(marker));
      return events;
    }
    assert.notEqual(result.reason, 'input-required', 'local fixture must not get stuck in approval or input');
    await new Promise(resolve => setTimeout(resolve, 200));
  }
  throw new Error('Timed out waiting for actual DSH answer: ' + marker);
}
async function prompt(cookie, sessionId, text) {
  return rpc(cookie, 'session/prompt', { sessionId, requestId: crypto.randomUUID(), mode: 'queue', content: [{ type: 'text', text }] });
}

(async () => {
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  fs.writeFileSync(path.join(home, 'cordis.patch.yml'), JSON.stringify([
    { id: 'session-title-llm', disabled: true },
    { id: 'llm-deepseek', config: { baseURL: `http://127.0.0.1:${server.address().port}/model/`,
      thinking: 'disabled', reasoningEffort: 'off', apiKeyEnv: 'DEEPSEEK_API_KEY' } },
  ]));
  let cookie = await startHost();
  parentSessionId = (await rpc(cookie, 'session/create', { agentPreset: 'standard' })).sessionId;
  await prompt(cookie, parentSessionId, parentPrompt + ': Delegate the file verification to a child Agent and report its completed result.');
  const parentEvents = await waitForAnswer(cookie, parentSessionId, parentAnswer, () => parentComplete);
  assert.equal(childTurns, 2);
  assert.match(JSON.stringify(parentEvents), new RegExp(childAnswer));
  assert.equal(fs.readFileSync(childFile, 'utf8'), childContent);
  console.log('PASS: real in-process child -> DSH write -> completion delivery -> parent answer.');

  scheduleSessionId = (await rpc(cookie, 'session/create', { agentPreset: 'standard' })).sessionId;
  await prompt(cookie, scheduleSessionId, setupPrompt + ': Create one scheduled task about one minute from now to write the proof file.');
  await waitForAnswer(cookie, scheduleSessionId, setupAnswer, () => scheduleRecord !== undefined);
  assert.equal(scheduleRecord.target.sessionId, scheduleSessionId);
  const before = await rpc(cookie, 'schedule/view', { id: scheduleRecord.id });
  assert.equal(before.status, 'active');
  assert.ok(!before.lastDelivery);
  save('schedule-before-restart.json', before);
  await stopHost();
  const persisted = path.join(home, 'storages/schedule.json');
  assert.ok(fs.existsSync(persisted), 'the actual schedule domain must be on disk before restart');
  assert.match(fs.readFileSync(persisted, 'utf8'), new RegExp(scheduleRecord.id));
  save('schedule-storage-proof.json', { path: path.relative(temporary, persisted), sha256: crypto.createHash('sha256').update(fs.readFileSync(persisted)).digest('hex') });
  cookie = await startHost();
  const restored = await rpc(cookie, 'schedule/view', { id: scheduleRecord.id });
  assert.equal(restored.id, scheduleRecord.id);
  assert.equal(restored.scheduledAt, before.scheduledAt);
  assert.equal(restored.prompt, before.prompt);
  save('schedule-after-restart.json', restored);
  console.log('PASS: actual schedule storage reopened with the same task identity, prompt, and due time.');
  const scheduledEvents = await waitForAnswer(cookie, scheduleSessionId, fireAnswer, () => scheduleComplete,
    Math.max(30000, firstScheduledAt - Date.now() + 45000));
  const messages = scheduledEvents.records.filter(record => record.event?.type === 'user/message' && record.event.data.source?.kind === 'schedule');
  assert.equal(messages.length, 1, 'exactly one genuine scheduled user message must drive the turn');
  assert.equal(scheduledTurns, 2);
  assert.equal(fs.readFileSync(scheduleFile, 'utf8'), scheduleContent);
  const after = await rpc(cookie, 'schedule/view', { id: scheduleRecord.id });
  const history = await rpc(cookie, 'schedule/history', { id: scheduleRecord.id, limit: 10 });
  assert.equal(after.status, 'ended', 'COUNT=1 must end without another pending occurrence');
  assert.equal(after.lastDelivery.targetSessionId, scheduleSessionId);
  assert.equal(history.records.length, 1);
  assert.equal(history.records[0].scheduledAt, before.scheduledAt);
  assert.equal(history.records[0].targetSessionId, scheduleSessionId);
  save('schedule-after-execution.json', { task: after, history });
  await stopHost();
  save('orchestration-evidence.json', { subagent: { childTurns, parentTurns, parentSessionId, completionDelivered: true },
    schedule: { setupTurns, scheduledTurns, scheduleSessionId, taskId: scheduleRecord.id, persisted: true,
      hostRestarts: starts - 1, scheduledAt: before.scheduledAt, deliveredAt: after.lastDelivery.deliveredAt,
      automaticDeliveryCount: history.records.length, status: after.status }, activity });
  console.log('PASS: real wall-clock one-shot task -> restored session -> DSH write -> answer; one durable receipt, ended task.');
})().catch(async error => {
  console.error(error.stack || error); process.exitCode = 1;
  if (ready && child?.exitCode === null && lastCookie) {
    for (const [label, sessionId] of [['parent', parentSessionId], ['schedule', scheduleSessionId]]) {
      if (!sessionId) continue;
      try { save(label + '-failure-events.json', await rpc(lastCookie, 'session/events', { address: { kind: 'session', sessionId }, maxMessages: 100 })); }
      catch { /* keep the original failure */ }
    }
  }
}).finally(() => {
  save('model-evidence.json', modelEvidence);
  fs.writeFileSync(path.join(temporary, 'host.log'), logs.replaceAll(secret, '[redacted]').replaceAll(ready?.token || secret, '[redacted]'));
  if (child?.exitCode === null) child.kill();
  server.closeAllConnections(); server.close();
  console.log('Evidence:', temporary);
});
