/* Complete-profile attachment + real visual-request serialization regression.
 * Uses a local SSE model, isolated home, and genuine PNG/JPEG codecs/storage.
 * Run after: python tools/build-agent-runtime.py --prepare-test
 */
const path = require('node:path');
const { spawnSync } = require('node:child_process');
const repo = path.resolve(__dirname, '..');
const node = process.argv[2] || path.join(repo, 'shots/toolchains/node-v26.13.1-win-x64/node.exe');
const result = spawnSync(node, [path.join(__dirname, 'test-agent-host.cjs'), node, '--attachments'], {
  cwd: repo, windowsHide: true, stdio: 'inherit', timeout: 180000,
});
if (result.error) console.error(result.error.message);
process.exitCode = result.status ?? 1;
