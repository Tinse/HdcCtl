/* Lifecycle tests using the real ExecutionCapsule manager and mocked PiP APIs.
 * Does not use a device, open windows, or make network calls.
 * node tools/test-execution-capsule.cjs [path/to/typescript.js]
 * ArkUI layout, SDK type checking and system background behavior require
 * separate compilation and device validation.
 */
'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.argv[2] ||
  'D:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const source = fs.readFileSync(
  path.join(__dirname, '../entry/src/main/ets/runtime/ExecutionCapsule.ets'), 'utf8');

// The ArkUI @Builder DSL needs the real SDK compiler. Extract only the actual
// manager, replacing its UI node and system dependencies with test doubles.
const classStart = source.indexOf('export class ExecutionCapsule');
const timeoutDeclaration = source.match(/const PREPARE_TIMEOUT_MS: number = \d+;/);
assert.ok(classStart >= 0, 'production manager class exists');
assert.ok(timeoutDeclaration, 'production preparation timeout exists');
const output = ts.transpileModule(timeoutDeclaration[0] + '\n' + source.slice(classStart), {
  compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2020 },
  reportDiagnostics: true,
});
assert.equal(output.diagnostics.length, 0, 'manager transpiles');

function deferred() {
  let resolve;
  const promise = new Promise(done => { resolve = done; });
  return { promise, resolve };
}

function setup(options = {}) {
  const state = {
    storage: new Map(), preferences: options.preferences || new Map(),
    controllers: [], createCalls: 0, disposedNodes: 0, timers: new Map(),
    nextTimerId: 1, stopFail: false, params: null,
  };

  class Controller {
    constructor() {
      this.auto = false;
      this.starts = 0;
      this.stops = 0;
      this.callback = null;
    }
    on(_event, callback) { this.callback = callback; }
    off() { this.callback = null; }
    emit(value, reason = 'requestStart') {
      if (this.callback) this.callback(value, reason);
    }
    setAutoStartEnabled(value) { this.auto = value; }
    async startPiP() {
      this.starts++;
      if (options.startFail) throw { code: 1300013, message: 'test start rejected' };
      this.emit(1);
      this.emit(2);
    }
    async stopPiP() {
      this.stops++;
      if (state.stopFail) throw { code: 1300011, message: 'test stop rejected' };
      this.emit(4, 'requestDelete');
    }
  }

  const context = {
    exports: {}, DOMAIN: 1, TAG: 'test',
    setTimeout: options.manualTimers ? (callback, delay) => {
      const id = state.nextTimerId++;
      state.timers.set(id, { callback, delay });
      return id;
    } : setTimeout,
    clearTimeout: options.manualTimers ? id => state.timers.delete(id) : clearTimeout,
    CapsuleParams: class {},
    CapsuleNodeController: class {
      update(params) { state.params = params; }
      dispose() { state.disposedNodes++; }
    },
    XComponentController: class {},
    XComponentType: { SURFACE: 0 },
    typeNode: { createNode: () => ({ dispose() { state.disposedNodes++; } }) },
    deviceInfo: { sdkApiVersion: 26 },
    preferences: { getPreferencesSync: () => ({
      getSync: (key, fallback) => state.preferences.get(key) ?? fallback,
      putSync: (key, value) => state.preferences.set(key, value),
      async flush() {},
    }) },
    AppStorage: { setOrCreate: (key, value) => state.storage.set(key, value) },
    hilog: { warn() {} },
    PiPWindow: {
      isPiPEnabled: () => true,
      PiPTemplateType: { VIDEO_LIVE: 1 },
      PiPState: { ABOUT_TO_START: 1, STARTED: 2, ABOUT_TO_STOP: 3, STOPPED: 4, ERROR: 6 },
      async create() {
        state.createCalls++;
        if (options.createGate) await options.createGate;
        const controller = new Controller();
        state.controllers.push(controller);
        return controller;
      },
    },
  };
  vm.runInNewContext(output.outputText, context);
  const capsule = context.exports.ExecutionCapsule.getInstance();
  capsule.init({
    abilityInfo: { bundleName: 'test', name: 'EntryAbility' },
    async startAbility() {},
  }, {});
  return { capsule, state };
}

async function sharedOwnership() {
  const { capsule, state } = setup();
  await capsule.acquire('mcp');
  assert.equal(state.params.text, 'MCP 服务运行中');
  await capsule.acquire('script');
  assert.equal(state.createCalls, 1);
  assert.equal(state.controllers[0].auto, true);
  await capsule.prepareForBackground();
  assert.equal(state.storage.get('capsuleActive'), true);
  await capsule.release('mcp');
  assert.equal(state.storage.get('capsuleActive'), true);
  await capsule.release('script');
  assert.equal(state.storage.get('capsuleActive'), false);
  assert.equal(state.controllers[0].auto, false);
  assert.equal(state.controllers[0].callback, null);
  assert.equal(state.disposedNodes, 2);
}

async function respectsUserDismissal() {
  const { capsule, state } = setup();
  await capsule.acquire('ai');
  await capsule.prepareForBackground();
  capsule.onBackground();
  state.controllers[0].emit(4, 'panelActionDelete');
  assert.equal(state.controllers[0].auto, false);
  capsule.onForeground();
  await capsule.tail;
  await capsule.prepareForBackground();
  assert.equal(state.controllers[0].starts, 1);
  await capsule.release('ai');
  await capsule.acquire('ai');
  await capsule.prepareForBackground();
  assert.equal(state.controllers[1].starts, 1);
  await capsule.release('ai');
}

async function foregroundControllerReuse() {
  const { capsule, state } = setup();
  await capsule.acquire('ai');
  await capsule.prepareForBackground();
  capsule.onBackground();
  capsule.onForeground();
  await capsule.tail;
  assert.equal(state.storage.get('capsuleActive'), false);
  assert.equal(state.controllers[0].auto, true);
  await capsule.prepareForBackground();
  assert.equal(state.createCalls, 1);
  assert.equal(state.controllers[0].starts, 2);
  await capsule.release('ai');
}

async function newExecutionAfterDismissalWithPersistentMcp() {
  const { capsule, state } = setup();
  await capsule.acquire('mcp-1');
  await capsule.acquire('ai-1');
  await capsule.prepareForBackground();
  capsule.onBackground();
  state.controllers[0].emit(4, 'panelActionDelete');
  capsule.onForeground();
  await capsule.tail;

  // A duplicate acquisition in the current run must not reopen a dismissed UI.
  await capsule.acquire('ai-1');
  await capsule.prepareForBackground();
  assert.equal(state.controllers[0].auto, false);
  assert.equal(state.controllers[0].starts, 1);
  assert.equal(state.storage.get('capsuleStatus'), '本次任务已关闭胶囊');

  await capsule.release('ai-1');
  assert.equal(capsule.owners.has('mcp-1'), true);
  await capsule.acquire('ai-2');
  assert.equal(state.controllers[0].auto, true);
  await capsule.prepareForBackground();
  assert.equal(state.createCalls, 1);
  assert.equal(state.controllers[0].starts, 2);
  assert.equal(state.storage.get('capsuleActive'), true);
  assert.equal(state.params.text, 'AI 任务执行中');
  await capsule.release('ai-2');
  await capsule.release('mcp-1');
}

async function boundedPreparationAndLateCleanup() {
  const gate = deferred();
  const { capsule, state } = setup({ createGate: gate.promise, manualTimers: true });
  const acquisition = capsule.acquire('ai');
  await Promise.resolve();
  assert.equal(state.createCalls, 1);
  assert.equal(state.controllers.length, 0);
  assert.equal(state.timers.size, 1);
  const [timerId, timer] = state.timers.entries().next().value;
  assert.equal(timer.delay, 800);
  state.timers.delete(timerId);
  timer.callback();
  await acquisition;
  // Public acquisition has returned while native creation is still pending.
  const release = capsule.release('ai');
  gate.resolve();
  await release;
  assert.equal(state.controllers[0].auto, false);
  assert.equal(state.controllers[0].starts, 0);
  assert.equal(state.disposedNodes, 2);
  assert.equal(state.timers.size, 0);
}

async function nativeStartRejection() {
  const { capsule, state } = setup({ startFail: true });
  await capsule.acquire('ai');
  await capsule.prepareForBackground();
  assert.equal(state.storage.get('capsuleActive'), false);
  assert.match(state.storage.get('capsuleStatus'), /1300013/);
  await capsule.release('ai');
}

async function stopControlIsIdempotent() {
  const { capsule, state } = setup();
  await capsule.acquire('ai');
  await capsule.prepareForBackground();
  let stops = 0;
  capsule.onStop = () => { stops++; };
  state.params.onStop();
  state.params.onStop();
  await capsule.tail;
  assert.equal(stops, 1);
  assert.equal(state.controllers[0].auto, false);
  await capsule.release('ai');
}

async function debugContinueIsScopedAndSingleUse() {
  const { capsule, state } = setup();
  await capsule.acquire('script');
  await capsule.prepareForBackground();
  let first = 0, second = 0, stops = 0;
  capsule.onStop = () => { stops++; };
  capsule.setDebugPause('other', () => { throw Error('wrong owner'); });
  assert.equal(state.params.paused, false);
  capsule.setDebugPause('script', () => { first++; });
  assert.equal(state.params.paused, true);
  assert.match(state.params.text, /已暂停/);
  capsule.updateStatus('其他状态');
  assert.match(state.params.text, /已暂停/);
  const stale = state.params.onContinue;
  stale(); stale();
  assert.equal(first, 1); assert.equal(state.params.paused, false);
  capsule.setDebugPause('script', () => { second++; });
  stale(); assert.equal(second, 0, 'old control must not resume the next pause');
  state.params.onStop();
  state.params.onContinue();
  assert.equal(second, 0); assert.equal(stops, 1); assert.equal(state.params.paused, false);
  await capsule.release('script');
}

async function finishedScriptRestoresServiceStatus() {
  const { capsule, state } = setup();
  await capsule.acquire('mcp-1');
  await capsule.acquire('script');
  capsule.setDebugPause('script', () => {});
  capsule.continueDebug('script');
  await capsule.release('script');
  assert.equal(state.params.text, 'MCP 服务运行中');
  assert.equal(state.params.paused, false);
  await capsule.release('mcp-1');
}

async function resumeFailureKeepsPauseRecoverable() {
  const { capsule, state } = setup();
  await capsule.acquire('script');
  let attempts = 0;
  capsule.setDebugPause('script', () => { if (++attempts === 1) throw Error('failed'); });
  const first = state.params.onContinue;
  first();
  assert.equal(state.params.paused, true);
  assert.match(state.params.text, /继续失败/);
  first(); assert.equal(attempts, 1, 'stale callback must not retry');
  state.params.onContinue(); assert.equal(attempts, 2);
  assert.equal(state.params.paused, false);
  await capsule.release('script');
}

async function failedClosePreservesNativeState() {
  const { capsule, state } = setup();
  await capsule.acquire('ai');
  await capsule.prepareForBackground();
  state.stopFail = true;
  await capsule.release('ai');
  assert.equal(state.storage.get('capsuleActive'), true);
  assert.match(state.storage.get('capsuleStatus'), /1300011/);
  assert.equal(state.disposedNodes, 0);
  assert.equal(typeof state.controllers[0].callback, 'function');
  state.stopFail = false;
  await capsule.release('ai');
  assert.equal(state.storage.get('capsuleActive'), false);
  assert.equal(state.disposedNodes, 2);
}

async function persistedOptOutAndReenable() {
  const { capsule, state } = setup();
  await capsule.acquire('ai');
  await capsule.setEnabled(false);
  await capsule.prepareForBackground();
  assert.equal(state.controllers[0].starts, 0);
  assert.equal(state.storage.get('capsuleEnabled'), false);
  assert.equal(state.preferences.get('capsuleEnabled'), false);
  const reloaded = setup({ preferences: state.preferences });
  assert.equal(reloaded.capsule.isEnabled(), false);
  await reloaded.capsule.acquire('ai');
  assert.equal(reloaded.state.createCalls, 0);
  await reloaded.capsule.release('ai');
  await capsule.setEnabled(true);
  assert.equal(state.createCalls, 2);
  assert.equal(state.preferences.get('capsuleEnabled'), true);
  await capsule.release('ai');
}

const tests = [
  sharedOwnership,
  respectsUserDismissal,
  foregroundControllerReuse,
  newExecutionAfterDismissalWithPersistentMcp,
  boundedPreparationAndLateCleanup,
  nativeStartRejection,
  stopControlIsIdempotent,
  debugContinueIsScopedAndSingleUse,
  finishedScriptRestoresServiceStatus,
  resumeFailureKeepsPauseRecoverable,
  failedClosePreservesNativeState,
  persistedOptOutAndReenable,
];

(async () => {
  for (const test of tests) {
    await test();
    console.log('PASS ' + test.name);
  }
  console.log(tests.length + '/' + tests.length + ' ExecutionCapsule lifecycle tests passed');
})().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
