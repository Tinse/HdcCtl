import { ScriptWorkspace } from '../components/ScriptWorkspace';
import { ChatWorkspace } from '../components/ChatWorkspace';
import { ChatService } from '../chat/ChatService';
import { RunCenter, runLabel } from '../components/RunCenter';
import { McpClientsPanel } from '../components/McpClientsPanel';
import { McpToolCatalog } from '../components/McpToolCatalog';
import { AppServices } from '../runtime/AppServices';
import { RunRecord } from '../runtime/RunService';
import { SavedScript, ScriptWriteInput } from '../hdc/ScriptStore';
import { ConfigurationConstant } from '@kit.AbilityKit';
import { BackgroundGuard, BackgroundModeChoice } from '../runtime/BackgroundGuard';
import { ExecutionCapsule } from '../runtime/ExecutionCapsule';
import { LengthMetrics } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { image } from '@kit.ImageKit';
import { http } from '@kit.NetworkKit';
import { pasteboard } from '@kit.BasicServicesKit';
import { preferences } from '@kit.ArkData';
import { HdcClient, HdcState, errText } from '../hdc/HdcClient';
import { Device, ForegroundApp, ScreenShot, UiNode } from '../hdc/Device';
import { HdcAuth } from '../hdc/HdcAuth';
import { McpServer } from '../hdc/McpServer';
import { execScriptLine } from '../hdc/Script';
import { JavaScriptRunner, JavaScriptResult, scriptShowsCapsule } from '../hdc/JavaScriptRunner';
import { ScriptRecorder } from '../hdc/ScriptRecorder';
import { NativeScheduleStorage } from '../hdc/NativeScheduleStorage';
import { ScriptScheduleRepository } from '../hdc/ScriptScheduleRepository';
import { ScheduledExecutor } from '../hdc/ScheduledExecutor';
import { ScheduledDeviceRunner } from '../hdc/ScheduledDeviceRunner';
import { SystemSchedule } from '../hdc/SystemSchedule';
import { JT_ARR, JT_OBJ, JsonParser, JsonVal } from '../hdc/Json';

const MAX_LOG: number = 400;

const SAMPLE_SCRIPT: string = '# 每行一条指令：tap/long/double/swipe/back/home/delay/text/start/kill/screen/shell\n' +
  '# 打开计算器并计算 1+2=（坐标按 1316×2832 实机计算器按键中心）\n' +
  'start com.huawei.hmos.calculator CalculatorAbility\n' +
  'delay 1500\n' +
  'tap 190 1195\n' +
  'delay 300\n' +
  'tap 187 2160\n' +
  'delay 300\n' +
  'tap 1140 1830\n' +
  'delay 300\n' +
  'tap 515 2160\n' +
  'delay 300\n' +
  'tap 1140 2300\n' +
  'delay 800\n' +
  'screen\n';

function sleep(ms: number): Promise<void> {
  return new Promise<void>((resolve: () => void) => {
    setTimeout(resolve, ms);
  });
}

@Entry
@Component
struct Index {
  @State activeArea: number = 0;
  @State private servicesReady: boolean = false;
  @State private initError: string = '';
  @State private panel: string = '';
  @State private currentRunId: string = '';
  @State private appearance: string = 'system';
  private services: AppServices | null = null;
  private chatService: ChatService | null = null;
  @StorageProp('bgStatus') bgStatus: string = '尚未启动';
  @StorageProp('bgError') bgError: string = '';
  @StorageProp('bgMode') bgMode: string = 'dataTransfer';
  @StorageProp('bgOwners') bgOwners: string = '';
  @StorageProp('capsuleEnabled') capsuleEnabled: boolean = false;
  @StorageProp('capsuleStatus') capsuleStatus: string = '尚未启动';
  private bgModes: BackgroundModeChoice[] = ['dataTransfer', 'location', 'taskKeeping', 'off'];
  private bgOptions: SelectOption[] = [{ value: '数据传输 + 短时兜底' }, { value: '定位兼容（可选）' },
    { value: '计算任务（设备支持时）' }, { value: '关闭后台保护' }];
  @State portText: string = '';
  @State statusText: string = '开启无线调试后，输入端口即可连接';
  @State connected: boolean = false;
  @State selectedTab: number = 0;
  @State private recording: boolean = false;
  @State private recordedCount: number = 0;
  @State showTools: boolean = false;
  @State statusColor: ResourceColor = $r('app.color.v2_warning');
  @State logLines: string[] = [];
  @State pixelMap: image.PixelMap | null = null;
  @State imgW: number = 0;
  @State imgH: number = 0;
  @State compW: number = 0;
  @State compH: number = 0;
  @State busy: boolean = false;
  @State touchMap: boolean = true;
  @State xText: string = '660';
  @State yText: string = '1400';
  @State swipeText: string = '660 2000 660 800 800';
  @State bundleText: string = 'com.huawei.hmos.calculator';
  @State abilityText: string = 'CalculatorAbility';
  @State cmdText: string = 'param get const.product.model';
  @State scriptText: string = SAMPLE_SCRIPT;
  @State uiNodes: UiNode[] = [];
  @State fgText: string = '';
  @State apps: string[] = [];
  @State fpText: string = '';
  @State running: boolean = false;
  @State private debugPaused: boolean = false;
  @State private debugSnapshot: string = '';
  @State runIndex: number = -1;
  @State scriptRunStatus: string = '';
  @State scriptRunFailed: boolean = false;
  private scriptScroller: Scroller = new Scroller();
  @State trafficText: string = '';
  @State mcpPortText: string = '8899';
  @State mcpRunning: boolean = false;
  @State mcpCode: string = '';
  @State mcpUrl: string = '';
  @State mcpStats: string = '';
  @State mcpCalls: string[] = [];
  @State mcpToolCount: number = 0;
  @State mcpTools: string[] = [];
  private ctx: common.UIAbilityContext | null = null;
  private client: HdcClient = new HdcClient();
  private dev: Device = new Device(this.client);
  private mcp: McpServer | null = null;
  private jsRunner: JavaScriptRunner = new JavaScriptRunner();
  private recorder: ScriptRecorder = new ScriptRecorder();
  private scheduleRepository: ScriptScheduleRepository | null = null;
  private scheduleExecutor: ScheduledExecutor | null = null;
  private scheduledDeviceRunner: ScheduledDeviceRunner | null = null;
  private systemSchedule: SystemSchedule | null = null;
  private recordingEpoch: number = 0;
  private jsRequestSerial: number = 0;
  private stopFlag: boolean = false;
  private downX: number = 0;
  private downY: number = 0;
  private downT: number = 0;
  private injectGuardUntil: number = 0;
  private scor: Scroller = new Scroller();
  private tabsCtl: TabsController = new TabsController();

  aboutToAppear(): void {
    this.ctx = getContext(this) as common.UIAbilityContext;
    PersistentStorage.persistProp('hdcPort', 0);
    PersistentStorage.persistProp('mcpPort', 8899);
    PersistentStorage.persistProp('appearance', 'system');
    this.portText = String(AppStorage.get<number>('hdcPort') || '');
    this.mcpPortText = String(AppStorage.get<number>('mcpPort') || 8899);
    this.appearance = AppStorage.get<string>('appearance') || 'system';
    ExecutionCapsule.getInstance().init(this.ctx, this.getUIContext());
    this.initializeServices();
  }

  private async initializeServices(): Promise<void> {
    if (this.ctx === null) { return; }
    try {
      const services: AppServices = AppServices.get(this.ctx);
      this.services = services;
      this.client = services.client; this.dev = services.device; this.mcp = services.mcp;
      this.jsRunner = services.runner;
      this.client.onState = (state: HdcState, message: string): void => this.applyState(state, message);
      this.client.onNotice = (message: string): void => this.log(message);
      this.client.onTraffic = (rx: number, tx: number): void => {
        this.trafficText = '收 ' + Math.round(rx / 1024) + 'KB  发 ' + Math.round(tx / 1024) + 'KB';
      };
      this.mcp.onLog = (line: string): void => { this.log(line); this.refreshMcpState(); };
      services.onScriptLog = (chunk: string): void => this.log(chunk);
      services.onBreakpoint = (snapshot: string): void => { this.debugSnapshot = snapshot; this.debugPaused = !!snapshot; };
      await services.initialize();
      this.mcpCode = this.mcp.tokenCode();
      this.chatService = ChatService.get(this.ctx, this.mcp);
      await this.chatService.initialize();
      this.connected = this.client.isReady();
      this.refreshMcpState(); this.servicesReady = true; this.initError = '';
    } catch (error) { this.initError = errText(error); this.log(this.initError); }
  }

  aboutToDisappear(): void {
    this.stopRecording();
    this.client.onState = (): void => {};
    this.client.onNotice = (): void => {};
    this.client.onTraffic = (): void => {};
    if (this.mcp !== null) { this.mcp.onLog = (): void => {}; }
    if (this.services !== null) { this.services.onScriptLog = null; this.services.onBreakpoint = null; }
  }

  onBackPress(): boolean {
    if (this.panel) { this.panel = ''; return true; }
    return false;
  }

  private applyState(s: HdcState, msg: string): void {
    this.statusText = msg;
    this.connected = s === HdcState.Ready;
    if (s === HdcState.Ready) {
      this.statusColor = $r('app.color.v2_accent');
    } else if (s === HdcState.Error) {
      this.statusColor = $r('app.color.v2_error');
    } else {
      this.statusColor = $r('app.color.v2_warning');
    }
    this.log('状态: ' + msg);
  }

  private log(line: string): void {
    const d: Date = new Date();
    const ts: string = d.getHours().toString().padStart(2, '0') + ':' + d.getMinutes().toString().padStart(2, '0') + ':' +
    d.getSeconds().toString().padStart(2, '0');
    this.logLines.push(ts + '  ' + line);
    console.info('[HdcCtl] ' + line);
    if (this.logLines.length > MAX_LOG) {
      this.logLines.splice(0, this.logLines.length - MAX_LOG);
    }
    try {
      this.scor.scrollEdge(Edge.Bottom);
    } catch (e) {
      // 日志页未挂载时忽略
    }
  }

  private async run(label: string, op: () => Promise<string>, showOutput: boolean = true): Promise<void> {
    this.busy = true;
    try {
      if (this.services === null) { throw new Error('服务尚未就绪'); }
      const out: string = await this.services.manual(label, op, ['UI树', '前台应用', '应用列表', '设备信息'].includes(label));
      const t: string = out.trim();
      if (showOutput) {
        this.log(label + (t.length > 0 ? ' → ' + t.substring(0, 400) : ' OK'));
      }
    } catch (e) {
      this.log(label + ' 失败: ' + errText(e));
    }
    this.busy = false;
  }

  private async recordedAction(method: string, args: string, op: () => Promise<string>): Promise<string> {
    const epoch: number = this.recordingEpoch;
    const shouldRecord: boolean = this.recording;
    const started: number = Date.now();
    const result: string = await op();
    if (shouldRecord && this.recording && epoch === this.recordingEpoch) {
      if (this.recorder.record(method, args, started, Date.now())) { this.recordedCount = this.recorder.count; }
      else { this.recording = false; this.recordingEpoch++; this.log('录制已停止：间隔超过两分钟或脚本达到长度上限'); }
    }
    return result;
  }

  private startRecording(): void {
    if (!this.connected || this.busy || this.running) { return; }
    if (this.recordedCount > 0) {
      AlertDialog.show({ title: '开始新的录制？', message: '此前未放入编辑器的录制内容会被替换。',
        primaryButton: { value: '取消', action: () => {} },
        secondaryButton: { value: '开始录制', action: () => { this.beginRecording(); } } });
      return;
    }
    this.beginRecording();
  }

  private beginRecording(): void {
    if (!this.connected || this.busy || this.running) { return; }
    this.recorder.start(this.imgW, this.imgH, Date.now());
    this.recordedCount = 0; this.recordingEpoch++; this.recording = true;
    this.log('开始录制 HdcCtl 内的操作');
  }

  private stopRecording(): void { this.recording = false; this.recordingEpoch++; }

  private useRecording(): void {
    if (this.recording || this.recordedCount === 0 || this.running) { return; }
    AlertDialog.show({ title: '替换编辑器内容？', message: '录制结果会替换当前编辑器内容；已有保存的脚本不会自动修改。',
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: { value: '替换', action: () => { this.scriptText = this.recorder.script(); this.log('录制结果已放入脚本编辑器，请检查后保存'); } } });
  }

  // ---------------- 连接 ----------------

  async connect(): Promise<void> {
    const port: number = parseInt(this.portText);
    if (isNaN(port) || port <= 0 || port > 65535) {
      this.statusText = '请输入有效端口（1–65535）';
      this.statusColor = $r('app.color.v2_error');
      this.getUIContext().getPromptAction().showToast({ message: this.statusText });
      this.log('端口无效，请输入“无线调试”界面显示的端口');
      return;
    }
    AppStorage.setOrCreate('hdcPort', port);
    this.busy = true;
    try {
      await this.client.connect(this.ctx as common.Context, port);
      this.fpText = this.client.getFingerprint();
      this.log('已连接: ' + this.client.getStateMessage() + '  公钥指纹 ' + this.fpText.substring(0, 16) + '…');
      await this.refreshShot(true);
      this.loadFg();
    } catch (e) {
      this.log('连接失败: ' + errText(e));
    }
    this.busy = false;
  }

  async disconnect(): Promise<void> {
    await this.client.disconnect();
    this.log('已断开');
  }

  // ---------------- 截屏 / 触控 ----------------

  async refreshShot(logIt: boolean = true): Promise<void> {
    if (!this.client.isReady()) {
      return;
    }
    try {
      if (this.services === null) { return; }
      const shot: ScreenShot = await this.services.manual('截屏', (): Promise<ScreenShot> => this.dev.screenShot(), true);
      const old: image.PixelMap | null = this.pixelMap;
      this.pixelMap = shot.pixelMap;
      this.imgW = shot.width;
      this.imgH = shot.height;
      if (old !== null) {
        old.release();
      }
      if (logIt) {
        this.log('截屏 ' + shot.width + '×' + shot.height + '  ' + Math.round(shot.rawBytes / 1024) + 'KB  ' + shot.costMs + 'ms');
      }
    } catch (e) {
      this.log('截屏失败: ' + errText(e));
    }
  }

  private mapToScreen(cx: number, cy: number): number[] {
    const scale: number = Math.min(this.compW / this.imgW, this.compH / this.imgH);
    const dx: number = (this.compW - this.imgW * scale) / 2;
    const dy: number = (this.compH - this.imgH * scale) / 2;
    return [(cx - dx) / scale, (cy - dy) / scale];
  }

  onImageTouch(e: TouchEvent): void {
    if (!this.touchMap || this.imgW === 0 || this.compW === 0 || !this.client.isReady()) {
      return;
    }
    // 注入保护：命令执行期间以及注入完成后一小段时间内忽略触摸，
    // 否则注入的点击会再次落在预览上，形成无限循环
    if (this.busy || Date.now() < this.injectGuardUntil) {
      return;
    }
    const t: TouchObject = e.changedTouches.length > 0 ? e.changedTouches[0] : e.touches[0];
    if (e.type === TouchType.Down) {
      this.downX = t.x;
      this.downY = t.y;
      this.downT = Date.now();
      return;
    }
    if (e.type === TouchType.Up) {
      const p1: number[] = this.mapToScreen(this.downX, this.downY);
      const p2: number[] = this.mapToScreen(t.x, t.y);
      if (p1[0] < 0 || p1[1] < 0 || p1[0] >= this.imgW || p1[1] >= this.imgH ||
        p2[0] < 0 || p2[1] < 0 || p2[0] >= this.imgW || p2[1] >= this.imgH) {
        return;
      }
      const dist: number = Math.hypot(p2[0] - p1[0], p2[1] - p1[1]);
      const self = this;
      this.injectGuardUntil = Date.now() + 1500;
      if (dist < 12) {
        const x: number = Math.round(p1[0]);
        const y: number = Math.round(p1[1]);
        this.run('点击(' + x + ',' + y + ')', () => self.recordedAction('tap', '{"x":' + x + ',"y":' + y + '}', () => self.dev.click(x, y)), true)
          .then(() => {
            self.injectGuardUntil = Date.now() + 600;
            return self.refreshShot(false);
          });
      } else {
        const dt: number = Math.max(1, Date.now() - this.downT);
        const vel: number = Math.round(Math.min(4000, Math.max(200, dist / (dt / 1000))));
        const x1: number = Math.round(p1[0]);
        const y1: number = Math.round(p1[1]);
        const x2: number = Math.round(p2[0]);
        const y2: number = Math.round(p2[1]);
        this.run('滑动(' + x1 + ',' + y1 + '→' + x2 + ',' + y2 + ')',
          () => self.recordedAction('swipe', '{"x1":' + x1 + ',"y1":' + y1 + ',"x2":' + x2 + ',"y2":' + y2 + ',"velocity":' + vel + '}',
            () => self.dev.swipe(x1, y1, x2, y2, vel)), true).then(() => {
          self.injectGuardUntil = Date.now() + 600;
          return self.refreshShot(false);
        });
      }
    }
  }

  // ---------------- 查询 ----------------

  async loadUiTree(): Promise<void> {
    await this.run('UI树', async (): Promise<string> => {
      const nodes: UiNode[] = await this.dev.uiTree();
      const picked: UiNode[] = [];
      for (const n of nodes) {
        if (n.text.length > 0 || n.clickable || n.id.length > 0 || n.key.length > 0) {
          picked.push(n);
        }
      }
      this.uiNodes = picked.slice(0, 400);
      return nodes.length + ' 个节点，显示 ' + this.uiNodes.length + ' 个可交互/有文本节点';
    });
  }

  loadFg(): void {
    this.run('前台应用', async (): Promise<string> => {
      const fg: ForegroundApp = await this.dev.foreground();
      this.fgText = fg.bundle.length > 0 ? fg.bundle + ' / ' + fg.ability : '(未解析到)';
      return this.fgText;
    });
  }

  loadApps(): void {
    this.run('应用列表', async (): Promise<string> => {
      const list: string[] = await this.dev.listApps();
      this.apps = list;
      return list.length + ' 个应用';
    });
  }

  loadInfo(): void {
    this.run('设备信息', (): Promise<string> => this.dev.deviceInfo());
  }

  // ---------------- 坐标操作 ----------------

  doClick(): void {
    const x: number = parseInt(this.xText);
    const y: number = parseInt(this.yText);
    if (!Number.isFinite(x) || !Number.isFinite(y) || x < 0 || y < 0) { this.log('坐标无效'); return; }
    const self = this;
    this.run('点击', () => self.recordedAction('tap', '{"x":' + x + ',"y":' + y + '}', () => self.dev.click(x, y)), true).then(() => self.refreshShot(false));
  }

  doLong(): void {
    const x: number = parseInt(this.xText);
    const y: number = parseInt(this.yText);
    if (!Number.isFinite(x) || !Number.isFinite(y) || x < 0 || y < 0) { this.log('坐标无效'); return; }
    const self = this;
    this.run('长按', () => self.recordedAction('long_press', '{"x":' + x + ',"y":' + y + '}', () => self.dev.longClick(x, y)), true).then(() => self.refreshShot(false));
  }

  doDouble(): void {
    const x: number = parseInt(this.xText);
    const y: number = parseInt(this.yText);
    if (!Number.isFinite(x) || !Number.isFinite(y) || x < 0 || y < 0) { this.log('坐标无效'); return; }
    const self = this;
    this.run('双击', () => self.recordedAction('double_tap', '{"x":' + x + ',"y":' + y + '}', () => self.dev.doubleClick(x, y)), true).then(() => self.refreshShot(false));
  }

  doSwipe(): void {
    const p: number[] = this.parseNums(this.swipeText, 5);
    const self = this;
    this.run('滑动', () => self.recordedAction('swipe', '{"x1":' + p[0] + ',"y1":' + p[1] + ',"x2":' + p[2] + ',"y2":' + p[3] + ',"velocity":' + p[4] + '}',
      () => self.dev.swipe(p[0], p[1], p[2], p[3], p[4])), true).then(() => self.refreshShot(false));
  }

  doKey(key: string): void {
    const self = this;
    this.run('按键 ' + key, () => self.recordedAction('press_key', '{"key":' + JSON.stringify(key) + '}', () => self.dev.keyEvent(key)), true).then(() => self.refreshShot(false));
  }

  private parseNums(s: string, count: number): number[] {
    const parts: string[] = s.trim().split(/\s+/);
    const out: number[] = [];
    for (let i: number = 0; i < count; i++) {
      const v: number = i < parts.length ? parseInt(parts[i]) : NaN;
      out.push(isNaN(v) ? 0 : v);
    }
    return out;
  }

  // ---------------- 应用 ----------------

  doStart(): void {
    const self = this;
    this.run('启动 ' + this.bundleText, () => self.dev.startApp(self.bundleText, self.abilityText))
      .then(() => self.refreshShot(false));
  }

  doStop(): void {
    const self = this;
    this.run('停止 ' + this.bundleText, () => self.dev.stopApp(self.bundleText));
  }

  // ---------------- Shell / 脚本 ----------------

  doShell(): Promise<void> {
    return this.run('$ ' + this.cmdText, (): Promise<string> => this.dev.raw().shell(this.cmdText, 60000));
  }

  private async launchScript(item: SavedScript, inputs: string, draft: boolean): Promise<void> {
    if (this.services === null || this.running) { return; }
    this.stopRecording(); this.running = true; this.scriptRunFailed = false;
    this.scriptRunStatus = '正在提交「' + item.name + '」';
    try {
      const record: RunRecord = await this.services.startScript(item, inputs, draft);
      this.currentRunId = record.id;
      this.scriptRunStatus = '已提交 · ' + record.id.substring(0, 8);
      const completed: RunRecord = await this.services.runs.wait(record.id);
      this.scriptRunFailed = completed.result.isError;
      this.scriptRunStatus = runLabel(completed.state) + '「' + item.name + '」';
      this.log(this.scriptRunStatus + '\n' + completed.result.text);
    } catch (error) { this.scriptRunFailed = true; this.scriptRunStatus = errText(error); }
    finally { this.running = false; this.debugPaused = false; this.debugSnapshot = ''; this.currentRunId = ''; }
  }

  async runScript(source: string, name: string): Promise<void> {
    const item: SavedScript = new SavedScript(); item.name = name; item.content = source; item.language = 'steps-v1';
    await this.launchScript(item, '{}', true);
  }
  async runJavaScript(source: string, name: string): Promise<void> {
    const item: SavedScript = new SavedScript(); item.name = name; item.content = source; item.language = 'javascript';
    await this.launchScript(item, '{}', true);
  }
  private async checkJavaScriptTool(source: string): Promise<string> {
    const result: JavaScriptResult = await this.jsRunner.checkSyntax(source);
    if (!result.ok) { throw new Error(result.error); }
    return '语法检查通过；脚本未执行';
  }
  private stopScript(): void {
    if (this.services !== null && this.currentRunId) { this.services.runs.cancel(this.currentRunId).catch((error: Error): void => this.log(error.message)); }
  }

  private async saveAiScript(source: string, language: string): Promise<void> {
    if (this.services === null) { return; }
    try {
      const input: ScriptWriteInput = new ScriptWriteInput();
      input.name = 'AI 脚本 ' + new Date().toLocaleString().replace(/[/:]/g, '-');
      input.content = source;
      input.language = language === 'javascript' || language === 'js' ? 'javascript' :
        language === 'steps-v1' || language === 'hdc' ? 'steps-v1' : 'unknown';
      const saved: SavedScript = await this.services.scripts.createScript(input);
      this.getUIContext().getPromptAction().showToast({ message: '已保存到脚本库：' + saved.name });
    } catch (error) { this.getUIContext().getPromptAction().showToast({ message: errText(error) }); }
  }

  private genCode(): string {
    return Math.floor(Math.random() * 900000 + 100000).toString();
  }

  private refreshMcpState(): void {
    if (this.mcp === null) {
      return;
    }
    this.mcpRunning = this.mcp.running;
    this.mcpUrl = this.mcp.url();
    this.mcpStats = '请求 ' + this.mcp.reqCount + ' · 工具调用 ' + this.mcp.callCount +
      (this.mcp.running ? (' · ' + BackgroundGuard.getInstance().statusText()) : '');
    this.mcpCalls = this.mcp.lastCalls.slice();
    this.mcpToolCount = this.mcp.toolCount();
    this.mcpTools = this.mcp.toolSummaries();
  }

  private async ensureHdcConnected(): Promise<boolean> {
    if (this.client.isReady()) {
      return true;
    }
    await this.connect();
    return this.client.isReady();
  }

  mcpRegenCode(): void {
    if (this.mcp === null) {
      return;
    }
    this.mcpCode = this.genCode();
    this.mcp.setToken(this.mcpCode);
    try {
      if (this.ctx !== null) {
        const p: preferences.Preferences = preferences.getPreferencesSync(this.ctx, { name: 'hdcctl' });
        p.putSync('mcpCode', this.mcpCode);
        p.flush();
      }
    } catch (e) {
      this.log('MCP 配对码保存失败: ' + errText(e));
    }
    this.log('兼容配对码已更新，旧配置已失效');
  }

  private mcpPort(): number {
    const p: number = parseInt(this.mcpPortText);
    return isNaN(p) || p < 1024 || p > 65535 ? 8899 : p;
  }

  mcpToggle(): void {
    if (this.mcp === null) {
      return;
    }
    const port: number = this.mcpPort();
    this.mcpPortText = String(port);
    AppStorage.setOrCreate('mcpPort', port);
    const self: Index = this;
    if (this.mcp.running) {
      this.mcp.stop().then(() => self.refreshMcpState()).catch((e: Error) => {
        self.log('MCP 停止失败: ' + errText(e));
      });
      return;
    }
    this.mcp.start(port).then(() => {
      self.refreshMcpState();
    }).catch((e: Error) => {
      self.log('MCP 启动失败: ' + errText(e));
      self.refreshMcpState();
    });
  }

  copyText(text: string, label: string): void {
    const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
    pasteboard.getSystemPasteboard().setData(data).then(() => {
      this.getUIContext().getPromptAction().showToast({ message: '已复制' + label });
      this.log('已复制' + label);
    }).catch((e: Error) => {
      this.log('复制失败: ' + e.message);
    });
  }

  /** 本机回环自测：initialize → tools/list → tools/call device_info */
  async mcpSelfTest(): Promise<void> {
    if (this.mcp === null || !this.mcp.running) {
      this.log('MCP 自测: 服务未启动');
      return;
    }
    const base: string = 'http://127.0.0.1:' + this.mcp.port + '/mcp';
    const hdr: Record<string, string> = {
      'Content-Type': 'application/json',
      'Accept': 'application/json, text/event-stream',
      'Authorization': 'Bearer ' + this.mcpCode
    };
    const parser: JsonParser = new JsonParser();
    try {
      const req1: http.HttpRequest = http.createHttp();
      const r1: http.HttpResponse = await req1.request(base, {
        method: http.RequestMethod.POST,
        header: hdr,
        extraData: '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18",' +
          '"capabilities":{},"clientInfo":{"name":"hdcctl-selftest","version":"1.0"}}}',
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: 5000,
        readTimeout: 20000
      });
      const hdrObj: Record<string, string> = r1.header as Record<string, string>;
      const sid: string = hdrObj['Mcp-Session-Id'] === undefined ? '' : hdrObj['Mcp-Session-Id'];
      const j1: JsonVal = parser.parse(String(r1.result));
      const r1res: JsonVal | null = j1.get('result');
      const r1info: JsonVal | null = r1res !== null && r1res.type === JT_OBJ ? r1res.get('serverInfo') : null;
      const serverName: string = r1info !== null && r1info.type === JT_OBJ ? r1info.getStr('name') : '';
      const toolsResp: http.HttpResponse = await http.createHttp().request(base, {
        method: http.RequestMethod.POST,
        header: hdr,
        extraData: '{"jsonrpc":"2.0","id":2,"method":"tools/list"}',
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: 5000,
        readTimeout: 20000
      });
      const j2: JsonVal = parser.parse(String(toolsResp.result));
      const tl: JsonVal | null = j2.get('result');
      const ta: JsonVal | null = tl !== null && tl.type === JT_OBJ ? tl.get('tools') : null;
      const toolCount: number = ta !== null && ta.type === JT_ARR ? ta.arr.length : 0;
      const callResp: http.HttpResponse = await http.createHttp().request(base, {
        method: http.RequestMethod.POST,
        header: hdr,
        extraData: '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"device_info","arguments":{}}}',
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: 5000,
        readTimeout: 60000
      });
      const j3: JsonVal = parser.parse(String(callResp.result));
      const res3: JsonVal | null = j3.get('result');
      const content: JsonVal | null = res3 !== null && res3.type === JT_OBJ ? res3.get('content') : null;
      const first: JsonVal | null = content !== null && content.type === JT_ARR && content.arr.length > 0 ?
        content.arr[0] : null;
      const text: string = first !== null ? first.getStr('text').replace(/\n/g, ' | ') : '(无内容)';
      this.log('MCP 自测: HTTP ' + r1.responseCode + ' server=' + serverName + ' tools=' + toolCount +
        ' device_info=' + text.substring(0, 120) + (sid.length > 0 ? ' session=' + sid.substring(0, 12) + '…' : ''));
      req1.destroy();
    } catch (e) {
      this.log('MCP 自测失败: ' + errText(e));
    }
    this.refreshMcpState();
  }

  // ---------------- 密钥 ----------------

  resetKey(): void {
    AlertDialog.show({
      message: '重置后会在下次连接时生成新密钥，手机需要重新允许调试。确定重置？',
      autoCancel: true,
      alignment: DialogAlignment.Center,
      primaryButton: {
        value: '取消',
        fontColor: $r('app.color.v2_accent'),
        action: () => {
        }
      },
      secondaryButton: {
        value: '重置',
        fontColor: $r('app.color.v2_error'),
        action: () => {
          if (this.ctx !== null) {
            HdcAuth.resetKey(this.ctx);
            this.log('已重置 RSA 密钥');
          }
        }
      }
    });
  }

  // ---------------- UI ----------------

  @Builder
  StatusDot() {
    Column().width(10).height(10).borderRadius(5).backgroundColor(this.statusColor)
  }

  @Builder
  Btn(label: string, action: () => void, tone: string = 'primary') {
    Button(label, { type: ButtonType.Normal, stateEffect: true })
      .fontSize(13)
      .fontColor(tone === 'secondary' ? $r('app.color.v2_text') : $r('app.color.v2_accent_text'))
      .height(48)
      .backgroundColor(tone === 'secondary' ? $r('app.color.v2_card') : tone === 'danger' ? $r('app.color.v2_error') : $r('app.color.v2_accent'))
      .borderRadius(12)
      .padding({ left: 10, right: 10 })
      .enabled(!this.busy)
      .opacity(this.busy ? 0.7 : 1)
      .onClick(action)
  }

  @Builder
  SectionTitle(title: string) {
    Text(title).fontSize(16).fontWeight(FontWeight.Medium).fontColor($r('app.color.v2_text'))
      .margin({ top: 18, bottom: 8 }).width('100%')
  }

  @Builder
  ScreenTab() {
    Scroll() {
      Column({ space: 8 }) {
        this.PageHeading('设备屏幕', '查看屏幕，轻触即可操作')
        Row({ space: 8 }) {
          Button(this.recording ? '停止录制' : '开始录制').id('record-toggle').height(48).fontSize(13)
            .backgroundColor(this.recording ? $r('app.color.v2_error') : $r('app.color.v2_accent'))
            .enabled(!this.busy && !this.running && (this.recording || this.connected))
            .onClick(() => { if (this.recording) { this.stopRecording(); } else { this.startRecording(); } })
          Button('放入脚本编辑器').id('record-use').height(48).fontSize(13).backgroundColor($r('app.color.v2_card'))
            .enabled(!this.recording && this.recordedCount > 0 && !this.running)
            .onClick(() => { this.useRecording(); })
          Text('已录 ' + this.recordedCount + ' 步').fontSize(12).fontColor($r('app.color.v2_muted'))
        }.width('100%')
        Text('只记录本页发出的点击、滑动和按键；不会录制其他应用中的触摸。').fontSize(12).fontColor($r('app.color.v2_muted')).width('100%')
        // 截图预览
        Stack({ alignContent: Alignment.Center }) {
          if (this.pixelMap !== null) {
            Image(this.pixelMap === null ? '' : this.pixelMap)
              .objectFit(ImageFit.Contain)
              .width('100%')
              .height('100%')
              .onTouch((e: TouchEvent) => {
                this.onImageTouch(e);
              })
          } else {
            Column({ space: 10 }) {
              Image($r('app.media.nav_screen')).width(44).height(48).opacity(0.9)
              Text(this.connected ? '准备查看屏幕' : '连接你的设备').fontColor($r('app.color.v2_text')).fontSize(20).fontWeight(FontWeight.Medium)
              Text(this.connected ? '轻点「截图」获取当前画面' : '设置 → 开发人员选项 → 无线调试')
                .fontColor($r('app.color.v2_muted')).fontSize(12)
              Text(this.connected ? '支持点击与拖动映射' : '输入 IP 地址冒号后的端口号')
                .fontColor($r('app.color.v2_accent')).fontSize(12)
            }
            .padding(16)
          }
          if (this.busy || this.running) {
            LoadingProgress().width(36).height(48).color($r('app.color.v2_accent'))
          }
        }
        .width('100%')
        .height(this.pixelMap === null ? 208 : 360)
        .backgroundColor($r('app.color.v2_surface'))
        .border({ width: 1, color: '#2B3C4D' })
        .borderRadius(10)
        .onAreaChange((_o: Area, n: Area) => {
          this.compW = Number(n.width);
          this.compH = Number(n.height);
        })

        Flex({ wrap: FlexWrap.Wrap, space: { main: LengthMetrics.vp(6), cross: LengthMetrics.vp(8) } }) {
          this.Btn('截图', () => {
            this.refreshShot();
          })
          this.Btn('返回', () => {
            this.doKey('Back');
          }, 'secondary')
          this.Btn('主页', () => {
            this.doKey('Home');
          }, 'secondary')
          this.Btn('UI树', () => {
            this.loadUiTree();
          }, 'secondary')
          this.Btn('前台', () => {
            this.loadFg();
          }, 'secondary')
        }
        .width('100%')

        Row({ space: 8 }) {
          Text('触控映射').fontSize(12).fontColor('#AAAAAA')
          Toggle({ type: ToggleType.Switch, isOn: this.touchMap })
            .selectedColor($r('app.color.v2_accent'))
            .onChange((on: boolean) => {
              this.touchMap = on;
            })
          Blank()
          Text(this.imgW > 0 ? this.imgW + '×' + this.imgH : '').fontSize(12).fontColor('#AAAAAA')
        }
        .width('100%')

        this.SectionTitle('坐标操作')
        Row({ space: 8 }) {
          Text('X 坐标').fontSize(12).fontColor($r('app.color.v2_muted')).layoutWeight(1)
          Text('Y 坐标').fontSize(12).fontColor($r('app.color.v2_muted')).layoutWeight(1)
        }.width('100%')
        Row({ space: 8 }) {
          TextInput({ text: this.xText, placeholder: 'X' }).type(InputType.Number).layoutWeight(1).height(48)
            .backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).placeholderColor($r('app.color.v2_muted')).onChange((s: string) => {
            this.xText = s;
          })
          TextInput({ text: this.yText, placeholder: 'Y' }).type(InputType.Number).layoutWeight(1).height(48)
            .backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).placeholderColor($r('app.color.v2_muted')).onChange((s: string) => {
            this.yText = s;
          })
        }.width('100%')
        Row({ space: 8 }) {
          this.Btn('点击', () => {
            this.doClick();
          })
          this.Btn('长按', () => {
            this.doLong();
          })
          this.Btn('双击', () => {
            this.doDouble();
          })
        }
        .width('100%')

        Row({ space: 8 }) {
          TextInput({ text: this.swipeText, placeholder: 'x1 y1 x2 y2 速度' }).layoutWeight(1).height(48)
            .backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).placeholderColor($r('app.color.v2_muted')).onChange((s: string) => {
            this.swipeText = s;
          })
          this.Btn('滑动', () => {
            this.doSwipe();
          }, 'secondary')
        }
        .width('100%')

        this.SectionTitle('应用')
        Column({ space: 8 }) {
          TextInput({ text: this.bundleText, placeholder: 'bundleName' }).width('100%').height(48)
            .backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).placeholderColor($r('app.color.v2_muted')).onChange((s: string) => {
            this.bundleText = s;
          })
          TextInput({ text: this.abilityText, placeholder: 'ability' }).width('100%').height(48)
            .backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).placeholderColor($r('app.color.v2_muted')).onChange((s: string) => {
            this.abilityText = s;
          })
        }
        .width('100%')
        Row({ space: 8 }) {
          this.Btn('启动', () => {
            this.doStart();
          }, 'primary')
          this.Btn('停止', () => {
            this.doStop();
          }, 'danger')
          this.Btn('应用列表', () => {
            this.loadApps();
          }, 'secondary')
          this.Btn('设备信息', () => {
            this.loadInfo();
          }, 'secondary')
        }
        .width('100%')

        if (this.fgText.length > 0) {
          Text('前台: ' + this.fgText).fontSize(12).fontColor($r('app.color.v2_accent')).width('100%')
        }

        if (this.uiNodes.length > 0) {
          this.SectionTitle('UI 树（点一项即在中心点击）  ' + this.uiNodes.length + ' 项')
          ForEach(this.uiNodes.slice(0, 200), (n: UiNode) => {
            Text('[' + n.depth + '] ' + n.type + (n.id.length > 0 ? ' #' + n.id : '') +
            (n.key.length > 0 ? ' @' + n.key : '') + (n.clickable ? ' ●' : '') +
            (n.text.length > 0 ? '  "' + n.text.substring(0, 40) + '"' : '') +
            '  (' + n.x1 + ',' + n.y1 + ')-(' + n.x2 + ',' + n.y2 + ')')
              .fontSize(12)
              .fontColor(n.clickable ? $r('app.color.v2_text') : $r('app.color.v2_muted'))
              .maxLines(2)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .padding(6)
              .backgroundColor($r('app.color.v2_surface'))
              .borderRadius(6)
              .width('100%')
              .onClick(() => {
                const self = this;
                this.run('点击节点', () => self.dev.click(n.cx(), n.cy()), true).then(() => self.refreshShot(false));
              })
          }, (n: UiNode) => n.depth + '_' + n.x1 + '_' + n.y1 + '_' + n.x2 + '_' + n.y2 + '_' + n.text + '_' + n.id)
        }

        if (this.apps.length > 0) {
          this.SectionTitle('应用列表 ' + this.apps.length)
          ForEach(this.apps.slice(0, 300), (a: string) => {
            Text(a).fontSize(12).fontColor($r('app.color.v2_muted')).padding(4).width('100%').onClick(() => {
              this.bundleText = a;
              this.abilityText = 'EntryAbility';
            })
          }, (a: string) => a)
        }
      }
      .padding(20)
      .width('100%')
    }
    .width('100%')
    .height('100%')
    .scrollBar(BarState.Auto)
  }

  @Builder
  ScriptTab() {
    Scroll(this.scriptScroller) {
      Column({ space: 8 }) {
        this.PageHeading('脚本库', '保存版本、配置参数、查看运行结果')
        ScriptWorkspace({
          scriptText: $scriptText,
          hdcPort: this.portText,
          running: this.running,
          connected: this.connected,
          busy: this.busy,
          runIndex: this.runIndex,
          debugPaused: this.debugPaused,
          debugSnapshot: this.debugSnapshot,
          runStatus: this.scriptRunStatus,
          runFailed: this.scriptRunFailed,
          onRunSaved: (item: SavedScript, inputs: string): void => { this.launchScript(item, inputs, false); },
          onRunDraft: (item: SavedScript, inputs: string): void => { this.launchScript(item, inputs, true); },
          onRun: (source: string, name: string) => { this.runScript(source, name); },
          onRunJavaScript: (source: string, name: string) => { this.runJavaScript(source, name); },
          onCheckJavaScript: (source: string): Promise<string> => this.checkJavaScriptTool(source),
          onContinueDebug: () => { this.jsRunner.continueDebug(); },
          onStop: () => { this.stopScript(); }
        })
      }.padding(20).width('100%')
    }.width('100%').height('100%').align(Alignment.Top).scrollBar(BarState.Auto)
  }

  @Builder
  McpTab() {
    Scroll() {
      Column({ space: 8 }) {
        this.PageHeading('MCP 服务', '为外部 AI 提供设备与脚本工具')
        Text('与电脑连接同一 Wi-Fi，启动服务后复制接入配置。')
          .fontSize(13).fontColor($r('app.color.v2_muted')).width('100%').margin({ bottom: 12 })
        Row({ space: 8 }) {
          Text('端口').fontSize(12).fontColor($r('app.color.v2_muted'))
          TextInput({ text: this.mcpPortText })
            .type(InputType.Number)
            .fontSize(13)
            .height(48)
            .width(100)
            .backgroundColor($r('app.color.v2_card'))
            .fontColor($r('app.color.v2_text'))
            .onChange((v: string) => {
              this.mcpPortText = v;
            })
          Button(this.mcpRunning ? '停止服务' : '启动服务', { type: ButtonType.Normal, stateEffect: true })
            .fontSize(13)
            .height(48)
            .backgroundColor(this.mcpRunning ? $r('app.color.v2_error') : $r('app.color.v2_accent'))
            .borderRadius(12)
            .padding({ left: 12, right: 12 })
            .enabled(!this.busy)
            .opacity(this.busy ? 0.5 : 1)
            .onClick(() => {
              this.mcpToggle();
            })

        }
        .width('100%')

        Text(this.mcpRunning ? '● 服务运行中  ·  ' + this.mcpStats : '○ 服务未启动')
          .fontSize(12).fontColor(this.mcpRunning ? $r('app.color.v2_accent') : $r('app.color.v2_muted')).width('100%').margin({ top: 8, bottom: 12 })
        Text('后台执行 · ' + this.bgStatus).id('mcp-background-status').fontSize(12).fontColor($r('app.color.v2_warning')).width('100%')
        if (this.mcp !== null) { McpClientsPanel({ server: this.mcp, running: this.mcpRunning }) }
        if (this.mcpRunning) {
          Column({ space: 6 }) {
            Text('端点（Endpoint）').fontSize(12).fontColor($r('app.color.v2_muted')).width('100%')
            Text(this.mcpUrl).fontSize(14).fontColor($r('app.color.v2_accent')).fontFamily('monospace').width('100%')
              .copyOption(CopyOptions.LocalDevice)
            Row({ space: 8 }) {
              Text('兼容配对码').fontSize(12).fontColor($r('app.color.v2_muted'))
              Text(this.mcpCode).fontSize(22).fontColor($r('app.color.v2_warning')).fontFamily('monospace').fontWeight(FontWeight.Bold)
                .letterSpacing(2)
              Blank()
              this.Btn('重新生成', () => {
                this.mcpRegenCode();
              }, 'secondary')
            }
            .width('100%')
            Text('兼容码提供完整设备权限。新客户端可在上方创建独立授权。请求头：Authorization: Bearer ' + this.mcpCode)
              .fontSize(12).fontColor($r('app.color.v2_muted')).width('100%')
          }
          .width('100%')
          .padding(10)
          .backgroundColor($r('app.color.v2_surface'))
          .borderRadius(12)

          Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.Start }) {
            Button('复制 Claude Code 命令', { type: ButtonType.Normal, stateEffect: true })
              .fontSize(12).height(48).backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).borderRadius(12).margin({ right: 8, bottom: 8 })
              .onClick(() => {
                if (this.mcp !== null) {
                  this.copyText(this.mcp.claudeCmd(), ' Claude Code 命令');
                }
              })
            Button('复制 JSON 配置', { type: ButtonType.Normal, stateEffect: true })
              .fontSize(12).height(48).backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).borderRadius(12).margin({ right: 8, bottom: 8 })
              .onClick(() => {
                if (this.mcp !== null) {
                  this.copyText(this.mcp.clientJson(), ' JSON 配置');
                }
              })
            Button('复制 Harness YAML', { type: ButtonType.Normal, stateEffect: true })
              .fontSize(12).height(48).backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).borderRadius(12).margin({ right: 8, bottom: 8 })
              .onClick(() => {
                if (this.mcp !== null) {
                  this.copyText(this.mcp.harnessYaml(), ' Harness YAML');
                }
              })
            Button('复制端点', { type: ButtonType.Normal, stateEffect: true })
              .fontSize(12).height(48).backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).borderRadius(12).margin({ right: 8, bottom: 8 })
              .onClick(() => {
                this.copyText(this.mcpUrl, '端点');
              })
          }
          .width('100%')

          Column({ space: 4 }) {
            Text('接入方法').fontSize(12).fontColor($r('app.color.v2_muted')).width('100%')
            Text('• Claude Code：终端执行上面复制的命令，然后 /mcp 查看 hdcctl 工具\n' +
              '• DeepSeek Harness：插件管理安装 dsh-mcp-center，再在配置中加入复制的 YAML，重启 Harness\n' +
              '• Cursor / Cherry Studio / Claude Desktop：设置 → MCP → 新建，类型 HTTP/Streamable HTTP，' +
              '粘贴端点 URL，请求头 Authorization = Bearer ' + this.mcpCode + '\n' +
              '• 电脑与手机须在同一 Wi‑Fi；通知栏会显示后台任务状态，系统仍可能限制或暂停执行')
              .fontSize(12).fontColor($r('app.color.v2_muted')).width('100%')
          }
          .width('100%')
          .padding(10)
          .backgroundColor($r('app.color.v2_surface'))
          .borderRadius(12)

          Row({ space: 8 }) {
            this.Btn('本机自测', () => {
              this.mcpSelfTest();
            }, 'secondary')
            Text('自测会在手机本机走一遍 initialize → tools/list → device_info，结果见日志页')
              .fontSize(12).fontColor($r('app.color.v2_muted')).layoutWeight(1)
          }
          .width('100%')

          this.SectionTitle('最近调用')
          if (this.mcpCalls.length === 0) {
            Text('暂无调用').fontSize(12).fontColor($r('app.color.v2_muted')).width('100%')
          }
          ForEach(this.mcpCalls, (line: string) => {
            Text(line).fontSize(12).fontColor(line.indexOf('✗') >= 0 ? $r('app.color.v2_error') : $r('app.color.v2_text'))
              .fontFamily('monospace').width('100%')
          }, (line: string, idx: number) => idx.toString() + '_' + line)
        } else {
          Text('启动后将显示连接地址、配对码和客户端配置。')
            .fontSize(12).fontColor($r('app.color.v2_muted')).width('100%')
        }
        Row() {
          Text('可用工具 · ' + this.mcpToolCount).fontSize(16).fontColor($r('app.color.v2_text'))
          Blank()
          Text(this.showTools ? '收起 −' : '展开 +').fontSize(13).fontColor($r('app.color.v2_accent'))
        }.width('100%').padding({ top: 20, bottom: 16 }).onClick(() => { this.showTools = !this.showTools; })
        if (this.showTools && this.mcp !== null) { McpToolCatalog({ server: this.mcp }) }
      }
      .padding(20)
      .width('100%')
    }
    .width('100%')
    .height('100%')
    .align(Alignment.Top)
    .backgroundColor($r('app.color.v2_bg'))
  }

  @Builder
  LogTab() {
    Column({ space: 12 }) {
      this.PageHeading('运行日志', '连接状态与每一步执行结果')
      Row({ space: 8 }) {
        this.Btn('清空日志', () => { this.logLines = []; }, 'secondary')
        Blank()
        Text(this.logLines.length + ' 条记录').fontSize(12).fontColor($r('app.color.v2_muted'))
      }.width('100%')
      if (this.trafficText.length > 0) {
        Text(this.trafficText).fontSize(12).fontColor($r('app.color.v2_accent')).width('100%')
      }
      List({ scroller: this.scor, space: 12 }) {
        if (this.logLines.length === 0) {
          ListItem() {
            Text('暂无日志，连接设备后将在这里显示运行记录。')
              .fontSize(14).fontColor($r('app.color.v2_muted')).padding(16)
          }
        }
        ForEach(this.logLines, (line: string) => {
          ListItem() {
            Text(line).fontSize(12).lineHeight(20)
              .fontColor(line.indexOf('失败') >= 0 || line.indexOf('✗') >= 0 ? $r('app.color.v2_error') : $r('app.color.v2_muted'))
              .fontFamily('monospace').copyOption(CopyOptions.LocalDevice).width('100%')
          }
        }, (line: string, idx: number) => idx.toString() + '_' + line)
      }.width('100%').layoutWeight(1).padding(16).backgroundColor($r('app.color.v2_surface')).borderRadius(16)
    }.padding(20).width('100%').height('100%')
  }

  @Builder
  AboutTab() {
    Scroll() {
      Column({ space: 10 }) {
        Text('关于 HdcCtl').fontSize(24).fontColor($r('app.color.v2_text')).fontWeight(FontWeight.Bold)
        Text('你的设备自动化工作台。\n通过 HDC 连接，让操作、脚本与 AI 在此协同。')
          .fontSize(12).fontColor($r('app.color.v2_muted'))
        this.SectionTitle('原理')
        Text('1. 开发人员选项 → 无线调试 打开后，hdcd 在本机监听一个随机端口\n' +
        '2. 本应用用 TCP 连接 127.0.0.1:端口，完成 hdc 通道握手与会话握手\n' +
        '3. 首次连接需在弹窗中允许调试：应用用 RSA-3072 密钥对 token 做 PSS/SHA-512 签名\n' +
        '4. 通过 CMD_UNITY_EXECUTE 执行 uitest uiInput / screenCap / dumpLayout 等指令')
          .fontSize(12).fontColor($r('app.color.v2_muted')).lineHeight(18)
        this.SectionTitle('本机公钥指纹 (SHA-256)')
        Text(this.fpText.length > 0 ? this.fpText : '连接后显示')
          .fontSize(12).fontColor($r('app.color.v2_accent')).fontFamily('monospace').copyOption(CopyOptions.LocalDevice)
        Row({ space: 8 }) {
          this.Btn('重置密钥', () => {
            this.resetKey();
          }, 'danger')
        }
        this.SectionTitle('开源参考')
        Text('• openharmony/developtools_hdc（官方 hdc 实现，协议来源）\n' +
        '• w1663/hdc-js（纯 JS 的 HDC 线协议实现，借鉴了帧解析思路）\n' +
        '• shuwei-ai/swai（后台管理与执行胶囊参考，Apache-2.0）\n' +
        '• HarmonyOS uitest（uiInput / screenCap / dumpLayout）')
          .fontSize(12).fontColor($r('app.color.v2_muted')).lineHeight(18)
        this.SectionTitle('如何获取端口')
        Text('设置 → 系统和更新 → 开发人员选项 → 无线调试 → 打开，界面显示“IP 地址和端口”，只需填端口（冒号后的数字）。\n' +
        '注意：无线调试关闭再打开后端口会变化；部分机型需先连接 Wi‑Fi 并保持屏幕解锁。')
          .fontSize(12).fontColor($r('app.color.v2_muted')).lineHeight(18)
      }
      .padding(16)
      .width('100%')
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .height('100%')
  }

  // ===== AI 聊天页 =====
  @Builder
  BackgroundSettings() {
    Column({ space: 10 }) {
      Text('后台执行').fontSize(18).fontColor($r('app.color.v2_text')).width('100%')
      Text('切换应用时继续当前任务。系统仍可能限制后台运行，请保持屏幕解锁。')
        .fontSize(12).fontColor($r('app.color.v2_muted')).width('100%')
      Select(this.bgOptions).id('background-mode')
        .selected(this.bgModes.indexOf(this.bgMode as BackgroundModeChoice))
        .value(this.bgOptions[this.bgModes.indexOf(this.bgMode as BackgroundModeChoice)].value)
        .font({ size: 13 }).fontColor($r('app.color.v2_text')).backgroundColor($r('app.color.v2_card'))
        .optionFontColor($r('app.color.v2_text')).optionBgColor($r('app.color.v2_card'))
        .onSelect((index: number) => {
          BackgroundGuard.getInstance().setMode(this.bgModes[index]).catch((e: Error) => this.log(e.message));
        })
      if (this.bgMode === 'location') {
        Text('定位兼容模式会申请定位权限并低频订阅位置；位置不保存、不上传，可能增加耗电。')
          .fontSize(12).fontColor($r('app.color.v2_warning')).width('100%')
      }
      Row() {
        Text('执行胶囊（实验性）').fontSize(14).fontColor($r('app.color.v2_text'))
        Blank()
        Toggle({ type: ToggleType.Switch, isOn: this.capsuleEnabled }).id('background-capsule-toggle')
          .selectedColor($r('app.color.v2_accent'))
          .onChange((enabled: boolean) => {
            ExecutionCapsule.getInstance().setEnabled(enabled).catch((e: Error) => this.log(e.message));
          })
      }.width('100%')
      Text('切换应用前准备浮窗，可返回应用、继续暂停的脚本或停止任务；兼容性以设备实际表现为准。')
        .fontSize(12).fontColor($r('app.color.v2_muted')).width('100%')
      Text(this.bgStatus).id('background-status').fontSize(12).fontColor($r('app.color.v2_accent')).width('100%')
      Text(this.capsuleStatus).id('capsule-status').fontSize(12).fontColor($r('app.color.v2_muted')).width('100%')
      if (this.bgError.length > 0) {
        Text(this.bgError).id('background-error').fontSize(12).fontColor($r('app.color.v2_error')).width('100%')
      }
      Row({ space: 8 }) {
        this.Btn('重试后台保护', () => {
          BackgroundGuard.getInstance().setMode(BackgroundGuard.getInstance().getMode())
            .catch((e: Error) => this.log(e.message));
        }, 'secondary')
        this.Btn('复制诊断', () => { this.copyText(BackgroundGuard.getInstance().diagnosticsJson(), '后台诊断'); }, 'secondary')
      }.width('100%')
    }.width('100%').alignItems(HorizontalAlign.Start).padding({ top: 12 })
  }

  @Builder
  PageHeading(title: string, subtitle: string) {
    Column({ space: 6 }) {
      Text(title).fontSize(24).fontWeight(FontWeight.Bold).fontColor($r('app.color.v2_text'))
      Text(subtitle).fontSize(13).fontColor($r('app.color.v2_muted'))
    }.width('100%').alignItems(HorizontalAlign.Start).margin({ bottom: 12 })
  }

  @Builder
  NavItem(index: number, label: string, icon: Resource) {
    Column({ space: 5 }) {
      Image(icon).width(21).height(21).opacity(this.activeArea === index ? 1 : 0.65)
      Text(label).fontSize(11).fontWeight(this.activeArea === index ? FontWeight.Bold : FontWeight.Normal)
        .fontColor(this.activeArea === index ? $r('app.color.v2_accent') : $r('app.color.v2_muted'))
    }.width('100%').height(60).justifyContent(FlexAlign.Center)
      .backgroundColor(this.activeArea === index ? $r('app.color.v2_card') : $r('app.color.v2_surface')).borderRadius(12)
  }

  @Builder
  AutomationArea() {
    Column() {
      Column({ space: 12 }) {
        Row({ space: 8 }) {
          Text('H').fontSize(18).fontWeight(FontWeight.Bold).fontColor($r('app.color.v2_bg'))
            .width(32).height(32).textAlign(TextAlign.Center).backgroundColor($r('app.color.v2_accent')).borderRadius(10)
          Text('HdcCtl').fontSize(20).fontWeight(FontWeight.Bold).fontColor($r('app.color.v2_text'))
          Blank()
          this.StatusDot()
          Text(this.connected ? '已连接' : (this.busy ? '连接中' : '未连接'))
            .fontSize(12).fontColor(this.statusColor)
        }.width('100%')
        Row({ space: 10 }) {
          TextInput({ text: this.portText, placeholder: '无线调试端口' })
            .type(InputType.Number).layoutWeight(1).height(48).fontSize(14)
            .backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).placeholderColor($r('app.color.v2_muted'))
            .borderRadius(12).enabled(!this.connected && !this.busy)
            .onChange((s: string) => { this.portText = s; })
          Button(this.connected ? '断开' : (this.busy ? '连接中…' : '连接设备'))
            .fontSize(14).fontWeight(FontWeight.Medium).height(48).borderRadius(12)
            .backgroundColor(this.connected ? $r('app.color.v2_card') : $r('app.color.v2_accent'))
            .fontColor(this.connected ? $r('app.color.v2_text') : $r('app.color.v2_accent_text')).enabled(!this.busy)
            .onClick(() => { if (this.connected) { this.disconnect(); } else { this.connect(); } })
        }.width('100%')
        if (this.statusText !== '开启无线调试后，输入端口即可连接') {
          Text(this.statusText).fontSize(12).fontColor(this.statusColor).width('100%').maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
      }.padding({ left: 20, right: 20, top: 12, bottom: 16 }).width('100%').backgroundColor($r('app.color.v2_surface'))
      Tabs({ barPosition: BarPosition.Start }) {
        TabContent() { this.ScreenTab() }.tabBar('设备')
        TabContent() { this.WorkbenchArea() }.tabBar('命令')
      }.barHeight(44).barBackgroundColor($r('app.color.v2_surface')).scrollable(false).vertical(false)
        .onChange((i: number) => { this.selectedTab = i; }).layoutWeight(1)
    }.width('100%').height('100%').backgroundColor($r('app.color.v2_bg'))
  }

  @Builder
  WorkbenchArea() {
    Column({ space: 12 }) {
      this.PageHeading('设备命令', '通过 HDC 执行 Shell，结果显示在下方')
      TextInput({ text: this.cmdText, placeholder: 'hdc shell 命令' })
        .backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text'))
        .onChange((value: string) => { this.cmdText = value; })
      Button(this.connected ? '执行命令' : '先连接设备').height(48).width('100%')
        .backgroundColor($r('app.color.v2_accent')).fontColor($r('app.color.v2_accent_text')).enabled(!this.busy)
        .onClick(() => { if (this.connected) { this.doShell(); } else { this.tabsCtl.changeIndex(3); } })
      this.LogTab()
    }.padding(16).height('100%').width('100%')
  }

  @Builder
  SettingsArea() {
    Tabs({ barPosition: BarPosition.Start }) {
      TabContent() {
        Scroll() {
          Column({ space: 14 }) {
            this.PageHeading('设置', '外观与运行保护')
            Text('外观').fontColor($r('app.color.v2_text')).width('100%')
            Select([{ value: '跟随系统' }, { value: '浅色' }, { value: '深色' }])
              .selected(this.appearance === 'light' ? 1 : this.appearance === 'dark' ? 2 : 0)
              .value(this.appearance === 'light' ? '浅色' : this.appearance === 'dark' ? '深色' : '跟随系统')
              .backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).height(48)
              .onSelect((index: number): void => {
                this.appearance = index === 1 ? 'light' : index === 2 ? 'dark' : 'system';
                AppStorage.setOrCreate('appearance', this.appearance);
                if (this.ctx !== null) {
                  this.ctx.getApplicationContext().setColorMode(index === 1 ? ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT :
                    index === 2 ? ConfigurationConstant.ColorMode.COLOR_MODE_DARK : ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET);
                }
              })
            this.BackgroundSettings()
          }.padding(20).width('100%').alignItems(HorizontalAlign.Start)
        }.height('100%').width('100%').align(Alignment.Top)
      }.tabBar('后台')
      TabContent() { this.LogTab() }.tabBar('日志')
      TabContent() { this.AboutTab() }.tabBar('关于')
    }.barHeight(44).barBackgroundColor($r('app.color.v2_surface')).scrollable(false).layoutWeight(1).width('100%')
  }

  build() {
    Column() {
      Row({ space: 8 }) {
        Text('HdcCtl').fontSize(19).fontWeight(FontWeight.Bold).fontColor($r('app.color.v2_text'))
        Blank()
        Button(this.panel === 'runs' ? '返回' : '运行中心').height(48)
          .backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text'))
          .onClick((): void => { this.panel = this.panel === 'runs' ? '' : 'runs'; })
        Button(this.panel === 'settings' ? '返回' : '设置').height(48)
          .backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text'))
          .onClick((): void => { this.panel = this.panel === 'settings' ? '' : 'settings'; })
      }.padding({ left: 16, right: 16, top: 6, bottom: 6 }).width('100%').backgroundColor($r('app.color.v2_surface'))
      if (!this.servicesReady) {
        Column({ space: 12 }) {
          Text(this.initError || '正在加载本地数据…').fontColor($r('app.color.v2_text'))
          if (this.initError) { Button('重试').onClick((): void => { this.initializeServices(); }) }
        }.layoutWeight(1).justifyContent(FlexAlign.Center)
      } else if (this.panel === 'runs' && this.services !== null) {
        RunCenter({ service: this.services.runs,
          onInspectDevice: (): void => { this.activeArea = 3; this.panel = ''; } }).layoutWeight(1)
      } else if (this.panel === 'settings') {
        this.SettingsArea()
      } else {
        Tabs({ barPosition: BarPosition.End, controller: this.tabsCtl, index: this.activeArea }) {
          TabContent() {
            if (this.chatService !== null) {
              ChatWorkspace({ service: this.chatService,
                onSaveScript: (source: string, language: string): void => { this.saveAiScript(source, language); } })
            }
          }.tabBar(this.NavItem(0, 'AI', $r('app.media.nav_ai')))
          TabContent() { this.ScriptTab() }.tabBar(this.NavItem(1, '脚本', $r('app.media.nav_script')))
          TabContent() { this.McpTab() }.tabBar(this.NavItem(2, 'MCP', $r('app.media.nav_mcp')))
          TabContent() { this.AutomationArea() }.tabBar(this.NavItem(3, '设备', $r('app.media.nav_screen')))
        }.barHeight(68).barBackgroundColor($r('app.color.v2_surface')).scrollable(false)
          .onChange((index: number): void => { this.activeArea = index; }).layoutWeight(1).width('100%')
      }
    }.width('100%').height('100%').backgroundColor($r('app.color.v2_bg'))
  }
}
