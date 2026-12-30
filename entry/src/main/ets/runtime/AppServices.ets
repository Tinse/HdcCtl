import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { preferences } from '@kit.ArkData';
import { screenLock } from '@kit.BasicServicesKit';
import { HdcClient } from '../hdc/HdcClient';
import { Device } from '../hdc/Device';
import { McpServer, ToolOut } from '../hdc/McpServer';
import { JavaScriptRunner, JavaScriptResult, scriptShowsCapsule } from '../hdc/JavaScriptRunner';
import { NativeScheduleStorage } from '../hdc/NativeScheduleStorage';
import { RdbScheduleStorage } from '../hdc/RdbScheduleStorage';
import { ScriptScheduleRepository } from '../hdc/ScriptScheduleRepository';
import { ScriptSchedule } from '../hdc/ScriptSchedulePolicy';
import { ScriptRepository } from '../hdc/ScriptRepository';
import { SavedScript } from '../hdc/ScriptStore';
import { JsonParser, JsonVal } from '../hdc/Json';
import { ScriptInputs } from '../script/ScriptInputs';
import { scriptSdk } from '../script/ScriptSdk';
import { RunService, RunRequest, RunRecord, RunControl, RunExecutionResult } from './RunService';
import { BackgroundGuard } from './BackgroundGuard';
import { ExecutionCapsule } from './ExecutionCapsule';
import { ProcessLifetime } from './ProcessLifetime';

/** Application lifetime services. Views subscribe to these; leaving a tab does
 * not tear down an AI request, the interpreter or the MCP listener. */
export class AppServices {
  private static instance: AppServices | null = null;
  readonly client: HdcClient = new HdcClient();
  readonly device: Device = new Device(this.client);
  readonly runner: JavaScriptRunner = new JavaScriptRunner();
  readonly mcp: McpServer;
  readonly runs: RunService;
  readonly scripts: ScriptRepository;
  readonly schedules: ScriptScheduleRepository;
  private context: common.Context;
  private lease: NativeScheduleStorage;
  private active: RunControl | null = null;
  private ready: Promise<void> | null = null;
  private lifetime: ProcessLifetime;
  private inheritedMutations: number = 0;
  onScriptLog: ((chunk: string) => void) | null = null;
  onBreakpoint: ((snapshot: string) => void) | null = null;

  private constructor(context: common.Context) {
    this.context = context;
    this.lifetime = new ProcessLifetime(context);
    this.lease = new NativeScheduleStorage(context);
    this.schedules = new ScriptScheduleRepository(new RdbScheduleStorage(context));
    this.runs = RunService.get(context);
    this.scripts = ScriptRepository.forContext(context);
    this.mcp = new McpServer(this.device, context);
    this.client.setHostName('HdcCtl');
    this.device.onTransfer = (file: string, received: number, total: number): void => {
      BackgroundGuard.getInstance().reportTransfer(file, received, total);
    };
    this.device.beforeUiAction = async (): Promise<void> => {
      if (this.active !== null && this.active.request.origin === 'schedule' && await screenLock.isScreenLocked()) {
        throw new Error('屏幕已锁定，计划执行已停止');
      }
      await ExecutionCapsule.getInstance().prepareForBackground();
    };
    this.client.commandGuard = (): void => { throw new Error('设备命令必须由运行中心调度'); };
  }

  static get(context: common.Context): AppServices {
    if (AppServices.instance === null) { AppServices.instance = new AppServices(context); }
    return AppServices.instance;
  }

  initialize(): Promise<void> {
    if (this.ready === null) {
      this.ready = this.setup().catch((error: Error): void => { this.ready = null; throw error; });
    }
    return this.ready;
  }

  private async setup(): Promise<void> {
    this.runs.setOwnerIdentity(this.lifetime.id, (id: string): boolean => this.lifetime.isAlive(id));
    await this.runs.initialize();
    await this.scripts.initialize();
    await this.schedules.migrateLegacy();
    const recovery: string | null = this.lease.tryAcquireExecution();
    if (recovery !== null) {
      try { await this.runs.recoverInterrupted(); }
      finally { this.lease.releaseExecution(recovery); }
    }
    this.scripts.setDeleteLease(async (id: string): Promise<string> => {
      if (this.active !== null) {
        if (this.active.request.scriptId === id) { throw new Error('SCRIPT_BUSY: 正在运行的脚本不能删除'); }
        this.inheritedMutations++;
        return 'shared:' + this.active.runId;
      }
      const token: string | null = this.lease.tryAcquireExecution();
      if (token === null) { throw new Error('SCRIPT_BUSY: 另一进程正在执行，请稍后删除'); }
      return token;
    }, async (token: string): Promise<void> => {
      if (token.startsWith('shared:')) { this.inheritedMutations--; }
      else if (!this.lease.releaseExecution(token)) { throw new Error('删除锁释放失败'); }
    });
    this.scripts.setBeforeDelete(async (id: string, _permanent: boolean): Promise<void> => {
      if (await this.runs.hasActiveScript(id)) { throw new Error('SCRIPT_BUSY: 请先停止此脚本的运行，再删除'); }
    });
    this.runs.setLeaseHooks((request: RunRequest, control: RunControl): Promise<string> =>
      this.acquire(request, control), (handle: string): Promise<void> => this.release(handle));
    this.runs.setExecutor((request: RunRequest, control: RunControl): Promise<RunExecutionResult> =>
      this.execute(request, control));
    this.mcp.runService = this.runs;
    this.mcp.ensureConnected = (): Promise<boolean> => this.ensureConnected();
    this.mcp.runJavaScript = async (source: string, timeout: number, stopped: () => boolean,
      control?: RunControl): Promise<string> => {
      const owner: RunControl | null = control === undefined ? this.active : control;
      if (owner === null) { throw new Error('RUN_CONTEXT_REQUIRED'); }
      const result: JavaScriptResult = await this.executeJavaScript(source, timeout, stopped, owner);
      if (!result.ok) { throw new Error(JSON.stringify(result)); }
      return JSON.stringify(result);
    };
    this.mcp.checkJavaScript = async (source: string): Promise<string> => {
      const result: JavaScriptResult = await this.runner.checkSyntax(source);
      if (!result.ok) { throw new Error(result.error); }
      return '{"ok":true,"message":"语法检查通过；脚本未执行"}';
    };
    const prefs: preferences.Preferences = preferences.getPreferencesSync(this.context, { name: 'hdcctl' });
    const saved: preferences.ValueType = prefs.getSync('mcpCode', '');
    if (typeof saved === 'string' && /^[1-9]\d{5}$/.test(saved)) {
      this.mcp.setToken(saved);
      return;
    }
    try {
      const token: string = await this.mcp.newPairingCode();
      prefs.putSync('mcpCode', token);
      await prefs.flush();
      this.mcp.setToken(token);
    } catch (error) {
      // Never fall back to a predictable code. Local scripts and chat can
      // still start if the platform random source or preference write fails.
      this.mcp.setToken('');
    }
  }

  private async acquire(request: RunRequest, control: RunControl): Promise<string> {
    control.checkpoint();
    const handle: string | null = this.lease.tryAcquireExecution();
    if (handle === null) { throw new Error('DEVICE_BUSY: 另一进程正在操作设备，请等待其结束'); }
    try {
      this.active = control;
      this.client.commandGuard = (): void => {
        if (this.active !== control) { throw new Error('RUN_GENERATION_EXPIRED'); }
        control.checkpoint();
      };
      this.client.commandSentAudit = async (channel: number): Promise<void> => {
        await control.append('dispatched', '设备传输完成 · 通道 ' + channel);
      };
      await this.runs.recoverInterrupted();
      for (const task of await this.schedules.list()) {
        if (task.state === 'claimed') { await this.schedules.markInterrupted(task.id, task.claimToken); }
      }
      await BackgroundGuard.getInstance().acquire(control.runId);
      await ExecutionCapsule.getInstance().acquire(control.runId, request.kind === 'script' && scriptShowsCapsule(request.source));
      ExecutionCapsule.getInstance().onStop = (): void => {
        this.runs.cancel(control.runId).catch((error: Error): void => console.error(error.message));
      };
      return handle;
    } catch (error) {
      await this.release(handle);
      throw error as Error;
    }
  }

  private async release(handle: string): Promise<void> {
    while (this.inheritedMutations > 0) {
      await new Promise<void>((resolve: () => void): void => { setTimeout(resolve, 10); });
    }
    const control: RunControl | null = this.active;
    this.active = null;
    this.client.commandSentAudit = null;
    this.client.commandGuard = (): void => { throw new Error('设备命令必须由运行中心调度'); };
    try {
      if (control !== null) {
        try { await ExecutionCapsule.getInstance().release(control.runId); }
        finally { await BackgroundGuard.getInstance().release(control.runId); }
      }
    } finally {
      if (!this.lease.releaseExecution(handle)) { throw new Error('设备执行锁释放失败'); }
    }
  }

  async ensureConnected(): Promise<boolean> {
    if (this.client.isReady()) { return true; }
    const port: number | undefined = AppStorage.get<number>('hdcPort');
    if (port === undefined || port < 1 || port > 65535) { throw new Error('请先在设备页设置无线调试端口'); }
    await this.client.connect(this.context, port);
    return this.client.isReady();
  }

  private async execute(request: RunRequest, control: RunControl): Promise<RunExecutionResult> {
    const result: RunExecutionResult = new RunExecutionResult();
    if (request.scriptId) {
      const snapshot: SavedScript = await this.scripts.getRevision(request.scriptId, request.revision);
      if (snapshot.content !== request.source || snapshot.language !== request.language) { throw new Error('SCRIPT_SNAPSHOT_MISMATCH'); }
    }
    if (request.language === 'javascript') {
      const js: JavaScriptResult = await this.executeJavaScript(request.source, request.timeoutMs,
        (): boolean => control.isCancelled(), control);
      result.text = JSON.stringify(js); result.isError = !js.ok;
    } else if (request.language === 'steps-v1') {
      const args: JsonVal = new JsonParser().parse('{"script":' + JSON.stringify(request.source) + '}');
      const out: ToolOut = await this.mcp.callToolPublic('run_script', args, (): boolean => control.isCancelled(), control);
      result.text = out.text; result.isError = out.isError; result.imageB64 = out.imageB64;
    } else { throw new Error('SCRIPT_LANGUAGE_REQUIRED: 请先确认旧脚本的语言并保存'); }
    // A later failed read does not invalidate an already acknowledged tap.
    // The dispatcher records unknown writes even if the script catches them.
    result.effectStatus = control.effectStatus();
    if (result.effectStatus === 'none' && control.didDispatch()) { result.effectStatus = 'unknown'; }
    return result;
  }

  private async executeJavaScript(source: string, timeout: number, stopped: () => boolean,
    control: RunControl): Promise<JavaScriptResult> {
    const request: RunRequest = control.request;
    const sdk: string = scriptSdk(request.parametersJson, control.runId, request.scriptId);
    const executable: string = sdk + source;
    if (new util.TextEncoder().encodeInto(executable).byteLength > 256 * 1024) {
      throw new Error('SCRIPT_PAYLOAD_TOO_LARGE: 脚本与参数合计超过 256 KiB');
    }
    return this.runner.run(executable, this.mcp, timeout, stopped,
      (_name: string): boolean => true, (): Promise<void> => control.refresh(),
      (chunk: string): void => {
        if (this.onScriptLog !== null) { this.onScriptLog(chunk); }
        control.append('log', chunk).catch((error: Error): void => console.error(error.message));
      }, request.origin === 'app' || request.origin === 'draft' ? this.onBreakpoint : null,
      (name: string, args: JsonVal, cancelled: () => boolean): Promise<ToolOut> =>
        this.mcp.callToolPublic(name, args, cancelled, control));
  }

  async startScript(item: SavedScript, inputs: string, draft: boolean = false): Promise<RunRecord> {
    await this.initialize();
    let selected: SavedScript = item;
    if (!draft) {
      const saved: SavedScript = await this.scripts.getRevision(item.id, item.revision);
      if (saved.content !== item.content || saved.language !== item.language) { throw new Error('保存版本已变化，请重新读取脚本'); }
      selected = saved;
    }
    const request: RunRequest = new RunRequest();
    request.title = selected.name + (draft ? ' · 草稿' : '');
    request.source = selected.content; request.language = selected.language;
    if (request.language === 'steps-v1') { request.timeoutMs = 120000; }
    request.scriptId = draft ? '' : selected.id; request.revision = draft ? 0 : selected.revision;
    request.parametersJson = ScriptInputs.validate(selected.inputSchema, inputs);
    request.origin = draft ? 'draft' : 'app';
    if (request.language === 'unknown') { throw new Error('请先确认脚本语言并保存'); }
    return this.runs.start(request);
  }

  async startScheduled(task: ScriptSchedule, stopped: () => boolean): Promise<RunRecord> {
    await this.initialize();
    const request: RunRequest = new RunRequest();
    request.title = task.name || '定时脚本'; request.origin = 'schedule';
    request.principalId = task.principalId;
    request.scriptId = task.scriptId; request.revision = task.scriptVersion;
    request.source = task.scriptContent; request.language = task.language;
    request.parametersJson = task.parametersJson; request.timeoutMs = 90000;
    request.idempotencyKey = 'schedule:' + task.occurrenceId;
    return this.runs.start(request, async (_request: RunRequest, control: RunControl): Promise<RunExecutionResult> => {
      control.setStopObserver(stopped); control.checkpoint();
      this.scripts.get(task.scriptId);
      const snapshot: SavedScript = await this.scripts.getRevision(task.scriptId, task.scriptVersion);
      if (snapshot.content !== task.scriptContent || snapshot.language !== task.language) { throw new Error('计划快照与保存版本不一致'); }
      ScriptInputs.validate(snapshot.inputSchema, task.parametersJson);
      const claim = await this.schedules.claim(task.id, control.runId, Date.now(), snapshot.revision, false, task.occurrenceId);
      if (!claim.acquired) { throw new Error('计划未执行：' + claim.state); }
      try {
        if (await screenLock.isScreenLocked()) { throw new Error('屏幕已锁定，计划未执行'); }
        await this.client.connect(this.context, task.hdcPort, 15000, false);
        const result: RunExecutionResult = await this.execute(request, control);
        await this.schedules.finish(task.id, control.runId, !result.isError && !control.isCancelled(), result.text.substring(0, 2048));
        return result;
      } catch (error) {
        await this.schedules.finish(task.id, control.runId, false, error instanceof Error ? error.message.substring(0, 2048) : '计划运行失败');
        throw error as Error;
      }
    });
  }

  async manual<T>(title: string, operation: () => Promise<T>, readOnly: boolean = false): Promise<T> {
    await this.initialize();
    const request: RunRequest = new RunRequest(); request.title = title; request.kind = 'manual';
    request.timeoutMs = 120000;
    request.readOnly = readOnly;
    let value: T | null = null;
    const record: RunRecord = await this.runs.runAndWait(request,
      async (_request: RunRequest, control: RunControl): Promise<RunExecutionResult> => {
        await control.refresh();
        await control.append('dispatch_intent', title);
        if (!readOnly) { control.markDispatched(); }
        value = await operation();
        await control.append('confirmed', title);
        const result: RunExecutionResult = new RunExecutionResult(); result.effectStatus = readOnly ? 'none' : 'confirmed';
        return result;
      });
    if (record.state !== 'succeeded') { throw new Error(record.result.text || record.state); }
    return value as T;
  }

  async stopCurrent(): Promise<void> { if (this.active !== null) { await this.runs.cancel(this.active.runId); } }
}
