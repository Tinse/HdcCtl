'use strict';
const assert = require('node:assert/strict'), fs = require('node:fs'), vm = require('node:vm');
const ts = require('D:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
function load(path, modules = {}) {
  const text = fs.readFileSync('entry/src/main/ets/hdc/' + path + '.ets', 'utf8');
  const code = ts.transpileModule(text, {compilerOptions:{target:ts.ScriptTarget.ES2020,module:ts.ModuleKind.CommonJS}}).outputText;
  const context = {exports:{}, require:name => modules[name], JSON, Number, Set, Error};
  vm.runInNewContext(code, context); return context.exports;
}
const json = load('Json'), policy = load('ScriptSchedulePolicy');
const repoModule = load('ScriptScheduleRepository', {'./Json':json, './ScriptSchedulePolicy':policy});
const {ScriptScheduleRepository} = repoModule;
const {ScheduledExecutor} = load('ScheduledExecutor', {'./ScriptScheduleRepository':repoModule, './ScriptSchedulePolicy':policy});
class Storage {
  constructor() { this.rev = 0; this.json = ''; this.unknown = false; }
  async read() { return {status:'ok',revision:String(this.rev),json:this.json}; }
  async compareSwap(revision, json) {
    await Promise.resolve();
    if (Number(revision) !== this.rev) return {status:'conflict',revision:String(this.rev),json:this.json};
    this.rev++; this.json = json;
    return {status:this.unknown ? 'commit_unknown' : 'ok',revision:String(this.rev),json:this.json};
  }
}
function task(id) { const t = new policy.ScriptSchedule(); Object.assign(t,{id,scriptId:'script-1',scriptVersion:1,language:'javascript',parametersJson:'{}',scriptContent:'6 * 7',hdcPort:12345,workId:Number(id.split('-')[1]),dueAt:1000,expiresAt:2000}); return t; }
(async () => {
  const store = new Storage(), a = new ScriptScheduleRepository(store), b = new ScriptScheduleRepository(store);
  const original = task('job-1'); await a.create(original); original.scriptContent = 'changed';
  assert.equal((await a.list())[0].scriptContent, '6 * 7');
  const claims = await Promise.all([a.claim('job-1','owner-a',1200,1,false), b.claim('job-1','owner-b',1200,1,false)]);
  assert.equal(claims.filter(x => x.acquired).length, 1);
  const token = claims[0].acquired ? 'owner-a' : 'owner-b';
  assert.equal(await b.cancel('job-1'), false);
  assert.equal(await b.finish('job-1','wrong',true,'bad'), false);
  assert.equal(await a.finish('job-1',token,true,'done'), true);
  assert.equal((await a.list())[0].state, 'completed');
  await a.create(task('job-2'));
  const race = await Promise.all([a.claim('job-2','owner-c',1200,1,false), b.cancel('job-2')]);
  assert.notEqual(race[0].acquired, race[1], 'only claim or cancel may win');
  await a.create(task('job-3'));
  assert.equal((await a.claim('job-3','owner-d',1200,2,false)).state, 'failed');
  const broken = new Storage(); broken.json = '{"version":1,"tasks":[]} trailing';
  await assert.rejects(new ScriptScheduleRepository(broken).list());
  const uncertain = new Storage(), repo = new ScriptScheduleRepository(uncertain);
  await repo.create(task('job-4')); uncertain.unknown = true;
  await assert.rejects(repo.claim('job-4','owner-e',1200,1,false), /未确认/);
  assert.equal((await repo.list())[0].state, 'claimed');
  assert.equal((await repo.claim('job-4','owner-f',1200,1,false)).acquired, false);
  const actual = new Storage(), actualRepo = new ScriptScheduleRepository(actual);
  let held = false, releaseOperation;
  const lease = {tryAcquireExecution: () => held ? null : (held = true, 'lease'),
    releaseExecution: handle => { assert.equal(handle, 'lease'); held = false; return true; }};
  const executor = new ScheduledExecutor(actualRepo, lease);
  await actualRepo.create(task('job-5'));
  const running = executor.run('job-5','owner-g',1200,1, (source, port) => {
    assert.equal(source, '6 * 7'); assert.equal(port, 12345); return new Promise(resolve => { releaseOperation = resolve; });
  });
  while (!releaseOperation) await new Promise(resolve => setTimeout(resolve, 1));
  assert.equal(await executor.run('job-5','owner-h',1200,1, async () => { throw Error('must not run'); }), 'busy');
  releaseOperation('done');
  assert.equal(await running, 'completed'); assert.equal(held, false);
  await actualRepo.create(task('job-6'));
  assert.equal((await actualRepo.claim('job-6','dead-owner',1200,1,false)).acquired, true);
  assert.equal(await executor.run('job-6','owner-i',1200,1, async () => { throw Error('must not replay'); }), 'interrupted');
  assert.equal((await actualRepo.list()).find(x => x.id === 'job-6').state, 'interrupted');
  const registering = task('job-7'); registering.state = 'registering';
  await actualRepo.create(registering);
  assert.equal((await actualRepo.claim('job-7','owner-j',1200,1,false)).acquired, false);
  assert.equal(await actualRepo.removeFinished('job-7'), false);
  assert.equal(await actualRepo.confirmRegistration('job-7'), true);
  assert.equal((await actualRepo.claim('job-7','owner-j',1200,1,false)).acquired, true);
  const cancelled = task('job-8'); cancelled.state = 'registering';
  await actualRepo.create(cancelled);
  assert.equal(await actualRepo.cancel('job-8'), true);
  assert.equal(await actualRepo.confirmRegistration('job-8'), false);
  assert.equal((await actualRepo.claim('job-8','owner-k',1200,1,false)).acquired, false);
  // Every pending v1 schedule needs explicit confirmation, including plausible JS.
  const migration = new Storage(); const legacy = task('job-9');
  delete legacy.language; delete legacy.parametersJson;
  migration.json = JSON.stringify({version:1,tasks:[legacy]});
  const migrating = new ScriptScheduleRepository(migration);
  await migrating.migrateLegacy();
  assert.equal(JSON.parse(migration.json).version,3);
  assert.equal((await migrating.list())[0].state,'awaiting_confirmation');
  assert.equal((await migrating.claim('job-9','not-run',1200,1,false)).acquired,false);
  await migrating.migrateLegacy();
  await migrating.cancelForScript('script-1');
  assert.equal((await migrating.list())[0].state,'cancelled');
  const cancelledPlans = new Storage(), cancelRepo = new ScriptScheduleRepository(cancelledPlans);
  await cancelRepo.create(task('job-10')); await cancelRepo.cancelForScript('script-1');
  assert.equal((await cancelRepo.claim('job-10','not-run',1200,1,false)).acquired,false);
  console.log('schedule repository: PASS (CAS, migration, cancellation, lease recovery)');
})().catch(e => { console.error(e); process.exitCode = 1; });
