'use strict';
const fs = require('node:fs'), vm = require('node:vm'), assert = require('node:assert/strict');
const ts = require('D:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const code = ts.transpileModule(fs.readFileSync('entry/src/main/ets/hdc/ScheduledDeviceRunner.ets','utf8'),
  {compilerOptions:{target:ts.ScriptTarget.ES2020,module:ts.ModuleKind.CommonJS}}).outputText;
let events = [], finish, locked = false;
class Client { async connect(ctx,port,timeout,generate) { events.push(['connect',port,timeout,generate]); }
  async disconnect() { events.push(['disconnect']); } }
class Device { constructor(client) { this.client = client; } }
class Mcp { constructor(device,ctx) { this.device=device; this.ctx=ctx; } }
class Runner { stop() { events.push(['stop']); }
  async run(source,mcp,timeout,stop,allow) {
    assert.equal(source,'6 * 7'); assert.equal(timeout,90000); assert.equal(allow('create_script'),false);
    assert.equal(allow('tap'),true); events.push(['run']);
    return await new Promise(resolve => { finish = () => resolve(stop() ? {ok:false,error:'stopped'} : {ok:true,value:'42'}); });
  } }
const modules = {'./HdcClient':{HdcClient:Client},'./Device':{Device},
  './McpServer':{McpServer:Mcp,isScriptLibraryTool:name=>name==='create_script'}, './JavaScriptRunner':{JavaScriptRunner:Runner},
  '@kit.BasicServicesKit':{screenLock:{isScreenLocked:async()=>locked}}};
const sandbox = {exports:{},require:name=>modules[name],JSON,Error}; vm.runInNewContext(code,sandbox);
const {ScheduledDeviceRunner} = sandbox.exports;
(async () => {
  let runner = new ScheduledDeviceRunner({filesDir:'/private'});
  let task = runner.run('6 * 7',12345);
  while (!finish) await new Promise(resolve=>setTimeout(resolve,1));
  finish(); assert.match(await task, /42/);
  assert.equal(events[0][1],12345); assert.equal(events[0][3],false); assert.equal(events.at(-1)[0],'disconnect');
  events = []; finish = null; runner = new ScheduledDeviceRunner({filesDir:'/private'});
  task = runner.run('6 * 7',12345);
  while (!finish) await new Promise(resolve=>setTimeout(resolve,1));
  await runner.stop(); finish(); await assert.rejects(task,/stopped/);
  assert.equal(events.filter(x=>x[0]==='disconnect').length,2);
  await assert.rejects(runner.run('6 * 7',12345),/已停止/);
  events = []; locked = true; runner = new ScheduledDeviceRunner({filesDir:'/private'});
  await assert.rejects(runner.run('6 * 7',12345),/锁/);
  assert.equal(events.some(x=>x[0]==='connect'),false);
  console.log('scheduled headless runner: PASS');
})().catch(error=>{console.error(error);process.exitCode=1;});
