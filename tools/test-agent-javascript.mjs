import assert from 'node:assert/strict';
import http from 'node:http';
import { executeJavaScript } from '../runtime/dsh/bridge/javascript-executor.mjs';
let passes = 0;
const check = name => { passes++; console.log('PASS', name); };
let result = await executeJavaScript('return input.values.reduce((a, b) => a + b, 0)', { values: [1, 2, 3] });
assert.equal(result.text, '6\n'); check('input and result');
result = await executeJavaScript('const { createHash } = await import("node:crypto"); return createHash("sha256").update("x").digest("hex")', null);
assert.equal(result.isError, false); assert.match(result.text, /^[a-f0-9]{64}\n$/); check('real Node builtin in worker');
result = await executeJavaScript('print("中🎉".repeat(100000))', null);
assert.ok(Buffer.byteLength(result.text) < 66000); assert.ok(!result.text.includes('\uFFFD')); check('UTF-8 bounded output');
result = await executeJavaScript('throw new Error("expected error")', null);
assert.equal(result.isError, true); assert.match(result.text, /expected error/); check('execution error returned');
await assert.rejects(executeJavaScript('while (true) {}', null, { timeoutMs: 100 }), /exceeded/); check('terminate infinite loop on timeout');
await assert.rejects(executeJavaScript('await new Promise(() => {})', null, { signal: AbortSignal.timeout(100) }), /cancelled/); check('cancel awaiting worker');
result = await executeJavaScript('globalThis.workerOnly = 1; return true', null);
result = await executeJavaScript('return typeof globalThis.workerOnly', null);
assert.equal(result.text, 'undefined\n'); check('fresh worker global state');
let entered, cancelled;
const enteredPromise = new Promise(resolve => { entered = resolve; });
const cancelledPromise = new Promise(resolve => { cancelled = resolve; });
let submittedId = '';
const bridge = http.createServer(async (req, res) => {
  assert.equal(req.headers.authorization, 'Bearer javascript-test-token');
  let body = ''; for await (const chunk of req) body += chunk;
  const data = JSON.parse(body);
  if (req.url === '/v1/tool/execute') { submittedId = data.requestId; entered(); }
  else if (req.url === '/v1/tool/cancel') {
    assert.equal(data.requestId, submittedId); cancelled(); res.end('{"ok":true}');
  } else res.writeHead(404).end();
});
await new Promise(resolve => bridge.listen(0, '127.0.0.1', resolve));
process.env.HDCCTL_TOOL_BRIDGE_PORT = String(bridge.address().port);
process.env.HDCCTL_TOOL_BRIDGE_TOKEN = 'javascript-test-token';
try {
  const abort = new AbortController();
  const execution = executeJavaScript('return await hdc("wait", {ms:10000})', null, { signal: abort.signal });
  const rejection = assert.rejects(execution, /cancelled/);
  await enteredPromise; abort.abort(); await rejection;
  let timer;
  await Promise.race([cancelledPromise, new Promise((_, reject) => {
    timer = setTimeout(() => reject(new Error('child HDC request was not cancelled')), 3000);
  })]).finally(() => clearTimeout(timer));
  check('worker cancellation propagates to claimed HDC request');
} finally { bridge.closeAllConnections(); await new Promise(resolve => bridge.close(resolve)); }
console.log(`${passes} JavaScript runtime checks passed`);
