'use strict';
const assert = require('node:assert/strict'), fs = require('node:fs'), vm = require('node:vm');
const ts = require('D:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
function load(name, modules) {
  const source = fs.readFileSync('entry/src/main/ets/hdc/' + name + '.ets', 'utf8');
  const code = ts.transpileModule(source, {compilerOptions:{target:ts.ScriptTarget.ES2020,module:ts.ModuleKind.CommonJS}}).outputText;
  const context = {exports:{}, require:n => modules[n], JSON, Number, Set, Error, Date, Math};
  vm.runInNewContext(code, context); return context.exports;
}
const policy = load('ScriptSchedulePolicy', {}), json = load('Json', {});
const repository = load('ScriptScheduleRepository', {'./Json':json,'./ScriptSchedulePolicy':policy});
class Store {
  constructor(){this.rev=0;this.json='';this.unknown=false;}
  async read(){return {status:'ok',revision:String(this.rev),json:this.json};}
  async compareSwap(rev,json){if(Number(rev)!==this.rev)return {status:'conflict'};this.rev++;this.json=json;return {status:this.unknown?'commit_unknown':'ok'};}
}
let system = [], fail = false;
const workScheduler = {NetworkType:{NETWORK_TYPE_ANY:0}, obtainAllWorks:async()=>system.slice(), startWork:work=>{assert.equal(work.networkType,0);system.push(work);if(fail)throw Error('uncertain');},
  stopWork:work=>{system=system.filter(x=>x.workId!==work.workId);}};
const {SystemSchedule} = load('SystemSchedule', {'@kit.BackgroundTasksKit':{workScheduler},
  '@kit.BasicServicesKit':{deviceInfo:{sdkApiVersion:22}}});
function task(id) {const t=new policy.ScriptSchedule(); Object.assign(t,{id:'job-'+id,scriptId:'s',scriptVersion:1,language:'javascript',parametersJson:'{}',scriptContent:'42',hdcPort:1234,workId:id,dueAt:Date.now()+60000,expiresAt:Date.now()+120000,state:'registering'});return t;}
(async()=>{
  const repo=new repository.ScriptScheduleRepository(new Store()), scheduler=new SystemSchedule(repo,'example');
  const first=task(1);await scheduler.register(first);
  assert.equal((await repo.list())[0].state,'pending');assert.equal(system.length,1);
  assert.deepEqual(Array.from(await scheduler.registeredWorkIds()),[1]);
  assert.equal(await scheduler.cancel(first),true);assert.equal(system.length,0);
  assert.deepEqual(Array.from(await scheduler.registeredWorkIds()),[]);
  assert.equal((await repo.list())[0].state,'cancelled');
  system.push({workId:1,bundleName:'example',abilityName:'ScriptWorkAbility'});
  assert.equal(await scheduler.removeFinished((await repo.list())[0]),true);
  assert.equal(system.length,0); assert.equal((await repo.list()).length,0);
  fail=true;await assert.rejects(scheduler.register(task(2)),/uncertain/);
  assert.equal(system.length,0);assert.equal((await repo.list()).find(x=>x.workId===2).state,'cancelled');
  assert.equal((await repo.claim('job-2','owner',Date.now()+60000,1,false)).acquired,false);
  console.log('system schedule registration: PASS');
})().catch(error=>{console.error(error);process.exitCode=1;});
