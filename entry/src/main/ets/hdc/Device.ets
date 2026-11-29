/**
 * 基于 hdc shell 的高层设备操作（对应“大圣自动点击器”的核心能力）：
 * 截屏 / 点击 / 双击 / 长按 / 滑动 / 按键 / 输入文本 / UI 树 / 前台应用 / 启停应用 / 设备信息。
 */
import { image } from '@kit.ImageKit';
import { util } from '@kit.ArkTS';
import { HdcClient } from './HdcClient';
import { JT_ARR, JT_OBJ, JsonParser, JsonVal, parseBounds } from './Json';

const TMP: string = '/data/local/tmp/hdcctl_';

export class ScreenShot {
  pixelMap: image.PixelMap | null = null;
  width: number = 0;
  height: number = 0;
  rawBytes: number = 0;
  costMs: number = 0;
  takenAt: number = 0;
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

function stripWs(s: string): string {
  let out: string = '';
  for (const ch of s) {
    if (ch !== ' ' && ch !== '\n' && ch !== '\r' && ch !== '\t') {
      out += ch;
    }
  }
  return out;
}

export function shellQuote(s: string): string {
  return "'" + s.replace(/'/g, `'\\''`) + "'";
}

export class Device {
  private client: HdcClient;
  private seq: number = 0;

  constructor(client: HdcClient) {
    this.client = client;
  }

  raw(): HdcClient {
    return this.client;
  }

  async click(x: number, y: number): Promise<string> {
    return this.client.shell('uitest uiInput click ' + x + ' ' + y);
  }

  async doubleClick(x: number, y: number): Promise<string> {
    return this.client.shell('uitest uiInput doubleClick ' + x + ' ' + y);
  }

  async longClick(x: number, y: number): Promise<string> {
    return this.client.shell('uitest uiInput longClick ' + x + ' ' + y);
  }

  /** velocity: px/s，默认 600 */
  async swipe(x1: number, y1: number, x2: number, y2: number, velocity: number = 600): Promise<string> {
    return this.client.shell('uitest uiInput swipe ' + x1 + ' ' + y1 + ' ' + x2 + ' ' + y2 + ' ' + velocity);
  }

  /** 拖拽（uitest drag，与 swipe 同参，语义为按住拖动） */
  async drag(x1: number, y1: number, x2: number, y2: number, velocity: number = 600): Promise<string> {
    return this.client.shell('uitest uiInput drag ' + x1 + ' ' + y1 + ' ' + x2 + ' ' + y2 + ' ' + velocity);
  }

  /** 方向甩动：direction 0=左 1=右 2=上 3=下 */
  async fling(direction: number, velocity: number = 600): Promise<string> {
    return this.client.shell('uitest uiInput dircFling ' + direction + ' ' + velocity);
  }

  /** key: Back / Home / Power 等（uitest keyEvent 支持的键名或键码） */
  async keyEvent(key: string): Promise<string> {
    return this.client.shell('uitest uiInput keyEvent ' + key);
  }

  async inputText(x: number, y: number, text: string): Promise<string> {
    return this.client.shell('uitest uiInput inputText ' + x + ' ' + y + ' ' + shellQuote(text));
  }

  /** savePath 非空时把 PNG 复制到该设备路径保留（否则截完即删） */
  async screenShot(savePath: string = ''): Promise<ScreenShot> {
    const t0: number = Date.now();
    const shot: ScreenShot = new ScreenShot();
    const path: string = TMP + (this.seq++ % 2) + '.png';
    await this.client.shell('rm -f ' + path + '; uitest screenCap -p ' + path, 20000);
    const b64: string = await this.client.shell('cat ' + path + ' | base64', 90000);
    const clean: string = stripWs(b64);
    if (clean.length < 200) {
      throw new Error('截屏失败: ' + b64.substring(0, 300));
    }
    if (savePath.length > 0) {
      await this.client.shell('cp ' + path + ' ' + shellQuote(savePath), 20000);
    }
    const bytes: Uint8Array = new util.Base64Helper().decodeSync(clean);
    const ab: ArrayBuffer = bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
    const src: image.ImageSource = image.createImageSource(ab);
    const info: image.ImageInfo = await src.getImageInfo();
    shot.width = info.size.width;
    shot.height = info.size.height;
    shot.pixelMap = await src.createPixelMap();
    shot.rawBytes = bytes.length;
    shot.takenAt = Date.now();
    shot.costMs = shot.takenAt - t0;
    this.client.shell('rm -f ' + path).catch((_e: Error) => {
    });
    return shot;
  }

  async uiTree(): Promise<UiNode[]> {
    const path: string = TMP + 'layout.json';
    await this.client.shell('uitest dumpLayout -p ' + path, 30000);
    const text: string = await this.client.shell('cat ' + path, 60000);
    const root: JsonVal = new JsonParser().parse(text);
    const nodes: UiNode[] = [];
    this.walk(root, 0, nodes);
    this.client.shell('rm -f ' + path).catch((_e: Error) => {
    });
    return nodes;
  }

  private walk(v: JsonVal, depth: number, out: UiNode[]): void {
    if (v.type !== JT_OBJ) {
      return;
    }
    const attrs: JsonVal | null = v.get('attributes');
    if (attrs !== null && attrs.type === JT_OBJ) {
      const n: UiNode = new UiNode();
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
        this.walk(c, depth + 1, out);
      }
    }
  }

  /** 解析 `aa dump -l`，取前台任务（实机格式：bundle name [x] / main name [x] / state #FOREGROUND）。
   *  分屏/悬浮窗时可能有多个 FOREGROUND，取 Mission ID 最大（最新创建）的那个 */
  async foreground(): Promise<ForegroundApp> {
    const fg: ForegroundApp = new ForegroundApp();
    const text: string = await this.client.shell('aa dump -l', 20000);
    fg.raw = text;
    // 实机格式（每个 mission 一段，main name 在 bundle name 之前）：
    //   Mission ID #7494  mission name #[#bundle:module:ability] ...
    //   main name [CalculatorAbility]
    //   bundle name [com.huawei.hmos.calculator]
    //   state #FOREGROUND  start time [...]
    //   app state #FOREGROUND
    // 必须按段解析，否则会把下一段的 state 安到上一段。
    const reId: RegExp = /^Mission ID #(\d+)/;
    const reBundle: RegExp = /bundle name \[([^\]]*)\]/;
    const reAbility: RegExp = /(?:main|ability) name \[([^\]]*)\]/;
    const reState: RegExp = /\n\s*state #([A-Za-z_]+)/;
    const reAppState: RegExp = /app state #([A-Za-z_]+)/;
    const blocks: string[] = text.split(/(?=Mission ID #)/);
    let bestId: number = -1;
    let firstBlock: RegExpExecArray | null = null;
    for (const b of blocks) {
      const mId: RegExpExecArray | null = reId.exec(b);
      const mBundle: RegExpExecArray | null = reBundle.exec(b);
      if (mId === null || mBundle === null) {
        continue;
      }
      const mAbility: RegExpExecArray | null = reAbility.exec(b);
      const ability: string = mAbility !== null ? mAbility[1] : '';
      if (firstBlock === null) {
        firstBlock = mBundle;
        if (fg.bundle.length === 0) {
          fg.bundle = mBundle[1];
          fg.ability = ability;
        }
      }
      const mState: RegExpExecArray | null = reState.exec(b);
      const mApp: RegExpExecArray | null = reAppState.exec(b);
      const isFg: boolean = (mState !== null && mState[1].indexOf('FOREGROUND') >= 0) ||
        (mApp !== null && mApp[1].indexOf('FOREGROUND') >= 0);
      if (isFg) {
        const id: number = parseInt(mId[1]);
        if (id > bestId) {
          bestId = id;
          fg.bundle = mBundle[1];
          fg.ability = ability;
        }
      }
    }
    if (fg.bundle.length === 0 && firstBlock !== null) {
      fg.bundle = firstBlock[1];
    }
    return fg;
  }

  async listApps(): Promise<string[]> {
    const text: string = await this.client.shell('bm dump -a', 30000);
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
    const dump: string = await this.client.shell('bm dump -n ' + shellQuote(bundle), 20000);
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
    let ab: string = ability;
    if (ab.length === 0) {
      ab = await this.mainAbility(bundle);
    }
    if (ab.length === 0) {
      ab = 'EntryAbility';
    }
    return this.client.shell('aa start -b ' + shellQuote(bundle) + ' -a ' + shellQuote(ab), 20000);
  }

  async stopApp(bundle: string): Promise<string> {
    return this.client.shell('aa force-stop ' + shellQuote(bundle), 20000);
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
