'use strict';
// Exercise production run/MCP implementations against real SQLite and platform adapters.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const vm = require('node:vm');
const crypto = require('node:crypto');
const { DatabaseSync } = require('node:sqlite');
const { RdbPredicates, attachNativeCrud } = require('./rdb-native-crud.cjs');
const arkData = { relationalStore: { RdbPredicates } };
const ts = require('D:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const root = path.resolve(__dirname, '..');
const temporary = fs.mkdtempSync(path.join(os.tmpdir(), 'hdcctl-run-v2-'));
let failFinal = false;
let failAudit = false;
let failRevision = false;
class Rows {
  constructor(rows) { this.rows = rows; this.index = -1; }
  goToFirstRow() { this.index = 0; return !!this.rows.length; }
  goToNextRow() { return ++this.index < this.rows.length; }
  getString(index) { return String(Object.values(this.rows[this.index])[index]); }
  getLong(index) { return Number(Object.values(this.rows[this.index])[index]); }
  close() {}
}
class Store {
  constructor() { this.db = new DatabaseSync(path.join(temporary, 'runs.db')); }
  beginTransaction() { this.db.exec('BEGIN IMMEDIATE'); }
  commit() { this.db.exec('COMMIT'); }
  rollBack() { this.db.exec('ROLLBACK'); }
  async executeSql(sql, values = []) {
    if (failFinal && sql.startsWith('UPDATE run_records') && values[0] === 'succeeded') { failFinal = false; throw Error('disk-full test'); }
    if (failAudit && sql.startsWith('INSERT INTO run_events')) { failAudit = false; throw Error('audit storage fault'); }
    if (failRevision && sql.startsWith('INSERT INTO scripts_revisions')) { failRevision = false; throw Error('revision storage fault'); }
    return this.db.prepare(sql).run(...values);
  }
  async querySql(sql, values = []) {
    if (/^SELECT changes\(\)/i.test(sql)) return new Rows([{changes:0}]); // pooled read connection regression
    return new Rows(this.db.prepare(sql).all(...values));
  }
}
attachNativeCrud(Store);
const database = new Store();
const kit = { util: { generateRandomUUID: () => crypto.randomUUID(), TextEncoder: class {
  encode(text) { return Buffer.from(text); } encodeInto(text) { return Buffer.from(text); }
}, TextDecoder: { create: () => ({ decodeToString: bytes => Buffer.from(bytes).toString('utf8') }) },
Base64Helper: class { encodeToStringSync(bytes) { return Buffer.from(bytes).toString('base64'); } decodeSync(text) { return Buffer.from(text, 'base64'); } } } };
const cryptokit = { cryptoFramework: { createMd() { const hash = crypto.createHash('sha256'); return {
  async update(blob) { hash.update(blob.data); }, async digest() { return { data: hash.digest() }; }
}; }, createRandom: () => ({ generateRandom: async size => ({ data: crypto.randomBytes(size) }) }) } };
function load(relative, modules) {
  const source = fs.readFileSync(path.join(root, 'entry/src/main/ets', relative + '.ets'), 'utf8');
  const output = ts.transpileModule(source, { compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2021 }, reportDiagnostics: true });
  assert.equal(output.diagnostics.length, 0, relative + ' syntax');
  const context = { exports: {}, require: name => { if (!(name in modules)) throw Error('Missing binding ' + name); return modules[name]; },
    console, Date, JSON, Number, Set, Map, Promise, Error, Array, Math, String, setTimeout, clearTimeout, setInterval, clearInterval, Uint8Array };
  vm.runInNewContext(output.outputText, context, { filename: relative }); return context.exports;
}
const dbModule = load('storage/AppDatabase', { '@kit.AbilityKit': {}, '@kit.ArkData': { relationalStore: {
  SecurityLevel: { S1: 1 }, getRdbStore: async () => database
} } });
const runModule = load('runtime/RunService', { '@kit.AbilityKit': {}, '@kit.ArkData': arkData, '@kit.ArkTS': kit, '../storage/AppDatabase': dbModule });
const json = load('hdc/Json', {});
const validation = load('hdc/ToolValidation', { './Json': json });
const protocol = load('hdc/McpProtocol', { '@kit.ArkTS': kit, './Json': json, './ToolValidation': validation });
const scripts = load('hdc/Script', {});
const inputModule = load('script/ScriptInputs', { '../hdc/Json': json });
const scriptModels = load('hdc/ScriptStore', { '@kit.AbilityKit': {}, '@kit.ArkTS': kit, './Json': json,
  '@kit.CoreFileKit': { fileIo: { accessSync: fs.existsSync, statSync: fs.statSync, readTextSync: name => fs.readFileSync(name, 'utf8') } } });
const scriptRepoModule = load('hdc/ScriptRepository', { '@kit.AbilityKit': {}, '@kit.ArkData': arkData, '@kit.ArkTS': kit,
  './ScriptStore': scriptModels, '../storage/AppDatabase': dbModule, '../script/ScriptInputs': inputModule, './Json': json,
  './RdbScheduleStorage': { RdbScheduleStorage: { cancelForScriptInStore: async () => {} } } });
const access = load('hdc/McpAccess', { '@kit.AbilityKit': {}, '@kit.ArkData': arkData, '@kit.ArkTS': kit,
  '@kit.CryptoArchitectureKit': cryptokit, '../storage/AppDatabase': dbModule });
const ctx = { filesDir: temporary };
const runs = runModule.RunService.get(ctx);
const sleep = ms => new Promise(resolve => setTimeout(resolve, ms));
function gate() { let resolve; return { promise: new Promise(r => { resolve = r; }), resolve: () => resolve() }; }
async function until(predicate) { for (let i = 0; i < 100 && !predicate(); i++) await sleep(2); assert(predicate(), 'expected stage reached'); }
function request(fields = {}) { return Object.assign(new runModule.RunRequest(), { timeoutMs: 3000 }, fields); }
function result(text = 'ok') { return Object.assign(new runModule.RunExecutionResult(), { text }); }
function args(value) { return new json.JsonParser().parse(JSON.stringify(value)); }
const checks = [];
const scheduleRoutes = [];
class ScheduleToolsAdapter {
  static supports(name) { return ['create_schedule','get_schedule','list_schedules','update_schedule','delete_schedule','set_schedule_enabled','list_occurrences'].includes(name); }
  capabilities() { return JSON.stringify({one_time:true,recurrence:false,system_supported:false}); }
  async call(name, input, principalId) { scheduleRoutes.push({name, input, principalId}); return JSON.stringify({name, principal_id:principalId}); }
}
(async () => {
  const releaseOrder = [];
  runs.setLeaseHooks(async (req, control) => control.runId, async id => {
    const persisted = await runs.get(id); assert(runModule.runIsTerminal(persisted.state), 'terminal persisted before lease release'); releaseOrder.push(id);
  });
  let executions = 0;
  const original = request({ principalId: 'client-a', idempotencyKey: 'once', source: 'return 42' });
  const duplicates = await Promise.all([runs.start(original, async () => { executions++; return result(); }), runs.start(original, async () => { executions++; return result(); })]);
  assert.equal(duplicates[0].id, duplicates[1].id); await runs.wait(duplicates[0].id, 'client-a'); assert.equal(executions, 1);
  await assert.rejects(runs.start(request({ principalId: 'client-a', idempotencyKey: 'once', source: 'other' }), async () => result()), /IDEMPOTENCY_CONFLICT/);
  await assert.rejects(runs.get(duplicates[0].id, 'client-b'), /RUN_NOT_FOUND/);
  await assert.rejects(runs.cancel(duplicates[0].id, 'client-b'), /RUN_NOT_FOUND/);
  assert.equal((await runs.list('client-b')).length, 0);
  checks.push('idempotency, conflict and ownership');
  const held = gate(); let started = false;
  const blocking = await runs.start(request(), async (_req, control) => { started = true; control.markDispatched(); await held.promise; return result(); });
  await until(() => started);
  let queuedExecuted = false;
  const queued = await runs.start(request(), async () => { queuedExecuted = true; return result(); });
  await runs.cancel(queued.id); assert.equal((await runs.wait(queued.id)).state, 'cancelled'); assert.equal(queuedExecuted, false);
  let successorExecuted = false;
  const successor = await runs.start(request(), async () => { successorExecuted = true; return result(); });
  await runs.cancel(blocking.id); assert.equal((await runs.get(blocking.id)).state, 'cancel_requested');
  assert(!releaseOrder.includes(blocking.id), 'cannot release while native operation settles');
  held.resolve(); assert.equal((await runs.wait(blocking.id)).state, 'cancelled');
  assert.equal((await runs.get(blocking.id)).result.effectStatus, 'unknown');
  assert.equal((await runs.getReviewGuard()).runId, blocking.id);
  const blockedSuccessor = await runs.wait(successor.id);
  assert.equal(blockedSuccessor.result.code, 'DEVICE_REVIEW_REQUIRED'); assert.equal(blockedSuccessor.result.effectStatus, 'none'); assert.equal(successorExecuted, false);
  const observed = await runs.runAndWait(request({ readOnly: true }), async () => result('observed'));
  assert.equal(observed.state, 'succeeded'); assert.equal((await runs.getReviewGuard()).runId, blocking.id, 'successful observation must not clear review guard');
  const computed = await runs.runAndWait(request({ requiresDevice: false }), async () => result('computed'));
  assert.equal(computed.state, 'succeeded');
  await assert.rejects(runs.acknowledgeReview('wrong-run'), /REVIEW_GUARD_CHANGED/);
  assert.equal((await runs.getReviewGuard()).runId, blocking.id);
  await runs.acknowledgeReview(blocking.id); assert.equal(await runs.getReviewGuard(), null);
  const resumed = await runs.runAndWait(request(), async () => result('resumed')); assert.equal(resumed.state, 'succeeded');
  checks.push('queued cancellation and in-flight lease retention');
  checks.push('persistent review guard, read-only exemption and acknowledgement CAS');
  const timed = await runs.start(request({ timeoutMs: 100 }), async (_req, control) => { await control.sleep(1500); return result(); });
  const timedResult = await runs.wait(timed.id); assert.equal(timedResult.state, 'timed_out'); assert.equal(timedResult.result.effectStatus, 'none');
  const budget = await runs.runAndWait(request(), async () => Object.assign(result(), { code: 'BUDGET_EXHAUSTED' })); assert.equal(budget.state, 'needs_attention');
  failFinal = true; const storageFailure = await runs.runAndWait(request(), async () => result()); assert.equal(storageFailure.state, 'interrupted'); assert.equal(storageFailure.result.code, 'PERSISTENCE_FAILURE');
  failFinal = true;
  const uncertainSave = await runs.runAndWait(request(), async (_req, control) => { control.markDispatched(); return result(); });
  assert.equal(uncertainSave.result.effectStatus, 'unknown'); assert.equal((await runs.getReviewGuard()).runId, uncertainSave.id);
  await runs.acknowledgeReview(uncertainSave.id);
  let continuedAfterAudit = false;
  const auditFault = await runs.runAndWait(request(), async (_req, control) => {
    control.markDispatched(); failAudit = true;
    await assert.rejects(control.append('tool_result', 'changed'), /PERSISTENCE_FAILURE/);
    assert(control.isCancelled()); assert.throws(() => control.checkpoint(), /PERSISTENCE_FAILURE/);
    try { await control.refresh(); continuedAfterAudit = true; } catch (_) {}
    return result('script caught the error');
  });
  assert.equal(continuedAfterAudit, false); assert.equal(auditFault.result.code, 'PERSISTENCE_FAILURE'); assert.equal(auditFault.result.effectStatus, 'unknown');
  assert.equal((await runs.getReviewGuard()).runId, auditFault.id); await runs.acknowledgeReview(auditFault.id);
  const beforeSendFault = await runs.runAndWait(request(), async (_req, control) => {
    failAudit = true; await control.append('dispatch_intent', 'about to send'); return result();
  });
  assert.equal(beforeSendFault.result.code, 'PERSISTENCE_FAILURE'); assert.equal(beforeSendFault.result.effectStatus, 'none'); assert.equal(await runs.getReviewGuard(), null);
  const asyncLogFault = await runs.runAndWait(request(), async (_req, control) => {
    control.markDispatched(); failAudit = true;
    control.append('log', 'unawaited native log').catch(() => {});
    return result('already returned');
  });
  assert.equal(asyncLogFault.result.code, 'PERSISTENCE_FAILURE'); assert.equal(asyncLogFault.result.effectStatus, 'unknown');
  await runs.acknowledgeReview(asyncLogFault.id);
  const eventPage = await runs.events(duplicates[0].id, 0, 1, 'client-a'); assert.equal(eventPage.length, 1);
  assert((await runs.events(duplicates[0].id, eventPage[0].sequence, 100, 'client-a')).every(event => event.sequence > eventPage[0].sequence));
  checks.push('deadline, budget state, persistence fault and cursor');
  checks.push('latched audit failure and asynchronous log drain');
  const caughtUnknown = await runs.runAndWait(request(), async (_req, control) => {
    control.markDispatched(); control.recordEffect('unknown'); control.recordEffect('confirmed');
    return Object.assign(result('script caught tool failure'), {effectStatus: 'confirmed'});
  });
  assert.equal(caughtUnknown.state, 'succeeded'); assert.equal(caughtUnknown.result.effectStatus, 'unknown');
  assert.equal((await runs.getReviewGuard()).runId, caughtUnknown.id); await runs.acknowledgeReview(caughtUnknown.id);
  const living = new Set(['live-owner']);
  runs.setOwnerIdentity('this-owner', owner => living.has(owner));
  function seed(owner, state) {
    const record = Object.assign(new runModule.RunRecord(), { id: crypto.randomUUID(), ownerId: owner, state,
      createdAt: Date.now(), updatedAt: Date.now(), startedAt: state === 'running' ? Date.now() : 0 });
    database.db.prepare('INSERT INTO run_records(id,principal,idem,fingerprint,state,updated,record) VALUES(?,?,?,?,?,?,?)')
      .run(record.id, 'local', null, '', state, record.updatedAt, JSON.stringify(record)); return record;
  }
  const liveQueued = seed('live-owner', 'queued');
  const deadQueued = seed('dead-owner', 'queued');
  const deadRunning = seed('dead-owner', 'running');
  await runs.recoverInterrupted(false);
  assert.equal((await runs.get(deadQueued.id)).state, 'interrupted'); assert.equal((await runs.get(deadQueued.id)).result.effectStatus, 'none');
  assert.equal((await runs.get(deadRunning.id)).state, 'running', 'running recovery requires the device lease');
  assert.equal((await runs.get(liveQueued.id)).state, 'queued', 'suspended living owner must not be stolen');
  await runs.recoverInterrupted(); assert.equal((await runs.get(deadRunning.id)).state, 'interrupted');
  assert.equal((await runs.get(deadRunning.id)).result.effectStatus, 'unknown');
  assert.equal((await runs.getReviewGuard()).runId, deadRunning.id); await runs.acknowledgeReview(deadRunning.id);
  const reopened = new runModule.RunService(ctx);
  let replayed = false; const previous = await reopened.start(original, async () => { replayed = true; return result(); });
  assert.equal(previous.id, duplicates[0].id); assert.equal(replayed, false);
  const racing = seed('foreign-owner', 'running');
  const originalGet = reopened.get.bind(reopened); let finishBetweenReadAndWrite = true;
  reopened.get = async (id, principal) => {
    const snapshot = await originalGet(id, principal);
    if (id === racing.id && finishBetweenReadAndWrite) {
      finishBetweenReadAndWrite = false;
      const finished = JSON.parse(JSON.stringify(snapshot)); finished.state = 'succeeded'; finished.finishedAt = Date.now(); finished.result.text = 'confirmed result';
      await runs.save(finished, 'succeeded', 'complete');
    }
    return snapshot;
  };
  const raceResult = await reopened.cancel(racing.id);
  assert.equal(raceResult.state, 'succeeded'); assert.equal(raceResult.result.text, 'confirmed result');
  racing.state = 'cancel_requested'; await reopened.save(racing);
  assert.equal((await runs.get(racing.id)).state, 'succeeded', 'stale heartbeat/save must not regress a terminal state');
  assert.equal((await runs.get(racing.id)).result.text, 'confirmed result');
  checks.push('OS-owner recovery and no replay after reopening');
  const effects = [];
  const device = { click: async (x,y) => effects.push([x,y]), keyEvent: async key => effects.push(key), raw: () => ({ isReady: () => true }), foreground: async () => ({ bundle: 'allowed.app' }) };
  for (const bad of ['tap nope 1', 'tap 1 2\nwhat 3', 'tap 1.5 2', 'tap -1 2', 'swipe 1 2 3', 'delay NaN']) {
    await assert.rejects(scripts.execScript(device, bad, () => false));
  }
  assert.equal(effects.length, 0, 'whole source compiled before first action');
  device.click = async () => { effects.push('failed'); throw Error('device failure'); };
  const stopped = await scripts.execScript(device, 'tap 1 2\nback', () => false); assert.equal(stopped.length, 1); assert.equal(stopped[0].ok, false);
  let cancelled = false; const delay = scripts.execScript(device, 'delay 2000\nback', () => cancelled); setTimeout(() => { cancelled = true; }, 20);
  const delayed = await delay; assert.equal(delayed.length, 1); assert.equal(delayed[0].ok, false);
  checks.push('strict full-step parsing, fail-stop and cancellable delay');
  const captureState = {fail:'', pixelsReleased:0, packersReleased:0, fast:[]};
  const imageKit = {image:{createImagePacker() {
    if(captureState.fail==='create')throw Error('create failed');
    return {async packing(){if(captureState.fail==='packing')throw Error('packing failed');return new Uint8Array(128*1024).buffer;},
      async release(){captureState.packersReleased++;}};
  }}};
  const { McpServer } = load('hdc/McpServer', { './McpRegistry': load('hdc/McpRegistry', {}), '@kit.NetworkKit': {}, '@kit.ArkTS': kit, '@kit.ImageKit': imageKit, '@kit.AbilityKit': {}, '@kit.CryptoArchitectureKit': cryptokit,
    '../runtime/RunService': runModule, './McpAccess': access, './ToolValidation': validation,
    '../runtime/BackgroundGuard': { BackgroundGuard: { getInstance: () => ({ isRunning: () => false }) } },
    '../runtime/ExecutionCapsule': {}, '@kit.ConnectivityKit': { wifiManager: { getIpInfo: () => ({ ipAddress: 0 }) } }, '@kit.ArkUI': {}, '@kit.BasicServicesKit': {},
    './Json': json, './Device': {}, './HdcClient': { errText: e => e.message }, './Script': scripts, './ScriptRepository': scriptRepoModule, './ScriptStore': scriptModels,
    '../script/ScriptInputs': inputModule, './ScreenOcr': {}, './ScreenMatch': {}, './AutomationTools': {}, './McpProtocol': protocol,
    './ScheduleTools': {ScheduleTools:ScheduleToolsAdapter} });
  const mcp = new McpServer(device, ctx); mcp.setToken('123456');
  const newCode = await mcp.newPairingCode();
  assert.match(newCode, /^[1-9][0-9]{5}$/);
  assert.notEqual(newCode, mcp.tokenCode());
  assert(!mcp.indexHtml().includes(mcp.tokenCode()));
  const definitions = JSON.parse(await mcp.toolsListJson());
  assert.equal(new Set(definitions.map(t => t.name)).size, definitions.length);
  for (const name of ['hilog', 'screenshot']) {
    assert.equal(definitions.find(t => t.name === name).annotations.readOnlyHint, false);
  }
  assert.equal(definitions.find(t => t.name === 'get_ui_tree').annotations.readOnlyHint, true);
  assert.deepEqual(JSON.parse(mcp.toolsJsonForLlm()).map(t => t.function.name), definitions.map(t => t.name));
  const managementFailure = await runs.runAndWait(request(), async (_request, control) => {
    control.markDispatched(); control.recordEffect('confirmed');
    const failedHelp = await mcp.callToolPublic('get_tool_help', args({name:'missing-tool'}), () => false, control);
    assert(failedHelp.isError); assert.equal(failedHelp.effectStatus, 'none');
    return Object.assign(result(), {effectStatus:'confirmed'});
  });
  assert.equal(managementFailure.result.effectStatus, 'confirmed'); assert.equal(await runs.getReviewGuard(), null);
  const call = async (name, value) => mcp.callToolPublic(name, args(value));
  device.screenShot = async (path,fast) => {
    captureState.fast.push([path,fast]);
    return {width:1080,height:2340,pixelMap:{
      async scale(){if(captureState.fail==='scale')throw Error('scale failed');},
      async release(){captureState.pixelsReleased++;}}};
  };
  for(const stage of ['scale','create','packing']) {
    captureState.fail=stage;
    const pixels=captureState.pixelsReleased, packers=captureState.packersReleased;
    await assert.rejects(mcp.screenshotB64(.5,''),/failed/);
    assert.equal(captureState.pixelsReleased,pixels+1);
    assert.equal(captureState.packersReleased,packers+(stage==='packing'?1:0));
  }
  captureState.fail='';
  const picture=await call('screenshot',{scale:.5,if_hash:''});
  assert(!picture.isError,picture.text);assert(picture.imageB64.length>100000);
  const imageHash=/image_hash=([0-9a-f]{64})/.exec(picture.text)[1];
  assert.equal((await runs.get(picture.runId)).result.imageB64,'','screenshot bytes must not enter durable history');
  const unchanged=await call('screenshot',{scale:.5,if_hash:imageHash});
  assert(!unchanged.isError,unchanged.text);assert.equal(unchanged.imageB64,'');assert(unchanged.text.includes('unchanged=true'));
  await mcp.screenshotB64(.5,'/tmp/saved.png');
  assert.deepEqual(captureState.fast.at(-1),['/tmp/saved.png',false]);
  assert(captureState.fast.slice(0,-1).every(entry=>entry[1]===true));
  checks.push('screenshot conditional transport, transient image history, JPEG preview and native failure cleanup');
  const createdScript = JSON.parse((await call('create_script', {name:'Patch fixture',language:'javascript',content:'const a=1;\nconst b=2;\nreturn a+b;'})).text);
  const patchId = createdScript.id;
  const receivedTimeouts = [];
  mcp.runJavaScript = async (_source, timeout, stopped) => {
    receivedTimeouts.push(timeout);
    await sleep(20);
    assert(!stopped(), 'unlimited run must not start an immediate cancellation timer');
    return '{"ok":true}';
  };
  for (const opts of [{}, {timeout_ms: 0}, {timeout_ms: 3600001}]) {
    const direct = await call('run_javascript', {script:'42', ...opts});
    assert(!direct.isError, direct.text);
    const asyncRun = await call('execute_script', {script_id:patchId, ...opts});
    assert(!asyncRun.isError, asyncRun.text);
    const completed = await runs.wait(asyncRun.runId);
    assert.equal(completed.state, 'succeeded', completed.result.text);
    assert.equal(completed.request.timeoutMs, opts.timeout_ms ?? 0);
  }
  for (const timeout_ms of [-1, 1, 99, 1.5, 2147483648, 4294967296]) {
    assert((await call('run_javascript', {script:'42', timeout_ms})).isError);
    assert((await call('execute_script', {language:'javascript', source:'42', timeout_ms})).isError);
  }
  assert.deepEqual(receivedTimeouts, [0, 0, 0, 0, 3600001, 3600001]);
  assert((await call('execute_script', {language:'steps-v1', source:'delay 1', timeout_ms:0})).isError);
  mcp.runJavaScript = null;
  checks.push('unlimited JavaScript, optional long deadlines and invalid timeout rejection');
  function publicScript(item) {
    assert.equal(typeof item.updated_at, 'number');
    assert.equal(typeof item.deleted_at, 'number');
    assert.equal(typeof item.char_count, 'number');
    assert.equal(item.input_schema.type, 'object');
    for (const internal of ['updatedAt', 'deletedAt', 'inputSchema']) assert.equal(item[internal], undefined);
  }
  publicScript(createdScript);
  assert.equal(createdScript.revision, 1);
  const partialPatch = await call('apply_script_patch', {id:patchId,expected_revision:1,patches:[{old_text:'a=1',new_text:'a=3'},{old_text:'missing',new_text:'no'}]});
  assert(partialPatch.isError); assert.match(partialPatch.text, /PATCH_NOT_FOUND/);
  assert.equal(JSON.parse((await call('get_script', {id:patchId})).text).revision, 1);
  const ambiguousPatch = await call('apply_script_patch', {id:patchId,expected_revision:1,patches:[{old_text:';',new_text:''}]});
  assert(ambiguousPatch.isError); assert.match(ambiguousPatch.text, /PATCH_AMBIGUOUS/);
  const malformedPatch = await call('apply_script_patch', {id:patchId,expected_revision:1,patches:[{old_text:'a=1',new_text:7}]}); assert(malformedPatch.isError);
  failRevision = true;
  const failedCommit = await call('apply_script_patch', {id:patchId,expected_revision:1,patches:[{old_text:'a=1',new_text:'a=8'}]}); assert(failedCommit.isError);
  assert.equal(JSON.parse((await call('get_script', {id:patchId})).text).content, 'const a=1;\nconst b=2;\nreturn a+b;');
  const patched = JSON.parse((await call('apply_script_patch', {id:patchId,expected_revision:1,patches:[{old_text:'a=1',new_text:'a=3'},{old_text:'b=2',new_text:'b=4'}]})).text);
  assert.equal(patched.revision, 2); assert(patched.content.includes('a=3')); assert(patched.content.includes('b=4'));
  const revisions = JSON.parse((await call('list_script_revisions', {id:patchId})).text);
  assert.equal(revisions.length, 2); revisions.forEach(publicScript);
  assert.equal((await call('list_script_revisions', {id:patchId})).text, (await call('list_script_versions', {id:patchId})).text);
  const oldSnapshot = JSON.parse((await call('get_script_revision', {id:patchId,revision:1})).text); assert(oldSnapshot.content.includes('a=1')); publicScript(oldSnapshot);
  const patchRace = await Promise.all([call('apply_script_patch', {id:patchId,expected_revision:2,patches:[{old_text:'a=3',new_text:'a=5'}]}),
    call('apply_script_patch', {id:patchId,expected_revision:2,patches:[{old_text:'b=4',new_text:'b=6'}]})]);
  assert.equal(patchRace.filter(out => !out.isError).length, 1);
  const restored = JSON.parse((await call('restore_script_revision', {id:patchId,revision:1,expected_revision:3})).text);
  assert.equal(restored.revision, 4); assert.equal(restored.content, oldSnapshot.content); publicScript(restored);
  const copied = JSON.parse((await call('copy_script', {id:patchId,name:'Public copy'})).text);
  publicScript(copied); assert.notEqual(copied.id, patchId); assert.equal(copied.content, restored.content);
  const exported = await call('export_script', {id:patchId});
  const imported = JSON.parse((await call('import_script', {text:exported.text,name:'Public import'})).text);
  publicScript(imported); assert.notEqual(imported.id, patchId); assert.equal(imported.content, restored.content);
  await call('set_script_state', {script_id:patchId,key:'amount',value:406.31});
  assert.equal((await call('list_script_state', {script_id:patchId})).text, (await call('get_script_state', {script_id:patchId})).text);
  const trashed = JSON.parse((await call('trash_script', {id:patchId,expected_revision:4})).text); assert(trashed.deleted_at > 0);
  assert((await call('get_script', {id:patchId})).isError);
  const untrashed = JSON.parse((await call('restore_script', {id:patchId,expected_revision:5})).text);
  publicScript(untrashed); assert.equal(untrashed.deleted_at, 0); assert.equal(untrashed.content, restored.content);
  assert(!(await call('delete_script', {id:patchId,expected_revision:6})).isError);
  assert((await call('get_script', {id:patchId})).isError);
  const legacyScript = JSON.parse((await call('create_script', {name:'Legacy permanent delete',content:'delay 1'})).text);
  assert(!(await call('delete_script', {id:legacyScript.id,expected_updated_at:legacyScript.updated_at})).isError);
  assert((await call('get_script_revision', {id:legacyScript.id,revision:1})).isError);
  const hiddenSource = JSON.parse((await call('get_run', {run_id:duplicates[0].id})).text);
  assert.equal(hiddenSource.request.source, undefined); assert.equal(hiddenSource.request.sourceLength, 'return 42'.length);
  assert.equal(JSON.parse((await call('get_run', {run_id:duplicates[0].id,include_source:true})).text).request.source, 'return 42');
  assert(JSON.parse((await call('list_runs', {})).text).every(run => run.request.source === undefined));
  const capabilities = JSON.parse((await call('get_capabilities', {})).text);
  assert.equal(capabilities.limits.javascript_timeout_default_ms, 0);
  assert.equal(capabilities.limits.javascript_timeout_zero_unlimited, true);
  assert.equal(capabilities.tool_count, capabilities.tools.length); assert(capabilities.tools.includes('apply_script_patch'));
  assert(capabilities.unsupported.includes('official_tasks_extension'));
  const patchHelp = JSON.parse((await call('get_tool_help', {name:'apply_script_patch'})).text);
  assert.equal(patchHelp.inputSchema.properties.patches.type, 'array'); assert(patchHelp.inputSchema.required.includes('expected_revision'));
  checks.push('real script repository: atomic patch/rollback/CAS, revision aliases, trash/permanent delete, state alias and source omission');
  const created = await mcp.createClient('Reader', ['observe']);
  const readerCaps = await mcp.dispatch('get_capabilities', args({}), () => false, undefined, created.client.id);
  assert(!readerCaps.isError); assert(!JSON.parse(readerCaps.text).tools.includes('apply_script_patch'));
  const deniedHelp = await mcp.dispatch('get_tool_help', args({name:'apply_script_patch'}), () => false, undefined, created.client.id);
  assert(deniedHelp.isError); assert.match(deniedHelp.text, /TOOL_NOT_AVAILABLE/);
  const scheduleClient = await mcp.createClient('Schedule client', ['scripts']);
  const scheduleCall = await mcp.dispatch('create_schedule', args({script_id:'fixture',due_at:Date.now()+60000,hdc_port:5555}), () => false, undefined, scheduleClient.client.id);
  assert(!scheduleCall.isError); assert.equal(scheduleRoutes.at(-1).principalId, scheduleClient.client.id);
  const beforeDeniedSchedule = scheduleRoutes.length;
  assert((await mcp.dispatch('list_schedules', args({}), () => false, undefined, created.client.id)).isError);
  assert.equal(scheduleRoutes.length, beforeDeniedSchedule);
  assert((await mcp.dispatch('create_schedule', args({script_id:'fixture',due_at:Date.now()+60000,hdc_port:5555,recurrence:'daily'}), () => false, undefined, scheduleClient.client.id)).isError);
  const stored = database.db.prepare('SELECT digest,record FROM mcp_clients WHERE id=?').get(created.client.id);
  assert(!JSON.stringify(stored).includes(created.token), 'plaintext token is never persisted');
  const badTap = await mcp.callToolPublic('tap', args({ x: '1', y: 2 })); assert(badTap.isError); assert.match(badTap.text, /INVALID_ARGUMENT/);
  const missingSwipe = await mcp.callToolPublic('swipe', args({ x1: 1, y1: 2 })); assert(missingSwipe.isError); assert.match(missingSwipe.text, /缺少/);
  const denied = await mcp.dispatch('tap', args({x: 1,y: 2}), () => false, undefined, created.client.id); assert(denied.isError); assert.match(denied.text, /PERMISSION_DENIED/);
  const injected = await mcp.callToolPublic('press_key', args({key:'Back; touch /data/local/tmp/injected'}));
  assert(injected.isError); assert.match(injected.text, /INVALID_ARGUMENT/);
  const saveDenied = await mcp.dispatch('screenshot', args({save_path:'/data/local/tmp/overwrite'}), () => false, undefined, created.client.id);
  assert(saveDenied.isError); assert.match(saveDenied.text, /PERMISSION_DENIED/);
  const clientWait = await mcp.dispatch('wait', args({ ms: 1 }), () => false, undefined, created.client.id); assert(!clientWait.isError); assert(clientWait.runId);
  const owned = await mcp.dispatch('get_run', args({ run_id: clientWait.runId }), () => false, undefined, created.client.id); assert(!owned.isError, owned.text);
  const stranger = await mcp.createClient('Other', ['observe']);
  const alien = await mcp.dispatch('get_run', args({ run_id: clientWait.runId }), () => false, undefined, stranger.client.id); assert(alien.isError);
  const limited = await mcp.createClient('Limited app', ['control', 'observe'], ['other.app']);
  const beforeDeniedTap = effects.length;
  const appDenied = await mcp.dispatch('tap', args({x:1,y:2}), () => false, undefined, limited.client.id);
  assert(appDenied.isError); assert.match(appDenied.text, /APP_NOT_ALLOWED/); assert.equal(effects.length, beforeDeniedTap);
  await mcp.revokeClient(created.client.id);
  const revoked = await mcp.dispatch('wait', args({ms: 1}), () => false, undefined, created.client.id); assert(revoked.isError); assert.match(revoked.text, /REVOKED/);
  checks.push('MCP argument schema, hashed tokens, grants, revocation and run isolation');
  // Independent initialized sessions must not overwrite each other, including response headers.
  const requestA = { principalId: 'mcp:legacy', responseSessionId: '', header: () => '', disconnected: () => false };
  const requestB = { principalId: stranger.client.id, responseSessionId: '', header: () => '', disconnected: () => false };
  await mcp.rpc(JSON.stringify({jsonrpc:'2.0',id:1,method:'initialize',params:{protocolVersion:'2025-06-18'}}), requestA);
  await mcp.rpc(JSON.stringify({jsonrpc:'2.0',id:1,method:'initialize',params:{protocolVersion:'2025-06-18'}}), requestB);
  assert.notEqual(requestA.responseSessionId, requestB.responseSessionId); assert.equal(mcp.sessions.size, 2);
  const rpcRequest = { principalId: stranger.client.id, responseSessionId: '', header: key => key === 'mcp-session-id' ? requestB.responseSessionId : '', disconnected: () => false };
  const rpcWait = mcp.rpc(JSON.stringify({ jsonrpc:'2.0',id:'slow',method:'tools/call',params:{name:'wait',arguments:{ms:2000}} }), rpcRequest);
  await until(() => [...mcp.operations.values()].some(op => op.runId));
  await mcp.rpc(JSON.stringify({ jsonrpc:'2.0',method:'notifications/cancelled',params:{requestId:'slow'} }), rpcRequest);
  const rpcResult = JSON.parse(await rpcWait); assert(rpcResult.result.isError); assert.equal(rpcResult.result.structuredContent.code, 'RUN_CANCELLED');
  let disconnected = false;
  const dropping = mcp.rpc(JSON.stringify({ jsonrpc:'2.0',id:'drop',method:'tools/call',params:{name:'wait',arguments:{ms:2000}} }),
    { ...rpcRequest, disconnected: () => disconnected });
  await until(() => [...mcp.operations.values()].some(op => op.runId)); disconnected = true;
  assert.equal(JSON.parse(await dropping).result.structuredContent.code, 'RUN_CANCELLED');
  assert.equal(JSON.parse(await mcp.rpc('{bad', rpcRequest)).error.code, -32700);
  checks.push('session isolation, notification cancellation and strict JSON');
  async function modernCall(method, parameters = {}, overrides = {}) {
    const version = overrides.version || '2026-07-28';
    const body = JSON.stringify({ jsonrpc:'2.0', id: 'modern', method, params: { ...parameters, _meta: {
      'io.modelcontextprotocol/protocolVersion': version, 'io.modelcontextprotocol/clientCapabilities': {}
    } } });
    const headers = { authorization: 'Bearer ' + stranger.token, 'content-type': 'application/json',
      accept: 'application/json, text/event-stream', 'mcp-protocol-version': version, 'mcp-method': method,
      'mcp-name': parameters.name || '', ...(overrides.headers || {}) };
    const req = { method: 'POST', path: '/mcp', body, query: '', keepAlive: false, responseSessionId: '',
      disconnected: () => false, header: name => headers[name] || '' };
    const response = await mcp.handle(req);
    return { status: Number(response.split(' ')[1]), body: JSON.parse(response.split('\r\n\r\n')[1]), response };
  }
  const discovered = await modernCall('server/discover'); assert.equal(discovered.status, 200);
  assert.equal(discovered.body.result.resultType, 'complete'); assert.equal(discovered.body.result.cacheScope, 'private');
  assert(discovered.body.result.supportedVersions.includes('2026-07-28')); assert(!discovered.response.includes('Mcp-Session-Id:'));
  const modernTools = await modernCall('tools/list'); assert.equal(modernTools.body.result.ttlMs, 0);
  assert(!modernTools.body.result.tools.some(tool => tool.name === 'shell'), 'catalogue must honor grants');
  const modernWait = await modernCall('tools/call', {name:'wait',arguments:{ms:1}}, {headers:{'mcp-name':'=?base64?d2FpdA==?='}});
  assert.equal(modernWait.status, 200); assert.equal(modernWait.body.result.resultType, 'complete'); assert(!modernWait.body.result.isError);
  const mismatch = await modernCall('tools/call', {name:'wait',arguments:{ms:1}}, {headers:{'mcp-name':'tap'}});
  assert.equal(mismatch.status, 400); assert.equal(mismatch.body.error.code, -32020);
  const unsupported = await modernCall('server/discover', {}, {version:'2999-01-01'});
  assert.equal(unsupported.status, 400); assert.equal(unsupported.body.error.code, -32022);
  const unknown = await modernCall('unknown/method'); assert.equal(unknown.status, 404); assert.equal(unknown.body.error.code, -32601);
  checks.push('2026 stateless discovery, metadata/header checks, cache hints and unsupported version/method errors');
  console.log('PASS run/MCP v2: ' + checks.join('; '));
})().finally(() => { if (runs.heartbeat !== -1) clearInterval(runs.heartbeat); database.db.close(); fs.rmSync(temporary, { recursive: true, force: true }); })
  .catch(error => { console.error(error); process.exitCode = 1; });
