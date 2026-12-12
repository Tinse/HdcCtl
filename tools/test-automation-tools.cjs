'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const ts = require('D:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
function load(name, modules={}) {
 const source=fs.readFileSync('entry/src/main/ets/hdc/'+name+'.ets','utf8');
 const code=ts.transpileModule(source,{compilerOptions:{target:ts.ScriptTarget.ES2020,module:ts.ModuleKind.CommonJS}}).outputText;
 const sandbox={exports:{},require:n=>modules[n],JSON,Date,Error,Math,setTimeout,Promise};
 vm.runInNewContext(code,sandbox);return sandbox.exports;
}
const json=load('Json');
const {observeDevice,actAndWait}=load('AutomationTools',{'./Json':json});
const args=o=>new json.JsonParser().parse(JSON.stringify(o));
const node=text=>({text,id:'amount',type:'Text',x1:0,y1:0,x2:10,y2:10,clickable:false});
(async()=>{
 let calls=0, observations=0;
 const dev={foreground:async()=>({bundle:'demo.app',ability:'Main'}),uiTree:async()=>[node('406.31'),node('Ready')]};
 const observed=JSON.parse(await observeDevice(dev,args({max_nodes:1}),async()=>{}));
 assert.equal(observed.nodes.length,1);assert.equal(observed.truncated,true);assert.equal(observed.total_nodes,2);
 await assert.rejects(observeDevice(dev,args({expected_bundle:'other'}),async()=>{}),/APP_CHANGED/);
 const request=args({action:'tap',arguments:{x:1,y:2},expected_bundle:'demo.app',text:'Ready',interval_ms:100,timeout_ms:1000});
 const result=JSON.parse(await actAndWait(dev,request,async()=>{calls++;return 'done';},async()=>{}));
 assert.equal(calls,1);assert.equal(result.observation.bundle,'demo.app');
 await assert.rejects(actAndWait(dev,args({action:'tap',arguments:{},expected_bundle:'other',text:'Ready'}),async()=>{calls++;},async()=>{}),/APP_CHANGED/);
 assert.equal(calls,1,'wrong foreground must not send action');
 const changed={foreground:async()=>({bundle:++observations>2?'other':'demo.app',ability:'Main'}),uiTree:dev.uiTree};
 await assert.rejects(actAndWait(changed,request,async()=>{calls++;return 'done';},async()=>{}),/APP_CHANGED/);
 assert.equal(calls,2,'app switch must never retry the action');
 const missing={foreground:dev.foreground,uiTree:async()=>[]};
 await assert.rejects(actAndWait(missing,args({action:'tap',arguments:{},expected_bundle:'demo.app',text:'missing',timeout_ms:100,interval_ms:100}),async()=>{calls++;return 'done';},async()=>{}),/WAIT_TIMEOUT/);
 let checkpoints=0;
 await assert.rejects(actAndWait(missing,request,async()=>{calls++;return 'done';},async()=>{if(++checkpoints===4)throw Error('RUN_CANCELLED');}),/RUN_CANCELLED/);
 console.log('PASS automation: bounded observations, stable condition, app changes, cancellation, no action replay');
})().catch(e=>{console.error(e);process.exitCode=1;});
