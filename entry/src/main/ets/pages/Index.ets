import { ScriptWorkspace } from '../components/ScriptWorkspace';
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
import { AI_DEFAULT_BASE, AI_MODELS, AiAgent, AiEvent, modelSupportsVision } from '../hdc/AiAgent';
import { execScriptLine } from '../hdc/Script';
import { JT_ARR, JT_OBJ, JsonParser, JsonVal } from '../hdc/Json';

const MAX_LOG: number = 400;

/** AI 聊天列表项（user / assistant / tool） */
class ChatItem {
  kind: string = 'assistant';
  text: string = '';
  thinking: string = '';
  name: string = '';
  args: string = '';
  result: string = '';
  isError: boolean = false;
  streaming: boolean = false;
}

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
  @State portText: string = '';
  @State statusText: string = '开启无线调试后，输入端口即可连接';
  @State connected: boolean = false;
  @State selectedTab: number = 0;
  @State showTools: boolean = false;
  @State statusColor: string = '#EAC58A';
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
  @State runIndex: number = -1;
  @State trafficText: string = '';
  @State mcpPortText: string = '8899';
  @State mcpRunning: boolean = false;
  @State mcpCode: string = '';
  @State mcpUrl: string = '';
  @State mcpStats: string = '';
  @State mcpCalls: string[] = [];
  @State mcpToolCount: number = 0;
  @State mcpTools: string[] = [];
  @State aiItems: ChatItem[] = [];
  @State aiInput: string = '';
  @State aiRunning: boolean = false;
  @State aiModelIdx: number = 0;
  @State aiKey: string = '';
  @State aiBase: string = AI_DEFAULT_BASE;
  @State aiStatus: string = '';
  @State aiShowCfg: boolean = false;
  @State aiKeySet: boolean = false;
  private ctx: common.UIAbilityContext | null = null;
  private client: HdcClient = new HdcClient();
  private dev: Device = new Device(this.client);
  private mcp: McpServer | null = null;
  private agent: AiAgent | null = null;
  private aiScor: Scroller = new Scroller();
  private aiModelOptions: SelectOption[] = [{ value: AI_MODELS[0] }, { value: AI_MODELS[1] }];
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
    const saved: number | undefined = AppStorage.get<number>('hdcPort');
    if (saved !== undefined && saved > 0) {
      this.portText = String(saved);
    }
    const savedMcp: number | undefined = AppStorage.get<number>('mcpPort');
    if (savedMcp !== undefined && savedMcp > 0) {
      this.mcpPortText = String(savedMcp);
    }
    this.client.onState = (s: HdcState, msg: string) => {
      this.applyState(s, msg);
    };
    this.client.onNotice = (m: string) => {
      this.log('提示: ' + m);
    };
    this.client.onTraffic = (r: number, t: number) => {
      this.trafficText = '收 ' + Math.round(r / 1024) + 'KB  发 ' + Math.round(t / 1024) + 'KB';
    };
    this.client.setHostName('HdcCtl');
    this.log('HdcCtl 就绪。原理：本机 TCP 连接 hdcd（无线调试端口），完成 hdc 握手+RSA 签名鉴权后执行 uitest 指令。');
    this.initMcp();
    this.initAi();
  }

  aboutToDisappear(): void {
    if (this.agent !== null) {
      this.agent.abort();
    }
    this.client.disconnect().catch((_e: Error) => {
    });
    if (this.mcp !== null && this.mcp.running) {
      this.mcp.stop().catch((_e: Error) => {
      });
    }
  }

  private applyState(s: HdcState, msg: string): void {
    this.statusText = msg;
    this.connected = s === HdcState.Ready;
    if (s === HdcState.Ready) {
      this.statusColor = '#72DCC6';
    } else if (s === HdcState.Error) {
      this.statusColor = '#F3A998';
    } else {
      this.statusColor = '#EAC58A';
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
      const out: string = await op();
      const t: string = out.trim();
      if (showOutput) {
        this.log(label + (t.length > 0 ? ' → ' + t.substring(0, 400) : ' OK'));
      }
    } catch (e) {
      this.log(label + ' 失败: ' + errText(e));
    }
    this.busy = false;
  }

  // ---------------- 连接 ----------------

  async connect(): Promise<void> {
    const port: number = parseInt(this.portText);
    if (isNaN(port) || port <= 0 || port > 65535) {
      this.statusText = '请输入有效端口（1–65535）';
      this.statusColor = '#F3A998';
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
      const shot: ScreenShot = await this.dev.screenShot();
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
      if (p2[0] < 0 || p2[1] < 0 || p2[0] > this.imgW || p2[1] > this.imgH) {
        return;
      }
      const dist: number = Math.hypot(p2[0] - p1[0], p2[1] - p1[1]);
      const self = this;
      this.injectGuardUntil = Date.now() + 1500;
      if (dist < 12) {
        const x: number = Math.round(p1[0]);
        const y: number = Math.round(p1[1]);
        this.run('点击(' + x + ',' + y + ')', () => self.dev.click(x, y), true)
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
          () => self.dev.swipe(x1, y1, x2, y2, vel), true).then(() => {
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
    const self = this;
    this.run('点击', () => self.dev.click(x, y), true).then(() => self.refreshShot(false));
  }

  doLong(): void {
    const x: number = parseInt(this.xText);
    const y: number = parseInt(this.yText);
    const self = this;
    this.run('长按', () => self.dev.longClick(x, y), true).then(() => self.refreshShot(false));
  }

  doDouble(): void {
    const x: number = parseInt(this.xText);
    const y: number = parseInt(this.yText);
    const self = this;
    this.run('双击', () => self.dev.doubleClick(x, y), true).then(() => self.refreshShot(false));
  }

  doSwipe(): void {
    const p: number[] = this.parseNums(this.swipeText, 5);
    const self = this;
    this.run('滑动', () => self.dev.swipe(p[0], p[1], p[2], p[3], p[4]), true).then(() => self.refreshShot(false));
  }

  doKey(key: string): void {
    const self = this;
    this.run('按键 ' + key, () => self.dev.keyEvent(key), true).then(() => self.refreshShot(false));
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

  async runScript(): Promise<void> {
    if (!this.client.isReady()) {
      this.log('请先连接');
      return;
    }
    this.running = true;
    this.stopFlag = false;
    this.log('脚本开始');
    const lines: string[] = this.scriptText.split('\n');
    for (let i: number = 0; i < lines.length; i++) {
      if (this.stopFlag) {
        this.log('脚本已停止');
        break;
      }
      const line: string = lines[i].trim();
      if (line.length === 0 || line.startsWith('#')) {
        continue;
      }
      this.runIndex = i;
      try {
        await this.execLine(line);
        this.log('[' + (i + 1) + '] ' + line + ' ✓');
      } catch (e) {
        this.log('[' + (i + 1) + '] ' + line + ' ✗ ' + errText(e));
      }
    }
    this.runIndex = -1;
    this.running = false;
    this.log('脚本结束');
  }

  async execLine(line: string): Promise<void> {
    await execScriptLine(this.dev, line, (): Promise<void> => this.refreshShot(false));
  }

  // ---------------- MCP ----------------

  private initMcp(): void {
    if (this.ctx === null) {
      return;
    }
    this.mcp = new McpServer(this.dev, this.ctx);
    this.mcp.onLog = (line: string) => {
      this.log(line);
      this.refreshMcpState();
    };
    this.mcp.ensureConnected = (): Promise<boolean> => this.ensureHdcConnected();
    try {
      const p: preferences.Preferences = preferences.getPreferencesSync(this.ctx, { name: 'hdcctl' });
      const saved: preferences.ValueType = p.getSync('mcpCode', '');
      if (typeof saved === 'string' && saved.length === 6) {
        this.mcpCode = saved;
      } else {
        this.mcpCode = this.genCode();
        p.putSync('mcpCode', this.mcpCode);
        p.flush();
      }
    } catch (e) {
      this.mcpCode = this.genCode();
      this.log('MCP 配对码读取失败，使用临时码: ' + errText(e));
    }
    this.mcp.setToken(this.mcpCode);
    this.refreshMcpState();
  }

  // ===== AI 聊天（DeepSeek 官方 API + 本机 MCP 工具） =====
  private initAi(): void {
    if (this.mcp === null || this.agent !== null) {
      return;
    }
    this.agent = new AiAgent(this.mcp);
    try {
      const p: preferences.Preferences = preferences.getPreferencesSync(this.ctx, { name: 'hdcctl' });
      const k: preferences.ValueType = p.getSync('dsKey', '');
      const b: preferences.ValueType = p.getSync('dsBase', AI_DEFAULT_BASE);
      const m: preferences.ValueType = p.getSync('dsModel', AI_MODELS[0]);
      if (typeof k === 'string') {
        this.aiKey = k;
      }
      if (typeof b === 'string' && b.length > 0) {
        this.aiBase = b;
      }
      if (typeof m === 'string') {
        const i: number = AI_MODELS.indexOf(m);
        this.aiModelIdx = i >= 0 ? i : 0;
      }
    } catch (e) {
      this.log('AI 配置读取失败: ' + errText(e));
    }
    this.applyAiCfg(false);
    this.agent.listener = (ev: AiEvent): void => {
      this.onAiEvent(ev);
    };
    this.aiShowCfg = this.aiKey.length === 0;
  }

  /** 把界面上的配置写入 agent；save=true 时持久化 */
  private applyAiCfg(save: boolean): void {
    if (this.agent === null) {
      return;
    }
    const key: string = this.aiKey.trim();
    const base: string = this.aiBase.trim().length > 0 ? this.aiBase.trim() : AI_DEFAULT_BASE;
    this.agent.cfg.apiKey = key;
    this.agent.cfg.baseUrl = base;
    this.agent.cfg.model = AI_MODELS[this.aiModelIdx];
    this.aiKeySet = key.length > 0;
    this.aiStatus = this.aiKeySet
      ? ('就绪 · ' + this.agent.cfg.model + (modelSupportsVision(this.agent.cfg.model) ? ' · 可看图' : ' · 仅文字'))
      : '未配置 API Key（点击右上角「配置」）';
    if (save && this.ctx !== null) {
      try {
        const p: preferences.Preferences = preferences.getPreferencesSync(this.ctx, { name: 'hdcctl' });
        p.putSync('dsKey', key);
        p.putSync('dsBase', base);
        p.putSync('dsModel', this.agent.cfg.model);
        p.flush();
        this.log('AI 配置已保存：' + this.agent.cfg.model + ' @ ' + base);
      } catch (e) {
        this.log('AI 配置保存失败: ' + errText(e));
      }
    }
  }

  private aiScroll(): void {
    try {
      this.aiScor.scrollEdge(Edge.Bottom);
    } catch (e) {
      // 列表未挂载时忽略
    }
  }

  private onAiEvent(ev: AiEvent): void {
    if (ev.kind === 'status') {
      this.aiStatus = ev.text;
      return;
    }
    const items: ChatItem[] = this.aiItems.slice();
    const last: ChatItem | undefined = items.length > 0 ? items[items.length - 1] : undefined;
    if (ev.kind === 'thinking' || ev.kind === 'text') {
      let a: ChatItem | undefined = (last !== undefined && last.kind === 'assistant') ? last : undefined;
      if (a === undefined) {
        a = new ChatItem();
        a.kind = 'assistant';
        a.streaming = true;
        items.push(a);
      }
      if (ev.kind === 'thinking') {
        a.thinking += ev.thinking;
      } else {
        a.text += ev.text;
      }
      this.aiItems = items;
      this.aiScroll();
      return;
    }
    if (ev.kind === 'tool_start') {
      const t: ChatItem = new ChatItem();
      t.kind = 'tool';
      t.name = ev.name;
      t.args = ev.args;
      t.streaming = true;
      items.push(t);
      this.aiItems = items;
      this.aiStatus = '执行工具 ' + ev.name + ' …';
      this.aiScroll();
      return;
    }
    if (ev.kind === 'tool_end') {
      for (let i: number = items.length - 1; i >= 0; i--) {
        if (items[i].kind === 'tool' && items[i].streaming) {
          items[i].result = ev.result;
          items[i].isError = ev.isError;
          items[i].streaming = false;
          break;
        }
      }
      this.aiItems = items;
      this.aiScroll();
      return;
    }
    if (ev.kind === 'done') {
      if (last !== undefined && last.kind === 'assistant') {
        last.streaming = false;
      }
      this.aiItems = items;
      this.aiRunning = false;
      this.aiStatus = ev.text === '已停止' ? '已停止' : ('完成 · ' + ev.steps + ' 步 · ' + (ev.costMs / 1000).toFixed(1) + 's');
      this.log('[AI] ' + this.aiStatus);
      return;
    }
    if (ev.kind === 'error') {
      if (last !== undefined && last.kind === 'assistant') {
        last.streaming = false;
        if (last.text.length === 0) {
          last.text = '⚠ ' + ev.text;
        }
      } else {
        const e2: ChatItem = new ChatItem();
        e2.kind = 'assistant';
        e2.text = '⚠ ' + ev.text;
        items.push(e2);
      }
      this.aiItems = items;
      this.aiRunning = false;
      this.aiStatus = '出错: ' + ev.text;
      this.log('[AI] 出错: ' + ev.text);
      this.aiScroll();
    }
  }

  private aiSend(): void {
    if (this.agent === null) {
      return;
    }
    if (this.aiRunning) {
      this.agent.abort();
      this.aiStatus = '正在停止…';
      return;
    }
    const text: string = this.aiInput.trim();
    if (text.length === 0) {
      return;
    }
    if (!this.aiKeySet) {
      this.aiShowCfg = true;
      this.aiStatus = '请先填写 DeepSeek API Key';
      return;
    }
    const self = this;
    const u: ChatItem = new ChatItem();
    u.kind = 'user';
    u.text = text;
    this.aiItems = this.aiItems.concat([u]);
    this.aiInput = '';
    this.aiRunning = true;
    this.aiStatus = '思考中…';
    this.aiScroll();
    const ag: AiAgent = this.agent;
    // Device tools connect on demand; chat and script-library tools work offline.
    ag.send(text).catch((e: Error) => {
      self.aiRunning = false;
      self.aiStatus = '出错: ' + errText(e);
      self.log('[AI] ' + self.aiStatus);
    });
  }

  private aiNewChat(): void {
    if (this.agent !== null) {
      this.agent.abort();
      this.agent.clear();
    }
    this.aiItems = [];
    this.aiRunning = false;
    this.applyAiCfg(false);
  }

  /** 快捷指令：填入并直接发送 */
  private aiQuick(t: string): void {
    if (this.aiRunning) {
      return;
    }
    this.aiInput = t;
    this.aiSend();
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
      (this.mcp.running ? (' · 后台保活 ' + (this.mcp.bgRunning ? '开' : '关')) : '');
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
    this.log('MCP 配对码已更新为 ' + this.mcpCode + '（电脑端需同步修改）');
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
        fontColor: '#72DCC6',
        action: () => {
        }
      },
      secondaryButton: {
        value: '重置',
        fontColor: '#F3A998',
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
  Btn(label: string, action: () => void, color: string = '#247D74') {
    Button(label, { type: ButtonType.Normal, stateEffect: true })
      .fontSize(13)
      .fontColor('#F2F7FB')
      .height(44)
      .backgroundColor(color)
      .borderRadius(12)
      .padding({ left: 10, right: 10 })
      .enabled(!this.busy && (this.selectedTab > 1 || this.connected))
      .opacity(this.busy ? 0.7 : 1)
      .onClick(action)
  }

  @Builder
  SectionTitle(title: string) {
    Text(title).fontSize(16).fontWeight(FontWeight.Medium).fontColor('#EDF3F8')
      .margin({ top: 18, bottom: 8 }).width('100%')
  }

  @Builder
  ScreenTab() {
    Scroll() {
      Column({ space: 8 }) {
        this.PageHeading('设备屏幕', '查看屏幕，轻触即可操作')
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
              Image($r('app.media.nav_screen')).width(44).height(44).opacity(0.9)
              Text(this.connected ? '准备查看屏幕' : '连接你的设备').fontColor('#EDF3F8').fontSize(20).fontWeight(FontWeight.Medium)
              Text(this.connected ? '轻点「截图」获取当前画面' : '设置 → 开发人员选项 → 无线调试')
                .fontColor('#A8B7C7').fontSize(12)
              Text(this.connected ? '支持点击与拖动映射' : '输入 IP 地址冒号后的端口号')
                .fontColor('#72DCC6').fontSize(12)
            }
            .padding(16)
          }
          if (this.busy || this.running) {
            LoadingProgress().width(36).height(44).color('#72DCC6')
          }
        }
        .width('100%')
        .height(this.pixelMap === null ? 208 : 360)
        .backgroundColor('#17222E')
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
          }, '#28394B')
          this.Btn('主页', () => {
            this.doKey('Home');
          }, '#28394B')
          this.Btn('UI树', () => {
            this.loadUiTree();
          }, '#28394B')
          this.Btn('前台', () => {
            this.loadFg();
          }, '#28394B')
        }
        .width('100%')

        Row({ space: 8 }) {
          Text('触控映射').fontSize(12).fontColor('#AAAAAA')
          Toggle({ type: ToggleType.Switch, isOn: this.touchMap })
            .selectedColor('#72DCC6')
            .onChange((on: boolean) => {
              this.touchMap = on;
            })
          Blank()
          Text(this.imgW > 0 ? this.imgW + '×' + this.imgH : '').fontSize(12).fontColor('#AAAAAA')
        }
        .width('100%')

        this.SectionTitle('坐标操作')
        Row({ space: 8 }) {
          Text('X 坐标').fontSize(12).fontColor('#98AABD').layoutWeight(1)
          Text('Y 坐标').fontSize(12).fontColor('#98AABD').layoutWeight(1)
        }.width('100%')
        Row({ space: 8 }) {
          TextInput({ text: this.xText, placeholder: 'X' }).type(InputType.Number).layoutWeight(1).height(44)
            .backgroundColor('#202E3D').fontColor('#FFFFFF').placeholderColor('#98AABD').onChange((s: string) => {
            this.xText = s;
          })
          TextInput({ text: this.yText, placeholder: 'Y' }).type(InputType.Number).layoutWeight(1).height(44)
            .backgroundColor('#202E3D').fontColor('#FFFFFF').placeholderColor('#98AABD').onChange((s: string) => {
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
          TextInput({ text: this.swipeText, placeholder: 'x1 y1 x2 y2 速度' }).layoutWeight(1).height(44)
            .backgroundColor('#202E3D').fontColor('#FFFFFF').placeholderColor('#98AABD').onChange((s: string) => {
            this.swipeText = s;
          })
          this.Btn('滑动', () => {
            this.doSwipe();
          }, '#28394B')
        }
        .width('100%')

        this.SectionTitle('应用')
        Column({ space: 8 }) {
          TextInput({ text: this.bundleText, placeholder: 'bundleName' }).width('100%').height(44)
            .backgroundColor('#202E3D').fontColor('#FFFFFF').placeholderColor('#98AABD').onChange((s: string) => {
            this.bundleText = s;
          })
          TextInput({ text: this.abilityText, placeholder: 'ability' }).width('100%').height(44)
            .backgroundColor('#202E3D').fontColor('#FFFFFF').placeholderColor('#98AABD').onChange((s: string) => {
            this.abilityText = s;
          })
        }
        .width('100%')
        Row({ space: 8 }) {
          this.Btn('启动', () => {
            this.doStart();
          }, '#247D74')
          this.Btn('停止', () => {
            this.doStop();
          }, '#8D4048')
          this.Btn('应用列表', () => {
            this.loadApps();
          }, '#28394B')
          this.Btn('设备信息', () => {
            this.loadInfo();
          }, '#28394B')
        }
        .width('100%')

        if (this.fgText.length > 0) {
          Text('前台: ' + this.fgText).fontSize(12).fontColor('#72DCC6').width('100%')
        }

        if (this.uiNodes.length > 0) {
          this.SectionTitle('UI 树（点一项即在中心点击）  ' + this.uiNodes.length + ' 项')
          ForEach(this.uiNodes.slice(0, 200), (n: UiNode) => {
            Text('[' + n.depth + '] ' + n.type + (n.id.length > 0 ? ' #' + n.id : '') +
            (n.key.length > 0 ? ' @' + n.key : '') + (n.clickable ? ' ●' : '') +
            (n.text.length > 0 ? '  "' + n.text.substring(0, 40) + '"' : '') +
            '  (' + n.x1 + ',' + n.y1 + ')-(' + n.x2 + ',' + n.y2 + ')')
              .fontSize(12)
              .fontColor(n.clickable ? '#E0E0E0' : '#A8B7C7')
              .maxLines(2)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .padding(6)
              .backgroundColor('#17222E')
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
            Text(a).fontSize(12).fontColor('#B9C7D5').padding(4).width('100%').onClick(() => {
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
    Scroll() {
      Column({ space: 8 }) {
        this.PageHeading('自动化脚本', '编写、保存，随时再次运行')
        ScriptWorkspace({
          scriptText: $scriptText,
          running: this.running,
          connected: this.connected,
          busy: this.busy,
          runIndex: this.runIndex,
          onRun: () => { this.runScript(); },
          onStop: () => { this.stopFlag = true; }
        })
        this.SectionTitle('Shell 命令')
        Row({ space: 8 }) {
          TextInput({ text: this.cmdText, placeholder: '任意 hdc shell 命令' }).layoutWeight(1).height(44)
            .backgroundColor('#202E3D').fontColor('#FFFFFF').placeholderColor('#98AABD')
            .onChange((s: string) => { this.cmdText = s; })
          this.Btn('执行', () => { this.doShell(); })
        }.width('100%')
        Row({ space: 8 }) {
          this.Btn('截屏', () => { this.refreshShot(); })
          this.Btn('UI树', () => { this.loadUiTree(); }, '#28394B')
        }.width('100%')
      }.padding(20).width('100%')
    }.width('100%').height('100%').align(Alignment.Top).scrollBar(BarState.Auto)
  }

  @Builder
  McpTab() {
    Scroll() {
      Column({ space: 8 }) {
        this.PageHeading('连接电脑 AI', 'MCP · 让电脑上的智能体操作这台设备')
        Text('与电脑连接同一 Wi-Fi，启动服务后复制接入配置。')
          .fontSize(13).fontColor('#A8B7C7').width('100%').margin({ bottom: 12 })
        Row({ space: 8 }) {
          Text('端口').fontSize(12).fontColor('#B9C7D5')
          TextInput({ text: this.mcpPortText })
            .type(InputType.Number)
            .fontSize(13)
            .height(44)
            .width(100)
            .backgroundColor('#202E3D')
            .fontColor('#FFFFFF')
            .onChange((v: string) => {
              this.mcpPortText = v;
            })
          Button(this.mcpRunning ? '停止服务' : '启动服务', { type: ButtonType.Normal, stateEffect: true })
            .fontSize(13)
            .height(44)
            .backgroundColor(this.mcpRunning ? '#8D4048' : '#247D74')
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
          .fontSize(12).fontColor(this.mcpRunning ? '#72DCC6' : '#98AABD').width('100%').margin({ top: 8, bottom: 12 })
        if (this.mcpRunning) {
          Column({ space: 6 }) {
            Text('端点（Endpoint）').fontSize(12).fontColor('#98AABD').width('100%')
            Text(this.mcpUrl).fontSize(14).fontColor('#72DCC6').fontFamily('monospace').width('100%')
              .copyOption(CopyOptions.LocalDevice)
            Row({ space: 8 }) {
              Text('配对码').fontSize(12).fontColor('#98AABD')
              Text(this.mcpCode).fontSize(22).fontColor('#FFD54F').fontFamily('monospace').fontWeight(FontWeight.Bold)
                .letterSpacing(2)
              Blank()
              this.Btn('重新生成', () => {
                this.mcpRegenCode();
              }, '#28394B')
            }
            .width('100%')
            Text('电脑端请求需带请求头  Authorization: Bearer ' + this.mcpCode + '（也可用 ?token=' + this.mcpCode + '）')
              .fontSize(12).fontColor('#98AABD').width('100%')
          }
          .width('100%')
          .padding(10)
          .backgroundColor('#17222E')
          .borderRadius(12)

          Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.Start }) {
            Button('复制 Claude Code 命令', { type: ButtonType.Normal, stateEffect: true })
              .fontSize(12).height(44).backgroundColor('#28394B').borderRadius(12).margin({ right: 8, bottom: 8 })
              .onClick(() => {
                if (this.mcp !== null) {
                  this.copyText(this.mcp.claudeCmd(), ' Claude Code 命令');
                }
              })
            Button('复制 JSON 配置', { type: ButtonType.Normal, stateEffect: true })
              .fontSize(12).height(44).backgroundColor('#28394B').borderRadius(12).margin({ right: 8, bottom: 8 })
              .onClick(() => {
                if (this.mcp !== null) {
                  this.copyText(this.mcp.clientJson(), ' JSON 配置');
                }
              })
            Button('复制 Harness YAML', { type: ButtonType.Normal, stateEffect: true })
              .fontSize(12).height(44).backgroundColor('#28394B').borderRadius(12).margin({ right: 8, bottom: 8 })
              .onClick(() => {
                if (this.mcp !== null) {
                  this.copyText(this.mcp.harnessYaml(), ' Harness YAML');
                }
              })
            Button('复制端点', { type: ButtonType.Normal, stateEffect: true })
              .fontSize(12).height(44).backgroundColor('#28394B').borderRadius(12).margin({ right: 8, bottom: 8 })
              .onClick(() => {
                this.copyText(this.mcpUrl, '端点');
              })
          }
          .width('100%')

          Column({ space: 4 }) {
            Text('接入方法').fontSize(12).fontColor('#B9C7D5').width('100%')
            Text('• Claude Code：终端执行上面复制的命令，然后 /mcp 查看 hdcctl 工具\n' +
              '• DeepSeek Harness：插件管理安装 dsh-mcp-center，再在配置中加入复制的 YAML，重启 Harness\n' +
              '• Cursor / Cherry Studio / Claude Desktop：设置 → MCP → 新建，类型 HTTP/Streamable HTTP，' +
              '粘贴端点 URL，请求头 Authorization = Bearer ' + this.mcpCode + '\n' +
              '• 电脑与手机须在同一 Wi‑Fi；手机通知栏会常驻“HdcCtl 正在传输数据”以保持后台不被冻结')
              .fontSize(12).fontColor('#A8B7C7').width('100%')
          }
          .width('100%')
          .padding(10)
          .backgroundColor('#17222E')
          .borderRadius(12)

          Row({ space: 8 }) {
            this.Btn('本机自测', () => {
              this.mcpSelfTest();
            }, '#28394B')
            Text('自测会在手机本机走一遍 initialize → tools/list → device_info，结果见日志页')
              .fontSize(12).fontColor('#98AABD').layoutWeight(1)
          }
          .width('100%')

          this.SectionTitle('最近调用')
          if (this.mcpCalls.length === 0) {
            Text('暂无调用').fontSize(12).fontColor('#98AABD').width('100%')
          }
          ForEach(this.mcpCalls, (line: string) => {
            Text(line).fontSize(12).fontColor(line.indexOf('✗') >= 0 ? '#FF8A80' : '#CFCFCF')
              .fontFamily('monospace').width('100%')
          }, (line: string, idx: number) => idx.toString() + '_' + line)
        } else {
          Text('启动后将显示连接地址、配对码和客户端配置。')
            .fontSize(12).fontColor('#98AABD').width('100%')
        }
        Row() {
          Text('可用工具 · ' + this.mcpToolCount).fontSize(16).fontColor('#EDF3F8')
          Blank()
          Text(this.showTools ? '收起 −' : '展开 +').fontSize(13).fontColor('#72DCC6')
        }.width('100%').padding({ top: 20, bottom: 16 }).onClick(() => { this.showTools = !this.showTools; })
        if (this.showTools) {
        ForEach(this.mcpTools, (line: string) => {
          if (line.startsWith('【')) {
            Text(line).fontSize(12).fontColor('#72DCC6').width('100%').margin({ top: 6 })
          } else {
            Text(line).fontSize(12).fontColor('#A8B7C7').width('100%')
          }
        }, (line: string, idx: number) => idx.toString() + '_' + line)
        }
      }
      .padding(20)
      .width('100%')
    }
    .width('100%')
    .height('100%')
    .align(Alignment.Top)
    .backgroundColor('#0D141C')
  }

  @Builder
  LogTab() {
    Column({ space: 12 }) {
      this.PageHeading('运行日志', '连接状态与每一步执行结果')
      Row({ space: 8 }) {
        this.Btn('清空日志', () => { this.logLines = []; }, '#28394B')
        Blank()
        Text(this.logLines.length + ' 条记录').fontSize(12).fontColor('#98AABD')
      }.width('100%')
      if (this.trafficText.length > 0) {
        Text(this.trafficText).fontSize(12).fontColor('#72DCC6').width('100%')
      }
      List({ scroller: this.scor, space: 12 }) {
        if (this.logLines.length === 0) {
          ListItem() {
            Text('暂无日志，连接设备后将在这里显示运行记录。')
              .fontSize(14).fontColor('#98AABD').padding(16)
          }
        }
        ForEach(this.logLines, (line: string) => {
          ListItem() {
            Text(line).fontSize(12).lineHeight(20)
              .fontColor(line.indexOf('失败') >= 0 || line.indexOf('✗') >= 0 ? '#F3A998' : '#B9C7D5')
              .fontFamily('monospace').copyOption(CopyOptions.LocalDevice).width('100%')
          }
        }, (line: string, idx: number) => idx.toString() + '_' + line)
      }.width('100%').layoutWeight(1).padding(16).backgroundColor('#17222E').borderRadius(16)
    }.padding(20).width('100%').height('100%')
  }

  @Builder
  AboutTab() {
    Scroll() {
      Column({ space: 10 }) {
        Text('关于 HdcCtl').fontSize(24).fontColor('#FFFFFF').fontWeight(FontWeight.Bold)
        Text('你的设备自动化工作台。\n通过 HDC 连接，让操作、脚本与 AI 在此协同。')
          .fontSize(12).fontColor('#A8B7C7')
        this.SectionTitle('原理')
        Text('1. 开发人员选项 → 无线调试 打开后，hdcd 在本机监听一个随机端口\n' +
        '2. 本应用用 TCP 连接 127.0.0.1:端口，完成 hdc 通道握手与会话握手\n' +
        '3. 首次连接需在弹窗中允许调试：应用用 RSA-3072 密钥对 token 做 PSS/SHA-512 签名\n' +
        '4. 通过 CMD_UNITY_EXECUTE 执行 uitest uiInput / screenCap / dumpLayout 等指令')
          .fontSize(12).fontColor('#B9C7D5').lineHeight(18)
        this.SectionTitle('本机公钥指纹 (SHA-256)')
        Text(this.fpText.length > 0 ? this.fpText : '连接后显示')
          .fontSize(12).fontColor('#72DCC6').fontFamily('monospace').copyOption(CopyOptions.LocalDevice)
        Row({ space: 8 }) {
          this.Btn('重置密钥', () => {
            this.resetKey();
          }, '#8D4048')
        }
        this.SectionTitle('开源参考')
        Text('• openharmony/developtools_hdc（官方 hdc 实现，协议来源）\n' +
        '• w1663/hdc-js（纯 JS 的 HDC 线协议实现，借鉴了帧解析思路）\n' +
        '• HarmonyOS uitest（uiInput / screenCap / dumpLayout）')
          .fontSize(12).fontColor('#B9C7D5').lineHeight(18)
        this.SectionTitle('如何获取端口')
        Text('设置 → 系统和更新 → 开发人员选项 → 无线调试 → 打开，界面显示“IP 地址和端口”，只需填端口（冒号后的数字）。\n' +
        '注意：无线调试关闭再打开后端口会变化；部分机型需先连接 Wi‑Fi 并保持屏幕解锁。')
          .fontSize(12).fontColor('#B9C7D5').lineHeight(18)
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
  AiTab() {
    Column({ space: 8 }) {
      Row() {
        Text('AI 助手').fontSize(24).fontWeight(FontWeight.Bold).fontColor('#EDF3F8')
        Blank()
        Button(this.aiShowCfg ? '收起' : '配置').fontSize(13).height(40)
          .backgroundColor('#202E3D').fontColor('#72DCC6')
          .onClick(() => { this.aiShowCfg = !this.aiShowCfg; })
        Button('新对话').fontSize(13).height(40).margin({ left: 8 })
          .backgroundColor('#202E3D').fontColor('#B9C7D5').onClick(() => { this.aiNewChat(); })
      }.width('100%')
      Row() {
        Select(this.aiModelOptions)
          .selected(this.aiModelIdx)
          .value(AI_MODELS[this.aiModelIdx])
          .font({ size: 12 })
          .fontColor('#E0E0E0')
          .backgroundColor('#202E3D')
          .arrowPosition(ArrowPosition.END)
          .selectedOptionBgColor('#247D74')
          .selectedOptionFontColor('#FFFFFF')
          .optionFontColor('#E0E0E0')
          .optionBgColor('#202E3D')
          .onSelect((index: number) => {
            this.aiModelIdx = index;
            this.applyAiCfg(true);
          })
        Blank()
        Text('本机工具 · ' + this.mcpToolCount).fontSize(12).fontColor('#98AABD')
      }.width('100%')

      if (this.aiShowCfg) {
        Scroll() {
        Column({ space: 8 }) {
          Text('连接你的 AI').fontSize(18).fontColor('#EDF3F8').width('100%')
          Text('密钥保存在本机，连接到下方服务。').fontSize(12).fontColor('#98AABD').width('100%')
          Text('API Key').fontSize(12).fontColor('#B9C7D5').width('100%')
          TextInput({ text: this.aiKey, placeholder: 'DeepSeek API Key（sk-…）' }).id('ai-config-key')
            .type(InputType.Password)
            .fontSize(13).height(44).backgroundColor('#17222E').fontColor('#FFFFFF').placeholderColor('#98AABD')
            .onChange((v: string) => {
              this.aiKey = v;
            })
          Text('服务地址').fontSize(12).fontColor('#B9C7D5').width('100%')
          TextInput({ text: this.aiBase, placeholder: 'API Base URL' }).id('ai-config-base')
            .fontSize(13).height(44).backgroundColor('#17222E').fontColor('#FFFFFF').placeholderColor('#98AABD')
            .onChange((v: string) => {
              this.aiBase = v;
            })
          Row({ space: 8 }) {
            this.Btn('保存配置', () => {
              this.applyAiCfg(true);
              if (this.aiKeySet) { this.aiShowCfg = false; }
            }, '#247D74')
            Text(this.aiKeySet ? '✓ Key 已配置' : '尚未配置 Key')
              .fontSize(12).fontColor(this.aiKeySet ? '#72DCC6' : '#EAC58A')

          }
          .width('100%')
        }
        .width('100%').padding(12).backgroundColor('#17222E').borderRadius(16)
        }.layoutWeight(1).width('100%').align(Alignment.Top)
      } else {
      if (this.aiKeySet || this.aiRunning) {
      Text(this.aiStatus)
        .fontSize(12).fontColor('#90A4AE').maxLines(2)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')

      }
      // 消息列表
      List({ scroller: this.aiScor, space: 6 }) {
        if (this.aiItems.length === 0) {
          ListItem() {
            Column({ space: 6 }) {
              Text('想让设备做些什么？').fontSize(18).fontColor('#EDF3F8').fontWeight(FontWeight.Medium)
              Text('描述任务，让 AI 操作设备。\n首次使用请先配置 API Key。')
                .fontSize(13).fontColor('#98AABD').lineHeight(20).margin({ top: 4, bottom: 8 })
              Flex({ wrap: FlexWrap.Wrap, space: { main: LengthMetrics.vp(8), cross: LengthMetrics.vp(10) } }) {
                ForEach(['看看屏幕上是什么', '查看已保存脚本', '回到桌面', '打开计算器'], (q: string) => {
                  Text(q)
                    .fontSize(12).fontColor('#72DCC6')
                    .padding({ left: 10, right: 10, top: 6, bottom: 6 })
                    .backgroundColor('#202E3D').borderRadius(14)
                    .onClick(() => {
                      this.aiQuick(q);
                    })
                }, (q: string) => q)
              }
            }
            .width('100%').padding(16).backgroundColor('#17222E').borderRadius(12)
            .alignItems(HorizontalAlign.Start)
          }
        }
        ForEach(this.aiItems, (item: ChatItem, idx: number) => {
          ListItem() {
            if (item.kind === 'user') {
              Row() {
                Text(item.text)
                  .fontSize(14).fontColor('#FFFFFF').padding({ left: 12, right: 12, top: 8, bottom: 8 })
                  .backgroundColor('#247D74').borderRadius(14).maxLines(30)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
              }
              .width('100%').justifyContent(FlexAlign.End)
            } else if (item.kind === 'assistant') {
              Column({ space: 4 }) {
                if (item.thinking.length > 0) {
                  Text('💭 ' + item.thinking)
                    .fontSize(12).fontColor('#8D9DB6').maxLines(6)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                }
                Text(item.text.length > 0 ? item.text : (item.streaming ? '…' : ''))
                  .fontSize(14).fontColor('#E8E8E8').width('100%')
                if (item.streaming) {
                  Text('▍').fontSize(14).fontColor('#72DCC6')
                }
              }
              .width('100%').padding(10).backgroundColor('#202E3D').borderRadius(12)
              .alignItems(HorizontalAlign.Start)
            } else {
              Column({ space: 4 }) {
                Row({ space: 6 }) {
                  Text((item.streaming ? '◌ ' : (item.isError ? '✗ ' : '✓ ')) + item.name)
                    .fontSize(12).fontColor(item.isError ? '#FF8A80' : '#72DCC6').fontWeight(FontWeight.Medium)
                  Text(item.streaming ? '执行中…' : '')
                    .fontSize(12).fontColor('#FFB74D')
                }
                if (item.args.length > 0 && item.args !== '{}') {
                  Text(item.args)
                    .fontSize(12).fontColor('#98AABD').fontFamily('monospace').maxLines(3)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                }
                if (item.result.length > 0) {
                  Text(item.result)
                    .fontSize(12).fontColor('#B0BEC5').fontFamily('monospace').maxLines(8)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                }
              }
              .width('100%').padding(10).backgroundColor('#17222E').borderRadius(10)
              .border({ width: 0.5, color: '#263238' })
              .alignItems(HorizontalAlign.Start)
            }
          }
        }, (item: ChatItem, idx: number) => {
          return idx.toString() + '_' + item.kind + '_' + item.text.length + '_' + item.thinking.length + '_' +
            item.result.length + '_' + (item.streaming ? 's' : 'd') + (item.isError ? 'e' : '')
        })
      }
      .width('100%')
      .layoutWeight(1)
      .scrollBar(BarState.Auto)
      .backgroundColor('#0D141C')

      // 输入区
      Row({ space: 8 }) {
        TextArea({ text: this.aiInput, placeholder: '描述任务…' }).id('ai-chat-input')
          .fontSize(14).backgroundColor('#17222E').fontColor('#FFFFFF').placeholderColor('#98AABD').borderRadius(10)
          .height(56).layoutWeight(1)
          .onChange((v: string) => {
            this.aiInput = v;
          })
        Button(this.aiRunning ? '停止' : '发送')
          .fontSize(14).fontWeight(FontWeight.Medium)
          .height(44).fontColor('#FFFFFF').backgroundColor(this.aiRunning ? '#8D4048' : '#247D74')
          .onClick(() => {
            this.aiSend();
          })
      }
      .width('100%')
      .alignItems(VerticalAlign.Bottom)
      }
    }
    .width('100%')
    .height('100%')
    .padding(20)
  }

  @Builder
  PageHeading(title: string, subtitle: string) {
    Column({ space: 6 }) {
      Text(title).fontSize(24).fontWeight(FontWeight.Bold).fontColor('#EDF3F8')
      Text(subtitle).fontSize(13).fontColor('#98AABD')
    }.width('100%').alignItems(HorizontalAlign.Start).margin({ bottom: 12 })
  }

  @Builder
  NavItem(index: number, label: string, icon: Resource) {
    Column({ space: 5 }) {
      Image(icon).width(21).height(21).opacity(this.selectedTab === index ? 1 : 0.65)
      Text(label).fontSize(11).fontWeight(this.selectedTab === index ? FontWeight.Bold : FontWeight.Normal)
        .fontColor(this.selectedTab === index ? '#72DCC6' : '#98AABD')
    }.width('100%').height(60).justifyContent(FlexAlign.Center)
      .backgroundColor(this.selectedTab === index ? '#1B2F36' : '#111C27').borderRadius(12)
  }

  build() {
    Column() {
      Column({ space: 12 }) {
        Row({ space: 8 }) {
          Text('H').fontSize(18).fontWeight(FontWeight.Bold).fontColor('#0D141C')
            .width(32).height(32).textAlign(TextAlign.Center).backgroundColor('#72DCC6').borderRadius(10)
          Text('HdcCtl').fontSize(20).fontWeight(FontWeight.Bold).fontColor('#EDF3F8')
          Blank()
          this.StatusDot()
          Text(this.connected ? '已连接' : (this.busy ? '连接中' : '未连接'))
            .fontSize(12).fontColor(this.statusColor)
        }.width('100%')
        Row({ space: 10 }) {
          TextInput({ text: this.portText, placeholder: '无线调试端口' })
            .type(InputType.Number).layoutWeight(1).height(44).fontSize(14)
            .backgroundColor('#202E3D').fontColor('#EDF3F8').placeholderColor('#98AABD')
            .borderRadius(12).enabled(!this.connected && !this.busy)
            .onChange((s: string) => { this.portText = s; })
          Button(this.connected ? '断开' : (this.busy ? '连接中…' : '连接设备'))
            .fontSize(14).fontWeight(FontWeight.Medium).height(44).borderRadius(12)
            .backgroundColor(this.connected ? '#28394B' : '#72DCC6')
            .fontColor(this.connected ? '#EDF3F8' : '#102D2A').enabled(!this.busy)
            .onClick(() => { if (this.connected) { this.disconnect(); } else { this.connect(); } })
        }.width('100%')
        if (this.statusText !== '开启无线调试后，输入端口即可连接') {
          Text(this.statusText).fontSize(12).fontColor(this.statusColor).width('100%').maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
      }.padding({ left: 20, right: 20, top: 12, bottom: 16 }).width('100%').backgroundColor('#111C27')
      Tabs({ barPosition: BarPosition.End, controller: this.tabsCtl }) {
        TabContent() { this.ScreenTab() }.tabBar(this.NavItem(0, '屏幕', $r('app.media.nav_screen')))
        TabContent() { this.ScriptTab() }.tabBar(this.NavItem(1, '脚本', $r('app.media.nav_script')))
        TabContent() { this.McpTab() }.tabBar(this.NavItem(2, 'MCP', $r('app.media.nav_mcp')))
        TabContent() { this.AiTab() }.tabBar(this.NavItem(3, 'AI', $r('app.media.nav_ai')))
        TabContent() { this.LogTab() }.tabBar(this.NavItem(4, '日志', $r('app.media.nav_log')))
        TabContent() { this.AboutTab() }.tabBar(this.NavItem(5, '关于', $r('app.media.nav_about')))
      }.barHeight(68).barBackgroundColor('#111C27').scrollable(false).vertical(false)
        .onChange((i: number) => { this.selectedTab = i; }).layoutWeight(1)
    }.width('100%').height('100%').backgroundColor('#0D141C')
      .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.BOTTOM])
  }
}
