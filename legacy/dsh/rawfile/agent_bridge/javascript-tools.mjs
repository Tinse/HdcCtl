import { defineTool } from '@deepseek-ai/dsh-tools';
import { executeJavaScript } from './javascript-executor.mjs';

export function registerJavaScriptTools(ctx) {
  ctx.tools.register(defineTool({
    name: 'phone_javascript',
    description: '在手机应用内的独立 Node worker 执行 JavaScript。可使用 await、Node 内置模块、input JSON、workspace 目录、print()、await hdc(工具名, 参数)。文件操作受应用权限约束；这不是独立系统安全沙箱。适合数据处理与组合手机工具。',
    parameters: {
      code: { type: 'string', required: true, description: '异步函数正文，可 return 结果；代码最多128KiB。' },
      inputJson: { type: 'string', description: '可选JSON字符串，解析后作为input。' },
      timeoutMs: { type: 'integer', description: '100–120000毫秒，默认30000。超时会终止worker。' },
    },
    timeoutMs: 125000,
    output: { schema: { type: 'object', properties: { text: { type: 'string', required: true } }, additionalProperties: false },
      render(_args, result) { return [{ type: 'text', text: result.text }]; } },
    async execute(args, exec) {
      const input = args.inputJson === undefined ? null : JSON.parse(args.inputJson);
      const result = await executeJavaScript(args.code, input, { signal: exec?.signal, timeoutMs: args.timeoutMs ?? 30000 });
      if (result.isError) throw new Error(result.text);
      return { text: result.text || 'JavaScript 执行完成（无输出）' };
    },
  }));
}
