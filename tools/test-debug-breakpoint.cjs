'use strict';
const fs=require('node:fs'), vm=require('node:vm'), assert=require('node:assert/strict');
const ts=require('D:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const source=fs.readFileSync('entry/src/main/ets/hdc/JavaScriptRunner.ets','utf8');
const code=ts.transpileModule(source,{compilerOptions:{target:ts.ScriptTarget.ES2020,module:ts.ModuleKind.CommonJS}}).outputText;
let pending=null, resolveNative=null, completed=[], cancelled=false;
const native={
  scriptStart(){cancelled=false;pending={id:'1',method:'__debug_pause__',args:'{"label":"check","variables":{"n":42}}'};
    return new Promise(resolve=>{resolveNative=resolve;});},
  scriptClaim(){const result=pending;pending=null;return result;},
  scriptComplete(id,ok,json,error){completed.push({id,ok,json,error}); if(resolveNative){let finish=resolveNative;resolveNative=null;
    finish({ok,value:ok?'42':'',error,log:'',logTruncated:false});}return true;},
  scriptCancel(){cancelled=true;if(resolveNative){let finish=resolveNative;resolveNative=null;
    finish({ok:false,value:'',error:'脚本已停止',log:'',logTruncated:false});}return true;},
  scriptGetLog(){return null;}
};
const modules={'libhdcagent.so':{__esModule:true,default:native},'@kit.ArkTS':{util:{generateRandomUUID:()=> 'run-1'}}};
const sandbox={exports:{},require:name=>modules[name],Promise,setInterval,clearInterval,setTimeout,clearTimeout,JSON,Error};
vm.runInNewContext(code,sandbox);
const {JavaScriptRunner}=sandbox.exports;
const sleep=ms=>new Promise(resolve=>setTimeout(resolve,ms));
async function until(fn){for(let i=0;i<100&&!fn();i++)await sleep(10);assert.ok(fn(),'pause was not reached');}
const mcp={callToolPublic(){throw Error('breakpoint must not call MCP');}};
(async()=>{
  let events=[],runner=new JavaScriptRunner();
  let task=runner.run('x',mcp,5000,()=>false,()=>true,async()=>{},null,s=>events.push(s));
  await until(()=>events.length>0);assert.match(events[0],/"n":42/);assert.equal(completed.length,0);
  runner.continueDebug();let result=await task;assert.equal(result.ok,true);assert.equal(completed.length,1);assert.equal(events.at(-1),'');
  completed=[];events=[];runner=new JavaScriptRunner();
  task=runner.run('x',mcp,5000,()=>false,()=>true,async()=>{},null,s=>events.push(s));
  await until(()=>events.length>0);runner.stop();result=await task;assert.equal(result.ok,false);assert.equal(cancelled,true);assert.equal(events.at(-1),'');
  completed=[];runner=new JavaScriptRunner();result=await runner.run('x',mcp,5000);
  assert.equal(result.ok,false);assert.match(completed[0].error,/编辑器/);
  events=[];runner=new JavaScriptRunner();task=runner.run('x',mcp,5000,()=>false,()=>true,async()=>{},null,s=>events.push(s));
  await until(()=>events.length>0);let finish=resolveNative;resolveNative=null;
  finish({ok:false,value:'',error:'脚本执行超时',log:'',logTruncated:false});
  result=await task;assert.equal(result.ok,false);assert.match(result.error,/超时/);assert.equal(events.at(-1),'');
  console.log('debug breakpoint orchestration: PASS');
})().catch(error=>{console.error(error);process.exitCode=1;});
