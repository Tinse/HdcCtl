/* SPDX-License-Identifier: Apache-2.0. Explicit DSH plugin replacing desktop ripgrep tools on OHOS. */
import { Worker } from 'node:worker_threads';
import { defineTool } from '@deepseek-ai/dsh-tools';
import { parseGlobArgs, parseGrepArgs } from '@deepseek-ai/dsh-tool-fs-search';
import { configuredWorkspace } from './workspace-data.mjs';

export const name = 'hdcctl-fs-search';
export const inject = ['tools', 'systemPrompt', 'workingDirectory'];
const active = new Set();
const MAX_WORKERS = 2;
const TIMEOUT_MS = 10000;

export function executeSearch(kind, input, { root, cwd = root, signal, timeoutMs = TIMEOUT_MS, limits } = {}) {
  if (!['glob', 'grep'].includes(kind)) return Promise.reject(new Error('Unknown phone search kind.'));
  if (signal?.aborted) return Promise.reject(new Error('Phone search cancelled.'));
  if (active.size >= MAX_WORKERS) return Promise.reject(new Error('Phone search is busy; wait for an active search to finish.'));
  root ??= configuredWorkspace(); cwd ??= root;
  const worker = new Worker(new URL('./fs-search-worker.mjs', import.meta.url), {
    workerData: { hdcctlSearch: true, kind, input, root, cwd, limits },
    resourceLimits: { maxOldGenerationSizeMb: 64, stackSizeMb: 4 },
  });
  active.add(worker);
  return new Promise((resolve, reject) => {
    let settled = false;
    const finish = (error, result) => {
      if (settled) return; settled = true;
      clearTimeout(timer); signal?.removeEventListener('abort', abort);
      // Await actual worker exit before freeing the concurrency slot or returning.
      worker.terminate().then(() => { active.delete(worker); error ? reject(error) : resolve(result); }, failure => {
        active.delete(worker); reject(error || failure);
      });
    };
    const abort = () => finish(new Error('Phone search cancelled.'));
    const timer = setTimeout(() => finish(new Error('Phone search timed out; narrow the pattern/path/include.')), Math.max(1, Math.min(TIMEOUT_MS, timeoutMs)));
    signal?.addEventListener('abort', abort, { once: true });
    worker.once('message', message => finish(message.error ? new Error(message.error) : undefined, message.result));
    worker.once('error', error => finish(error));
    worker.once('exit', code => { if (!settled) finish(new Error(`Phone search worker exited without a result (${code}).`)); });
    if (signal?.aborted) abort();
  });
}

function render(kind, result) {
  const values = kind === 'glob' ? result.paths : result.matches;
  const lines = kind === 'glob' ? values : values.map(match => `${match.path}:${match.lineNumber}: ${match.line}`);
  return `${kind}: ${values.length} result(s); ${result.complete ? 'complete within declared search scope' : 'INCOMPLETE'}; ` +
    `${result.scannedFiles} files examined.\n` + lines.join('\n') +
    (result.notes.length ? '\n\n' + result.notes.join('\n') : '');
}

export function apply(ctx) {
  for (const kind of ['glob', 'grep']) {
    ctx.tools.register(defineTool({
      name: kind,
      description: kind === 'glob'
        ? 'Find files in the private phone workspace by glob; hidden/ignored files included, VCS directories and symlinks excluded. Sorted by modification time. Explicitly reports incomplete bounded results.'
        : 'Search UTF-8 text in the private phone workspace using JavaScript Unicode regex (optional leading (?i), (?m), (?s)); one line at a time. Hidden/ignored files included; binary files, symlinks and VCS directories excluded. Files >2 MiB are skipped and reported. Explicitly reports incomplete bounded results.',
      parameters: {
        pattern: { type: 'string', required: true, description: kind === 'glob' ? 'Glob, e.g. **/*.ts or *.{js,mjs}; basename patterns match at any depth.' : 'JavaScript Unicode regular expression. Not ripgrep/PCRE syntax.' },
        path: { type: 'string', description: 'Workspace-relative or absolute path inside the private phone workspace. Defaults to the session working directory.' },
        ...(kind === 'grep' ? { include: { type: 'string', description: 'One positive glob filter, e.g. *.ts or *.{js,mjs}.' } } : {}),
      },
      timeoutMs: TIMEOUT_MS + 2000,
      isConcurrencySafe: () => true,
      output: {
        schema: { type: 'object', additionalProperties: false, properties: {
          text: { type: 'string', required: true }, complete: { type: 'boolean', required: true },
          scannedFiles: { type: 'integer', required: true },
        } },
        render: (_args, value) => [{ type: 'text', text: value.text }],
      },
      async execute(args, exec) {
        if (exec.environment !== undefined) throw new Error('Phone search only supports the local private workspace.');
        const root = configuredWorkspace();
        const cwd = exec.agent ? await ctx.workingDirectory.ensure(exec.agent, exec.signal) : root;
        const input = kind === 'glob' ? parseGlobArgs(args) : parseGrepArgs(args);
        const result = await executeSearch(kind, input, { root, cwd, signal: exec.signal });
        return { text: render(kind, result), complete: result.complete, scannedFiles: result.scannedFiles };
      },
    }));
  }
  ctx.systemPrompt.section({ name: 'tool:hdcctl-search', order: 401, text: () =>
    '手机文件搜索：glob / grep 是纯 Node 工作区搜索，不运行 rg/find/Bash。范围仅应用私有工作区；grep 使用 JavaScript Unicode 正则，逐行匹配。' +
    '结果 INCOMPLETE 时缩小 path/include 后重查，不可据部分结果断言不存在。文本预览截断后使用 read 查看正文。' });
  ctx.on('dispose', async () => { await Promise.allSettled([...active].map(worker => worker.terminate())); active.clear(); });
}
