/* SPDX-License-Identifier: Apache-2.0. Real embedded CPython tool for DSH. */
import { defineTool } from '@deepseek-ai/dsh-tools';
import { dispatchAgentTool } from './bridge-client.mjs';

export function registerPythonTools(ctx) {
  ctx.tools.register(defineTool({
    name: 'phone_python',
    description: 'Execute Python 3.13 on the phone (arm64 only), using code or a .py file inside the default workspace. ' +
      'Use pathlib.Path(__workspace__) for files; process cwd is unchanged. __input__ contains parsed input_json. ' +
      'Includes common standard libraries, not pip or arbitrary binary extensions. import hdc; hdc.call("tool_name", {arguments}) ' +
      'uses existing HdcCtl tools and script versions; hdc.shell(command) is a shortcut. This shares app permissions, not an isolated security sandbox. ' +
      'One Python run at a time; cancellation is cooperative and cannot forcibly stop an unresponsive C extension. ' +
      'Output is capped at 32 KiB with an explicit truncated flag.',
    parameters: {
      code: { type: 'string', description: 'Python source, up to 256 KiB. Supply exactly one of code or path.' },
      path: { type: 'string', description: 'Existing .py file within the default workspace, relative or absolute.' },
      input_json: { type: 'string', description: 'JSON text supplied as __input__, defaults to null.' },
      timeout_ms: { type: 'integer', description: 'Execution deadline 100..120000 ms, default 10000 ms.' },
    },
    timeoutMs: 135000,
    output: {
      schema: { type: 'object', additionalProperties: false, properties: {
        text: { type: 'string', required: true },
        elapsedMs: { type: 'number', required: true },
        truncated: { type: 'boolean', required: true },
      } },
      render(_args, result) { return [{ type: 'text', text: result.text }]; },
    },
    async execute(args, exec) {
      if ((!args.code && !args.path) || (args.code && args.path)) throw new Error('Supply exactly one of code or path.');
      if (args.timeout_ms !== undefined && (args.timeout_ms < 100 || args.timeout_ms > 120000)) {
        throw new Error('timeout_ms must be between 100 and 120000.');
      }
      if (args.input_json) JSON.parse(args.input_json);
      const raw = await dispatchAgentTool('hdcctl_python', args, (args.timeout_ms ?? 10000) + 10000, { signal: exec?.signal });
      const result = JSON.parse(raw);
      if (typeof result.ok !== 'boolean' || typeof result.stdout !== 'string' || typeof result.stderr !== 'string') {
        throw new Error('Invalid embedded Python response.');
      }
      const text = [result.stdout, result.stderr && `stderr:\n${result.stderr}`,
        result.truncated && '[Output stopped at the 32 KiB limit.]'].filter(Boolean).join('\n') || '(no output)';
      if (!result.ok) throw new Error(text + (result.pendingNativeCall ? '\n[Native call still running; restart may be required.]' : ''));
      return { text, elapsedMs: result.elapsedMs, truncated: result.truncated === true };
    },
  }));
}
