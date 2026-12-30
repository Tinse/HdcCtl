/* Host-only module resolution seam: the upstream preset registrar remains in
 * control of scopes, revisions, sessions and hot reload. Its child composition
 * is adapted before registration, including persisted/user-edited presets. */
import fs from 'node:fs';
import path from 'node:path';
import { registerHooks } from 'node:module';
import { fileURLToPath } from 'node:url';

const PINNED_DSH_VERSION = '0.2.3-alpha.4';
export function installMobileProfile() {
  const bridgeRoot = path.dirname(fileURLToPath(import.meta.url));
  const adapters = [
    { packageName: 'dsh-agent-preset', wrapperName: 'mobile-agent-preset.mjs' },
    { packageName: 'dsh-plugin-manager', wrapperName: 'mobile-plugin-manager.mjs' },
  ].map(adapter => {
    const packageRoot = path.join(path.dirname(bridgeRoot), 'node_modules', '@deepseek-ai', adapter.packageName);
    const manifest = JSON.parse(fs.readFileSync(path.join(packageRoot, 'package.json'), 'utf8'));
    if (manifest.version !== PINNED_DSH_VERSION || manifest.main !== 'lib/index.js') {
      throw new Error('Unsupported DSH ' + adapter.packageName + '; review the mobile composition adapter before updating.');
    }
    return { wrapper: new URL('./' + adapter.wrapperName, import.meta.url).href,
      expected: fs.realpathSync(path.join(packageRoot, 'lib', 'index.js')) };
  });
  return registerHooks({ resolve(specifier, context, nextResolve) {
    const resolved = nextResolve(specifier, context);
    if (!resolved.url.startsWith('file:')) return resolved;
    // Match the exact installed module, including an absolute URL or an
    // alternate package export spelling; never intercept unrelated packages.
    const adapter = adapters.find(item => fileURLToPath(resolved.url) === item.expected);
    if (!adapter || context.parentURL === adapter.wrapper) return resolved;
    return nextResolve(adapter.wrapper, context);
  } });
}
