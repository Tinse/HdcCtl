// Exercise the real --jitless HTTP replacement, including TLS rejection.
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import http from 'node:http';
import https from 'node:https';
import { execFileSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { installFetchCompatibility } from '../runtime/dsh/bridge/fetch-compat.mjs';

const root = path.dirname(path.dirname(fileURLToPath(import.meta.url)));
assert.equal(typeof WebAssembly, 'undefined', 'run this test with --jitless');
assert.equal(installFetchCompatibility(), true);
let passed = 0;
const check = name => { passed++; console.log('PASS', name); };
const server = http.createServer(async (req, res) => {
  if (req.url === '/redirect') { res.writeHead(302, { Location: '/utf8' }).end(); return; }
  if (req.url === '/slow') { res.on('close', () => clearTimeout(timer)); const timer = setTimeout(() => res.end('late'), 1000); return; }
  if (req.url === '/empty') { res.writeHead(204).end(); return; }
  if (req.url === '/stream') {
    res.writeHead(200, { 'Content-Type': 'text/event-stream' });
    res.write('data: 思考\n\n');
    const timer = setTimeout(() => res.end('data: 完成\n\n'), 25);
    res.on('close', () => clearTimeout(timer)); return;
  }
  if (req.url === '/echo') {
    let text = ''; for await (const part of req) text += part.toString('utf8');
    res.writeHead(200, { 'Content-Type': 'application/json' }).end(JSON.stringify({ method: req.method, text })); return;
  }
  res.writeHead(200, { 'Content-Type': 'text/plain; charset=utf-8' }).end('中文与 emoji 🎉');
});
let tlsServer;
try {
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  const origin = `http://127.0.0.1:${server.address().port}`;
  const response = await fetch(origin + '/utf8');
  assert.ok(response instanceof Response);
  assert.equal(response.url, origin + '/utf8');
  assert.equal(await response.text(), '中文与 emoji 🎉'); check('UTF-8 and standard Response');
  const echoed = await fetch(new Request(origin + '/echo', { method: 'POST', body: JSON.stringify({ text: '保存' }) }));
  assert.deepEqual(await echoed.json(), { method: 'POST', text: '{"text":"保存"}' }); check('Request body and method');
  const redirect = await fetch(origin + '/redirect');
  assert.equal(redirect.redirected, true); assert.equal(redirect.url, origin + '/utf8'); check('redirect metadata');
  const manual = await fetch(origin + '/redirect', { redirect: 'manual' });
  assert.equal(manual.status, 302); assert.equal(manual.headers.get('location'), '/utf8'); check('manual redirect');
  assert.equal(await (await fetch(origin + '/empty')).text(), ''); check('204 empty body');
  const stream = await fetch(origin + '/stream');
  assert.equal(typeof stream.body.getReader, 'function');
  assert.equal(await stream.text(), 'data: 思考\n\ndata: 完成\n\n'); check('streamed SSE as Web ReadableStream');
  await assert.rejects(fetch(origin + '/slow', { signal: AbortSignal.timeout(25) }), /abort|timeout/i); check('abort in-flight request');
  const temp = fs.mkdtempSync(path.join(root, 'shots/fetch-tls-'));
  const cert = path.join(temp, 'cert.pem'), key = path.join(temp, 'key.pem');
  const config = path.join(temp, 'openssl.cnf');
  fs.writeFileSync(config, '[req]\ndistinguished_name=dn\n[dn]\nCN=localhost\n');
  execFileSync('openssl', ['req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1',
    '-config', config, '-subj', '/CN=localhost', '-addext', 'subjectAltName=DNS:localhost,IP:127.0.0.1', '-keyout', key, '-out', cert],
  { stdio: 'ignore', windowsHide: true });
  tlsServer = https.createServer({ cert: fs.readFileSync(cert), key: fs.readFileSync(key) }, (_req, res) => res.end('unsafe'));
  await new Promise(resolve => tlsServer.listen(0, '127.0.0.1', resolve));
  await assert.rejects(fetch(`https://127.0.0.1:${tlsServer.address().port}`), /self.signed|certificate/i);
  check('reject untrusted TLS certificate');
  console.log(`${passed} fetch compatibility checks passed`);
} finally {
  server.closeAllConnections(); await new Promise(resolve => server.close(resolve));
  if (tlsServer) { tlsServer.closeAllConnections(); await new Promise(resolve => tlsServer.close(resolve)); }
}
