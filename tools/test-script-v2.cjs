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
const schedulePolicy = load('hdc/ScriptSchedulePolicy', {});
const scheduleRepository = load('hdc/ScriptScheduleRepository', {'./Json':json,'./ScriptSchedulePolicy':schedulePolicy});
const scheduleStorage = load('hdc/RdbScheduleStorage', {'@kit.AbilityKit':{},'@kit.ArkData':arkData,
  '../storage/AppDatabase':dbModule,'./NativeScheduleStorage':{},'./ScriptScheduleRepository':scheduleRepository,
  './ScriptSchedulePolicy':schedulePolicy,'./Json':json,'../script/ScriptInputs':inputs});
const { ScriptRepository } = load('hdc/ScriptRepository', { '@kit.AbilityKit': {}, '@kit.ArkData': arkData, '@kit.ArkTS': kit,
  './ScriptStore': models, '../storage/AppDatabase': dbModule, '../script/ScriptInputs': inputs, './Json': json,
  './RdbScheduleStorage':scheduleStorage });
function writeInput(values) { return Object.assign(new models.ScriptWriteInput(), values); }
(async () => {
  const ctx = { filesDir: tmp };
  const oldText = JSON.stringify({ version: 1, scripts: [{ id: 'legacy', name: '旧步骤', content: 'delay 3000', updatedAt: 1000 }] });
  fs.writeFileSync(path.join(tmp, 'scripts-v1.json'), oldText);
  const repo = ScriptRepository.forContext(ctx); await repo.initialize();
  assert.equal(repo.get('legacy').language, 'unknown');
  assert.equal(fs.readFileSync(path.join(tmp, 'scripts-v1.json'), 'utf8'), oldText);
  const legacy = await repo.updateScript('legacy', writeInput({ language: 'steps-v1' }), 1);
  assert.equal(legacy.revision, 2); assert.equal((await repo.getRevision('legacy', 1)).language, 'unknown');
  const item = await repo.createScript(writeInput({ name: '余额同步', content: 'return inputs.amount;' }));
  assert.equal(item.language, 'javascript');
  const snapshot = repo.get(item.id); snapshot.content = 'mutated'; assert.equal(repo.get(item.id).content, item.content);
  const writes = await Promise.allSettled([
    repo.updateScript(item.id, writeInput({ content: 'return 1;' }), 1),
    repo.updateScript(item.id, writeInput({ content: 'return 2;' }), 1)
  ]);
  assert.equal(writes.filter(v => v.status === 'fulfilled').length, 1);
  const second = repo.get(item.id); assert.equal(second.revision, 2); assert(second.updatedAt > item.updatedAt);
  assert.equal((await repo.getRevision(item.id, 1)).content, item.content);
  const restored = await repo.restoreRevision(item.id, 1, 2); assert.equal(restored.revision, 3);
  assert.equal(restored.content, item.content); assert.equal((await repo.listVersions(item.id)).length, 3);
  failSql = 'INSERT INTO scripts_revisions';
  await assert.rejects(repo.updateScript(item.id, writeInput({ name: '不应保存' }), 3), /injected/);
  await repo.refresh(); assert.equal(repo.get(item.id).name, '余额同步'); assert.equal(repo.get(item.id).revision, 3);
  assert.equal((await repo.listVersions(item.id)).length, 3, 'failed revision must roll back');
  const firstState = await repo.setState(item.id, 'amount', '"406.31"'); assert.equal(firstState.version, 1);
  await assert.rejects(repo.setState(item.id, 'amount', '0'), /CONFLICT/);
  const stateRace = await Promise.allSettled([repo.setState(item.id, 'amount', '"406.32"', 1), repo.setState(item.id, 'amount', '"999"', 1)]);
  assert.equal(stateRace.filter(v => v.status === 'fulfilled').length, 1);
  await repo.deleteState(item.id, 'amount', 2); assert.equal(await repo.getState(item.id, 'amount'), null);
  const recreated = await repo.setState(item.id, 'amount', '"406.31"'); assert.equal(recreated.version, 4);
  await assert.rejects(repo.setState(item.id, 'amount', '"stale"', 1), /CONFLICT/);
  await assert.rejects(repo.setState(item.id, 'large', JSON.stringify('中'.repeat(6000))), /LIMIT/);
  const copy = await repo.copy(item.id, '余额同步副本'); assert.equal((await repo.listState(copy.id)).length, 0);
  const draft = Object.assign(new models.ScriptDraft(), { scriptId: item.id, baseRevision: 3, content: 'draft content' });
  const saving = repo.saveDraft(draft); draft.content = 'later mutation'; await saving;
  assert.equal((await repo.getDraft(item.id)).content, 'draft content'); assert.equal(repo.get(item.id).content, item.content);
  let deleteHeld = false, deleteReleases = 0;
  repo.setDeleteLease(async () => { assert.equal(deleteHeld, false); deleteHeld = true; return 'deletion'; },
    async token => { assert.equal(token, 'deletion'); assert.equal(deleteHeld, true); deleteHeld = false; deleteReleases++; });
  repo.setBeforeDelete(async () => { assert.equal(deleteHeld, true); throw Error('ACTIVE_RUN'); });
  await assert.rejects(repo.trash(item.id, 3), /ACTIVE_RUN/); assert.equal(repo.get(item.id).deletedAt, 0);
  assert.equal(deleteHeld, false); assert.equal(deleteReleases, 1, 'failure must release the deletion lease');
  const deletion = []; repo.setBeforeDelete(async (id, permanent) => { assert.equal(deleteHeld, true); deletion.push([id, permanent]); });
  const trashed = await repo.trash(item.id, 3); assert.equal(trashed.revision, 4);
  assert.equal(deleteHeld, false); assert.equal(deleteReleases, 2);
  assert.throws(() => repo.get(item.id), /NOT_FOUND/); await assert.rejects(repo.getRevision(item.id, 1), /NOT_FOUND/);
  const returned = await repo.restore(item.id, 4); assert.equal(returned.revision, 5); assert.equal(returned.id, item.id);
  const imported = await repo.importScript(repo.exportScript(item.id), '导入副本'); assert.notEqual(imported.id, item.id);
  assert.equal(imported.content, item.content); assert.equal((await repo.listState(imported.id)).length, 0);
  await assert.rejects(repo.importScript(JSON.stringify({ format: 'hdcctl-script', version: 2, apiVersion: 1, resources: ['../evil'] })), /RESOURCES/);
  assert.equal((await repo.importScript('tap 1 2', '纯文本')).language, 'unknown');
  assert.equal((await repo.importScript('{ const value = 1; }', 'JS代码块', 'javascript')).language, 'javascript');
  // Separate repository cache simulates another process's view. SQL CAS must catch stale data.
  ScriptRepository.instances.clear(); const other = ScriptRepository.forContext(ctx); await other.initialize();
  const crossProcess = await Promise.allSettled([
    repo.updateScript(item.id, writeInput({ content: 'return "new process";' }), 5),
    other.updateScript(item.id, writeInput({ content: 'return "other process";' }), 5)
  ]);
  assert.equal(crossProcess.filter(result => result.status === 'fulfilled').length, 1, 'SQL CAS must reject concurrent writers after both read revision 5');
  await assert.rejects(other.updateScript(item.id, writeInput({ content: 'stale' }), 5), /CONFLICT/);
  await other.refresh(); assert.equal(other.get(item.id).revision, 6);
  await repo.purge(item.id, 6); assert.equal(deletion.at(-1)[1], true);
  await other.refresh(); assert.throws(() => other.get(item.id), /NOT_FOUND/);
  assert.equal((await repo.getDraft(item.id)), null);
  // Re-open must not re-import v1 after a successful migration.
  ScriptRepository.instances.clear(); const reopened = ScriptRepository.forContext(ctx); await reopened.initialize();
  assert.equal(reopened.get('legacy').language, 'steps-v1'); assert.equal(reopened.get('legacy').revision, 2);
  const schema = JSON.stringify({ type: 'object', properties: { amount: { type: 'string', format: 'decimal', default: '406.31' },
    count: { type: 'integer', minimum: 1, maximum: 5 }, enabled: { type: 'boolean', default: false },
    options: { type: 'array', items: { type: 'string', enum: ['a', 'b'] }, maxItems: 2 } }, required: ['amount'], additionalProperties: false });
  assert.equal(JSON.parse(inputs.ScriptInputs.validate(schema)).amount, '406.31');
  assert.equal(JSON.parse(inputs.ScriptInputs.validate(schema)).enabled, false);
  for (const bad of ['{"amount":406.31}', '{"amount":"1e3"}', '{"count":0}', '{"count":1.2}', '{"options":["c"]}', '{"unknown":1}']) {
    assert.throws(() => inputs.ScriptInputs.validate(schema, bad), /SCRIPT_INPUT/);
  }
  assert.throws(() => inputs.ScriptInputs.validateSchema('{"type":"object","oneOf":[]}'), /SCRIPT_SCHEMA/);
  assert.throws(() => inputs.ScriptInputs.validateSchema('{"type":"object","properties":{"secret":{"type":"string","format":"secret-reference","default":"raw-key"}}}'), /SCRIPT_INPUT/);
  assert.equal(fs.readFileSync(path.join(tmp, 'scripts-v1.json'), 'utf8'), oldText, 'all v2 writes preserve original backup');
  console.log('PASS script v2: real SQLite migration, immutable revisions, CAS, rollback, state ABA, drafts, trash/restore/purge, import/export and inputs');
})().finally(() => { if (database) database.db.close(); fs.rmSync(tmp, { recursive: true, force: true }); }).catch(error => { console.error(error); process.exitCode = 1; });
