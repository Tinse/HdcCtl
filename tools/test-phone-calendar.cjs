/* Executes the production ArkTS CalendarKit service with a deterministic SDK
 * fixture. Covers permission/write boundaries, merging, versions and in-flight
 * cancellation; real CalendarKit permissions/database still require a device. */
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const crypto = require('node:crypto');
const ts = require('D:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const repo = path.resolve(__dirname, '..');
function compile(file, modules = {}, extras = {}) {
  const result = ts.transpileModule(fs.readFileSync(path.join(repo, file), 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS }, reportDiagnostics: true,
  });
  assert.equal(result.diagnostics.length, 0);
  const sandbox = { exports: {}, require(name) { if (!(name in modules)) throw Error(name); return modules[name]; },
    Date, setInterval, clearInterval, ...extras };
  vm.runInNewContext(result.outputText, sandbox, { filename: file });
  return sandbox.exports;
}
const json = compile('entry/src/main/ets/hdc/Json.ets');
const parse = value => new json.JsonParser().parse(JSON.stringify(value));
const clone = value => JSON.parse(JSON.stringify(value));
function gate() { let resolve; const promise = new Promise(r => { resolve = r; }); return { promise, resolve }; }
async function until(test) { for (let i = 0; i < 500 && !test(); i++) await new Promise(r => setTimeout(r, 1)); assert.ok(test()); }
const original = { id: 41, type: 0, title: '原日程', startTime: 1796688000000, endTime: 1796691600000,
  description: '保留说明', timeZone: 'Asia/Shanghai', isAllDay: false, reminderTime: [5],
  location: { location: '上海', longitude: 121.4, latitude: 31.2 }, attendee: [{ name: '同事', email: 'fixture@example.invalid' }] };
function setup(options = {}) {
  const state = { permissions: [], granted: new Set(options.granted || []), sdkCalls: [], writes: [], events: [clone(original)] };
  const calendar = { id: 7, getAccount: () => ({ name: 'fixture', type: 'local', displayName: '测试日历' }),
    getConfig: () => ({ enableReminder: true }),
    async getEvents(filter, keys) {
      state.sdkCalls.push(['get', filter, keys]);
      assert.ok(keys.includes('recurrenceRule'), 'must request recurrence explicitly before any write');
      if (options.readGate) await options.readGate.promise;
      return clone(state.events.filter(event => filter.kind !== 'id' || filter.ids.includes(event.id)));
    },
    async queryEventInstances(start, end, ids, keys) { state.sdkCalls.push(['instances', start, end, ids, keys]); return clone(state.events); },
    async addEvent(event) {
      state.writes.push(['create', clone(event)]);
      if (options.writeGate) await options.writeGate.promise;
      if (options.sdkError) throw options.sdkError;
      state.events.push({ ...clone(event), id: 77 }); return options.invalidId ? -1 : 77;
    },
    async updateEvent(event) { state.writes.push(['update', clone(event)]); state.events = [clone(event)]; },
    async deleteEvent(id) { state.writes.push(['delete', id]); state.events = state.events.filter(event => event.id !== id); },
  };
  const manager = { async getCalendar() { state.sdkCalls.push(['default']); return calendar; },
    async getAllCalendars() { state.sdkCalls.push(['list']); return [calendar]; } };
  const mod = compile('entry/src/main/ets/agent/PhoneCalendar.ets', {
    '../hdc/Json': json,
    '@kit.AbilityKit': { abilityAccessCtrl: { GrantStatus: { PERMISSION_GRANTED: 0 }, createAtManager: () => ({
      checkAccessTokenSync(_id, permission) { return state.granted.has(permission) ? 0 : -1; },
      async requestPermissionsFromUser(_ctx, requested) {
        state.permissions.push([...requested]);
        if (options.permissionGate) await options.permissionGate.promise;
        if (!options.denied) requested.forEach(permission => state.granted.add(permission));
        return { authResults: requested.map(() => options.denied ? -1 : 0) };
      },
    }) } },
    '@kit.CalendarKit': { calendarManager: { getCalendarManager: () => manager,
      EventType: { NORMAL: 0 }, EventFilter: { filterById: ids => ({ kind: 'id', ids }), filterByTime: (start, end) => ({ kind: 'time', start, end }) } } },
    '@kit.BasicServicesKit': { deviceInfo: { sdkApiVersion: options.api || 23 } },
    '@kit.CryptoArchitectureKit': { cryptoFramework: { createMd() { const hash = crypto.createHash('sha256');
      return { async update(blob) { hash.update(blob.data); }, async digest() { return { data: new Uint8Array(hash.digest()) }; } }; } } },
    '@kit.ArkTS': { util: { TextEncoder: class { encodeInto(value) { return new TextEncoder().encode(value); } } } },
  }, { canIUse: () => options.supported !== false });
  const service = mod.PhoneCalendar.getInstance(); service.init({ applicationInfo: { accessTokenId: 42 } });
  const run = (args, stop = () => false) => service.execute(parse(args), stop).then(JSON.parse);
  return { state, service, run };
}
const cases = [];
const test = (name, run) => cases.push([name, run]);
const create = { action: 'create', event: { title: '新日程', start_time: original.startTime, end_time: original.endTime } };

test('strict arguments reject before requesting calendar permissions', async () => {
  const s = setup();
  for (const value of [ { action: 'delete_calendar' }, { ...create, event: {} },
    { ...create, event: { ...create.event, start_time: 1796688000 } },
    { ...create, event: { ...create.event, end_time: original.startTime } },
    { ...create, event: { ...create.event, recurrence: 'daily' } },
    { action: 'query', start_time: original.startTime, end_time: original.startTime + 32 * 86400000 },
    { action: 'delete', event_id: 41 }, { action: 'get', event_id: 41, unexpected: true },
    { action: 'update', event_id: 41, expected_version: 'f'.repeat(64), event: { reminder_minutes: [10081] } },
  ]) await assert.rejects(s.run(value), /CALENDAR_ARGUMENT/);
  assert.equal(s.state.permissions.length, 0); assert.equal(s.state.sdkCalls.length, 0);
});
test('read-only operation asks READ and lists real accessible calendar IDs', async () => {
  const s = setup(); const response = await s.run({ action: 'list_calendars' });
  assert.deepEqual(s.state.permissions, [['ohos.permission.READ_CALENDAR']]);
  assert.equal(response.calendars[0].calendar_id, 7); assert.match(response.scope, /不代表/);
  const created = await s.run(create);
  assert.deepEqual(s.state.permissions[1], ['ohos.permission.WRITE_CALENDAR']);
  assert.equal(created.event_id, 77); assert.equal(created.status, 'created');
  assert.equal(s.state.writes[0][1].type, 0); assert.equal(s.state.writes[0][1].id, undefined);
});
test('denied permission and unsupported capability never enter SDK data calls', async () => {
  for (const [options, pattern] of [[{ denied: true }, /CALENDAR_PERMISSION/], [{ supported: false }, /CALENDAR_UNSUPPORTED/]]) {
    const s = setup(options); await assert.rejects(s.run(create), pattern);
    assert.equal(s.state.writes.length, 0); assert.equal(s.state.sdkCalls.length, 0);
  }
});
test('time query expands instances when supported and reports bounded/truncated output', async () => {
  const s = setup(); s.state.events.push({ ...original, id: 42, instanceStartTime: original.startTime - 1000 });
  const response = await s.run({ action: 'query', calendar_id: 7, start_time: original.startTime - 2000,
    end_time: original.endTime, limit: 1 });
  assert.equal(response.events[0].id, 42); assert.equal(response.truncated, true); assert.equal(response.recurrence_expanded, true);
  const older = setup({ api: 12 });
  const fallback = await older.run({ action: 'query', start_time: original.startTime, end_time: original.endTime });
  assert.equal(fallback.recurrence_expanded, false);
  assert.ok(older.state.sdkCalls.some(call => call[0] === 'get' && call[1].kind === 'time'));
});
test('get versions are canonical and partial update preserves unmentioned data', async () => {
  const s = setup(); const first = await s.run({ action: 'get', event_id: 41 });
  s.state.events[0] = Object.fromEntries(Object.entries(s.state.events[0]).reverse());
  const second = await s.run({ action: 'get', event_id: 41 }); assert.equal(first.version, second.version);
  const result = await s.run({ action: 'update', event_id: 41, expected_version: first.version,
    event: { title: '修改标题', reminder_minutes: [] } });
  assert.equal(result.status, 'updated');
  const written = s.state.writes[0][1];
  assert.equal(written.title, '修改标题'); assert.equal(written.description, original.description);
  assert.deepEqual(written.location, original.location); assert.deepEqual(written.attendee, original.attendee);
  assert.deepEqual(written.reminderTime, []);
});
test('location replacement clears stale coordinates and merged time validation rejects invalid duration', async () => {
  const s = setup(); let view = await s.run({ action: 'get', event_id: 41 });
  await assert.rejects(s.run({ action: 'update', event_id: 41, expected_version: view.version,
    event: { start_time: original.endTime + 1 } }), /CALENDAR_ARGUMENT/);
  assert.equal(s.state.writes.length, 0);
  await s.run({ action: 'update', event_id: 41, expected_version: view.version, event: { location: '北京' } });
  assert.deepEqual(s.state.writes[0][1].location, { location: '北京' });
});
test('stale version and recurring series cannot be overwritten or deleted', async () => {
  const s = setup(); const view = await s.run({ action: 'get', event_id: 41 });
  s.state.events[0].description = '被其他应用改过';
  await assert.rejects(s.run({ action: 'delete', event_id: 41, expected_version: view.version }), /CALENDAR_CONFLICT/);
  s.state.events[0].recurrenceRule = { recurrenceFrequency: 0 };
  const recurring = await s.run({ action: 'get', event_id: 41 });
  await assert.rejects(s.run({ action: 'delete', event_id: 41, expected_version: recurring.version }), /CALENDAR_RECURRING/);
  assert.equal(s.state.writes.length, 0);
});
test('single deletion uses exact observed event ID and missing IDs fail clearly', async () => {
  const s = setup(); const view = await s.run({ action: 'get', calendar_id: 7, event_id: 41 });
  assert.equal((await s.run({ action: 'delete', calendar_id: 7, event_id: 41, expected_version: view.version })).status, 'deleted');
  assert.deepEqual(s.state.writes, [['delete', 41]]);
  await assert.rejects(s.run({ action: 'get', event_id: 41 }), /CALENDAR_NOT_FOUND/);
  await assert.rejects(s.run({ action: 'get', calendar_id: 99, event_id: 41 }), /CALENDAR_NOT_FOUND/);
});
test('cancellation during permission prompt does not later create an event', async () => {
  const permissionGate = gate(); const s = setup({ permissionGate }); let cancelled = false;
  const pending = assert.rejects(s.run(create, () => cancelled), /CALENDAR_CANCELLED/);
  await until(() => s.state.permissions.length === 1); cancelled = true; await pending;
  assert.equal(s.state.writes.length, 0);
  permissionGate.resolve(); await until(() => !s.service.busy); assert.equal(s.state.writes.length, 0);
});
test('in-flight write cancellation reports unknown outcome and locks until real SDK completion', async () => {
  const writeGate = gate(); const s = setup({ writeGate }); let cancelled = false;
  const pending = assert.rejects(s.run(create, () => cancelled), /CALENDAR_COMMIT_UNKNOWN/);
  await until(() => s.state.writes.length === 1); cancelled = true; await pending;
  await assert.rejects(s.run({ action: 'list_calendars' }), /CALENDAR_BUSY/);
  writeGate.resolve(); await until(() => !s.service.busy);
  assert.equal((await s.run({ action: 'get', event_id: 77 })).event_id, 77);
  assert.equal(s.state.writes.length, 1, 'must not retry or undo the committed create');
});
test('invalid system IDs and SDK failures never claim successful writes', async () => {
  await assert.rejects(setup({ invalidId: true }).run(create), /CALENDAR_WRITE_FAILED/);
  await assert.rejects(setup({ sdkError: { code: 201, message: 'denied' } }).run(create), /CALENDAR_PERMISSION/);
  await assert.rejects(setup({ sdkError: { code: 801, message: 'unsupported' } }).run(create), /CALENDAR_UNSUPPORTED/);
});
(async () => {
  let passed = 0;
  for (const [name, run] of cases) { await run(); passed++; console.log('PASS', name); }
  console.log(`${passed}/${cases.length} calendar service cases passed.`);
})().catch(error => { console.error(error); process.exitCode = 1; });
