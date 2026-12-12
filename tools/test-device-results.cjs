'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const ts = require('D:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
function load(name, modules = {}) {
  const source = fs.readFileSync('entry/src/main/ets/hdc/' + name + '.ets', 'utf8');
  const code = ts.transpileModule(source, { compilerOptions: { target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS } }).outputText;
  const sandbox = { exports: {}, require: name => modules[name], Date, Error, Number, RegExp, JSON };
  vm.runInNewContext(code, sandbox); return sandbox.exports;
}
const json = load('Json');
const { Device } = load('Device', { '@kit.ImageKit': {}, '@kit.ArkTS': {}, './Json': json, './HdcClient': {} });
(async () => {
  let response = '', status = 0, missing = false, calls = [];
  const client = { shell: async command => {
    calls.push(command);
    const marker = /__HDCCTL_EXIT_\d+_\d+__/.exec(command);
    if (!marker || missing) return response;
    assert(command.endsWith('"$?"'), 'exit status must be expanded immediately after command');
    return response + '\n' + marker[0] + status + '\n';
  } };
  const device = new Device(client);
  const operations = [() => device.click(1, 2), () => device.doubleClick(1, 2), () => device.longClick(1, 2),
    () => device.swipe(1, 2, 3, 4), () => device.drag(1, 2, 3, 4), () => device.fling(0),
    () => device.keyEvent('Home'), () => device.inputText(1, 2, "it's safe; echo test"),
    () => device.startApp('example.app', 'Main'), () => device.stopApp('example.app')];
  for (const operation of operations) { assert.equal(await operation(), ''); }
  response = 'start ability successfully.\n';
  assert.equal(await device.startApp('example.app', 'Main'), response);
  status = 1;
  await assert.rejects(device.click(1, 2), /DEVICE_COMMAND_FAILED: exit=1/);
  status = 0;
  for (response of ['error: failed to start ability.\n', 'Error: invalid coordinate', '[ERROR] connection lost', 'Failed to connect']) {
    await assert.rejects(device.startApp('example.app', 'Main'), /DEVICE_COMMAND_FAILED/);
  }
  response = 'error: bundle does not exist';
  const before = calls.length;
  await assert.rejects(device.startApp('example.app', ''), /DEVICE_COMMAND_FAILED/);
  assert.equal(calls.length, before + 1, 'failed bm lookup must not launch a guessed ability');
  await assert.rejects(device.listApps(), /DEVICE_COMMAND_FAILED/);
  response = '{"mainElementName":"example.app.Main","description":"error: is plain data"}';
  assert.equal(await device.mainAbility('example.app'), 'Main');
  response = 'ordinary unconfirmed output'; missing = true;
  await assert.rejects(device.click(1, 2), /DEVICE_RESULT_UNKNOWN/);
  assert.equal(await device.raw().shell('echo test'), response, 'raw shell preserves original contract');
  missing = false; response = 'not a UI tree';
  await assert.rejects(device.uiTree(), /控件树不是有效 JSON/);
  const count = calls.length;
  await assert.rejects(device.keyEvent('Back; rm x'), /INVALID_KEY/);
  assert.equal(calls.length, count);
  console.log('PASS device results: controlled command status, explicit zero-status errors, missing result, raw compatibility and invalid tree');
})().catch(error => { console.error(error); process.exitCode = 1; });
