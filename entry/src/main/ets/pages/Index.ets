import { common } from '@kit.AbilityKit';
import { image } from '@kit.ImageKit';
import { HdcClient, HdcState, errText } from '../hdc/HdcClient';
import { Device, ForegroundApp, ScreenShot, UiNode } from '../hdc/Device';
import { HdcAuth } from '../hdc/HdcAuth';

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
  @State portText: string = '';
  @State statusText: string = '未连接（请先在手机 开发人员选项 打开“无线调试”，填入端口）';
  @State statusColor: string = '#FF9800';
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
  private ctx: common.UIAbilityContext | null = null;
  private client: HdcClient = new HdcClient();
  private dev: Device = new Device(this.client);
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
    const saved: number | undefined = AppStorage.get<number>('hdcPort');
    if (saved !== undefined && saved > 0) {
      this.portText = String(saved);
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
  }

  aboutToDisappear(): void {
    this.client.disconnect().catch((_e: Error) => {
    });
  }

  private applyState(s: HdcState, msg: string): void {
    this.statusText = msg;
    if (s === HdcState.Ready) {
      this.statusColor = '#4CD964';
    } else if (s === HdcState.Error) {
      this.statusColor = '#FF5252';
    } else {
      this.statusColor = '#FF9800';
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
    const sp: number = line.indexOf(' ');
    const cmd: string = (sp < 0 ? line : line.substring(0, sp)).toLowerCase();
    const rest: string = sp < 0 ? '' : line.substring(sp + 1).trim();
    const nums: number[] = this.parseNums(rest, 6);
    if (cmd === 'tap' || cmd === 'click') {
      await this.dev.click(nums[0], nums[1]);
      return;
    }
    if (cmd === 'long') {
      await this.dev.longClick(nums[0], nums[1]);
      return;
    }
    if (cmd === 'double') {
      await this.dev.doubleClick(nums[0], nums[1]);
      return;
    }
    if (cmd === 'swipe') {
      await this.dev.swipe(nums[0], nums[1], nums[2], nums[3], nums[4] > 0 ? nums[4] : 600);
      return;
    }
    if (cmd === 'back') {
      await this.dev.keyEvent('Back');
      return;
    }
    if (cmd === 'home') {
      await this.dev.keyEvent('Home');
      return;
    }
    if (cmd === 'delay') {
      await sleep(nums[0] > 0 ? nums[0] : 500);
      return;
    }
    if (cmd === 'screen') {
      await this.refreshShot(false);
      return;
    }
    if (cmd === 'text') {
      const parts: string[] = rest.split(/\s+/);
      const text: string = rest.substring(parts[0].length + parts[1].length + 2).replace(/^"|"$/g, '');
      await this.dev.inputText(parseInt(parts[0]), parseInt(parts[1]), text);
      return;
    }
    if (cmd === 'start') {
      const parts2: string[] = rest.split(/\s+/);
      await this.dev.startApp(parts2[0], parts2.length > 1 ? parts2[1] : '');
      return;
    }
    if (cmd === 'kill') {
      await this.dev.stopApp(rest);
      return;
    }
    if (cmd === 'shell') {
      await this.dev.raw().shell(rest, 60000);
      return;
    }
    throw new Error('未知指令 ' + cmd);
  }

  // ---------------- 密钥 ----------------

  resetKey(): void {
    AlertDialog.show({
      message: '重置后会在下次连接时生成新密钥，手机需要重新允许调试。确定重置？',
      autoCancel: true,
      alignment: DialogAlignment.Center,
      primaryButton: {
        value: '取消',
        fontColor: '#4CD964',
        action: () => {
        }
      },
      secondaryButton: {
        value: '重置',
        fontColor: '#FF5252',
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
  Btn(label: string, action: () => void, color: string = '#2E8BFC') {
    Button(label, { type: ButtonType.Normal, stateEffect: true })
      .fontSize(13)
      .height(34)
      .backgroundColor(color)
      .borderRadius(8)
      .padding({ left: 12, right: 12 })
      .enabled(!this.busy)
      .opacity(this.busy ? 0.5 : 1)
      .onClick(action)
  }

  @Builder
  SectionTitle(title: string) {
    Text(title).fontSize(12).fontColor('#7F8C8D').margin({ top: 14, bottom: 6 }).width('100%')
  }

  @Builder
  ScreenTab() {
    Scroll() {
      Column({ space: 8 }) {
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
            Column() {
              Text('暂无截图').fontColor('#555555').fontSize(14)
              Text('连接后自动截屏；点图片=点击，拖动=滑动').fontColor('#444444').fontSize(11).margin({ top: 6 })
            }
          }
          if (this.busy || this.running) {
            LoadingProgress().width(36).height(36).color('#4CD964')
          }
        }
        .width('100%')
        .height(400)
        .backgroundColor('#000000')
        .borderRadius(10)
        .onAreaChange((_o: Area, n: Area) => {
          this.compW = Number(n.width);
          this.compH = Number(n.height);
        })

        Row({ space: 8 }) {
          this.Btn('截图', () => {
            this.refreshShot();
          })
          this.Btn('返回', () => {
            this.doKey('Back');
          }, '#5E35B1')
          this.Btn('主页', () => {
            this.doKey('Home');
          }, '#5E35B1')
          this.Btn('UI树', () => {
            this.loadUiTree();
          }, '#00897B')
          this.Btn('前台', () => {
            this.loadFg();
          }, '#00897B')
        }
        .width('100%')
        .justifyContent(FlexAlign.SpaceBetween)

        Row({ space: 8 }) {
          Text('触控映射').fontSize(12).fontColor('#AAAAAA')
          Toggle({ type: ToggleType.Switch, isOn: this.touchMap })
            .selectedColor('#4CD964')
            .onChange((on: boolean) => {
              this.touchMap = on;
            })
          Blank()
          Text(this.imgW > 0 ? this.imgW + '×' + this.imgH : '').fontSize(12).fontColor('#AAAAAA')
        }
        .width('100%')

        this.SectionTitle('坐标操作')
        Row({ space: 8 }) {
          TextInput({ text: this.xText, placeholder: 'X' }).type(InputType.Number).layoutWeight(1).height(36)
            .backgroundColor('#1E2229').fontColor('#FFFFFF').onChange((s: string) => {
            this.xText = s;
          })
          TextInput({ text: this.yText, placeholder: 'Y' }).type(InputType.Number).layoutWeight(1).height(36)
            .backgroundColor('#1E2229').fontColor('#FFFFFF').onChange((s: string) => {
            this.yText = s;
          })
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
          TextInput({ text: this.swipeText, placeholder: 'x1 y1 x2 y2 速度' }).layoutWeight(1).height(36)
            .backgroundColor('#1E2229').fontColor('#FFFFFF').onChange((s: string) => {
            this.swipeText = s;
          })
          this.Btn('滑动', () => {
            this.doSwipe();
          }, '#F57C00')
        }
        .width('100%')

        this.SectionTitle('应用')
        Row({ space: 8 }) {
          TextInput({ text: this.bundleText, placeholder: 'bundleName' }).layoutWeight(2).height(36)
            .backgroundColor('#1E2229').fontColor('#FFFFFF').onChange((s: string) => {
            this.bundleText = s;
          })
          TextInput({ text: this.abilityText, placeholder: 'ability' }).layoutWeight(1).height(36)
            .backgroundColor('#1E2229').fontColor('#FFFFFF').onChange((s: string) => {
            this.abilityText = s;
          })
        }
        .width('100%')
        Row({ space: 8 }) {
          this.Btn('启动', () => {
            this.doStart();
          }, '#43A047')
          this.Btn('停止', () => {
            this.doStop();
          }, '#E53935')
          this.Btn('应用列表', () => {
            this.loadApps();
          }, '#00897B')
          this.Btn('设备信息', () => {
            this.loadInfo();
          }, '#00897B')
        }
        .width('100%')

        if (this.fgText.length > 0) {
          Text('前台: ' + this.fgText).fontSize(12).fontColor('#4FC3F7').width('100%')
        }

        if (this.uiNodes.length > 0) {
          this.SectionTitle('UI 树（点一项即在中心点击）  ' + this.uiNodes.length + ' 项')
          ForEach(this.uiNodes.slice(0, 200), (n: UiNode) => {
            Text('[' + n.depth + '] ' + n.type + (n.id.length > 0 ? ' #' + n.id : '') +
            (n.key.length > 0 ? ' @' + n.key : '') + (n.clickable ? ' ●' : '') +
            (n.text.length > 0 ? '  "' + n.text.substring(0, 40) + '"' : '') +
            '  (' + n.x1 + ',' + n.y1 + ')-(' + n.x2 + ',' + n.y2 + ')')
              .fontSize(11)
              .fontColor(n.clickable ? '#E0E0E0' : '#9E9E9E')
              .maxLines(2)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .padding(6)
              .backgroundColor('#1A1D23')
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
            Text(a).fontSize(11).fontColor('#BDBDBD').padding(4).width('100%').onClick(() => {
              this.bundleText = a;
              this.abilityText = 'EntryAbility';
            })
          }, (a: string) => a)
        }
      }
      .padding(12)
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
        this.SectionTitle('Shell 命令')
        Row({ space: 8 }) {
          TextInput({ text: this.cmdText, placeholder: '任意 hdc shell 命令' }).layoutWeight(1).height(36)
            .backgroundColor('#1E2229').fontColor('#FFFFFF').onChange((s: string) => {
            this.cmdText = s;
          })
          this.Btn('执行', () => {
            this.doShell();
          })
        }
        .width('100%')

        this.SectionTitle('步骤脚本（每行一条指令）')
        TextArea({ text: this.scriptText, placeholder: 'tap 100 200' })
          .fontSize(12)
          .fontColor('#E0E0E0')
          .backgroundColor('#1A1D23')
          .borderRadius(8)
          .height(300)
          .width('100%')
          .onChange((s: string) => {
            this.scriptText = s;
          })
        Text('指令: tap x y | long x y | double x y | swipe x1 y1 x2 y2 [速度] | back | home | delay ms | ' +
        'text x y "文本" | start bundle ability | kill bundle | screen | shell 命令')
          .fontSize(11).fontColor('#7F8C8D').width('100%')
        Row({ space: 8 }) {
          this.Btn(this.running ? '运行中… 第' + (this.runIndex + 1) + '行' : '运行脚本', () => {
            if (!this.running) {
              this.runScript();
            }
          }, '#43A047')
          this.Btn('停止', () => {
            this.stopFlag = true;
          }, '#E53935')
          this.Btn('截屏', () => {
            this.refreshShot();
          })
          this.Btn('UI树', () => {
            this.loadUiTree();
          }, '#00897B')
        }
        .width('100%')
      }
      .padding(12)
      .width('100%')
    }
    .width('100%')
    .height('100%')
    .scrollBar(BarState.Auto)
  }

  @Builder
  LogTab() {
    List({ scroller: this.scor, space: 2 }) {
      ListItem() {
        Row({ space: 8 }) {
          this.Btn('清空日志', () => {
            this.logLines.splice(0, this.logLines.length);
          }, '#546E7A')
          this.Btn('断开', () => {
            this.disconnect();
          }, '#E53935')
          Blank()
          Text(this.trafficText)
            .fontSize(11).fontColor('#7F8C8D')
        }
        .width('100%')
      }
      ForEach(this.logLines, (line: string) => {
        ListItem() {
          Text(line)
            .fontSize(11)
            .fontColor(line.indexOf('失败') >= 0 || line.indexOf('✗') >= 0 ? '#FF8A80' : '#CFCFCF')
            .fontFamily('monospace')
            .width('100%')
            .padding({ left: 12, right: 12, top: 2, bottom: 2 })
        }
      }, (line: string, idx: number) => idx.toString() + '_' + line)
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#121418')
  }

  @Builder
  AboutTab() {
    Scroll() {
      Column({ space: 10 }) {
        Text('HdcCtl').fontSize(22).fontColor('#FFFFFF').fontWeight(FontWeight.Bold)
        Text('复刻“大圣自动点击器”核心能力：不依赖无障碍服务，通过 hdc 协议操控本机')
          .fontSize(12).fontColor('#9E9E9E')
        this.SectionTitle('原理')
        Text('1. 开发人员选项 → 无线调试 打开后，hdcd 在本机监听一个随机端口\n' +
        '2. 本应用用 TCP 连接 127.0.0.1:端口，完成 hdc 通道握手与会话握手\n' +
        '3. 首次连接需在弹窗中允许调试：应用用 RSA-3072 密钥对 token 做 PSS/SHA-512 签名\n' +
        '4. 通过 CMD_UNITY_EXECUTE 执行 uitest uiInput / screenCap / dumpLayout 等指令')
          .fontSize(12).fontColor('#BDBDBD').lineHeight(18)
        this.SectionTitle('本机公钥指纹 (SHA-256)')
        Text(this.fpText.length > 0 ? this.fpText : '连接后显示')
          .fontSize(11).fontColor('#4FC3F7').fontFamily('monospace').copyOption(CopyOptions.LocalDevice)
        Row({ space: 8 }) {
          this.Btn('重置密钥', () => {
            this.resetKey();
          }, '#E53935')
        }
        this.SectionTitle('开源参考')
        Text('• openharmony/developtools_hdc（官方 hdc 实现，协议来源）\n' +
        '• w1663/hdc-js（纯 JS 的 HDC 线协议实现，借鉴了帧解析思路）\n' +
        '• HarmonyOS uitest（uiInput / screenCap / dumpLayout）')
          .fontSize(12).fontColor('#BDBDBD').lineHeight(18)
        this.SectionTitle('如何获取端口')
        Text('设置 → 系统和更新 → 开发人员选项 → 无线调试 → 打开，界面显示“IP 地址和端口”，只需填端口（冒号后的数字）。\n' +
        '注意：无线调试关闭再打开后端口会变化；部分机型需先连接 Wi‑Fi 并保持屏幕解锁。')
          .fontSize(12).fontColor('#BDBDBD').lineHeight(18)
      }
      .padding(16)
      .width('100%')
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .height('100%')
  }

  build() {
    Column() {
      // 顶部：连接栏
      Column({ space: 6 }) {
        Row({ space: 8 }) {
          Text('HdcCtl').fontSize(18).fontWeight(FontWeight.Bold).fontColor('#FFFFFF')
          Blank()
          TextInput({ text: this.portText, placeholder: '无线调试端口' })
            .type(InputType.Number)
            .width(120)
            .height(36)
            .fontSize(13)
            .backgroundColor('#1E2229')
            .fontColor('#FFFFFF')
            .onChange((s: string) => {
              this.portText = s;
            })
          if (this.client.isReady()) {
            this.Btn('断开', () => {
              this.disconnect();
            }, '#E53935')
          } else {
            this.Btn('连接', () => {
              this.connect();
            }, '#43A047')
          }
        }
        .width('100%')
        Row({ space: 6 }) {
          this.StatusDot()
          Text(this.statusText).fontSize(11).fontColor('#BDBDBD').layoutWeight(1).maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .width('100%')
      }
      .padding({ left: 12, right: 12, top: 10, bottom: 8 })
      .width('100%')
      .backgroundColor('#1A1D23')

      Tabs({ barPosition: BarPosition.End, controller: this.tabsCtl }) {
        TabContent() {
          this.ScreenTab()
        }
        .tabBar('屏幕')

        TabContent() {
          this.ScriptTab()
        }
        .tabBar('脚本')

        TabContent() {
          this.LogTab()
        }
        .tabBar('日志')

        TabContent() {
          this.AboutTab()
        }
        .tabBar('关于')
      }
      .barHeight(52)
      .scrollable(true)
      .vertical(false)
      .onChange((_i: number) => {
      })
      .layoutWeight(1)
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#121418')
  }
}
