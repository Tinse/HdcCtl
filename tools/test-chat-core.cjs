'use strict';
// Exercises production ArkTS service/agent logic against in-memory platform adapters.
// No provider, phone or HDC connection is used.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const ts = require('D:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
function load(path, modules) {
  const source = fs.readFileSync('entry/src/main/ets/' + path + '.ets', 'utf8');
  const code = ts.transpileModule(source, { compilerOptions: { target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS } }).outputText;
  const context = { exports: {}, require: name => { if (!(name in modules)) throw Error('Unexpected import: ' + name); return modules[name]; },
    console, JSON, Date, Math, Number, String, Map, Set, Error, Promise, Uint8Array, ArrayBuffer, setTimeout, clearTimeout, setInterval, clearInterval };
  vm.runInNewContext(code, context, { filename: path }); return context.exports;
}
const json = load('hdc/Json', {});
const packets = [];
const requests = [];
const network = { http: { RequestMethod: { POST: 'POST' }, createHttp() {
  const events = {}; let destroyed = false;
  return { on: (name, fn) => events[name] = fn, destroy: () => { destroyed = true; },
    requestInStream(url, options, callback) {
      requests.push(JSON.parse(options.extraData));
      const response = packets.shift();
      assert.ok(response, 'Unexpected model request');
      callback(null, 200);
      setTimeout(() => {
        if (destroyed) return;
        for (const text of response) {
          if (destroyed) break;
          const bytes = new TextEncoder().encode(text);
          events.dataReceive(bytes.buffer);
        }
        if (!destroyed && events.dataEnd) events.dataEnd();
      }, 0);
    }
  };
} } };
const guard = { getInstance: () => ({ acquire: async () => {}, release: async () => {}, updateStatus: () => {} }) };
const mcpModule = { jsonStr: JSON.stringify, isScriptLibraryTool: n => /^(get|create|update|list|delete)_script/.test(n) };
const agentModule = load('hdc/AiAgent', {
  '@kit.NetworkKit': network, '@kit.ArkTS': { util: { TextDecoder: { create: () => ({ decodeToString: b => new TextDecoder().decode(b) }) } } },
  './Json': json, './McpServer': mcpModule, './HdcClient': { errText: e => e.message || String(e) },
  '../runtime/BackgroundGuard': { BackgroundGuard: guard }, '../runtime/ExecutionCapsule': { ExecutionCapsule: guard }
});
const { AiAgent, AiMessage, ToolCall } = agentModule;
const tool = (id, name = 'get_ui_tree', args = '{}') => ({ index: 0, id, type: 'function', function: { name, arguments: args } });
const sse = delta => 'data: ' + JSON.stringify({ choices: [{ delta }] }) + '\n\n';
const done = 'data: [DONE]\n\n';
const reply = content => [sse({ content }), done];
function agent() { const a = new AiAgent({ toolsJsonForLlm: () => '[]', callToolPublic: async () => ({ text: 'ok', imageB64: '', isError: false }) }); a.cfg.apiKey = 'test-secret'; return a; }
const clone = value => JSON.parse(JSON.stringify(value));

async function agentTests() {
  let a = agent(); const checkpoints = [], events = [];
  a.checkpoint = async stage => checkpoints.push({ stage, messages: clone(a.history) }); a.listener = e => events.push(clone(e));
  packets.push([sse({ reasoning_content: 'private-not-for-display' }), sse({ content: '你好' }), done]);
  await a.send('测试');
  assert.equal(a.finalStatus, 'completed');
  assert.equal(checkpoints[0].stage, 'user');
  assert.equal(a.history[1].content, '你好');
  assert.ok(!JSON.stringify(events).includes('private-not-for-display'));
  assert.ok(!JSON.stringify(checkpoints).includes('private-not-for-display'));

  a = agent(); let dispatched = 0;
  a.toolExecutor = async () => { dispatched++; return { text: 'ok', imageB64: '', isError: false }; };
  a.checkpoint = async stage => { if (stage === 'tool_start') throw Error('disk full'); };
  packets.push([sse({ tool_calls: [tool('call-failed-save')] }), done]);
  await a.send('操作');
  assert.equal(dispatched, 0, 'Failed intent persistence must stop side effects');
  assert.equal(a.finalStatus, 'failed');

  a = agent(); a.cfg.maxSteps = 1; dispatched = 0;
  a.toolExecutor = async () => { dispatched++; a.abort(); return { text: 'first command settled', imageB64: '', isError: false }; };
  const second = tool('call2'); second.index = 1;
  packets.push([sse({ tool_calls: [tool('call1'), second] }), done]);
  await a.send('两个操作');
  assert.equal(dispatched, 1); assert.equal(a.finalStatus, 'cancelled');
  assert.equal(a.history.find(m => m.toolCallId === 'call1').content, 'first command settled');
  assert.equal(a.history.find(m => m.toolCallId === 'call2').state, 'cancelled');

  a = agent(); a.cfg.maxSteps = 1;
  packets.push([sse({ tool_calls: [tool('budget-call')] }), done]);
  await a.send('继续工作'); assert.equal(a.finalStatus, 'needs_attention');

  a = agent(); packets.push([sse({ content: 'partial reply' })]);
  await a.send('流式连接中断'); assert.equal(a.finalStatus, 'failed');
  assert.equal(a.history[1].content, 'partial reply'); assert.equal(a.history[1].state, 'failed');

  a = agent(); dispatched = 0;
  a.toolExecutor = async () => { dispatched++; throw Error('should not dispatch'); };
  packets.push([sse({ tool_calls: [tool('invalid', 'tap', '{bad')] }), done]);
  await a.send('非法工具参数'); assert.equal(dispatched, 0); assert.equal(a.finalStatus, 'failed');

  a = agent(); a.cfg.contextChars = 500000;
  let user = new AiMessage(); user.role = 'user'; user.content = 'one long turn'; a.history.push(user);
  for (let i = 0; i < 60; i++) {
    const assistant = new AiMessage(); assistant.role = 'assistant';
    const call = new ToolCall(); call.id = 'id' + i; call.name = 'get_ui_tree'; call.args = '{}'; assistant.toolCalls = [call];
    const result = new AiMessage(); result.role = 'tool'; result.toolCallId = call.id; result.name = call.name; result.content = 'ok';
    a.history.push(assistant, result);
  }
  const wire = JSON.parse(a.buildWireMessages());
  assert.equal(wire.length, 122); assert.equal(wire[1].role, 'user');
  for (let i = 2; i < wire.length; i += 2) assert.equal(wire[i].tool_calls[0].id, wire[i + 1].tool_call_id);
  a.history.at(-1).imageB64 = 'anImage'; a.cfg.model = 'deepseek-flash'; a.cfg.vision = false;
  assert.ok(!a.buildWireMessages().includes('data:image'));
  a.cfg.model = 'arbitrary-model'; a.cfg.vision = true; assert.ok(a.buildWireMessages().includes('data:image'));
  assert.equal(packets.length, 0);
}

async function serviceTests() {
  const types = load('chat/ChatTypes', {});
  class Repo {
    constructor() { this.sessions = new Map(); this.msgs = new Map(); this.modelList = []; this.metadata = new Map(); this.checkpoints = []; }
    async initialize() {}
    async models() { return clone(this.modelList); }
    async saveModel(m) { this.modelList = this.modelList.filter(x => x.id !== m.id).concat(clone(m)); }
    async list(query = '', scope = 'recent') { return [...this.sessions.values()].filter(s => scope === 'trash' ? s.deletedAt > 0 : !s.deletedAt).filter(s => !query || s.title.includes(query) || (this.msgs.get(s.id) || []).some(m => m.content.includes(query))).map(clone); }
    async get(id) { return clone(this.sessions.get(id) || null); }
    async saveSession(s) { this.sessions.set(s.id, clone(s)); }
    async messages(id) { return clone(this.msgs.get(id) || []); }
    async checkpoint(s, messages, turn, offset = 0) { await this.saveSession(s); const old = this.msgs.get(s.id) || []; old.splice(offset, messages.length, ...clone(messages)); this.msgs.set(s.id, old); this.checkpoints.push(clone({ s, messages, turn })); }
    async meta(id) { return this.metadata.get(id) || ''; }
    async setMeta(id, value) { this.metadata.set(id, value); }
    async deletePermanently(id) { this.sessions.delete(id); this.msgs.delete(id); }
  }
  class Secrets { async load() { return 'secret'; } async save() { return true; } async remove() {} }
  const runs = { get: () => ({}) };
  const serviceModule = load('chat/ChatService', {
    '@kit.ArkData': { preferences: { getPreferencesSync: () => ({ getSync: (_k, d) => d, deleteSync: () => {}, flush: async () => {} }) } },
    '@kit.NetworkKit': network, '../hdc/AiAgent': agentModule, '../hdc/HdcClient': { errText: e => e.message || String(e) },
    '../runtime/RunService': { RunService: runs }, './ChatRepository': { ChatRepository: Repo }, './ChatSecrets': { ChatSecrets: Secrets }, './ChatTypes': types
  });
  // Runtime private fields remain accessible in this isolated compiled test; no production test hooks.
  const service = new serviceModule.ChatService({}, {}); await service.initialize(); service.startNext = () => {};
  service.updateDraft('persist me'); await service.flushDraft();
  assert.equal(service.repo.metadata.get('newDraft'), 'persist me');
  await service.send('original request');
  const first = service.current.id; const job = service.queue[0]; const firstModel = job.turn.model.model;
  const modified = clone(service.models[0]); modified.model = 'next-model'; await service.saveModel(modified, '');
  assert.equal(job.turn.model.model, firstModel, 'Queued model snapshot is immutable');
  await service.newChat(); assert.equal(service.isBusy(first), true, 'Switching chats must not stop queued work');
  await service.send('second request'); const second = service.current.id;
  await service.stop(second); assert.equal(service.queue.length, 1); assert.equal(service.repo.sessions.get(second).state, 'cancelled');
  await service.select(first); await service.rename(first, 'Renamed');
  await service.pin(first); assert.ok(service.repo.sessions.get(first).pinnedAt > 0);
  await assert.rejects(service.trash(first), /仍在运行/);
  await service.trash(first, true); assert.ok(service.repo.sessions.get(first).deletedAt > 0);
  await service.restore(first); assert.equal(service.repo.sessions.get(first).deletedAt, 0);
  await service.refresh('original request'); assert.equal(service.sessions.length, 1);
  const exported = await service.exportConversation(first, 'json'); assert.ok(!exported.includes('secret')); assert.ok(exported.includes('original request'));
  await service.select(first); await service.branch(service.messages[0].id, 'edited request');
  assert.notEqual(service.current.id, first); assert.equal(service.draft, 'edited request');
  assert.equal(service.repo.msgs.get(first)[0].content, 'original request');
  const partial = new AiMessage(); partial.role = 'assistant'; const call = new ToolCall(); call.id = 'unfinished'; call.name = 'tap'; partial.toolCalls = [call];
  const recovered = [partial]; service.repairInterruptedGroups(recovered);
  assert.equal(recovered[1].state, 'interrupted'); assert.equal(recovered[1].toolCallId, 'unfinished');

  const boundSession = service.current.id;
  let releaseKey;
  service.secrets.load = () => new Promise(resolve => { releaseKey = resolve; });
  const pendingSend = service.send('bound to original view');
  while (!releaseKey) await Promise.resolve();
  await service.select(first);
  service.updateDraft('other view draft');
  releaseKey('secret'); await pendingSend;
  assert.equal(service.queue.at(-1).session.id, boundSession, 'A delayed credential lookup must not retarget the send');
  assert.equal(service.current.id, first, 'A late send callback must not navigate away from the selected chat');
  assert.equal(service.draft, 'other view draft', 'A late send must not erase another chat draft');
  await service.flushDraft();

  const pendingJob = service.queue.pop();
  service.active = pendingJob;
  let settle;
  service.activePromise = new Promise(resolve => { settle = resolve; });
  const stopping = service.stop(pendingJob.session.id);
  assert.equal(pendingJob.cancelRequested, true, 'Stop before run ID creation must remain latched');
  settle(); await stopping;

  // Deletion must see a send that is still waiting for its credential/database work.
  service.active = null; service.activePromise = null;
  await service.select(first);
  const messagesBeforeSubmission = service.repo.msgs.get(first).length;
  let finishPendingKey;
  service.secrets.load = () => new Promise(resolve => { finishPendingKey = resolve; });
  const submitting = service.send('must not execute after deletion');
  while (!finishPendingKey) await Promise.resolve();
  assert.equal(service.isBusy(first), true, 'Submitting a turn reserves its session before credential awaits');
  await assert.rejects(service.trash(first), /仍在运行/);
  await assert.rejects(service.purge(first), /正在运行/);
  const stopAndTrash = service.trash(first, true);
  await Promise.resolve();
  assert.equal(service.pendingSubmissions.get(first).cancelled, true);
  finishPendingKey('secret');
  await Promise.all([submitting, stopAndTrash]);
  assert.equal(service.isBusy(first), false);
  assert.ok(service.repo.sessions.get(first).deletedAt > 0);
  assert.equal(service.repo.msgs.get(first).length, messagesBeforeSubmission, 'Cancellation before persistence must not queue or resurrect the deleted session');
  assert.ok(!service.queue.some(job => job.session.id === first));

  await service.restore(first); service.secrets.load = async () => 'secret';
  const checkpoint = service.repo.checkpoint.bind(service.repo);
  let releaseCheckpoint, blockedOnce = false;
  service.repo.checkpoint = async (...args) => {
    if (!blockedOnce && args[1].at(-1).content === 'cancel during checkpoint') {
      blockedOnce = true; await new Promise(resolve => { releaseCheckpoint = resolve; });
    }
    return checkpoint(...args);
  };
  const writing = service.send('cancel during checkpoint');
  while (!releaseCheckpoint) await Promise.resolve();
  const deletingWhileWriting = service.trash(first, true);
  await Promise.resolve(); releaseCheckpoint();
  await Promise.all([writing, deletingWhileWriting]);
  assert.ok(service.repo.sessions.get(first).deletedAt > 0);
  assert.equal(service.repo.msgs.get(first).at(-1).state, 'cancelled');
  assert.ok(!service.queue.some(job => job.session.id === first), 'A committed but cancelled submission must never be dispatched');
}

(async () => { await agentTests(); await serviceTests(); console.log('chat core: PASS (durable checkpoints, cancellation, context groups, streaming errors, model snapshots, history, drafts, recovery, export)'); })().catch(error => { console.error(error); process.exitCode = 1; });
