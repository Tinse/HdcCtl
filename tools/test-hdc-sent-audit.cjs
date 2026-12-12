'use strict';
// Runs production HdcClient and wire framing against controllable TCP send promises.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const ts = require('D:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
function load(file, modules) {
  const source = fs.readFileSync('entry/src/main/ets/hdc/' + file + '.ets', 'utf8');
  const compiled = ts.transpileModule(source, { compilerOptions: { target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS }, reportDiagnostics: true });
  assert.equal(compiled.diagnostics.length, 0);
  const context = { exports: {}, require: name => { if (!(name in modules)) throw Error('Missing import ' + name); return modules[name]; },
    console, Date, Math, Promise, ArrayBuffer, Uint8Array, DataView, Map, Error, String, setTimeout, clearTimeout };
  vm.runInNewContext(compiled.outputText, context, { filename: file }); return context.exports;
}
const proto = load('HdcProto', { '@kit.ArkTS': { util: {
  TextEncoder: class { encodeInto(text) { return new TextEncoder().encode(text); } },
  TextDecoder: { create: () => ({ decodeWithStream: bytes => new TextDecoder().decode(bytes) }) }
} } });
const { HdcClient, HdcState } = load('HdcClient', { '@kit.NetworkKit': { socket: {} }, './HdcProto': proto, './HdcAuth': {} });
function gate() { let resolve, reject; const promise = new Promise((a, b) => { resolve = a; reject = b; }); return { promise, resolve, reject }; }
function tcp() {
  return { writes: [], close: async () => {}, off: () => {},
    send(options) {
      const pending = gate(); const buffer = new proto.ByteBuf(); buffer.push(new Uint8Array(options.data));
      const frame = proto.tryParseFrame(buffer); assert.ok(frame); this.writes.push({ frame, pending }); return pending.promise;
    }
  };
}
function client() { const c = new HdcClient(); c.tcp = tcp(); c.state = HdcState.Ready; return c; }
function feed(c, channel, command, text = '') { const bytes = proto.buildFrame(channel, command, proto.utf8Encode(text)); c.onData(bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength)); }
function close(c, channel) { feed(c, channel, proto.CMD_KERNEL_CHANNEL_CLOSE); }
const flush = () => new Promise(resolve => setImmediate(resolve));
function observe(promise) { const result = { settled: false, value: '', error: null }; promise.then(value => { result.settled = true; result.value = value; }, error => { result.settled = true; result.error = error; }); return result; }

(async () => {
  // Close may race ahead of socket.send; both send and durable audit must finish.
  let c = client(); const firstAudit = gate(); const calls = []; let guarded = 0;
  c.commandGuard = () => guarded++;
  c.commandSentAudit = async channel => { calls.push(['first', channel]); await firstAudit.promise; };
  const first = observe(c.shell('one', 5000));
  const firstWire = c.tcp.writes[0]; const ch1 = firstWire.frame.channelId;
  c.commandSentAudit = async channel => { calls.push(['second', channel]); };
  const second = observe(c.shell('two', 5000));
  c.commandSentAudit = async () => { throw Error('late owner must never be used'); };
  feed(c, ch1, proto.CMD_KERNEL_ECHO_RAW, 'first output'); close(c, ch1); close(c, ch1);
  await flush(); assert.equal(first.settled, false); assert.equal(c.tcp.writes.length, 1); assert.equal(calls.length, 0);
  firstWire.pending.resolve(); await flush();
  assert.equal(calls.length, 1); assert.equal(first.settled, false); assert.equal(c.tcp.writes.length, 1);
  firstAudit.resolve(); await flush();
  assert.equal(first.value, 'first output'); assert.equal(c.tcp.writes.length, 2); assert.equal(guarded, 2);
  const secondWire = c.tcp.writes[1]; secondWire.pending.resolve(); await flush();
  assert.equal(second.settled, false); close(c, secondWire.frame.channelId); await flush();
  assert.equal(second.value, ''); assert.deepEqual(calls.map(row => row[0]), ['first', 'second']); assert.equal(c.getPendingCount(), 0);
  await c.disconnect();

  // Failed audit cannot turn a received CLOSE into success or send the next command.
  c = client(); const failedAudit = gate(); c.commandSentAudit = () => failedAudit.promise;
  const failed = observe(c.shell('may-have-run', 5000)); const queued = observe(c.shell('must-not-run', 5000));
  const sent = c.tcp.writes[0]; close(c, sent.frame.channelId); sent.pending.resolve(); await flush();
  failedAudit.reject(Error('disk full')); await flush();
  assert.match(failed.error.message, /审计失败.*结果未知/); assert.match(queued.error.message, /停止后续排队/);
  assert.equal(c.tcp.writes.length, 1); assert.equal(c.getState(), HdcState.Error); assert.equal(c.getPendingCount(), 0);
  await assert.rejects(c.shell('new command'), /未连接/); await c.disconnect();

  // Rejected send has no successful-send audit and clears the queued promises.
  c = client(); let audits = 0; c.commandSentAudit = async () => { audits++; };
  const unsent = observe(c.shell('one', 5000)); const blocked = observe(c.shell('two', 5000));
  c.tcp.writes[0].pending.reject(Error('socket rejected')); await flush();
  assert.equal(audits, 0); assert.match(unsent.error.message, /发送失败/); assert.ok(blocked.error); assert.equal(c.tcp.writes.length, 1); await c.disconnect();

  // A timeout while audit is pending cannot pump the queue; late success stays terminal.
  c = client(); const slowAudit = gate(); c.commandSentAudit = () => slowAudit.promise;
  const timed = observe(c.shell('slow', 15)); const afterTimeout = observe(c.shell('blocked', 5000));
  c.tcp.writes[0].pending.resolve(); await new Promise(resolve => setTimeout(resolve, 30));
  assert.match(timed.error.message, /超时.*结果未知/); assert.ok(afterTimeout.error);
  assert.equal(c.tcp.writes.filter(write => write.frame.command === proto.CMD_UNITY_EXECUTE).length, 1);
  slowAudit.resolve(); await flush(); assert.ok(timed.error); assert.equal(c.getPendingCount(), 0); await c.disconnect();

  // An old connection's audit failure must not reject commands on a replacement socket.
  c = client(); const oldAudit = gate(); c.commandSentAudit = () => oldAudit.promise;
  const old = observe(c.shell('old', 5000)); c.tcp.writes[0].pending.resolve(); await flush();
  await c.disconnect(); assert.ok(old.error);
  c.tcp = tcp(); c.state = HdcState.Ready; c.commandSentAudit = async () => {};
  const replacement = observe(c.shell('new', 5000)); const replacementWire = c.tcp.writes[0];
  oldAudit.reject(Error('stale disk failure')); await flush();
  assert.equal(c.getState(), HdcState.Ready); assert.equal(replacement.settled, false);
  replacementWire.pending.resolve(); close(c, replacementWire.frame.channelId); await flush(); assert.equal(replacement.error, null); assert.equal(replacement.settled, true); await c.disconnect();

  // Generation guards run before the socket send; protocol handshake is never audited.
  c = client(); c.commandGuard = () => { throw Error('stale run'); };
  await assert.rejects(c.shell('forbidden', 5000), /stale run/); assert.equal(c.tcp.writes.length, 0);
  c.commandSentAudit = async () => { throw Error('handshake must not be audited'); };
  c.sendSessionHandshake(0, proto.AUTH_NONE, new Uint8Array());
  assert.equal(c.tcp.writes[0].frame.command, proto.CMD_KERNEL_HANDSHAKE);
  c.tcp.writes[0].pending.resolve(); await flush(); assert.equal(c.getState(), HdcState.Ready); await c.disconnect();
  console.log('HDC sent audit: PASS (close/send race, audit gate, captured owner, failure, timeout, reconnect, guard and handshake)');
})().catch(error => { console.error(error); process.exitCode = 1; });
