/* SPDX-License-Identifier: Apache-2.0. Credentials come only from the native session store, never tool arguments. */
import { Worker } from 'node:worker_threads';
import { defineTool } from '@deepseek-ai/dsh-tools';
import { dispatchAgentTool } from './bridge-client.mjs';

const active = new Set();
export function executeSsh(profile, options, { signal } = {}) {
  if (signal?.aborted) return Promise.reject(new Error('SSH cancelled before connecting.'));
  if (active.size >= 2) return Promise.reject(new Error('SSH is busy; wait for an existing remote command to finish.'));
  const worker = new Worker(new URL('./ssh-worker.mjs', import.meta.url), {
    workerData: { hdcctlSsh: true, profile, options }, resourceLimits: { maxOldGenerationSizeMb: 64, stackSizeMb: 4 },
  });
  active.add(worker);
  return new Promise((resolve, reject) => {
    let settled = false, stopping, aborted = false;
    const finish = (error, result) => {
      if (settled) return; settled = true;
      clearTimeout(timer); clearTimeout(stopping); signal?.removeEventListener('abort', abort);
      worker.terminate().then(() => { active.delete(worker); error ? reject(error) : resolve(result); }, failure => {
        active.delete(worker); reject(error || failure);
      });
    };
    const abort = () => {
      if (settled || aborted) return; aborted = true; worker.postMessage('cancel');
      stopping = setTimeout(() => finish(new Error('SSH cancelled. The remote process may still run.')), 500);
    };
    const deadline = Number.isInteger(options?.timeoutMs) ? Math.max(1000, Math.min(120000, options.timeoutMs)) : 30000;
    const timer = setTimeout(() => finish(new Error('SSH worker timed out. The remote process may still run.')), deadline + 1000);
    signal?.addEventListener('abort', abort, { once: true });
    worker.once('message', message => finish(message.error ? new Error(message.error) : undefined, message.result));
    worker.once('error', error => finish(error));
    worker.once('exit', code => { if (!settled) finish(new Error(`SSH worker exited without a result (${code}); the remote process may still run.`)); });
    if (signal?.aborted) abort();
  });
}

export function registerSshTools(ctx) {
  ctx.tools.register(defineTool({
    name: 'phone_ssh',
    description: 'Run a non-interactive command on the SSH server explicitly configured in the phone SSH settings. Uses pinned SHA256 host-key verification and credentials held only for this app session. No local ssh/Bash/PTY dependency. Never include passwords/private keys in tool arguments or commands. Cancelling closes the connection; remote side effects or detached processes may continue.',
    parameters: {
      command: { type: 'string', required: true, description: 'Command for the configured remote server, max 16 KiB. No credential values.' },
      cwd: { type: 'string', description: 'Optional remote POSIX directory; defaults to the configured directory. Does not refer to the phone workspace.' },
      timeout_ms: { type: 'integer', description: 'Total deadline 1000..120000 ms; default 30000.' },
    },
    timeoutMs: 125000,
    output: { schema: { type: 'object', additionalProperties: false, properties: {
      text: { type: 'string', required: true }, exitCode: { type: 'integer', required: true },
      truncated: { type: 'boolean', required: true },
    } }, render: (_args, value) => [{ type: 'text', text: value.text }] },
    async execute(args, exec) {
      // Native route is internal-only and is not registered as an LLM tool.
      const profile = JSON.parse(await dispatchAgentTool('hdcctl_ssh_profile', {}, 10000, { signal: exec?.signal }));
      const result = await executeSsh(profile, { command: args.command, cwd: args.cwd, timeoutMs: args.timeout_ms ?? 30000 }, { signal: exec?.signal });
      const text = [result.stdout, result.stderr && `stderr:\n${result.stderr}`, result.error,
        result.truncated && 'Output truncated to 64 KiB.', `Remote exit: ${result.exitCode ?? 'unknown'}.`].filter(Boolean).join('\n');
      if (!result.ok) throw new Error(text || 'SSH failed.');
      return { text, exitCode: result.exitCode, truncated: result.truncated };
    },
  }));
  ctx.on('dispose', async () => { await Promise.allSettled([...active].map(worker => worker.terminate())); active.clear(); });
}
