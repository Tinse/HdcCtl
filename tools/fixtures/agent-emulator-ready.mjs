/* TEST ONLY. Never copy into rawfile/runtime: installed temporarily by the
 * disposable-emulator harness, with a unique marker and authenticated rport.
 * Reports the real DSH launch URL; does not alter authentication or tool bridges. */
import fs from 'node:fs/promises';
import path from 'node:path';
import http from 'node:http';

export const inject = ['webServer', 'credentials'];
export async function apply(ctx, config) {
  if (!/^[a-f0-9]{32}$/.test(config.runId) || !/^[a-f0-9]{64}$/.test(config.secret) ||
      !Number.isInteger(config.port) || config.port < 1024 || config.port > 65535) {
    throw new Error('Invalid emulator fixture configuration');
  }
  const marker = JSON.parse(await fs.readFile(path.join(process.env.HDCCTL_AGENT_ROOT,
    'e2e', config.runId, 'owner.json'), 'utf8'));
  if (marker.runId !== config.runId || marker.secret !== config.secret) throw new Error('Emulator fixture ownership mismatch');
  // Unique test credential in the harness-owned, temporary DSH home only.
  await ctx.credentials.set('HDCCTL_EMULATOR_MODEL_KEY', 'sk-emulator-' + config.secret);
  let disposed = false, reported = false, pending = false;
  const publish = async () => {
    if (disposed || reported || pending) return;
    pending = true;
    try {
      const origin = ctx.webServer.getOrigin();
      const candidates = [];
      ctx.emit(ctx.webServer, 'webserver/entry-url', origin + '/', candidates);
      const item = candidates.find(entry => {
        try { const url = new URL(entry.url); return url.origin === origin && url.searchParams.has('token'); }
        catch { return false; }
      });
      if (!item) return;
      const url = new URL(item.url);
      if (url.protocol !== 'http:' || url.hostname !== '127.0.0.1' || !url.port) throw new Error('Invalid test runtime origin');
      const body = JSON.stringify({ launchUrl: item.url, nodeVersion: process.version,
        arch: process.arch, platform: process.platform });
      await new Promise((resolve, reject) => {
        const request = http.request({ hostname: '127.0.0.1', port: config.port, path: '/fixture/ready', method: 'POST',
          headers: { Authorization: 'Bearer ' + config.secret, 'Content-Type': 'application/json',
            'Content-Length': Buffer.byteLength(body) }, timeout: 4000 }, response => {
          response.resume(); response.on('end', () => response.statusCode === 200 ? resolve() : reject(new Error('Fixture report refused')));
        });
        request.on('error', reject); request.on('timeout', () => request.destroy(new Error('Fixture report timed out')));
        request.end(body);
      });
      reported = true;
    } catch { /* retry without logging the launch URL, credentials or network body */ }
    finally { pending = false; }
  };
  const timer = setInterval(() => { void publish(); }, 500);
  ctx.effect(() => () => { disposed = true; clearInterval(timer); }, 'emulator-fixture: report lifetime');
  void publish();
}
