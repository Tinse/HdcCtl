import nodeFetch from 'node-fetch';
import { Readable } from 'node:stream';

/** V8 --jitless disables WASM, which Node's bundled HTTP/1 fetch parser needs.
 * Keep the standard Request/Response API and TLS verification; use the native
 * http/https parser through node-fetch only on runtimes without WebAssembly.
 */
export function installFetchCompatibility() {
  if (typeof globalThis.WebAssembly !== 'undefined') return false;
  const NativeRequest = globalThis.Request;
  const NativeResponse = globalThis.Response;
  globalThis.fetch = async function fetchWithoutWasm(input, init) {
    const request = new NativeRequest(input, init);
    const response = await nodeFetch(request.url, {
      method: request.method,
      headers: Object.fromEntries(request.headers),
      body: request.body === null ? undefined : Readable.fromWeb(request.body),
      signal: request.signal,
      redirect: request.redirect,
    });
    const noBody = request.method === 'HEAD' || [204, 205, 304].includes(response.status);
    const result = new NativeResponse(noBody || !response.body ? null : Readable.toWeb(response.body), {
      status: response.status, statusText: response.statusText, headers: response.headers.raw(),
    });
    Object.defineProperties(result, {
      url: { value: response.url }, redirected: { value: response.redirected },
      type: { value: response.type || 'basic' },
    });
    return result;
  };
  return true;
}
