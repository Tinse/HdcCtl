/* Runs the production browser service and injected page scripts against a
 * deterministic DOM/controller fixture. No device, network or real login.
 * node tools/test-agent-browser.cjs [path/to/typescript.js]
 * ArkWeb rendering/events and real website behavior still need device tests.
 */
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.argv[2] ||
  'D:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
function compile(relative) {
  const output = ts.transpileModule(fs.readFileSync(path.join(__dirname, relative), 'utf8'), {
    compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2020 }, reportDiagnostics: true,
  });
  assert.equal(output.diagnostics.length, 0);
  return output.outputText;
}
const jsonModule = { exports: {} };
vm.runInNewContext(compile('../entry/src/main/ets/hdc/Json.ets'), jsonModule);
const compiled = compile('../entry/src/main/ets/agent/AgentBrowserService.ets');

function setup(options = {}) {
  let clock = 0;
  const sandbox = { exports: {}, require(name) {
    if (name === '@kit.ArkTS') return { url: { URL } };
    if (name === '@kit.ArkWeb') return {};
    if (name === '../hdc/Json') return jsonModule.exports;
    throw Error(name);
  }, Date: class extends Date { static now() { return clock; } },
  setTimeout(callback, ms) { clock += ms; queueMicrotask(callback); return clock; } };
  vm.runInNewContext(compiled, sandbox);
  const service = sandbox.exports.AgentBrowserService.getInstance();
  class Element {
    constructor(tag, label, type = '') {
      this.tagName = tag; this.innerText = label; this.type = type; this.name = '';
      this.disabled = false; this.readOnly = false; this.isConnected = true;
      this.events = []; this.clicked = 0; this.isContentEditable = false; this._value = '';
    }
    getBoundingClientRect() { return { top: 10, left: 0, bottom: 30, right: 100, width: 100, height: 20 }; }
    getAttribute() { return ''; }
    scrollIntoView() {}
    focus() { this.focused = true; }
    click() { this.clicked++; }
    dispatchEvent(event) { this.events.push(event.type); }
  }
  class Input extends Element { get value() { return this._value; } set value(value) { this._value = value; } }
  const input = new Input('INPUT', 'Search', 'text');
  const password = new Input('INPUT', 'Password', 'password'); password.value = 'not-for-output';
  const button = new Element('BUTTON', 'Submit');
  const elements = [input, password, button];
  const page = {
    location: { href: 'https://example.com/' }, innerWidth: 400, innerHeight: 800, scrollX: 0, scrollY: 0,
    document: { title: 'Fixture', body: { innerText: 'x'.repeat(13000) }, querySelectorAll: () => elements },
    getComputedStyle: () => ({ display: 'block', visibility: 'visible' }),
    HTMLInputElement: Input, HTMLTextAreaElement: Input, HTMLSelectElement: Input,
    Event: class { constructor(type) { this.type = type; } },
  };
  page.window = page;
  page.scrollBy = (_x, y) => { page.scrollY += y; };
  vm.createContext(page);
  const state = { scriptCalls: 0, loads: 0, reveals: [], quoteResult: options.quoteResult || false };
  const controller = {
    getUrl: () => page.location.href,
    async runJavaScript(script) {
      state.scriptCalls++;
      if (options.neverResolve) return new Promise(() => {});
      const result = vm.runInContext(script, page);
      if (options.changeDuringScript) service.navigationStarted('https://example.net/');
      return state.quoteResult ? JSON.stringify(result) : result;
    },
    accessBackward: () => true,
    backward: () => navigate('https://previous.example/'),
    refresh: () => navigate(page.location.href),
  };
  function navigate(target) {
    state.loads++; service.navigationStarted(target); page.location.href = target;
    service.navigationFinished(target);
  }
  service.attach(controller, navigate);
  service.navigationFinished(page.location.href);
  service.onNavigate = target => state.reveals.push(target);
  function args(value) { return new jsonModule.exports.JsonParser().parse(JSON.stringify(value)); }
  return { service, controller, page, state, elements, input, password, button,
    url: sandbox.exports.externalBrowserUrl,
    execute: (value, cancel = () => false) => service.execute(args(value), cancel),
  };
}

const cases = [];
function test(name, body) { cases.push({ name, body }); }
test('URL guard rejects schemes, credentials and canonical loopback variants', async () => {
  const t = setup();
  for (const value of ['file:///tmp/a', 'javascript:alert(1)', 'http://localhost:9/',
    'http://foo.localhost/', 'http://foo.localhost./', 'http://127.0.0.1/', 'http://127.1/', 'http://2130706433/',
    'http://0x7f000001/', 'http://[::1]/', 'http://[::ffff:127.0.0.1]/',
    'https://user:pass@example.com/']) {
    assert.equal(t.url(value), '', value);
    await assert.rejects(t.execute({ action: 'navigate', url: value }), /HTTP\/HTTPS/);
  }
  assert.equal(t.url('https://example.com/a'), 'https://example.com/a');
  assert.equal(t.url('http://192.168.1.10:8000/'), 'http://192.168.1.10:8000/');
  assert.equal(t.state.loads, 0);
});
test('navigate reveals the external browser and waits for its real loaded state', async () => {
  const t = setup(); const result = JSON.parse(await t.execute({ action: 'navigate', url: 'https://example.org/page' }));
  assert.equal(result.url, 'https://example.org/page'); assert.equal(t.state.loads, 1);
  assert.equal(t.state.reveals[0], 'https://example.org/page');
});
test('snapshot is bounded, includes observed IDs and redacts passwords', async () => {
  const t = setup({ quoteResult: true });
  const data = JSON.parse(await t.execute({ action: 'snapshot' }));
  assert.equal(data.text.length, 12000); assert.equal(data.textTruncated, true);
  assert.equal(data.elements.length, 3); assert.match(data.elements[0].elementId, /^e\d+s\d+-0$/);
  assert.equal(data.elements[1].value, '[redacted]');
  assert.ok(!JSON.stringify(data).includes('not-for-output'));
});
test('fill and click use the observed element and dispatch real DOM events', async () => {
  const t = setup(); const data = JSON.parse(await t.execute({ action: 'snapshot' }));
  await t.execute({ action: 'fill', elementId: data.elements[0].elementId, text: 'hello "世界" ELEMENT_ID FILL_VALUE' });
  assert.equal(t.input.value, 'hello "世界" ELEMENT_ID FILL_VALUE'); assert.deepEqual(t.input.events, ['input', 'change']);
  await t.execute({ action: 'click', elementId: data.elements[2].elementId }); assert.equal(t.button.clicked, 1);
  await assert.rejects(t.execute({ action: 'fill', elementId: data.elements[1].elementId, text: 'secret' }), /manual interaction/);
  assert.equal(t.password.value, 'not-for-output');
});
test('new snapshots and navigation invalidate old element IDs', async () => {
  const t = setup(); const first = JSON.parse(await t.execute({ action: 'snapshot' }));
  await t.execute({ action: 'snapshot' });
  await assert.rejects(t.execute({ action: 'click', elementId: first.elements[2].elementId }), /当前网页快照/);
  const second = JSON.parse(await t.execute({ action: 'snapshot' }));
  await t.execute({ action: 'navigate', url: 'https://different.example/' });
  await assert.rejects(t.execute({ action: 'click', elementId: second.elements[2].elementId }), /当前网页快照/);
  assert.equal(t.button.clicked, 0);
});
test('same-document location changes and detached elements are rejected by page guard', async () => {
  const t = setup(); const first = JSON.parse(await t.execute({ action: 'snapshot' }));
  t.page.location.href = 'https://example.com/#changed';
  await assert.rejects(t.execute({ action: 'click', elementId: first.elements[2].elementId }), /stale/);
  const second = JSON.parse(await t.execute({ action: 'snapshot' })); t.button.isConnected = false;
  await assert.rejects(t.execute({ action: 'click', elementId: second.elements[2].elementId }), /no longer exists/);
});
test('cancellation, navigation races and blocked script timeouts reject safely', async () => {
  const t = setup(); await assert.rejects(t.execute({ action: 'snapshot' }, () => true), /取消/);
  assert.equal(t.state.scriptCalls, 0);
  const changing = setup({ changeDuringScript: true });
  await assert.rejects(changing.execute({ action: 'snapshot' }), /已导航/);
  const hung = setup({ neverResolve: true });
  await assert.rejects(hung.execute({ action: 'snapshot' }), /超时/);
  const detached = setup(); detached.service.detach(detached.controller);
  await assert.rejects(detached.execute({ action: 'snapshot' }), /离开当前页面/);
});
test('scroll, back and reload perform actions and blocked runtime URL is never evaluated', async () => {
  const t = setup(); await t.execute({ action: 'scroll', direction: 'down', amount: 500 }); assert.equal(t.page.scrollY, 500);
  await t.execute({ action: 'back' }); assert.equal(t.page.location.href, 'https://previous.example/');
  await t.execute({ action: 'reload' }); assert.equal(t.state.loads, 2);
  t.page.location.href = 'http://127.0.0.1:18991/?token=private';
  const before = t.state.scriptCalls;
  await assert.rejects(t.execute({ action: 'snapshot' }), /外部网页/); assert.equal(t.state.scriptCalls, before);
});
test('plugin registers actual bounded dispatch tools and cannot override their action', async () => {
  const file = path.join(__dirname, '../entry/src/main/resources/rawfile/agent_bridge/browser-tools.mjs');
  const plugin = fs.readFileSync(file, 'utf8').replace(/^import .*;\r?\n/gm, '').replace('export function', 'function');
  const registered = []; const calls = [];
  const context = { defineTool: value => value, dispatchAgentTool: async (...values) => { calls.push(values); return '{"real":true}'; } };
  vm.runInNewContext(plugin + '\nregisterBrowserTools(testContext);', { ...context,
    testContext: { tools: { register: tool => registered.push(tool) }, systemPrompt: { section() {} } } });
  assert.equal(registered.length, 7);
  const tool = registered.find(value => value.name === 'browser_snapshot');
  const result = await tool.execute({ action: 'evaluate' }, { signal: 'fixture-signal' });
  assert.equal(result.text, '{"real":true}'); assert.equal(calls[0][0], 'hdcctl_browser');
  assert.equal(calls[0][1].action, 'snapshot'); assert.equal(calls[0][3].signal, 'fixture-signal');
});

(async () => {
  for (const { name, body } of cases) { await body(); console.log('PASS ' + name); }
  console.log(`${cases.length}/${cases.length} browser service tests passed.`);
})().catch(error => { console.error(error); process.exitCode = 1; });
