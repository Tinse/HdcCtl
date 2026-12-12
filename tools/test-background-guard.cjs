/* Lifecycle tests using the real BackgroundGuard source and mocked HarmonyOS APIs.
 * Does not use a device, request permissions, or make network calls.
 * node tools/test-background-guard.cjs [path/to/typescript.js]
 * SDK compilation and actual system freeze behavior require separate validation.
 */
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.argv[2] || 'D:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const source = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/runtime/BackgroundGuard.ets'), 'utf8');
const output = ts.transpileModule(source, {
  compilerOptions: { target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS },
  reportDiagnostics: true,
});
assert.equal(output.diagnostics.length, 0, 'source transpiles');
const failure = (message = 'system rejected') => Object.assign(new Error(message), { code: 9800005 });

function setup(options = {}) {
  const state = {
    starts: [], stops: 0, tasks: [], permissions: [], listeners: new Map(),
    locationOn: 0, locationOff: 0, transientRequests: [], transientCancels: [],
    notificationPrompts: 0, storage: new Map(), preferences: new Map(), timers: new Map(),
    nextId: 1, config: { sdk: 26, device: 'phone', notification: true, ...options },
  };
  if (options.savedMode) state.preferences.set('mode', options.savedMode);
  const bg = {
    async startBackgroundRunning(_ctx, modes) {
      state.starts.push(modes[0]);
      if (state.config.startGate) await state.config.startGate;
      if (state.config.failStart) throw failure();
      const id = state.nextId++;
      state.tasks.push({ continuousTaskId: id, notificationId: id + 100, suspendState: false });
      return { continuousTaskId: id, notificationId: id + 100 };
    },
    async stopBackgroundRunning() {
      state.stops++;
      if (state.config.failStop) throw failure('stop rejected');
      state.tasks = [];
    },
    async getAllContinuousTasks() { return state.tasks; },
    on(event, callback) { state.listeners.set(event, callback); },
    off(event, callback) { assert.equal(state.listeners.get(event), callback); state.listeners.delete(event); },
    requestSuspendDelay(_reason, callback) {
      if (state.config.failTransient) throw failure('quota exhausted');
      const id = state.nextId++;
      state.transientRequests.push({ id, callback });
      return { requestId: id, actualDelayTime: 30000 };
    },
    async getRemainingDelayTime() { return 28000; },
    cancelSuspendDelay(id) { state.transientCancels.push(id); },
  };
  const modules = {
    '@kit.AbilityKit': {
      abilityAccessCtrl: { createAtManager: () => ({
        async requestPermissionsFromUser(_ctx, permissions) {
          state.permissions.push(permissions);
          return { authResults: permissions.map(() => state.config.denyLocation ? -1 : 0) };
        },
      }) },
      wantAgent: { OperationType: { START_ABILITY: 1 }, WantAgentFlags: { UPDATE_PRESENT_FLAG: 1 },
        async getWantAgent(info) { return info; } },
    },
    '@kit.BackgroundTasksKit': { backgroundTaskManager: bg },
    '@kit.BasicServicesKit': { deviceInfo: { sdkApiVersion: state.config.sdk, deviceType: state.config.device } },
    '@kit.LocationKit': { geoLocationManager: {
      LocationRequestPriority: { LOW_POWER: 1 },
      on() { if (state.config.failLocation) throw failure('location unavailable'); state.locationOn++; },
      off() { state.locationOff++; },
    } },
    '@kit.NotificationKit': { notificationManager: {
      async isNotificationEnabled() { return state.config.notification; },
      async requestEnableNotification() { state.notificationPrompts++; },
    } },
    '@kit.ArkData': { preferences: { getPreferencesSync: () => ({
      getSync: (key, fallback) => state.preferences.get(key) ?? fallback,
      putSync: (key, value) => state.preferences.set(key, value),
      async flush() {},
    }) } },
  };
  const context = {
    exports: {}, require: name => { assert.ok(modules[name], name); return modules[name]; },
    AppStorage: { setOrCreate: (key, value) => state.storage.set(key, value) },
    console: { info() {} },
    setInterval: callback => { const id = state.nextId++; state.timers.set(id, callback); return id; },
    clearInterval: id => state.timers.delete(id),
  };
  vm.runInNewContext(output.outputText, context, { filename: 'BackgroundGuard.js' });
  state.guard = new context.exports.BackgroundGuard();
  state.init = () => state.guard.init({ abilityInfo: { bundleName: 'test.hdcctl', name: 'EntryAbility' } });
  state.drain = () => state.guard.queue;
  state.info = () => JSON.parse(state.guard.diagnosticsJson());
  return state;
}

const cases = [];
function test(name, fn) { cases.push([name, fn]); }

test('default mode: AI and MCP share a task, stopping MCP keeps AI alive', async () => {
  const s = setup(); await s.init();
  await Promise.all([s.guard.acquire('ai'), s.guard.acquire('mcp')]);
  assert.equal(s.starts.length, 1);
  assert.equal(s.starts[0], 'dataTransfer');
  assert.equal(s.permissions.length, 0);
  await s.guard.release('mcp');
  assert.equal(s.stops, 0);
  assert.equal(s.guard.isRunning(), true);
  await s.guard.release('ai');
  assert.equal(s.stops, 1);
  assert.equal(s.guard.isRunning(), false);
});

test('release during in-flight acquire does not leak a background task', async () => {
  let resolve; const gate = new Promise(r => { resolve = r; });
  const s = setup({ startGate: gate }); await s.init();
  const acquiring = s.guard.acquire('ai');
  while (s.starts.length === 0) await new Promise(setImmediate);
  const releasing = s.guard.release('ai');
  resolve(); await Promise.all([acquiring, releasing]);
  assert.equal(s.tasks.length, 0);
  assert.equal(s.guard.isRunning(), false);
});

test('persisted off stays off across foreground/background and new owners', async () => {
  const s = setup({ savedMode: 'off' }); await s.init(); await s.guard.acquire('ai');
  s.guard.onBackground(); s.guard.onForeground(); await s.drain();
  assert.equal(s.starts.length, 0);
  assert.equal(s.transientRequests.length, 0);
  await s.guard.setMode('dataTransfer');
  assert.equal(s.preferences.get('mode'), 'dataTransfer');
  assert.equal(s.guard.isRunning(), true);
});

test('mode off during an in-flight request cleans up the late result', async () => {
  let resolve; const gate = new Promise(r => { resolve = r; });
  const s = setup({ startGate: gate }); await s.init();
  const acquiring = s.guard.acquire('ai');
  while (s.starts.length === 0) await new Promise(setImmediate);
  const disabling = s.guard.setMode('off');
  s.guard.onBackground();
  assert.equal(s.transientRequests.length, 0, 'off immediately suppresses fallback');
  resolve(); await Promise.all([acquiring, disabling]);
  assert.equal(s.tasks.length, 0); assert.equal(s.guard.isRunning(), false);
  assert.equal(s.preferences.get('mode'), 'off');
});

test('onBackground immediately covers an in-flight start with a bounded fallback', async () => {
  let resolve; const gate = new Promise(r => { resolve = r; });
  const s = setup({ startGate: gate }); await s.init();
  const acquiring = s.guard.acquire('ai');
  while (s.starts.length === 0) await new Promise(setImmediate);
  s.guard.onBackground();
  assert.equal(s.transientRequests.length, 1, 'fallback does not wait for lifecycle queue');
  assert.equal(s.guard.isRunning(), true);
  resolve(); await acquiring;
  assert.equal(s.transientCancels.length, 1, 'successful continuous task releases fallback');
  assert.equal(s.info().transientRequestId, -1);
  await s.guard.shutdown();
});

test('explicit location requires permission; denial falls back without subscription', async () => {
  const s = setup({ denyLocation: true }); await s.init(); await s.guard.setMode('location');
  assert.equal(s.permissions.length, 0);
  await s.guard.acquire('ai');
  assert.equal(s.permissions.length, 1);
  assert.equal(s.starts.join(','), 'dataTransfer');
  assert.equal(s.locationOn, 0);
  assert.match(s.info().error, /定位权限未授予/);
  assert.equal(s.info().requestedMode, 'location');
  assert.equal(s.info().activeMode, 'dataTransfer');
});

test('optional location subscription is removed on final release', async () => {
  const s = setup({ savedMode: 'location' }); await s.init(); await s.guard.acquire('ai');
  assert.equal(s.starts[0], 'location'); assert.equal(s.locationOn, 1);
  await s.guard.release('ai'); assert.equal(s.locationOff, 1);
  assert.equal(s.tasks.length, 0);
});

test('location API failure cleans up its task before dataTransfer fallback', async () => {
  const s = setup({ savedMode: 'location', failLocation: true }); await s.init(); await s.guard.acquire('ai');
  assert.equal(s.starts.join(','), 'location,dataTransfer');
  assert.equal(s.stops, 1);
  assert.equal(s.tasks.length, 1);
  assert.match(s.info().error, /定位兼容模式不可用/);
});

test('taskKeeping on a phone falls back without requesting location', async () => {
  const s = setup({ savedMode: 'taskKeeping' }); await s.init(); await s.guard.acquire('ai');
  assert.equal(s.starts.join(','), 'dataTransfer');
  assert.equal(s.permissions.length, 0);
  assert.match(s.info().error, /特殊授权/);
});

test('notification rejection remains visible in diagnostics', async () => {
  const s = setup({ notification: false }); await s.init(); await s.guard.acquire('ai');
  assert.equal(s.notificationPrompts, 1);
  assert.match(s.info().error, /通知未允许/);
});

test('transient fallback is bounded and stale expiry cannot cancel a newer request', async () => {
  const s = setup({ failStart: true }); await s.init(); await s.guard.acquire('ai');
  assert.equal(s.transientRequests.length, 1); assert.equal(s.guard.isRunning(), true);
  s.transientRequests[0].callback();
  assert.equal(s.guard.isRunning(), false);
  s.guard.onBackground(); assert.equal(s.transientRequests.length, 1);
  s.guard.onForeground(); await s.drain();
  assert.equal(s.transientRequests.length, 2);
  s.transientRequests[0].callback();
  assert.equal(s.guard.isRunning(), true);
  await s.guard.release('ai'); assert.equal(s.timers.size, 0);
});

test('system suspend/active/cancel updates actual state and foreground retries', async () => {
  const s = setup({ failTransient: true }); await s.init(); await s.guard.acquire('ai');
  const taskId = s.info().continuousTaskId;
  s.listeners.get('continuousTaskSuspend')({ continuousTaskId: taskId, suspendState: true, suspendReason: 2 });
  assert.equal(s.guard.isRunning(), false); assert.equal(s.info().suspended, true);
  s.listeners.get('continuousTaskActive')({ id: taskId });
  assert.equal(s.guard.isRunning(), true);
  s.listeners.get('continuousTaskCancel')({ id: taskId, reason: 2, detailedReason: 6 });
  s.tasks = [];
  assert.equal(s.guard.isRunning(), false); assert.match(s.info().error, /detailedReason=6/);
  assert.equal(s.starts.length, 1);
  s.guard.onForeground(); await s.drain();
  assert.equal(s.starts.length, 2); assert.equal(s.guard.isRunning(), true);
  s.listeners.get('continuousTaskCancel')({ id: taskId, reason: 2 });
  assert.equal(s.guard.isRunning(), true, 'old task cancellation ignored');
});

test('foreground audit detects silently removed task', async () => {
  const s = setup(); await s.init(); await s.guard.acquire('ai'); s.tasks = [];
  s.guard.onForeground(); await s.drain();
  assert.equal(s.starts.length, 2); assert.equal(s.tasks.length, 1);
});

test('failed cleanup blocks duplicate starts; queue recovers after SDK error', async () => {
  const s = setup(); await s.init(); await s.guard.acquire('ai');
  s.config.failStop = true;
  await s.guard.setMode('location');
  assert.equal(s.starts.length, 1); assert.equal(s.info().cleanupPending, true);
  s.config.failStop = false;
  s.guard.onForeground(); await s.drain();
  assert.equal(s.starts.length, 2); assert.equal(s.info().activeMode, 'location');
});

test('API 12 skips unavailable lifecycle subscriptions; shutdown releases resources', async () => {
  const old = setup({ sdk: 12 }); await old.init(); assert.equal(old.listeners.size, 0);
  const s = setup({ savedMode: 'location' }); await s.init(); await s.guard.acquire('ai');
  assert.equal(s.listeners.size, 3);
  await s.guard.shutdown();
  assert.equal(s.listeners.size, 0); assert.equal(s.locationOff, 1);
  assert.equal(s.tasks.length, 0); assert.equal(s.info().owners.length, 0);
  assert.equal(s.guard.isRunning(), false);
});

(async () => {
  for (const [name, run] of cases) { await run(); console.log('PASS ' + name); }
  console.log(`${cases.length} background lifecycle scenarios passed.`);
})().catch(error => { console.error(error); process.exitCode = 1; });
