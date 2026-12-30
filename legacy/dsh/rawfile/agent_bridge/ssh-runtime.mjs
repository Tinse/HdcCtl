/* SPDX-License-Identifier: Apache-2.0. A version-pinned module seam, not a source-text patch. */
import { createRequire, registerHooks } from 'node:module';
import { pathToFileURL } from 'node:url';
const require = createRequire(import.meta.url);
if (require('ssh2/package.json').version !== '1.17.0' || require('tweetnacl/package.json').version !== '1.0.3') {
  throw new Error('Phone SSH dependency versions do not match the verified adapter. Rebuild the runtime.');
}
const cryptoPath = require.resolve('ssh2/lib/protocol/crypto.js');
const cryptoUrl = pathToFileURL(cryptoPath).href;
const replacement = new URL('./ssh-poly1305.cjs', import.meta.url).href;
const hook = registerHooks({
  resolve(specifier, context, nextResolve) {
    if (context.parentURL === cryptoUrl && specifier === './crypto/poly1305.js') {
      return { url: replacement, shortCircuit: true };
    }
    return nextResolve(specifier, context);
  },
});
let ssh;
try {
  ssh = require('ssh2');
  await require(cryptoPath).init;
} finally { hook.deregister(); }
export const Client = ssh.Client;
export const Server = ssh.Server;
export const utils = ssh.utils;
