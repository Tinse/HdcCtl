'use strict';
const fs = require('node:fs'), vm = require('node:vm'), assert = require('node:assert/strict');
const ts = require('D:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const source = fs.readFileSync('entry/src/main/ets/hdc/ScreenMatch.ets', 'utf8');
const compiled = ts.transpileModule(source, {compilerOptions: {module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2020}}).outputText;
let released = 0, resolveNative;
const pixel = (w, h) => ({getImageInfo: async () => ({size:{width:w,height:h},pixelFormat:3}),
  readPixelsToBuffer: async () => {}, release: async () => { released++; }});
const image = {PixelMapFormat:{RGBA_8888:3}, createImageSource: () => ({getImageInfo: async () => ({size:{width:2,height:2}}),
  createPixelMap: async () => pixel(2,2), release: async () => { released++; }})};
const native = {imageMatch: () => new Promise(resolve => { resolveNative = resolve; })};
const sandbox = {exports:{}, ArrayBuffer, Uint8Array, Number, Math, JSON, Error,
  require: name => name === '@kit.ImageKit' ? {image} : name === '@kit.ArkTS' ? {util:{Base64Helper:class {decodeSync() { return new Uint8Array([1,2,3]); }}}} :
    name === 'libhdcagent.so' ? {default:native} : name === './Json' ? {JT_OBJ:5,JT_NUM:2,JT_STR:3} : {}};
vm.runInNewContext(compiled, sandbox);
const obj = values => ({type:5, get:key => values[key] ?? null});
(async () => {
  const args = obj({template_base64:{type:3,str:'AQID'}});
  const device = {screenShot: async () => ({pixelMap:pixel(4,4)})};
  const pending = sandbox.exports.matchScreen(device, args, () => false);
  while (!resolveNative) await new Promise(resolve => setTimeout(resolve, 1));
  await assert.rejects(sandbox.exports.matchScreen(device, args, () => false), /正在进行/);
  resolveNative({valid:true,found:true,x:1,y:2,score:1,error:''});
  const result = await pending;
  assert.equal(result.center_x, 2); assert.equal(result.center_y, 3); assert.equal(released, 3);
  await assert.rejects(sandbox.exports.matchScreen(device, obj({template_base64:{type:3,str:'bad!'}}), () => false), /Base64/);
  resolveNative = null;
  let cancelled = false;
  const cancelPending = sandbox.exports.matchScreen(device, args, () => cancelled);
  while (!resolveNative) await new Promise(resolve => setTimeout(resolve, 1));
  cancelled = true;
  resolveNative({valid:true,found:true,x:1,y:2,score:1,error:''});
  await assert.rejects(cancelPending, /已取消/);
  assert.equal(released, 6);
  console.log('screen match bridge: PASS');
})().catch(error => { console.error(error); process.exitCode = 1; });
