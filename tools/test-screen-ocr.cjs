/* Production ScreenOcr/McpServer with mocked Device PixelMaps and CoreVision.
 * No device, network, cloud OCR or real screen content is used.
 * node tools/test-screen-ocr.cjs [path/to/typescript.js]
 * Actual CoreVision recognition accuracy/support requires device validation.
 */
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.argv[2] ||
  'D:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
function compile(file) {
  const result = ts.transpileModule(fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/hdc', file), 'utf8'), {
    compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2020 }, reportDiagnostics: true,
  });
  assert.equal(result.diagnostics.length, 0, file); return result.outputText;
}
const json = { exports: {} }; vm.runInNewContext(compile('Json.ets'), json);
const registry = { exports: {} };
vm.runInNewContext(compile('McpRegistry.ets'), registry);
const ocrCode = compile('ScreenOcr.ets'); const mcpCode = compile('McpServer.ets');
function gate() { let resolve; const promise = new Promise(done => { resolve = done; }); return { resolve, promise }; }
async function until(test) {
  for (let i = 0; i < 1000 && !test(); i++) await new Promise(resolve => setTimeout(resolve, 1));
  assert.equal(test(), true, 'expected asynchronous stage reached');
}
function line(text, left = 10, top = 20, right = 100, bottom = 80) {
  return { value: text, cornerPoints: [{ x: left, y: top }, { x: right, y: top }, { x: right, y: bottom }, { x: left, y: bottom }], words: [] };
}
function setup(config = {}) {
  const state = { clock: 0, captures: 0, recognizes: 0, releases: 0, crops: [], scales: [],
    width: config.width || 1316, height: config.height || 2832, ensureHdc: 0 };
  const pixelMap = {
    async getImageInfo() { return { size: { width: state.width, height: state.height }, pixelFormat: config.format || 3 }; },
    async crop(region) {
      state.crops.push(region);
      if (!config.badCrop) { state.width = region.size.width; state.height = region.size.height; }
    },
    async scale(x, y) {
      state.scales.push([x, y]); state.width = Math.round(state.width * x); state.height = Math.round(state.height * y);
    },
    async release() { state.releases++; },
  };
  const device = { async screenShot() {
    state.captures++;
    if (config.captureGate) await config.captureGate.promise;
    if (config.captureError) throw Error('capture failed');
    return { pixelMap, width: config.width || 1316, height: config.height || 2832, takenAt: 123456 };
  } };
  const modules = {
    '@kit.CoreVisionKit': { textRecognition: { async recognizeText(vision, options) {
      state.recognizes++; assert.equal(vision.pixelMap, pixelMap);
      assert.equal(options.isDirectionDetectionSupported, false);
      if (config.ocrGate) await config.ocrGate.promise;
      if (config.ocrError) throw Object.assign(Error('native details'), { code: 1001400002 });
      return { value: 'not authoritative for ROI', blocks: [{ lines: config.lines || [line('文字 A')] }] };
    } } },
    '@kit.ImageKit': { image: { PixelMapFormat: { RGBA_8888: 3 } } },
    '@kit.BasicServicesKit': {}, './Device': {}, './Json': json.exports,
  };
  const sandbox = { exports: {}, require: name => modules[name] || {},
    canIUse: name => { assert.equal(name, 'SystemCapability.AI.OCR.TextRecognition'); return !config.unsupported; },
    Date: class extends Date { static now() { return state.clock; } },
    setTimeout(callback, ms) { return setTimeout(() => { state.clock += ms; callback(); }, 1); },
  };
  vm.runInNewContext(ocrCode, sandbox);
  const service = sandbox.exports.ScreenOcr.getInstance();
  const parse = value => value === null ? null : new json.exports.JsonParser().parse(JSON.stringify(value));
  const options = value => sandbox.exports.screenOcrOptions(parse(value));
  const mcpSandbox = { exports: {}, require: name => name === './McpRegistry' ? registry.exports : name === './ScreenOcr' ? sandbox.exports :
    name === './Json' ? json.exports : name === './HdcClient' ? { errText: error => error.message } :
      name === '../runtime/RunService' ? {RunService:{get:()=>({})}} :
      name === './McpAccess' ? {McpAccess:class {}} :
      name === '@kit.ArkTS' ? { util: { TextEncoder, TextDecoder: { create: () => ({ decodeToString: bytes => new TextDecoder().decode(bytes) }) } } } : {},
    setTimeout, clearTimeout };
  vm.runInNewContext(mcpCode, mcpSandbox);
  const mcp = new mcpSandbox.exports.McpServer(device, {});
  mcp.ensureHdc = async () => { state.ensureHdc++; };
  return { state, service, options, parse, mcp,
    recognize: (value = {}, cancelled = () => false) => service.recognize(device, options(value), cancelled),
    // OCR adapter only; persistent dispatch is exercised by test-run-v2.cjs.
    call: (value = {}, cancelled = () => false) => mcp.callTool('screen_ocr', parse(value), cancelled),
  };
}
const cases = [];
function test(name, body) { cases.push([name, body]); }

test('full screen uses actual scaled dimensions and restores each coordinate axis', async () => {
  const t = setup(); const result = await t.recognize();
  assert.equal(result.screen_width, 1316); assert.equal(result.screen_height, 2832);
  assert.equal(result.decoded_height, 1600); assert.equal(result.decoded_width, Math.round(1316 * 1600 / 2832));
  assert.equal(result.lines[0].bbox.x, Math.floor(10 * 1316 / result.decoded_width));
  assert.equal(result.lines[0].bbox.y, Math.floor(20 * 2832 / 1600));
  assert.equal(result.captured_at, 123456); assert.equal(result.coordinate_space, 'screen_pixels');
  assert.equal(result.text, '文字 A'); assert.equal(t.state.crops.length, 0); assert.equal(t.state.releases, 1);
});
test('ROI is actually cropped before scaling and coordinates include the original offset', async () => {
  const t = setup(); const result = await t.recognize({ roi: { x: 100, y: 300, width: 800, height: 1200 }, max_dimension: 320 });
  assert.deepEqual(JSON.parse(JSON.stringify(t.state.crops)), [{ x: 100, y: 300, size: { width: 800, height: 1200 } }]);
  assert.equal(result.decoded_width, 213); assert.equal(result.decoded_height, 320);
  assert.equal(result.lines[0].bbox.x, Math.floor(100 + 10 * 800 / 213));
  assert.equal(result.lines[0].bbox.y, 375); assert.equal(result.lines[0].center_y, 488);
  assert.equal(t.state.releases, 1);
});
test('invalid schemas and off-screen ROI fail without an OCR call', async () => {
  for (const args of [[], { roi: null }, { roi: { x: 1, y: 2, width: 0, height: 10 } },
    { roi: { x: 1.5, y: 2, width: 10, height: 10 } }, { roi: { x: 0, y: 0, width: 10 } },
    { max_dimension: 10 }, { max_lines: '100' }, { max_lines: 201 }, { fake: true }]) {
    const t = setup(); const out = await t.call(args); assert.equal(out.isError, true);
    assert.equal(t.state.ensureHdc, 0); assert.equal(t.state.captures, 0);
  }
  const outside = setup(); await assert.rejects(outside.recognize({ roi: { x: 1300, y: 0, width: 100, height: 10 } }), /超出实际屏幕/);
  assert.equal(outside.state.recognizes, 0); assert.equal(outside.state.releases, 1);
  const badCrop = setup({ badCrop: true });
  await assert.rejects(badCrop.recognize({ roi: { x: 0, y: 0, width: 100, height: 100 } }), /裁剪/);
  assert.equal(badCrop.state.recognizes, 0); assert.equal(badCrop.state.releases, 1);
});
test('unsupported systems and native errors are explicit and all owned maps are released', async () => {
  const unsupported = setup({ unsupported: true }); await assert.rejects(unsupported.recognize(), /不支持 CoreVision/);
  assert.equal(unsupported.state.captures, 0);
  const native = setup({ ocrError: true }); await assert.rejects(native.recognize(), /1001400002/); assert.equal(native.state.releases, 1);
  const wrongFormat = setup({ format: 5 }); await assert.rejects(wrongFormat.recognize(), /RGBA_8888/);
  assert.equal(wrongFormat.state.recognizes, 0); assert.equal(wrongFormat.state.releases, 1);
  const capture = setup({ captureError: true }); await assert.rejects(capture.recognize(), /capture failed/); assert.equal(capture.state.releases, 0);
});
test('cancellation before capture and during capture never starts native recognition', async () => {
  const before = setup(); const out = await before.call({}, () => true);
  assert.equal(out.isError, true); assert.equal(before.state.ensureHdc, 0); assert.equal(before.state.captures, 0);
  const pending = gate(); const t = setup({ captureGate: pending }); let cancelled = false;
  const work = t.recognize({}, () => cancelled); await until(() => t.state.captures === 1); cancelled = true;
  await assert.rejects(work, /取消/); assert.equal(t.state.releases, 0);
  pending.resolve(); await until(() => t.state.releases === 1);
  assert.equal(t.state.recognizes, 0);
});
test('cancelled OCR retains PixelMap until native settles and rejects overlapping work', async () => {
  const pending = gate(); const t = setup({ ocrGate: pending }); let cancelled = false;
  const work = t.recognize({}, () => cancelled); await until(() => t.state.recognizes === 1); cancelled = true;
  await assert.rejects(work, /取消/); assert.equal(t.state.releases, 0);
  await assert.rejects(t.recognize(), /正在收尾/); assert.equal(t.state.captures, 1);
  pending.resolve(); await until(() => t.state.releases === 1); assert.equal(t.state.recognizes, 1);
});
test('timeout does not free an in-flight native input or report success', async () => {
  const pending = gate(); const t = setup({ ocrGate: pending });
  const work = t.recognize(); await until(() => t.state.recognizes === 1); t.state.clock += 21000;
  await assert.rejects(work, /超时/); assert.equal(t.state.releases, 0);
  pending.resolve(); await until(() => t.state.releases === 1);
});
test('bad boxes are skipped, valid boxes are clipped and output is explicitly bounded', async () => {
  const bad = line('bad'); bad.cornerPoints = [{ x: NaN, y: 10 }];
  const t = setup({ lines: [bad, line(' clipped ', -5, -5, 100, 80), line('x'.repeat(3000)), line('extra')] });
  const result = await t.recognize({ max_lines: 2 });
  assert.equal(result.lines.length, 2); assert.equal(result.lines[0].bbox.x, 0); assert.equal(result.lines[0].bbox.y, 0);
  assert.equal(result.lines[1].text.length, 2000); assert.equal(result.truncated, true);
  const total = setup({ lines: Array.from({ length: 20 }, () => line('x'.repeat(3000))) });
  const bounded = await total.recognize(); assert.equal(bounded.lines.length, 6);
  assert.ok(bounded.text.length <= 12005); assert.equal(bounded.truncated, true);
});
test('real MCP tool exposes matching schema, structured coordinates and forwards cancellation', async () => {
  const t = setup(); const tools = JSON.parse(t.mcp.toolsJsonForLlm());
  assert.equal(new Set(tools.map(tool=>tool.function.name)).size, tools.length);
  const schema = tools.find(tool => tool.function.name === 'screen_ocr').function.parameters;
  assert.equal(schema.additionalProperties, false); assert.deepEqual(schema.properties.roi.required, ['x', 'y', 'width', 'height']);
  const output = await t.call({ roi: { x: 10, y: 20, width: 500, height: 500 } });
  assert.equal(output.isError, false); const result = JSON.parse(output.text);
  assert.equal(result.lines[0].bbox.x, 20); assert.equal(result.lines[0].bbox.y, 40);
  assert.equal(output.imageB64, ''); assert.equal(t.state.ensureHdc, 1);
  const pending = gate(); const cancelled = setup({ ocrGate: pending }); let stop = false;
  const call = cancelled.call({}, () => stop); await until(() => cancelled.state.recognizes === 1); stop = true;
  const failure = await call; assert.equal(failure.isError, true); assert.match(failure.text, /取消/);
  pending.resolve(); await until(() => cancelled.state.releases === 1);
});

(async () => {
  for (const [name, body] of cases) { await body(); console.log('PASS ' + name); }
  console.log(`${cases.length}/${cases.length} screen OCR scenarios passed.`);
})().catch(error => { console.error(error); process.exitCode = 1; });
