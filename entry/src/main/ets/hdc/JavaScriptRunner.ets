import native from 'libhdcagent.so';
import { util } from '@kit.ArkTS';
import { McpServer, ToolOut } from './McpServer';
import { JsonParser, JsonVal, JT_OBJ } from './Json';

export interface JavaScriptResult { ok: boolean; value: string; error: string; log: string; logTruncated: boolean; }
interface ScriptRequest { id: string; method: string; args: string; }
interface DeviceResult { text: string; imageB64: string; }
export type ScriptToolDispatch = (name: string, args: JsonVal, stopped: () => boolean) => Promise<ToolOut>;
function pause(ms: number): Promise<void> {
  return new Promise<void>((resolve: () => void) => { setTimeout(resolve, ms); });
}

/** Put this directive on the first line of scripts that need an unobstructed screen. */
export function scriptShowsCapsule(source: string): boolean {
  return !/^\s*\/\/\s*@hdcctl no-capsule[ \t]*(?:\r?\n|$)/.test(source);
}

/** The device call stays on ArkTS; the interpreter runs on native async work. */
export class JavaScriptRunner {
  private running: boolean = false;
  private cancelled: boolean = false;
  private debugPaused: boolean = false;

  stop(): void { this.cancelled = true; this.debugPaused = false; if (this.running) { native.scriptCancel(); } }
  continueDebug(): void { this.debugPaused = false; }

  /** Compiles with the same grammar as run(), without executing code or device calls. */
  async checkSyntax(source: string): Promise<JavaScriptResult> {
    if (this.running) { throw new Error('已有 JavaScript 脚本运行中'); }
    this.running = true;
    try { return await native.scriptCheck(source, 5000); }
    finally { this.running = false; }
  }

  async run(source: string, mcp: McpServer, timeoutMs: number = 120000,
    stopFlag: () => boolean = (): boolean => false,
    allowTool: (name: string) => boolean = (_name: string): boolean => true,
    preflight: () => Promise<void> = async (): Promise<void> => {},
    onLog: ((chunk: string) => void) | null = null,
    onBreakpoint: ((snapshot: string) => void) | null = null,
    dispatch: ScriptToolDispatch | null = null): Promise<JavaScriptResult> {
    if (this.running) { throw new Error('已有 JavaScript 脚本运行中'); }
    this.running = true;
    this.cancelled = false;
    let done: boolean = false;
    let watcher: number = -1;
    const token: string = util.generateRandomUUID();
    let emitted: number = 0;
    const publish: (text: string) => void = (text: string): void => {
      if (onLog === null || text.length <= emitted) { return; }
      const chunk: string = text.substring(emitted);
      emitted = text.length;
      try { onLog(chunk); } catch (_) { /* Logging must not interrupt the script. */ }
    };
    let result: JavaScriptResult = { ok: false, value: '', error: '脚本没有返回结果', log: '', logTruncated: false };
    try {
      const promise: Promise<void> = native.scriptStart(source, timeoutMs, token).then((value: JavaScriptResult): void => {
        result = value;
        done = true;
      }).catch((error: Error): void => { result.error = error.message; done = true; });
      watcher = setInterval((): void => {
        if (stopFlag() && !this.cancelled) { this.stop(); }
        if (onLog !== null) {
          try {
            const log = native.scriptGetLog(token);
            if (log !== null) { publish(log.text); }
          } catch (_) { /* Final result still contains the bounded log. */ }
        }
      }, 100);
      while (!done) {
        const request: ScriptRequest | null = native.scriptClaim() as ScriptRequest | null;
        if (request !== null) { await this.execute(mcp, request, (): boolean => done, allowTool, preflight, onBreakpoint, dispatch); }
        else { await pause(25); }
      }
      await promise;
      publish(result.log);
      return result;
    } finally { if (watcher >= 0) { clearInterval(watcher); } this.debugPaused = false; this.running = false; }
  }

  private async execute(mcp: McpServer, request: ScriptRequest, finished: () => boolean,
    allowTool: (name: string) => boolean, preflight: () => Promise<void>,
    onBreakpoint: ((snapshot: string) => void) | null, dispatch: ScriptToolDispatch | null): Promise<void> {
    try {
      if (this.cancelled || finished()) { throw new Error('脚本已停止或超时'); }
      if (request.method === '__debug_pause__') {
        if (onBreakpoint === null) { throw new Error('暂停点只支持在脚本编辑器中运行'); }
        this.debugPaused = true;
        try {
          onBreakpoint(request.args.length > 4096 ? request.args.substring(0, 4096) + '…（已截断）' : request.args);
          while (this.debugPaused && !this.cancelled && !finished()) { await pause(50); }
          if (this.cancelled || finished()) { throw new Error('脚本已停止或超时'); }
          native.scriptComplete(request.id, true, '{"text":"已继续","imageB64":""}', '');
        } finally { this.debugPaused = false; onBreakpoint(''); }
        return;
      }
      // Recursive script execution would deadlock the one-script device queue.
      if (['run_script', 'run_javascript', 'check_javascript', 'execute_script'].includes(request.method)) {
        throw new Error('JavaScript 内不能嵌套运行或检查脚本');
      }
      if (!allowTool(request.method)) { throw new Error('该工具不能在此执行上下文中使用'); }
      await preflight();
      if (this.cancelled || finished()) { throw new Error('脚本已停止或超时'); }
      const parser: JsonParser = new JsonParser();
      const args: JsonVal = parser.parse(request.args);
      if (!parser.valid() || args.type !== JT_OBJ) { throw new Error('设备工具参数必须是 JSON 对象'); }
      const stopped: () => boolean = (): boolean => this.cancelled || finished();
      const out: ToolOut = dispatch === null ? await mcp.callToolPublic(request.method, args, stopped) :
        await dispatch(request.method, args, stopped);
      if (out.isError) { throw new Error(out.text); }
      const payload: DeviceResult = { text: out.text, imageB64: out.imageB64 };
      native.scriptComplete(request.id, true, JSON.stringify(payload), '');
    } catch (error) {
      const message: string = (error as Error).message || '设备调用失败';
      native.scriptComplete(request.id, false, '', message.substring(0, 1024));
    }
  }
}
