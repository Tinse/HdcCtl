/** Embedded DSH launcher. Never calls process.exit(), kills the process, or
 * rewrites application-wide stdio/signal handlers. The native host owns life.
 * Uses DSH's public lower-level boot API to avoid CLI forced-process teardown.
 */
import fs from 'node:fs';
import path from 'node:path';
import http from 'node:http';
import { fileURLToPath } from 'node:url';
import { installFetchCompatibility } from './fetch-compat.mjs';
import { installMobileProfile } from './mobile-profile.mjs';

const bridgeDir = path.dirname(fileURLToPath(import.meta.url));
const runtimeRoot = path.dirname(bridgeDir);
const agentRoot = process.env.HDCCTL_AGENT_ROOT;
if (!agentRoot || !process.env.DSH_HOME || !process.env.HDCCTL_WORKSPACE_ROOT) {
  throw new Error('HdcCtl runtime paths were not provided by the host.');
}
process.env.DSH_TELEMETRY_DISABLED = '1';
process.env.DSH_USER_AGENT_SUFFIX = 'hdcctl-mobile/1';

function report(route, body) {
  const port = Number(process.env.HDCCTL_TOOL_BRIDGE_PORT);
  const token = process.env.HDCCTL_TOOL_BRIDGE_TOKEN;
  if (!Number.isInteger(port) || port < 1 || port > 65535 || !token) {
    return Promise.reject(new Error('HdcCtl tool bridge configuration is missing.'));
  }
  const encoded = JSON.stringify(body);
  return new Promise((resolve, reject) => {
    const req = http.request({ host: '127.0.0.1', port, path: route, method: 'POST',
      headers: { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json',
        'Content-Length': Buffer.byteLength(encoded) }, timeout: 5000,
    }, res => {
      res.resume();
      res.on('end', () => res.statusCode === 200 ? resolve() :
        reject(new Error(`HdcCtl lifecycle report failed (HTTP ${res.statusCode}).`)));
    });
    req.on('error', reject);
    req.on('timeout', () => req.destroy(new Error('HdcCtl lifecycle report timed out.')));
    req.end(encoded);
  });
}

let root;
try {
  const [major, minor, patch] = process.versions.node.split('.').map(Number);
  const supported = (major === 24 && (minor > 22 || (minor === 22 && patch >= 3))) ||
    major > 26 || (major === 26 && (minor > 13 || (minor === 13 && patch >= 1)));
  if (!supported) throw new Error('DSH requires Node ^24.22.3 or >=26.13.1; update the bundled phone runtime.');
  // The phone sandbox need not expose a writable /tmp. Configure this before
  // importing DSH: spill, HMR and subprocess services consult os.tmpdir() while
  // activating. Keep temporary data outside the user workspace and runtime.
  const temporaryRoot = path.join(agentRoot, 'tmp');
  fs.mkdirSync(temporaryRoot, { recursive: true, mode: 0o700 });
  const temporaryInfo = fs.lstatSync(temporaryRoot);
  if (!temporaryInfo.isDirectory() || temporaryInfo.isSymbolicLink()) {
    throw new Error('The Agent temporary directory is not a regular private directory.');
  }
  process.env.TMPDIR = temporaryRoot;
  process.env.TMP = temporaryRoot;
  process.env.TEMP = temporaryRoot;
  installFetchCompatibility();
  installMobileProfile();
  // Imports are deliberately deferred until fetch is compatible with --jitless.
  const { prepareProfile, INSTALL_ANCHOR, PROFILE_ROOT_FILENAME } =
    await import('@deepseek-ai/dsh/profile-boot');
  const { boot, createRuntimeResolution, PluginPackages, readProfilePatches } =
    await import('@deepseek-ai/dsh-app-boot');
  const { createLaunchEnvironmentSnapshot, DSH_LAUNCH_ENVIRONMENT_KEY } =
    await import('@deepseek-ai/dsh-launch-environment');
  const { provideCmdline } = await import('@deepseek-ai/dsh-cmdline');
  const profile = prepareProfile('web');
  if (profile.skippedBundles.length) {
    throw new Error('Required DSH bundles are unavailable: ' +
      profile.skippedBundles.map(item => `${item.packageName}: ${item.reason}`).join('; '));
  }
  const resolution = await createRuntimeResolution({ installAnchor: INSTALL_ANCHOR, profile });
  const overlayPath = path.join(agentRoot, 'hdcctl-host.patch.json');
  fs.mkdirSync(agentRoot, { recursive: true });
  fs.writeFileSync(overlayPath, JSON.stringify([
    { id: 'working-directory', config: { defaultDirectory: process.env.HDCCTL_WORKSPACE_ROOT } },
    { id: 'web-runtime', config: { openBrowser: false, printUrl: false, surfaceContext: true } },
    { id: 'attachment-local', disabled: true },
    { insert: [{ id: 'hdcctl-attachments', name: path.join(bridgeDir, 'mobile-attachment-store.mjs') }] },
    { id: 'tool-fs-search', disabled: true },
    { insert: [{ id: 'hdcctl-fs-search', name: path.join(bridgeDir, 'fs-search-tools.mjs') }] },
    ...['tool-bash', 'tool-pwsh', 'tool-plugin-manager', 'terminal-controller', 'ui-sidebar-terminal',
      'ui-settings-shell', 'office-kit', 'skill-office'].map(id => ({ id, disabled: true })),
    { insert: [{ id: 'hdcctl-plugin-inventory', name: path.join(bridgeDir, 'mobile-plugin-tools.mjs') }] },
    { insert: [{ id: 'hdcctl-tools', name: path.join(bridgeDir, 'hdcctl-tools.mjs') }] },
  ], null, 2));
  const profileContext = {
    name: 'web', dir: profile.dir, patchPath: profile.patchPath, installAnchor: INSTALL_ANCHOR,
    startedBundles: profile.layers.map(layer => layer.packageName),
    cwd: process.env.HDCCTL_WORKSPACE_ROOT, home: process.env.DSH_HOME,
    overlayPaths: [overlayPath], telemetryDisabledEnv: '1',
  };
  const environment = createLaunchEnvironmentSnapshot([{ source: 'process', values: { ...process.env } }]);
  let ready = false;
  const readyListeners = new Set();
  const readiness = { onReady(listener) {
    if (ready) { listener(); return () => {}; }
    readyListeners.add(listener);
    return () => readyListeners.delete(listener);
  } };
  root = await boot('hdcctl', path.join(profile.dir, PROFILE_ROOT_FILENAME),
    readProfilePatches('hdcctl', profileContext, profile), async ctx => {
      root = ctx;
      ctx.provide('profileContext', profileContext);
      ctx.provide(DSH_LAUNCH_ENVIRONMENT_KEY, environment);
      await ctx.plugin(PluginPackages, { resolution });
      provideCmdline(ctx, {
        args: ['--host', '127.0.0.1', '--port', '0', '--no-open'], ready: readiness,
        exit: code => { process.exitCode = code; void ctx.fiber.dispose(); },
      });
    });
  if (root.fiber.state !== 2 || !root.get('webServer')) {
    throw new Error('DSH did not reach a running web service.');
  }
  ready = true;
  for (const listener of readyListeners) listener();
  readyListeners.clear();
  const webServer = root.get('webServer');
  const origin = webServer.getOrigin();
  const entries = [];
  root.emit(webServer, 'webserver/entry-url', `${origin}/`, entries);
  const authenticated = entries.find(entry => {
    try { const url = new URL(entry.url); return url.origin === origin && url.searchParams.has('token'); }
    catch { return false; }
  });
  if (!authenticated) throw new Error('DSH did not provide an authenticated launch URL.');
  const url = new URL(authenticated.url);
  await report('/v1/host/ready', { port: Number(url.port), baseUrl: url.origin,
    token: url.searchParams.get('token'), nodeVersion: process.version });
} catch (error) {
  // Report a bounded diagnostic, never the environment or authentication URL.
  const message = String(error?.message || error).replace(/([?&]token=)[^\s&]+/gi, '$1[redacted]').slice(0, 1500);
  await report('/v1/host/error', { code: 'DSH_BOOT_FAILED', message: `${process.version}: ${message}` }).catch(() => {});
  console.error('[HdcCtl] DSH startup failed:', message);
  try { await root?.fiber.dispose(); } catch { /* native host reports restart-required if handles remain */ }
  process.exitCode = 1;
}
