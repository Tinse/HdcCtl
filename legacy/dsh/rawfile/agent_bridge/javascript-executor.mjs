import { Worker } from 'node:worker_threads';
import { dispatchAgentTool } from './bridge-client.mjs';

/** Isolated worker lifetime and memory budget; this is not an OS sandbox.
 * Code runs with the application's Node privileges and can use Node builtins.
 */
export async function executeJavaScript(code, input, { signal, timeoutMs = 30000 } = {}) {
  if (typeof code !== 'string' || Buffer.byteLength(code) > 128 * 1024) throw new Error('JavaScript code exceeds 128 KiB.');
  if (!Number.isInteger(timeoutMs) || timeoutMs < 100 || timeoutMs > 120000) throw new Error('timeoutMs must be 100–120000.');
  if (signal?.aborted) throw new Error('JavaScript execution cancelled.');
  return new Promise((resolve, reject) => {
    let settled = false, timer;
    const children = new AbortController();
    const worker = new Worker(new URL('./javascript-worker.mjs', import.meta.url), {
      workerData: { code, input },
      resourceLimits: { maxOldGenerationSizeMb: 64, maxYoungGenerationSizeMb: 16, stackSizeMb: 4 },
      stdout: true, stderr: true,
    });
    // Untrusted programs may write process.stdout directly. Drain to avoid
    // blocking, but only the bounded explicit console/result is model-visible.
    worker.stdout.resume(); worker.stderr.resume();
    const finish = async (error, result) => {
      if (settled) return;
      settled = true; clearTimeout(timer); signal?.removeEventListener('abort', cancel);
      children.abort();
      try { await worker.terminate(); } catch { /* already exited */ }
      if (error) reject(error); else resolve(result);
    };
    const cancel = () => { void finish(new Error('JavaScript execution cancelled.')); };
    worker.on('message', message => {
      if (settled) return;
      if (message.type === 'tool-call') {
        void dispatchAgentTool('hdcctl_mcp', { name: message.name, arguments: message.args }, 120000,
          { signal: children.signal }).then(output => {
          if (!settled) worker.postMessage({ type: 'tool-result', id: message.id, output });
        }, error => {
          if (!settled) worker.postMessage({ type: 'tool-result', id: message.id, error: String(error.message || error) });
        });
      } else if (message.type === 'result') void finish(null, message.result);
    });
    worker.on('error', error => { void finish(error); });
    worker.on('exit', code => { if (!settled) void finish(new Error(`JavaScript worker exited before returning a result (${code}).`)); });
    timer = setTimeout(() => { void finish(new Error(`JavaScript execution exceeded ${timeoutMs} ms.`)); }, timeoutMs);
    signal?.addEventListener('abort', cancel, { once: true });
    if (signal?.aborted) cancel();
  });
}
