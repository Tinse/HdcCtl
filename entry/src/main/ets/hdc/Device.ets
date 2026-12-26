/**
 * 基于 hdc shell 的高层设备操作（对应“大圣自动点击器”的核心能力）：
 * 截屏 / 点击 / 双击 / 长按 / 滑动 / 按键 / 输入文本 / UI 树 / 前台应用 / 启停应用 / 设备信息。
 */
import { image } from '@kit.ImageKit';
import { util } from '@kit.ArkTS';
import { HdcClient } from './HdcClient';
import { JT_ARR, JT_BOOL, JT_OBJ, JsonParser, JsonVal, parseBounds } from './Json';

const TMP: string = '/data/local/tmp/hdcctl_';

export class ScreenShot {
  pixelMap: image.PixelMap | null = null;
  width: number = 0;
  height: number = 0;
  rawBytes: number = 0;
  costMs: number = 0;
  startedAt: number = 0;
  takenAt: number = 0;
  transferredAt: number = 0;
  decodedAt: number = 0;
  format: string = '';
}

export class UiNode {
  text: string = '';
  type: string = '';
  id: string = '';
  key: string = '';
  x1: number = 0;
  y1: number = 0;
  x2: number = 0;
  y2: number = 0;
  clickable: boolean = false;
  depth: number = 0;
  attributes: JsonVal = new JsonVal();
  visible: boolean = true;
  windowIndex: number = 0;
  parentIndex: number = -1;

  cx(): number {
    return Math.floor((this.x1 + this.x2) / 2);
  }

  cy(): number {
    return Math.floor((this.y1 + this.y2) / 2);
  }
}

export class ForegroundApp {
  bundle: string = '';
  ability: string = '';
  raw: string = '';
}



export function shellQuote(s: string): string {
  return "'" + s.replace(/'/g, `'\\''`) + "'";
}

export class Device {
  private client: HdcClient;
  beforeUiAction: (() => Promise<void>) | null = null;
  private seq: number = 0;
  private commandSeq: number = 0;

  constructor(client: HdcClient) {
    this.client = client;
  }

  raw(): HdcClient {
    return this.client;
  }

  /** A closed HDC channel only confirms transport completion. Keep the raw
   * shell API unchanged; controlled device commands must also report an exit
   * status, and some OHOS utilities report explicit errors with status zero. */
  private async checkedShell(command: string, timeoutMs: number = 30000): Promise<string> {
    const marker: string = '__HDCCTL_EXIT_' + Date.now() + '_' + this.commandSeq++ + '__';
    const response: string = await this.client.shell('( ' + command +
      ' ) 2>&1; printf \'\\n' + marker + '%s\\n\' "$?"', timeoutMs);
    const boundary: number = response.lastIndexOf('\n' + marker);
    if (boundary < 0) {
      throw new Error('DEVICE_RESULT_UNKNOWN: 设备未返回命令退出状态: ' + response.substring(0, 2000));
    }
    const output: string = response.substring(0, boundary);
    const status: string = response.substring(boundary + marker.length + 1).trim();
    if (!/^\d+$/.test(status)) {
      throw new Error('DEVICE_RESULT_UNKNOWN: 设备返回了无效退出状态: ' + response.substring(0, 2000));
    }
    // Deliberately match diagnostic line prefixes, not arbitrary user text or
    // JSON fields that happen to contain words such as "error" or "failed".
    const diagnostic: RegExp = /(?:^|\n)[ \t]*(?:error\s*(?::|\[)|\[error\]|fail(?:ed)?\s*:|failed to\b)/i;
    if (Number(status) !== 0 || diagnostic.test(output)) {
      throw new Error('DEVICE_COMMAND_FAILED: exit=' + status + '\n' + output.substring(0, 2000));
    }
    return output;
  }

  async click(x: number, y: number): Promise<string> {
    if (this.beforeUiAction !== null) { await this.beforeUiAction(); }
    return this.checkedShell('uitest uiInput click ' + x + ' ' + y);
  }

  async doubleClick(x: number, y: number): Promise<string> {
    if (this.beforeUiAction !== null) { await this.beforeUiAction(); }
    return this.checkedShell('uitest uiInput doubleClick ' + x + ' ' + y);
  }

  async longClick(x: number, y: number): Promise<string> {
    if (this.beforeUiAction !== null) { await this.beforeUiAction(); }
    return this.checkedShell('uitest uiInput longClick ' + x + ' ' + y);
  }

  /** velocity: px/s，默认 600 */
  async swipe(x1: number, y1: number, x2: number, y2: number, velocity: number = 600): Promise<string> {
    if (this.beforeUiAction !== null) { await this.beforeUiAction(); }
    return this.checkedShell('uitest uiInput swipe ' + x1 + ' ' + y1 + ' ' + x2 + ' ' + y2 + ' ' + velocity);
  }

  /** 拖拽（uitest drag，与 swipe 同参，语义为按住拖动） */
  async drag(x1: number, y1: number, x2: number, y2: number, velocity: number = 600): Promise<string> {
    if (this.beforeUiAction !== null) { await this.beforeUiAction(); }
    return this.checkedShell('uitest uiInput drag ' + x1 + ' ' + y1 + ' ' + x2 + ' ' + y2 + ' ' + velocity);
  }

  /** 方向甩动：direction 0=左 1=右 2=上 3=下 */
  async fling(direction: number, velocity: number = 600): Promise<string> {
    if (this.beforeUiAction !== null) { await this.beforeUiAction(); }
    return this.checkedShell('uitest uiInput dircFling ' + direction + ' ' + velocity);
  }

  /** key: Back / Home / Power 等（uitest keyEvent 支持的键名或键码） */
  async keyEvent(key: string): Promise<string> {
    const named: string[] = ['Back', 'Home', 'Power', 'Menu', 'Enter', 'Tab', 'Space', 'Backspace',
      'Delete', 'Escape', 'Up', 'Down', 'Left', 'Right', 'VolumeUp', 'VolumeDown'];
    if (!named.includes(key) && !/^\d{1,5}$/.test(key)) {
      throw new Error('INVALID_KEY: 按键须为支持的键名或数字键码');
    }
    if (this.beforeUiAction !== null) { await this.beforeUiAction(); }
    return this.checkedShell('uitest uiInput keyEvent ' + shellQuote(key));
  }

  async inputText(x: number, y: number, text: string): Promise<string> {
    if (this.beforeUiAction !== null) { await this.beforeUiAction(); }
    return this.checkedShell('uitest uiInput inputText ' + x + ' ' + y + ' ' + shellQuote(text));
  }

  onTransfer: ((file: string, received: number, total: number) => void) | null = null;

  private async readFile(path: string, size: number): Promise<Uint8Array> {
    if (!Number.isSafeInteger(size) || size < 1 || size > 32 * 1024 * 1024) {
      throw new Error('DEVICE_COMMAND_FAILED: 无效的设备文件大小 ' + size);
    }
    const bytes: Uint8Array = await this.client.shellBytes('cat ' + path, 30000, (received: number): void => {
      if (this.onTransfer !== null) { this.onTransfer(path, received, size); }
    });
    if (bytes.length !== size) { throw new Error('DEVICE_COMMAND_FAILED: 文件传输不完整 ' + bytes.length + '/' + size); }
    return bytes;
  }

  /** OCR uses device JPEG. Saved screenshots and template matching stay lossless. */
  async screenShot(savePath: string = '', fast: boolean = false): Promise<ScreenShot> {
    const shot: ScreenShot = new ScreenShot();
    shot.startedAt = Date.now();
    const jpeg: boolean = fast && !savePath;
    const path: string = TMP + shot.startedAt + '_' + this.seq++ + (jpeg ? '.jpeg' : '.png');
    try {
      let size: number = 0;
      try {
        const capture: string = jpeg ? 'snapshot_display -f ' : 'uitest screenCap -p ';
        size = Number((await this.checkedShell(capture + path + ' >/dev/null && wc -c < ' + path, 20000)).trim());
        if (!Number.isSafeInteger(size) || size < 100) { throw new Error('DEVICE_COMMAND_FAILED: 截图文件不可用'); }
      } catch (failure) {
        if (!jpeg || !(failure as Error).message.startsWith('DEVICE_COMMAND_FAILED:')) { throw failure as Error; }
        const fallback: ScreenShot = await this.screenShot('', false);
        fallback.startedAt = shot.startedAt;
        fallback.costMs = Date.now() - shot.startedAt;
        return fallback;
      }
      shot.takenAt = Date.now();
      shot.format = jpeg ? 'jpeg' : 'png';
      const bytes: Uint8Array = await this.readFile(path, size);
      shot.transferredAt = Date.now();
      shot.rawBytes = bytes.length;
      if (savePath) { await this.checkedShell('cp ' + path + ' ' + shellQuote(savePath), 20000); }
      const ab: ArrayBuffer = bytes.byteOffset === 0 && bytes.byteLength === bytes.buffer.byteLength ?
        bytes.buffer as ArrayBuffer : bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength) as ArrayBuffer;
      const src: image.ImageSource = image.createImageSource(ab);
      try {
        const info: image.ImageInfo = await src.getImageInfo();
        shot.width = info.size.width;
        shot.height = info.size.height;
        shot.pixelMap = await src.createPixelMap({ desiredPixelFormat: image.PixelMapFormat.RGBA_8888, editable: true });
        shot.decodedAt = Date.now();
      } finally { try { await src.release(); } catch (_) {} }
    } finally {
      await this.client.shell('rm -f ' + path, 5000).catch((_e: Error) => {});
    }
    shot.costMs = Date.now() - shot.startedAt;
    return shot;
  }

  async uiTree(mode: string = 'default'): Promise<UiNode[]> {
    if (!['default', 'extended', 'unfiltered'].includes(mode)) { throw new Error('INVALID_ARGUMENT: mode'); }
    const flag: string = mode === 'extended' ? '-a ' : mode === 'unfiltered' ? '-i ' : '';
    const path: string = TMP + 'layout_' + Date.now() + '_' + this.seq++ + '.json';
    try {
      const size: number = Number((await this.checkedShell('uitest dumpLayout ' + flag + '-p ' + path +
        ' >/dev/null && wc -c < ' + path, 30000)).trim());
      if (!Number.isSafeInteger(size) || size < 1) { throw new Error('DEVICE_COMMAND_FAILED: 控件树不是有效 JSON 对象'); }
      const bytes: Uint8Array = await this.readFile(path, size);
      const text: string = util.TextDecoder.create('utf-8', { fatal: true }).decodeToString(bytes);
      const parser: JsonParser = new JsonParser();
      const root: JsonVal = parser.parse(text);
      const windows: JsonVal[] = root.type === JT_ARR && mode === 'unfiltered' ? root.arr : [root];
      if (!parser.valid() || !windows.length || windows.some((v: JsonVal): boolean => v.type !== JT_OBJ)) {
        throw new Error('DEVICE_COMMAND_FAILED: 控件树不是有效 JSON 对象或窗口列表');
      }
      const nodes: UiNode[] = [];
      for (let i: number = 0; i < windows.length; i++) { this.walk(windows[i], 0, nodes, i, -1, true); }
      return nodes;
    } finally { await this.client.shell('rm -f ' + path, 5000).catch((_e: Error) => {}); }
  }

  private walk(v: JsonVal, depth: number, out: UiNode[], windowIndex: number, parent: number, visible: boolean): void {
    if (v.type !== JT_OBJ) {
      return;
    }
    const attrs: JsonVal | null = v.get('attributes');
    if (attrs !== null && attrs.type === JT_OBJ) {
      const n: UiNode = new UiNode();
      n.attributes = attrs;
      n.windowIndex = windowIndex;
      n.parentIndex = parent;
      const opacity: string = attrs.getStr('opacity');
      const visibility: JsonVal | null = attrs.get('visible');
      n.visible = visible && attrs.getStr('visible') !== 'false' && !(visibility !== null &&
        visibility.type === JT_BOOL && !visibility.bool) && !(opacity.length > 0 && Number(opacity) === 0);
      visible = n.visible;
      parent = out.length;
      n.text = attrs.getStr('text');
      n.type = attrs.getStr('type');
      n.id = attrs.getStr('id');
      n.key = attrs.getStr('key');
      n.clickable = attrs.getStr('clickable') === 'true';
      const b: number[] = [0, 0, 0, 0];
      if (parseBounds(attrs.getStr('bounds'), b)) {
        n.x1 = b[0];
        n.y1 = b[1];
        n.x2 = b[2];
        n.y2 = b[3];
      }
      n.depth = depth;
      out.push(n);
    }
    const children: JsonVal | null = v.get('children');
    if (children !== null && children.type === JT_ARR) {
      for (const c of children.arr) {
        this.walk(c, depth + 1, out, windowIndex, parent, visible);
      }
    }
  }

  /** 解析 `aa dump -l`，取前台任务（实机格式：bundle name [x] / main name [x] / state #FOREGROUND）。
   *  分屏/悬浮窗时可能有多个 FOREGROUND，取 Mission ID 最大（最新创建）的那个 */
  async foreground(): Promise<ForegroundApp> {
    const fg: ForegroundApp = new ForegroundApp();
    const text: string = await this.checkedShell('aa dump -l', 20000);
    // 实机格式（每个 mission 一段，main name 在 bundle name 之前）：
    //   Mission ID #7494  mission name #[#bundle:module:ability] ...
    //   main name [CalculatorAbility]
    //   bundle name [com.huawei.hmos.calculator]
    //   state #FOREGROUND  start time [...]
    //   app state #FOREGROUND
    // 按任务解析窗口状态。后台任务和画中画能让进程保持 FOREGROUND，
    // 此时 app state 与用户实际操作的前台窗口可以不同。
    const reId: RegExp = /^Mission ID #(\d+)/;
    const reBundle: RegExp = /bundle name \[([^\]]*)\]/;
    const reAbility: RegExp = /(?:main|ability) name \[([^\]]*)\]/;
    const reState: RegExp = /^[ \t]*state #FOREGROUND\b/m;
    const blocks: string[] = text.split(/(?=Mission ID #)/);
    let bestId: number = -1;
    for (const b of blocks) {
      const mId: RegExpExecArray | null = reId.exec(b);
      const mBundle: RegExpExecArray | null = reBundle.exec(b);
      if (mId === null || mBundle === null || mBundle[1].length === 0 || !reState.test(b)) {
        continue;
      }
      const id: number = parseInt(mId[1]);
      if (id <= bestId) { continue; }
      bestId = id;
      const mAbility: RegExpExecArray | null = reAbility.exec(b);
      fg.bundle = mBundle[1];
      fg.ability = mAbility !== null ? mAbility[1] : '';
      fg.raw = b.trim();
    }
    return fg;
  }

  async listApps(): Promise<string[]> {
    const text: string = await this.checkedShell('bm dump -a', 30000);
    const out: string[] = [];
    for (const line of text.split('\n')) {
      const s: string = line.trim();
      if (s.length > 0 && s.indexOf('.') > 0) {
        out.push(s);
      }
    }
    return out;
  }

  /** 查询应用主 Ability（bm dump 的 mainElementName 形如 bundle.abilityName）；失败返回空串 */
  async mainAbility(bundle: string): Promise<string> {
    const dump: string = await this.checkedShell('bm dump -n ' + shellQuote(bundle), 20000);
    const m: RegExpExecArray | null = /"mainElementName":\s*"([^"]+)"/.exec(dump);
    if (m === null) {
      return '';
    }
    let name: string = m[1];
    const prefix: string = bundle + '.';
    if (name.startsWith(prefix)) {
      name = name.substring(prefix.length);
    }
    return name;
  }

  async startApp(bundle: string, ability: string): Promise<string> {
    if (this.beforeUiAction !== null) { await this.beforeUiAction(); }
    let ab: string = ability;
    if (ab.length === 0) {
      ab = await this.mainAbility(bundle);
    }
    if (ab.length === 0) {
      ab = 'EntryAbility';
    }
    return this.checkedShell('aa start -b ' + shellQuote(bundle) + ' -a ' + shellQuote(ab), 20000);
  }

  async stopApp(bundle: string): Promise<string> {
    return this.checkedShell('aa force-stop ' + shellQuote(bundle), 20000);
  }

  async deviceInfo(): Promise<string> {
    const cmd: string = 'echo "model=$(param get const.product.model)"; ' +
      'echo "name=$(param get const.product.name)"; ' +
      'echo "version=$(param get const.product.software.version)"; ' +
      'echo "api=$(param get const.ohos.apiversion)"; uname -a';
    return this.client.shell(cmd, 20000);
  }

  /** 取屏幕分辩率（优先 uitest 截屏，失败时用 hidumper） */
  async screenSize(): Promise<string> {
    return this.client.shell('hidumper -s RenderService -a screen', 20000);
  }
}
