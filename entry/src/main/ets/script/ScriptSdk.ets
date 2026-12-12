import { JT_OBJ, JsonVal } from '../hdc/Json';
import { parseScriptJson, scriptJson } from './ScriptInputs';

/** The SDK only forwards to the shared tool registry. It has no device backend
 * or permissions of its own, and remains usable with the legacy deviceCall. */
export function scriptSdk(parametersJson: string, runId: string, scriptId: string): string {
  const parameters: JsonVal = parseScriptJson(parametersJson);
  if (parameters.type !== JT_OBJ) { throw new Error('SCRIPT_INPUTS: 参数根类型必须为对象'); }
  return '(function(){' +
    'const freeze=(v)=>{if(v&&typeof v==="object"){for(const k of Object.keys(v))freeze(v[k]);Object.freeze(v);}return v;};' +
    'const call=(name,args={})=>deviceCall(name,args);' +
    'const json=(name,args={})=>{const r=call(name,args);try{return JSON.parse(r.text);}catch(_){return r.text;}};' +
    'const scriptId=' + JSON.stringify(scriptId) + ';' +
    'const stateArgs=(key)=>{if(!scriptId)throw new Error("临时脚本没有持久变量命名空间，请先保存脚本");const args={script_id:scriptId};if(key!==undefined)args.key=key;return args;};' +
    'const storage=Object.freeze({' +
    'get:(key)=>json("get_script_state",stateArgs(key)),' +
    'list:()=>json("list_script_state",stateArgs()),' +
    'set:(key,value,expected_version=0)=>json("set_script_state",Object.assign(stateArgs(key),{value,expected_version})),' +
    'delete:(key,expected_version)=>json("delete_script_state",Object.assign(stateArgs(key),{expected_version}))});' +
    'globalThis.hdc=Object.freeze({' +
    'apiVersion:2,inputs:freeze(JSON.parse(' + JSON.stringify(scriptJson(parameters)) + ')),runId:' + JSON.stringify(runId) + ',scriptId,call,' +
    'state:storage,storage,' +
    'ui:Object.freeze({' +
    'observe:(options={})=>json("observe",options),' +
    'tree:(options={})=>json("get_ui_tree",options),' +
    'tap:(x,y)=>call("tap",{x,y}),' +
    'tapText:(text,options={})=>call("tap_text",Object.assign({},options,{text})),' +
    'inputText:(x,y,text)=>call("input_text",{x,y,text}),' +
    'pressKey:(key)=>call("press_key",{key}),' +
    'swipe:(x1,y1,x2,y2,velocity=600)=>call("swipe",{x1,y1,x2,y2,velocity}),' +
    'waitFor:(text,options={})=>json("wait_for_text",Object.assign({},options,{text})),' +
    'actAndWait:(options)=>json("act_and_wait",options),' +
    'screenshot:(options={})=>call("screenshot",options)}),' +
    'apps:Object.freeze({' +
    'list:(filter="")=>json("list_apps",{filter}),' +
    'info:(bundle)=>json("app_info",{bundle}),' +
    'foreground:()=>json("current_app"),' +
    'launch:(bundle,ability="")=>call("launch_app",{bundle,ability}),' +
    'stop:(bundle)=>call("stop_app",{bundle})}),' +
    'files:Object.freeze({' +
    'list:(path)=>json("list_dir",{path}),' +
    'read:(path)=>call("read_file",{path}).text,' +
    'write:(path,content)=>call("write_file",{path,content}),' +
    'remove:(path)=>call("delete_file",{path}),' +
    'stat:(path)=>call("file_stat",{path})}),' +
    'runtime:Object.freeze({' +
    'capabilities:()=>json("get_capabilities"),' +
    'help:(name)=>json("get_tool_help",{name}),' +
    'sleep:(ms)=>{if(!Number.isFinite(ms)||ms<0||ms>2147483647)throw new Error("等待时间须为0–2147483647毫秒");return new Promise(resolve=>setTimeout(resolve,ms));},' +
    'assert:(value,message="断言失败")=>{if(!value)throw new Error(message);},' +
    'log:(message)=>console.log(message)})' +
    '});})();\n';
}
