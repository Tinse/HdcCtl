import { parentPort, workerData } from 'node:worker_threads';
import { inspect } from 'node:util';
import { randomUUID } from 'node:crypto';

const LIMIT = 64 * 1024;
const chunks = [];
let bytes = 0, truncated = false;
function append(value) {
  if (bytes >= LIMIT) { truncated = true; return; }
  const encoded = Buffer.from(value + '\n');
  const remaining = LIMIT - bytes;
  if (encoded.length > remaining) {
    const decoder = new TextDecoder();
    chunks.push(decoder.decode(encoded.subarray(0, remaining), { stream: true }));
    bytes = LIMIT; truncated = true;
  } else { chunks.push(value + '\n'); bytes += encoded.length; }
}
const print = (...values) => append(values.map(value => typeof value === 'string' ? value :
  inspect(value, { depth: 5, maxArrayLength: 100, maxStringLength: 4096 })).join(' '));
globalThis.console = { log: print, info: print, warn: print, error: print, debug: print,
  dir: print, trace: print, assert: (condition, ...values) => { if (!condition) print('Assertion failed:', ...values); },
  time() {}, timeEnd() {}, timeLog() {}, clear() {}, count() {}, countReset() {}, group() {}, groupEnd() {}, table: print };
const pending = new Map();
parentPort.on('message', message => {
  const call = pending.get(message.id);
  if (message.type !== 'tool-result' || !call) return;
  pending.delete(message.id);
  if (message.error) call.reject(new Error(message.error));
  else { try { call.resolve(JSON.parse(message.output)); } catch (error) { call.reject(error); } }
});
const hdc = (name, args = {}) => new Promise((resolve, reject) => {
  const id = randomUUID();
  pending.set(id, { resolve, reject });
  parentPort.postMessage({ type: 'tool-call', id, name, args });
});
try {
  const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor;
  const run = new AsyncFunction('input', 'workspace', 'hdc', 'print', '"use strict";\n' + workerData.code);
  const value = await run(workerData.input, process.env.HDCCTL_WORKSPACE_ROOT || '', hdc, print);
  if (value !== undefined) print(value);
  parentPort.postMessage({ type: 'result', result: { text: chunks.join('') + (truncated ? '\n[输出已达到 64 KiB 上限]' : ''), isError: false } });
} catch (error) {
  append(String(error?.stack || error).slice(0, 4096));
  parentPort.postMessage({ type: 'result', result: { text: chunks.join('') + (truncated ? '\n[输出已达到 64 KiB 上限]' : ''), isError: true } });
}
