'use strict';
// Generated SDK executes in an isolated VM. Every call is validated against the
// production MCP registry/schema; the only fake is the synchronous native bridge.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const ts = require('D:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const read = file => fs.readFileSync('entry/src/main/ets/' + file + '.ets', 'utf8');
function compile(source, modules = {}) {
  const output = ts.transpileModule(source, { compilerOptions: { target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS }, reportDiagnostics: true });
  assert.equal(output.diagnostics.length, 0);
  const context = { exports: {}, require: name => { assert.ok(name in modules, name); return modules[name]; }, JSON, Number, Map, Set, Error, Math };
  vm.runInNewContext(output.outputText, context); return context.exports;
}
const json = compile(read('hdc/Json'));
const inputs = compile(read('script/ScriptInputs'), { '../hdc/Json': json });
const { scriptSdk } = compile(read('script/ScriptSdk'), { '../hdc/Json': json, './ScriptInputs': inputs });
const { validateToolArguments } = compile(read('hdc/ToolValidation'), { './Json': json });
const mcp = read('hdc/McpServer');
const registrySource = mcp.slice(mcp.indexOf('export function jsonStr('), mcp.indexOf('class HttpReq'));
const registry = compile(registrySource + '\nexport const sdkRegistry = TOOLS;').sdkRegistry;
const normalize = value => JSON.parse(JSON.stringify(value));

function environment(parameters = '{}', scriptId = 'saved-script', runId = 'root-run') {
  const calls = [], state = new Map(), logs = [], timers = [];
  function deviceCall(name, args) {
    const tool = registry.find(tool => tool.name === name); assert.ok(tool, 'SDK tool is registered: ' + name);
    args = normalize(args); validateToolArguments(tool.schema, new json.JsonParser().parse(JSON.stringify(args)));
    calls.push({ name, args });
    let value = { ok: true, name };
    if (/^(get|list|set|delete)_script_state$/.test(name)) {
      assert.equal(args.script_id, scriptId, 'state is confined to captured script ID');
      const old = state.get(args.key);
      if (name === 'list_script_state' || name === 'get_script_state' && args.key === undefined) value = [...state.values()].filter(row => !row.deleted);
      else if (name === 'get_script_state') value = old && !old.deleted ? old : { script_id: scriptId, key: args.key, value: null, version: 0, updated_at: 0 };
      else if (name === 'set_script_state') {
        if (old && !old.deleted ? args.expected_version !== old.version : args.expected_version !== 0) throw Error('SCRIPT_STATE_CONFLICT');
        value = { script_id: scriptId, key: args.key, value: args.value, version: old ? old.version + 1 : 1, updated_at: 10 };
        state.set(args.key, value);
      } else {
        if (!old || old.deleted || args.expected_version !== old.version) throw Error('SCRIPT_STATE_CONFLICT');
        state.set(args.key, { ...old, version: old.version + 1, deleted: true }); value = { deleted: true };
      }
    }
    if (name === 'read_file' || name === 'list_apps') return { text: name === 'read_file' ? 'file body' : 'app.one\napp.two', imageB64: '' };
    return { text: JSON.stringify(value), imageB64: name === 'screenshot' ? 'image-data' : '' };
  }
  const context = vm.createContext({ deviceCall, console: { log: value => logs.push(value) }, setTimeout: (callback, ms) => { timers.push(ms); callback(); } });
  vm.runInContext(scriptSdk(parameters, runId, scriptId), context);
  return { context, hdc: context.hdc, calls, state, logs, timers };
}

(async () => {
  const env = environment('{"amount":"406.31","nested":{"n":42},"list":[1,2],"__proto__":{"marker":true}}', 'script"\nID', 'run"\nID');
  const hdc = env.hdc;
  assert.equal(hdc.apiVersion, 2); assert.equal(hdc.scriptId, 'script"\nID'); assert.equal(hdc.runId, 'run"\nID');
  assert.equal(hdc.inputs.amount, '406.31'); assert.equal(hdc.inputs.nested.n, 42);
  assert.ok(Object.hasOwn(hdc.inputs, '__proto__'), 'JSON input must not gain object-literal prototype semantics');
  assert.ok(Object.isFrozen(hdc.inputs)); assert.ok(Object.isFrozen(hdc.inputs.nested)); assert.ok(Object.isFrozen(hdc.inputs.list));
  assert.throws(() => vm.runInContext('"use strict"; hdc.inputs.nested.n = 9;', env.context), /read only|assign/i);
  assert.throws(() => scriptSdk('{});globalThis.injected=true;({}', '', ''), /JSON/);
  assert.throws(() => scriptSdk('[]', '', ''), /参数根类型/);
  assert.throws(() => scriptSdk('{"n":1e999}', '', ''), /有限/);

  assert.equal(hdc.state, hdc.storage);
  assert.equal(hdc.state.get('balance').version, 0);
  const first = hdc.state.set('balance', { amount: '406.31', count: 42 });
  assert.equal(first.version, 1); assert.equal(first.value.count, 42); assert.equal(first.value.amount, '406.31');
  assert.throws(() => hdc.state.set('balance', 43), /SCRIPT_STATE_CONFLICT/);
  const second = hdc.state.set('balance', 43, first.version); assert.equal(second.version, 2);
  assert.equal(hdc.state.list().length, 1); assert.equal(hdc.state.get().length, 1);
  assert.throws(() => hdc.state.delete('balance'), /expected_version/);
  assert.throws(() => hdc.state.delete('balance', first.version), /SCRIPT_STATE_CONFLICT/);
  assert.equal(hdc.state.delete('balance', second.version).deleted, true); assert.equal(hdc.state.get('balance').version, 0);
  assert.equal(hdc.state.set('balance', 44).version, 4, 'recreate retains monotonically increasing backend version');
  const temporary = environment('{}', ''); assert.throws(() => temporary.hdc.state.set('x', 1), /先保存脚本/); assert.equal(temporary.calls.length, 0);

  const start = env.calls.length;
  const options = { exact: true, text: 'must not override explicit argument' };
  hdc.ui.observe({ expected_bundle: 'app.one', max_nodes: 10 }); hdc.ui.tree({ max_nodes: 5 });
  hdc.ui.tap(10, 20); hdc.ui.tapText('确定', options); hdc.ui.inputText(10, 20, 'value'); hdc.ui.pressKey('Back');
  hdc.ui.swipe(1, 2, 3, 4); hdc.ui.waitFor('完成', { timeout_ms: 1000 });
  hdc.ui.actAndWait({ action: 'tap', arguments: { x: 1, y: 2 }, expected_bundle: 'app.one', text: '完成' });
  assert.equal(hdc.ui.screenshot().imageB64, 'image-data');
  assert.equal(hdc.apps.list('app.'), 'app.one\napp.two'); hdc.apps.info('app.one'); hdc.apps.foreground(); hdc.apps.launch('app.one'); hdc.apps.stop('app.one');
  assert.deepEqual(env.calls.slice(start).map(call => call.name), ['observe', 'get_ui_tree', 'tap', 'tap_text', 'input_text', 'press_key', 'swipe', 'wait_for_text', 'act_and_wait', 'screenshot', 'list_apps', 'app_info', 'current_app', 'launch_app', 'stop_app']);
  assert.equal(env.calls.find(call => call.name === 'tap_text').args.text, '确定'); assert.equal(options.text, 'must not override explicit argument');
  assert.equal(env.calls.find(call => call.name === 'swipe').args.velocity, 600);
  assert.equal(env.calls.find(call => call.name === 'list_apps').args.filter, 'app.');
  assert.throws(() => hdc.ui.tap(-1, 2), /INVALID_ARGUMENT/);
  assert.equal(hdc.files.read('/tmp/text'), 'file body'); hdc.files.list('/tmp'); hdc.files.write('/tmp/text', 'body'); hdc.files.stat('/tmp/text'); hdc.files.remove('/tmp/text');
  hdc.runtime.capabilities(); hdc.runtime.help('tap'); await hdc.runtime.sleep(12); assert.deepEqual(env.timers, [12]);
  await hdc.runtime.sleep(180000); assert.deepEqual(env.timers, [12, 180000]);
  assert.throws(() => hdc.runtime.sleep(2147483648), /等待时间/); assert.throws(() => hdc.runtime.assert(false, 'expected'), /expected/);
  hdc.runtime.log('trace'); assert.deepEqual(env.logs, ['trace']);
  const raw = hdc.call('screenshot'); assert.equal(raw.imageB64, 'image-data');
  console.log('script SDK: PASS (safe immutable inputs, IDs, structured state/CAS, MCP registry mappings, bridge results and runtime helpers)');
})().catch(error => { console.error(error); process.exitCode = 1; });
