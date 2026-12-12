'use strict';
// Uses real SQLite transactions; only the Harmony platform bindings are adapted.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const vm = require('node:vm');
const { DatabaseSync } = require('node:sqlite');
const { RdbPredicates, attachNativeCrud } = require('./rdb-native-crud.cjs');
const arkData = { relationalStore: { RdbPredicates } };
const ts = require('D:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const root = path.resolve(__dirname, '..');
const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'hdcctl-script-v2-'));
let database;
let failSql = '';
let legacyText = '';
let legacyWrites = 0;
class Rows {
  constructor(rows) { this.rows = rows; this.index = -1; }
  goToFirstRow() { this.index = 0; return this.rows.length > 0; }
  goToNextRow() { return ++this.index < this.rows.length; }
  getString(index) { return String(Object.values(this.rows[this.index])[index]); }
  getLong(index) { return Number(Object.values(this.rows[this.index])[index]); }
  close() {}
}
class Store {
  constructor(dir) { this.db = new DatabaseSync(path.join(dir, 'scripts.db')); }
  beginTransaction() { this.db.exec('BEGIN IMMEDIATE'); }
  commit() { this.db.exec('COMMIT'); }
  rollBack() { this.db.exec('ROLLBACK'); }
  async executeSql(sql, values = []) {
    if (failSql && sql.includes(failSql)) { failSql = ''; throw Error('injected storage failure'); }
    return this.db.prepare(sql).run(...values);
  }
  async querySql(sql, values = []) {
    if (/^SELECT changes\(\)/i.test(sql)) return new Rows([{changes:0}]); // pooled read connection regression
    return new Rows(this.db.prepare(sql).all(...values));
  }
}
attachNativeCrud(Store);
const kit = { util: { TextEncoder: class { encodeInto(value) { return Buffer.from(value); } }, generateRandomUUID: require('node:crypto').randomUUID } };
const core = { fileIo: { accessSync: fs.existsSync, statSync: fs.statSync, readTextSync: (p) => fs.readFileSync(p, 'utf8') } };
function load(relative, modules) {
  const source = fs.readFileSync(path.join(root, 'entry/src/main/ets', relative + '.ets'), 'utf8');
  const js = ts.transpileModule(source, { compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2021 } }).outputText;
  const context = { exports: {}, require: name => {
    if (!(name in modules)) throw Error('Missing binding: ' + name);
    return modules[name];
  }, console, Date, JSON, Number, Set, Map, Promise, Error, Array, Math };
  vm.runInNewContext(js, context, { filename: relative }); return context.exports;
}
const json = load('hdc/Json', {});
const inputs = load('script/ScriptInputs', { '../hdc/Json': json });
const models = load('hdc/ScriptStore', { '@kit.AbilityKit': {}, '@kit.ArkTS': kit, '@kit.CoreFileKit': core, './Json': json });
const dbModule = load('storage/AppDatabase', { '@kit.AbilityKit': {}, '@kit.ArkData': { relationalStore: { SecurityLevel: { S1: 1 }, getRdbStore: async (ctx) => database || (database = new Store(ctx.filesDir)) } } });
const { ScriptRepository } = load('hdc/ScriptRepository', { '@kit.AbilityKit': {}, '@kit.ArkData': arkData, '@kit.ArkTS': kit,
  './ScriptStore': models, '../storage/AppDatabase': dbModule, '../script/ScriptInputs': inputs, './Json': json,
  './RdbScheduleStorage': { RdbScheduleStorage: { cancelForScriptInStore: (...args) => RdbScheduleStorage.cancelForScriptInStore(...args) } } });
const policy = load('hdc/ScriptSchedulePolicy', {});
const scheduleModule = load('hdc/ScriptScheduleRepository', { './Json': json, './ScriptSchedulePolicy': policy });
const { RdbScheduleStorage } = load('hdc/RdbScheduleStorage', { '@kit.AbilityKit': {}, '@kit.ArkData': arkData,
  '../storage/AppDatabase': dbModule, './ScriptScheduleRepository': scheduleModule, './Json':json, './ScriptSchedulePolicy':policy, '../script/ScriptInputs':inputs,
  './NativeScheduleStorage': { NativeScheduleStorage: class { async read() { return {status:'ok', revision:'0', json:legacyText}; }
    async compareSwap() { legacyWrites++; throw Error('legacy backup must not change'); } } } });
let works = [], failStart = false;
const background = { workScheduler: { NetworkType: { NETWORK_TYPE_ANY: 0 }, obtainAllWorks: async () => works.slice(),
  startWork: item => { works.push(item); if (failStart) throw Error('registration failed'); },
  stopWork: item => { works = works.filter(v => v.workId !== item.workId); } } };
const basic = { deviceInfo: { sdkApiVersion: 22 } };
const { SystemSchedule } = load('hdc/SystemSchedule', { '@kit.BackgroundTasksKit': background, '@kit.BasicServicesKit': basic });
const { ScheduleTools } = load('hdc/ScheduleTools', { '@kit.AbilityKit': {}, '@kit.ArkTS': kit, '@kit.BasicServicesKit': basic,
  './Json': json, './ScriptRepository': { ScriptRepository }, './ScriptStore': models,
  '../script/ScriptInputs': inputs, './ScriptSchedulePolicy': policy, './ScriptScheduleRepository': scheduleModule,
  './RdbScheduleStorage': { RdbScheduleStorage }, './SystemSchedule': { SystemSchedule } });
const args = obj => new json.JsonParser().parse(JSON.stringify(obj));
(async () => {
  const ctx = { filesDir: tmp };
  const scripts = ScriptRepository.forContext(ctx); await scripts.initialize();
  const source = await scripts.createScript(Object.assign(new models.ScriptWriteInput(), { name:'测试', content:'return hdc.inputs.amount;',
    language:'javascript', inputSchema:JSON.stringify({type:'object', properties:{amount:{type:'number', default:42}}, additionalProperties:false}) }));
  const legacy = Object.assign(new policy.ScriptSchedule(), {id:'old',scriptId:source.id,scriptVersion:1,scriptContent:source.content,
    language:'javascript',hdcPort:1234,workId:100,dueAt:1000,expiresAt:2000,state:'pending'});
  legacyText = JSON.stringify({version:2,tasks:[legacy]});
  const backup = legacyText;
  const storage = new RdbScheduleStorage(ctx), repo = new scheduleModule.ScriptScheduleRepository(storage);
  await repo.migrateLegacy(); assert.equal((await repo.get('old')).state, 'awaiting_confirmation');
  assert.equal(JSON.parse((await storage.read()).json).version, 3); assert.equal(legacyText, backup); assert.equal(legacyWrites, 0);
  const system = new SystemSchedule(repo, 'example');
  const tools = new ScheduleTools(ctx, repo, scripts, system);
  const call = async (name, data, principal='client-a') => JSON.parse(await tools.call(name, args(data), principal));
  assert.equal(JSON.parse(tools.capabilities()).recurrence, false);
  assert.equal(await tools.call('not_schedule', null), null);
  const due = Date.now()+60000;
  const created = await call('create_schedule', {script_id:source.id,due_at:due,hdc_port:1234});
  assert.equal(created.state,'pending'); assert.equal(created.revision,1); assert.equal(created.parameters.amount,42);
  assert.equal(created.script_revision,1); assert.equal(created.principal_id,'client-a'); assert.equal(works.length,1);
  assert.equal('scriptContent' in created,false);
  await assert.rejects(call('get_schedule',{id:created.id},'client-b'), /NOT_FOUND/);
  assert.equal((await call('list_schedules',{},'client-b')).total,0);
  await assert.rejects(call('update_schedule',{id:created.id,expected_revision:2,name:'bad'}), /CONFLICT/);
  await assert.rejects(call('create_schedule',{script_id:source.id,due_at:due,hdc_port:1234,recurrence:'daily'}), /UNSUPPORTED/);
  await assert.rejects(call('create_schedule',{script_id:source.id,due_at:due,hdc_port:1234,parameters:{amount:'bad'}}), /SCRIPT_INPUT/);
  const first = await repo.get(created.id);
  await scripts.updateScript(source.id,Object.assign(new models.ScriptWriteInput(),{content:'return 9;'}),1);
  const changed = await call('update_schedule',{id:created.id,expected_revision:1,name:'修改'});
  assert.equal(changed.revision,2); assert.equal(changed.script_revision,1); assert.notEqual(changed.work_id,first.workId);
  assert.notEqual(changed.occurrence_id,first.occurrenceId); assert.equal(works.length,1);
  assert.equal((await repo.get(created.id)).scriptContent,source.content, 'immutable pinned source');
  assert.equal((await repo.claim(created.id,'stale',due,1,false,first.occurrenceId)).acquired,false);
  assert.equal(await repo.failPending(created.id,'stale failure',first.occurrenceId),false);
  const paused = await call('set_schedule_enabled',{id:created.id,expected_revision:2,enabled:false});
  assert.equal(paused.state,'disabled');assert.equal(paused.revision,3);assert.equal(works.length,0);
  const resumed = await call('set_schedule_enabled',{id:created.id,expected_revision:3,enabled:true});
  assert.equal(resumed.revision,4);assert.notEqual(paused.occurrence_id,resumed.occurrence_id);assert.equal(works.length,1);
  const outcomes = await Promise.allSettled([
    call('update_schedule',{id:created.id,expected_revision:4,name:'one'}),
    call('update_schedule',{id:created.id,expected_revision:4,name:'two'})]);
  assert.equal(outcomes.filter(v=>v.status==='fulfilled').length,1);
  const latest = await call('get_schedule',{id:created.id});
  const claim = await repo.claim(created.id,'run-one',due,1,false,latest.occurrence_id);assert.equal(claim.acquired,true);
  await assert.rejects(call('delete_schedule',{id:created.id,expected_revision:latest.revision}),/BUSY/);
  await assert.rejects(scripts.trash(source.id,2),/SCRIPT_BUSY/);
  assert.equal(scripts.get(source.id).deletedAt,0);
  await repo.finish(created.id,'run-one',true,'done');
  const removed = await call('delete_schedule',{id:created.id,expected_revision:latest.revision});
  assert.equal(removed.state,'deleted');assert.equal(works.length,0);
  assert.equal((await call('list_schedules',{})).total,0);assert.equal((await call('list_schedules',{include_deleted:true})).total,1);
  const history = await call('list_occurrences',{schedule_id:created.id});
  assert.equal(history.total,5);assert(history.items.some(v=>v.run_id==='run-one'&&v.state==='completed'));
  assert.equal((await call('list_occurrences',{},'client-b')).total,0);
  assert.equal((await repo.claim(created.id,'late',due,1,false,latest.occurrence_id)).acquired,false);
  await repo.removeFinished(created.id,removed.revision);
  assert.equal((await call('list_occurrences',{schedule_id:created.id})).total,5,'legacy UI removal keeps queryable history');
  await assert.rejects(call('list_occurrences',{schedule_id:created.id},'client-b'),/NOT_FOUND/);
  failStart=true;
  await assert.rejects(call('create_schedule',{script_id:source.id,due_at:due,hdc_port:1234}),/registration failed/);
  assert.equal(works.length,0);assert.equal((await call('list_schedules',{})).items[0].state,'cancelled');
  const snap = await storage.read(); const other = new RdbScheduleStorage(ctx);
  assert.equal((await storage.compareSwap(snap.revision,snap.json)).status,'ok');
  assert.equal((await other.compareSwap(snap.revision,snap.json)).status,'conflict');
  failStart=false;
  const atomic = await call('create_schedule',{script_id:source.id,due_at:due,hdc_port:1234});
  const staleSource = await repo.get(atomic.id);
  const shared = dbModule.AppDatabase.get(ctx);
  await assert.rejects(shared.transaction(async store => {
    await RdbScheduleStorage.cancelForScriptInStore(store,source.id);
    throw Error('injected script delete failure');
  }),/injected/);
  assert.equal((await repo.get(atomic.id)).state,'pending','rollback preserves both sides');
  failSql='UPDATE scripts_entries';
  await assert.rejects(scripts.trash(source.id,2),/injected storage failure/);
  assert.equal((await repo.get(atomic.id)).state,'pending','failed script CAS write rolls back schedule cancellation');
  const trashed=await scripts.trash(source.id,2);
  assert.equal((await repo.get(atomic.id)).state,'cancelled');
  assert.equal((await repo.claim(atomic.id,'late-script',due,2,false,atomic.occurrence_id)).acquired,false);
  Object.assign(staleSource,{id:'stale-source',occurrenceId:'stale-occurrence',workId:123456});
  await assert.rejects(repo.create(staleSource),/SCRIPT_NOT_FOUND/,'create using stale source cannot resurrect deleted script');
  const restored=await scripts.restore(source.id,trashed.revision);
  const purgePlan=await call('create_schedule',{script_id:source.id,due_at:due,hdc_port:1234});
  await scripts.purge(source.id,restored.revision);
  assert.equal((await repo.get(purgePlan.id)).state,'cancelled','purge invalidates active schedule atomically');
  const finalScript=await scripts.createScript(Object.assign(new models.ScriptWriteInput(),{name:'legacy-delete',content:'return 1;'}));
  const finalPlan=await call('create_schedule',{script_id:finalScript.id,due_at:due,hdc_port:1234});
  await scripts.delete(finalScript.id,finalScript.updatedAt);
  assert.equal((await repo.get(finalPlan.id)).state,'cancelled','legacy delete uses the same atomic transaction');
  assert.equal(legacyText,backup);assert.equal(legacyWrites,0);
  database.db.close(); fs.rmSync(tmp,{recursive:true,force:true});
  console.log('schedule v2: PASS (SQLite migration/CAS, pinned revisions, owners, lifecycle, stale callbacks, occurrences, registration failure)');
})().catch(error => { console.error(error); process.exitCode=1; });
