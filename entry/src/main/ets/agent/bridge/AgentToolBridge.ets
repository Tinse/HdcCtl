/*
 * SPDX-License-Identifier: Apache-2.0
 * DSH claim/finish integration adapted for HdcCtl from shuwei-ai/swai
 * entry/src/main/ets/agent/dsh/DshToolBridge.ets, commit
 * cf77620bb6912bea1041b2d3b1082121ff2431d3. Changes: reuse the existing MCP
 * registry, authenticated transport, cooperative cancellation, shared owners,
 * and file-backed lossless results instead of the upstream fixed-size payload.
 */
import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { fileIo as fs } from '@kit.CoreFileKit';
import { McpServer, ToolOut, jsonStr } from '../../hdc/McpServer';
import { JT_ARR, JT_NUM, JT_OBJ, JsonParser, JsonVal } from '../../hdc/Json';
import { BackgroundGuard } from '../../runtime/BackgroundGuard';
import { ExecutionCapsule } from '../../runtime/ExecutionCapsule';
import { AgentBrowserService } from '../AgentBrowserService';
import { PhoneCalendar } from '../PhoneCalendar';
import { AgentSshService } from '../AgentSshService';
import { PythonRuntime } from '../runtime/PythonRuntime';
import {
  DshToolClaimResult, DshToolFinishInput, dshHostClaimNative,
  dshHostFinishNative, dshHostIsCancelled, dshHostTryLockFileNative
} from '../native/AgentNative';

const INLINE_LIMIT: number = 40 * 1024;
const RESULT_TTL_MS: number = 24 * 60 * 60 * 1000;
const UI_TOOLS: string[] = [
  'shell', 'screenshot', 'screen_ocr', 'get_ui_tree', 'tap', 'long_press', 'double_tap',
  'swipe', 'drag', 'fling', 'press_key', 'input_text', 'tap_text', 'wait_for_text',
  'clipboard_set', 'launch_app', 'stop_app', 'clear_app_data', 'install_app',
  'uninstall_app', 'wake_up', 'lock_screen', 'screen_timeout', 'run_script', 'wait'
];

export class AgentBridgeActivity {
  event: string = '';
  runId: string = '';
  text: string = '';
}

class AgentToolPayload {
  version: number = 1;
  isError: boolean = false;
  text: string = '';
  imagePath: string = '';
  imageMimeType: string = '';
}

/** One bridge for the real DSH Node engine. MCP HTTP listening is not required. */
export class AgentToolBridge {
  private static instance: AgentToolBridge = new AgentToolBridge();
  onActivity: ((event: AgentBridgeActivity) => void) | null = null;
  private mcp: McpServer | null = null;
  private root: string = '';
  private resultsRoot: string = '';
  private tools: Set<string> = new Set<string>();
  private running: boolean = false;
  private epoch: number = 0;
  private uiTail: Promise<void> = Promise.resolve();
  private inFlight: Set<string> = new Set<string>();
  private activeRuns: Set<string> = new Set<string>();
  private encoder: util.TextEncoder = new util.TextEncoder();

  static getInstance(): AgentToolBridge {
    return AgentToolBridge.instance;
  }

  async init(ctx: common.UIAbilityContext, mcp: McpServer): Promise<void> {
    if (this.running) {
      await this.stop();
    }
    this.mcp = mcp;
    PythonRuntime.getInstance().init(ctx);
    PhoneCalendar.getInstance().init(ctx);
    AgentSshService.getInstance().init(ctx);
    this.root = ctx.filesDir + '/agent/bridge';
    this.resultsRoot = this.root + '/results';
    fs.mkdirSync(this.resultsRoot, true);
    const definitions: string = mcp.toolsJsonForLlm();
    const parser: JsonParser = new JsonParser();
    const parsed: JsonVal = parser.parse(definitions);
    if (!parser.valid() || parsed.type !== JT_ARR) {
      throw new Error('MCP 工具定义无效，无法初始化 DSH');
    }
    this.tools.clear();
    for (const definition of parsed.arr) {
      const fn: JsonVal | null = definition.get('function');
      if (fn !== null && fn.type === JT_OBJ && fn.getStr('name').length > 0) {
        this.tools.add(fn.getStr('name'));
      }
    }
    const manifest: string = '{"version":1,"resultsRoot":' + jsonStr(this.resultsRoot) +
      ',"tools":' + definitions + '}';
    this.writeText(this.manifestPath() + '.tmp', manifest);
    fs.renameSync(this.manifestPath() + '.tmp', this.manifestPath());
    this.cleanupExpiredResults();
    this.log('initialized tools=' + this.tools.size);
  }

  manifestPath(): string {
    return this.root + '/mcp-tools.json';
  }

  isRunning(): boolean {
    return this.running;
  }

  start(): void {
    if (this.running) {
      return;
    }
    if (this.mcp === null || this.tools.size === 0) {
      throw new Error('DSH 工具桥尚未初始化');
    }
    this.running = true;
    const epoch: number = ++this.epoch;
    this.poll(epoch).catch((error: Error): void => {
      this.log('claim loop failed: ' + error.message);
    });
  }

  async stop(): Promise<void> {
    this.running = false;
    this.epoch++;
    const runs: string[] = Array.from(this.activeRuns);
    this.activeRuns.clear();
    for (const owner of runs) {
      await this.releaseOwner(owner);
    }
    // In-flight calls observe the epoch through stopFlag and release their own
    // owners in finally; stopping a bridge does not stop an independent MCP run.
    this.log('stopped; pending tools=' + this.inFlight.size);
  }

  private async poll(epoch: number): Promise<void> {
    while (this.running && this.epoch === epoch) {
      try {
        const claim: DshToolClaimResult | null = await dshHostClaimNative(250);
        if (claim !== null) {
          if (!this.running || this.epoch !== epoch) {
            this.finishError(claim.requestId, 'DSH 工具桥已停止');
          } else {
            this.dispatch(claim, epoch);
          }
        } else {
          // A native host that is still starting may return null immediately.
          // Yield instead of spinning microtasks on the ArkTS UI thread.
          await new Promise<void>((resolve: () => void): void => { setTimeout(resolve, 25); });
        }
      } catch (error) {
        this.log('claim: ' + (error as Error).message);
        await new Promise<void>((resolve: () => void): void => { setTimeout(resolve, 300); });
      }
    }
  }

  private dispatch(claim: DshToolClaimResult, epoch: number): void {
    if (this.inFlight.has(claim.requestId)) {
      this.log('ignored duplicate request');
      return;
    }
    this.inFlight.add(claim.requestId);
    let args: JsonVal;
    try {
      JSON.parse(claim.argsJson);
      const parser: JsonParser = new JsonParser();
      args = parser.parse(claim.argsJson);
      if (!parser.valid() || args.type !== JT_OBJ) {
        throw new Error('工具参数必须是 JSON 对象');
      }
    } catch (error) {
      this.inFlight.delete(claim.requestId);
      this.finishError(claim.requestId, (error as Error).message);
      return;
    }
    const execute = async (): Promise<void> => {
      try {
        if (this.cancelled(claim, epoch)) {
          throw new Error('请求已取消或超时');
        }
        if (claim.tool === 'hdcctl_activity') {
          this.handleActivity(args, epoch);
          this.finishSuccess(claim.requestId, '{"accepted":true}');
        } else if (claim.tool === 'hdcctl_mcp') {
          await this.executeMcp(claim, args, epoch);
        } else if (claim.tool === 'hdcctl_python') {
          await this.executePython(claim, args, epoch);
        } else if (claim.tool === 'hdcctl_flock') {
          const fd: JsonVal | null = args.get('fd');
          if (fd === null || fd.type !== JT_NUM || !Number.isInteger(fd.num) || fd.num < 0 || fd.num > 2147483647) {
            throw new Error('flock 需要有效的文件描述符');
          }
          const errno: number = dshHostTryLockFileNative(fd.num);
          this.finishSuccess(claim.requestId, '{"errno":' + errno + '}');
        } else if (claim.tool === 'hdcctl_ssh_profile') {
          this.finishSuccess(claim.requestId, AgentSshService.getInstance().profileJson());
        } else if (claim.tool === 'hdcctl_calendar') {
          const owner: string = 'dsh-calendar-' + epoch + '-' + claim.requestId;
          try {
            await BackgroundGuard.getInstance().acquire(owner);
            await ExecutionCapsule.getInstance().acquire(owner);
            ExecutionCapsule.getInstance().updateStatus('DSH · 日历');
            const output: string = await PhoneCalendar.getInstance().execute(args,
              (): boolean => this.cancelled(claim, epoch));
            this.finishSuccess(claim.requestId, output);
          } finally { await this.releaseOwner(owner); }
        } else if (claim.tool === 'hdcctl_browser') {
          const owner: string = 'dsh-browser-' + epoch + '-' + claim.requestId;
          try {
            await BackgroundGuard.getInstance().acquire(owner);
            await ExecutionCapsule.getInstance().acquire(owner);
            ExecutionCapsule.getInstance().updateStatus('DSH · 浏览器');
            const output: string = await AgentBrowserService.getInstance().execute(args,
              (): boolean => this.cancelled(claim, epoch));
            this.finishSuccess(claim.requestId, output);
          } finally {
            await this.releaseOwner(owner);
          }
        } else {
          throw new Error('未知宿主工具路由: ' + claim.tool);
        }
      } catch (error) {
        this.finishError(claim.requestId, (error as Error).message);
      } finally {
        this.inFlight.delete(claim.requestId);
      }
    };
    if (claim.tool === 'hdcctl_browser' || (claim.tool === 'hdcctl_mcp' && UI_TOOLS.includes(args.getStr('name')))) {
      // All device UI operations share this queue, while file/skill/native
      // service calls remain independent (important for future script callbacks).
      this.uiTail = this.uiTail.then(execute, execute);
    } else {
      execute();
    }
  }

  private cancelled(claim: DshToolClaimResult, epoch: number): boolean {
    if (!this.running || this.epoch !== epoch ||
      !Number.isFinite(claim.deadlineMs) || claim.deadlineMs <= Date.now()) {
      return true;
    }
    try {
      return dshHostIsCancelled(claim.requestId);
    } catch (_error) {
      // Losing the native request state must never authorize a device action.
      return true;
    }
  }

  private async executePython(claim: DshToolClaimResult, args: JsonVal, epoch: number): Promise<void> {
    // The Python parent never owns uiTail: hdc.call children re-enter this
    // dispatcher and acquire the UI queue only for the actual device operation.
    const owner: string = 'dsh-python-' + epoch + '-' + claim.requestId;
    try {
      await BackgroundGuard.getInstance().acquire(owner);
      if (this.cancelled(claim, epoch)) { throw new Error('Python 请求已取消'); }
      await ExecutionCapsule.getInstance().acquire(owner);
      if (this.cancelled(claim, epoch)) { throw new Error('Python 请求已取消'); }
      ExecutionCapsule.getInstance().updateStatus('DSH · Python');
      const result: string = await PythonRuntime.getInstance().execute(claim.requestId, args,
        (): boolean => this.cancelled(claim, epoch));
      if (this.cancelled(claim, epoch)) { throw new Error('Python 请求已取消'); }
      this.finishSuccess(claim.requestId, result);
    } finally { await this.releaseOwner(owner); }
  }

  private async executeMcp(claim: DshToolClaimResult, args: JsonVal, epoch: number): Promise<void> {
    const name: string = args.getStr('name');
    if (!this.tools.has(name) || this.mcp === null) {
      throw new Error('未注册的 HdcCtl 工具: ' + name);
    }
    const parameters: JsonVal | null = args.get('arguments');
    if (parameters === null || parameters.type !== JT_OBJ) {
      throw new Error('arguments 必须为对象');
    }
    const owner: string = 'dsh-tool-' + epoch + '-' + claim.requestId;
    const mcp: McpServer = this.mcp;
    const files: string[] = [];
    try {
      await BackgroundGuard.getInstance().acquire(owner);
      if (this.cancelled(claim, epoch)) {
        throw new Error('请求已取消或超时');
      }
      await ExecutionCapsule.getInstance().acquire(owner);
      if (this.cancelled(claim, epoch)) {
        throw new Error('请求已取消或超时');
      }
      ExecutionCapsule.getInstance().updateStatus('DSH · ' + name);
      const result: ToolOut = await mcp.callToolPublic(name, parameters,
        (): boolean => this.cancelled(claim, epoch));
      if (this.cancelled(claim, epoch)) {
        throw new Error('请求已取消；已发出的单步系统命令可能已完成');
      }
      const payload: AgentToolPayload = new AgentToolPayload();
      payload.isError = result.isError;
      payload.text = result.text;
      if (result.imageB64.length > 0) {
        const imagePath: string = this.resultPath('.jpg');
        files.push(imagePath);
        this.writeBytes(imagePath, new util.Base64Helper().decodeSync(result.imageB64));
        payload.imagePath = imagePath;
        payload.imageMimeType = 'image/jpeg';
      }
      let output: string = JSON.stringify(payload);
      if (this.encoder.encodeInto(output).byteLength > INLINE_LIMIT) {
        const path: string = this.resultPath('.json');
        files.push(path);
        this.writeText(path, output);
        output = '{"version":1,"payloadPath":' + jsonStr(path) + '}';
      }
      if (!this.finishSuccess(claim.requestId, output)) {
        this.removeFiles(files);
      }
    } catch (error) {
      this.removeFiles(files);
      throw error as Error;
    } finally {
      await this.releaseOwner(owner);
    }
  }

  private handleActivity(args: JsonVal, epoch: number): void {
    const event: string = args.getStr('event');
    const runId: string = args.getStr('runId');
    if (!/^[a-zA-Z0-9_-]{1,96}$/.test(runId) ||
      !['start', 'status', 'end', 'error'].includes(event)) {
      throw new Error('DSH 生命周期事件无效');
    }
    const activity: AgentBridgeActivity = new AgentBridgeActivity();
    activity.event = event;
    activity.runId = runId;
    activity.text = args.getStr('text').slice(0, 120);
    const owner: string = 'dsh-run-' + epoch + '-' + runId;
    if (event === 'start') {
      this.activeRuns.add(owner);
      this.acquireRun(owner, epoch).catch((error: Error): void => this.log('run guard: ' + error.message));
    } else if (event === 'end' || event === 'error') {
      this.activeRuns.delete(owner);
      this.releaseOwner(owner).catch((error: Error): void => this.log('run release: ' + error.message));
    }
    if (activity.text.length > 0 && (event === 'start' || event === 'status')) {
      ExecutionCapsule.getInstance().updateStatus(activity.text);
    }
    if (this.onActivity !== null) {
      try { this.onActivity(activity); } catch (error) { this.log('activity callback: ' + (error as Error).message); }
    }
  }

  private async acquireRun(owner: string, epoch: number): Promise<void> {
    await BackgroundGuard.getInstance().acquire(owner);
    if (!this.activeRuns.has(owner) || !this.running || this.epoch !== epoch) {
      await this.releaseOwner(owner);
      return;
    }
    await ExecutionCapsule.getInstance().acquire(owner);
    if (!this.activeRuns.has(owner) || !this.running || this.epoch !== epoch) {
      await this.releaseOwner(owner);
    }
  }

  private async releaseOwner(owner: string): Promise<void> {
    try { await ExecutionCapsule.getInstance().release(owner); }
    finally { await BackgroundGuard.getInstance().release(owner); }
  }

  private finishSuccess(requestId: string, output: string): boolean {
    const result: DshToolFinishInput = { requestId: requestId, success: true, output: output, error: '', exitCode: 0 };
    return dshHostFinishNative(result);
  }

  private finishError(requestId: string, message: string): void {
    const result: DshToolFinishInput = {
      requestId: requestId, success: false, output: '', error: message.slice(0, 2000), exitCode: 1
    };
    try { dshHostFinishNative(result); } catch (error) { this.log('finish: ' + (error as Error).message); }
  }

  private resultPath(extension: string): string {
    return this.resultsRoot + '/hdc-' + Date.now() + '-' + util.generateRandomUUID() + extension;
  }

  private writeText(path: string, value: string): void {
    this.writeBytes(path, this.encoder.encodeInto(value));
  }

  private writeBytes(path: string, bytes: Uint8Array): void {
    const file: fs.File = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    try {
      const written: number = fs.writeSync(file.fd,
        bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength));
      if (written !== bytes.byteLength) {
        throw new Error('DSH 共享结果写入不完整');
      }
    } finally {
      fs.closeSync(file);
    }
  }

  private removeFiles(paths: string[]): void {
    for (const path of paths) {
      try { fs.unlinkSync(path); } catch (_error) {}
    }
  }

  private cleanupExpiredResults(): void {
    try {
      for (const name of fs.listFileSync(this.resultsRoot)) {
        // Only our generated flat files are eligible for expiry. No recursive
        // deletion, and no path from an incoming tool argument is accepted.
        const match: RegExpMatchArray | null = name.match(/^hdc-(\d+)-[a-fA-F0-9-]+\.(json|jpg)$/);
        if (match !== null && Date.now() - Number(match[1]) > RESULT_TTL_MS) {
          this.removeFiles([this.resultsRoot + '/' + name]);
        }
      }
    } catch (error) {
      this.log('result expiry: ' + (error as Error).message);
    }
  }

  private log(message: string): void {
    console.info('[AgentToolBridge] ' + message);
  }
}
