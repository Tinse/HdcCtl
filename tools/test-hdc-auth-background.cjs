'use strict';
const fs = require('node:fs'), vm = require('node:vm'), assert = require('node:assert/strict');
const ts = require('D:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const source = fs.readFileSync('entry/src/main/ets/hdc/HdcAuth.ets', 'utf8');
const code = ts.transpileModule(source, {compilerOptions:{module:ts.ModuleKind.CommonJS,target:ts.ScriptTarget.ES2020}}).outputText;
function create(files, corrupt) {
  let generates = 0, writes = 0;
  const fakeFs = {accessSync: p => Object.hasOwn(files,p), readTextSync: p => files[p],
    openSync: () => { writes++; throw Error('unexpected write'); }, OpenMode:{READ_WRITE:1,CREATE:2,TRUNC:4}};
  const generator = {convertKey: async () => { if (corrupt) throw Error('bad key'); return {marker:'existing'}; },
    generateKeyPair: async () => { generates++; throw Error('unexpected generation'); }};
  const modules = {'@kit.CryptoArchitectureKit':{cryptoFramework:{createAsyKeyGenerator:()=>generator}},
    '@kit.CoreFileKit':{fileIo:fakeFs}, '@kit.ArkTS':{util:{Base64Helper:class {decodeSync() { return new Uint8Array([1]); }}}}};
  const sandbox = {exports:{},require:name=>modules[name],Uint8Array,DataView,Error,Math};
  vm.runInNewContext(code,sandbox);
  return {auth:sandbox.exports.HdcAuth, counts:()=>({generates,writes})};
}
(async () => {
  const ctx = {filesDir:'/private'};
  for (const [files, corrupt] of [[{},false],[{'/private/hdckey.pub.b64':'x'},false],
      [{'/private/hdckey.pub.b64':'x','/private/hdckey.b64':'x'},true]]) {
    const t = create(files,corrupt);
    await assert.rejects(t.auth.ensureKeyPair(ctx,false));
    assert.deepEqual(t.counts(),{generates:0,writes:0});
  }
  const files = {'/private/hdckey.pub.b64':'x','/private/hdckey.b64':'x'};
  const valid = create(files,false);
  assert.equal((await valid.auth.ensureKeyPair(ctx,false)).marker,'existing');
  delete files['/private/hdckey.b64'];
  await assert.rejects(valid.auth.ensureKeyPair(ctx,false), /未找到/);
  assert.deepEqual(valid.counts(),{generates:0,writes:0});
  console.log('background HDC authorization: PASS');
})().catch(e => {console.error(e);process.exitCode=1;});
