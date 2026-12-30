/* SPDX-License-Identifier: Apache-2.0.
 * ssh2 1.17.0's narrow Emscripten Poly1305 interface backed by TweetNaCl 1.0.3.
 * No cryptographic primitive is implemented here. This works without WASM/JIT.
 */
'use strict';
const nacl = require('tweetnacl');
module.exports = function createPoly1305Module() {
  const heap = new Uint8Array(16);
  let allocated = false;
  return {
    HEAPU8: heap,
    _malloc(size) {
      if (allocated || size !== 16) throw new Error('Unsupported ssh2 Poly1305 allocation contract.');
      allocated = true; return 0;
    },
    cwrap(name, returnType, argumentTypes) {
      if (name !== 'poly1305_auth' || returnType !== null ||
        JSON.stringify(argumentTypes) !== '["number","array","number","array","number","array"]') {
        throw new Error('Unsupported ssh2 Poly1305 call contract.');
      }
      return (output, first, firstLength, second, secondLength, key) => {
        if (!allocated || output !== 0 || !(first instanceof Uint8Array) || !(second instanceof Uint8Array) ||
          !(key instanceof Uint8Array) || key.length !== 32 || !Number.isInteger(firstLength) || !Number.isInteger(secondLength) ||
          firstLength < 0 || secondLength < 0 || firstLength > first.length || secondLength > second.length ||
          firstLength + secondLength > 35004) throw new Error('Invalid SSH Poly1305 packet bounds.');
        const message = new Uint8Array(firstLength + secondLength);
        message.set(first.subarray(0, firstLength)); message.set(second.subarray(0, secondLength), firstLength);
        nacl.lowlevel.crypto_onetimeauth(heap, 0, message, 0, message.length, key);
      };
    },
  };
};
