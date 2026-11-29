/**
 * 内置 MCP Server（Model Context Protocol，Streamable HTTP 传输：JSON-RPC 2.0 over POST /mcp）。
 * 复刻“大圣自动点击器”的 MCP（我的电脑）能力：电脑端任意 MCP 客户端
 * （DeepSeek Harness / Claude Code / Cursor / Cherry Studio …）用
 *   http://手机局域网IP:端口/mcp  +  Authorization: Bearer <6位配对码>
 * 连接后，即可通过工具让 AI 操作这台手机（截屏 / 点击 / 滑动 / 按键 / UI 树 / 应用 / shell / 脚本）。
 *
 * 协议要点（MCP 2025-03-26 / 2025-06-18 Streamable HTTP）：
 *  - POST /mcp  JSON-RPC：initialize → notifications/initialized → tools/list → tools/call
 *  - 服务端对 request 返回 application/json，对 notification 返回 202 Accepted
 *  - initialize 响应头带 Mcp-Session-Id；GET /mcp（SSE 上行通道）本服务不需要 → 405；DELETE /mcp → 200
 */
import { socket } from '@kit.NetworkKit';
import { util } from '@kit.ArkTS';
import { image } from '@kit.ImageKit';
import { common, wantAgent, Want } from '@kit.AbilityKit';
import type { WantAgent } from '@kit.AbilityKit';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { wifiManager } from '@kit.ConnectivityKit';
import { display } from '@kit.ArkUI';
import { JT_NULL, JT_NUM, JT_OBJ, JT_STR, JsonParser, JsonVal } from './Json';
import { Device, ForegroundApp, ScreenShot, UiNode } from './Device';
import { errText } from './HdcClient';
import { execScript, ScriptResult } from './Script';

const SERVER_NAME: string = 'HdcCtl';
const SERVER_VERSION: string = '1.0.0';
const PROTOCOL_DEFAULT: string = '2025-06-18';
const MAX_BODY: number = 4 * 1024 * 1024;
const MAX_OUT: number = 20000;

export function lanIp(): string {
  try {
    const ip: number = wifiManager.getIpInfo().ipAddress;
    if (ip !== 0) {
      // ipAddress 为网络字节序打包的整数：高字节是第一段
      return ((ip >>> 24) & 0xff) + '.' + ((ip >>> 16) & 0xff) + '.' + ((ip >>> 8) & 0xff) + '.' + (ip & 0xff);
    }
  } catch (e) {
    // 无 Wi‑Fi 或无权限时返回空串
  }
  return '';
}

/** 屏幕分辨率（px），用于 device_info / get_ui_tree 头部 */
export function screenSize(): number[] {
  try {
    const d: display.Display = display.getDefaultDisplaySync();
    return [d.width, d.height];
  } catch (e) {
    return [0, 0];
  }
}

export function jsonStr(s: string): string {
  let out: string = '"';
  for (let i: number = 0; i < s.length; i++) {
    const c: string = s[i];
    const code: number = s.charCodeAt(i);
    if (c === '"') {
      out += '\\"';
    } else if (c === '\\') {
      out += '\\\\';
    } else if (c === '\n') {
      out += '\\n';
    } else if (c === '\r') {
      out += '\\r';
    } else if (c === '\t') {
      out += '\\t';
    } else if (code < 0x20) {
      out += '\\u' + code.toString(16).padStart(4, '0');
    } else {
      out += c;
    }
  }
  return out + '"';
}

class ToolDef {
  name: string = '';
  desc: string = '';
  schema: string = '';
}

function tool(name: string, desc: string, schema: string): ToolDef {
  const t: ToolDef = new ToolDef();
  t.name = name;
  t.desc = desc;
  t.schema = schema;
  return t;
}

const NUM: string = '{"type":"integer"}';
const STR: string = '{"type":"string"}';

const TOOLS: ToolDef[] = [
  tool('screenshot', '截取当前屏幕，返回 JPEG 图片（image 块）及分辨率。scale 可缩小（0.25~1）以省 token。',
    '{"type":"object","properties":{"scale":{"type":"number","description":"缩放比例 0.25~1，默认 1"}}}'),
  tool('get_ui_tree', '获取当前界面控件树：每个节点的类型/文本/ID/坐标范围与中心坐标(c=)。可按文本过滤，用于精准定位后再 tap。',
    '{"type":"object","properties":{"filter":{"type":"string","description":"只返回文本/ID/key/类型包含该子串的节点（不区分大小写）"},' +
    '"max_nodes":{"type":"integer","description":"最多返回节点数，默认 200"}}}'),
  tool('device_info', '获取设备信息：型号、名称、系统版本、API、屏幕分辨率、hdc 连接状态。', '{"type":"object","properties":{}}'),
  tool('tap', '点击屏幕坐标 (x, y)。先用 screenshot / get_ui_tree 确定坐标。',
    '{"type":"object","required":["x","y"],"properties":{"x":' + NUM + ',"y":' + NUM + '}}'),
  tool('long_press', '长按屏幕坐标 (x, y)。', '{"type":"object","required":["x","y"],"properties":{"x":' + NUM + ',"y":' + NUM + '}}'),
  tool('double_tap', '双击屏幕坐标 (x, y)。', '{"type":"object","required":["x","y"],"properties":{"x":' + NUM + ',"y":' + NUM + '}}'),
  tool('swipe', '从 (x1,y1) 滑动到 (x2,y2)。velocity 为速度 px/s，默认 600（越小越慢）。',
    '{"type":"object","required":["x1","y1","x2","y2"],"properties":{"x1":' + NUM + ',"y1":' + NUM + ',"x2":' + NUM + ',"y2":' + NUM +
    ',"velocity":' + NUM + '}}'),
  tool('press_key', '按系统键：Back（返回）、Home（主页）等 uitest 支持的键名。',
    '{"type":"object","required":["key"],"properties":{"key":' + STR + '}}'),
  tool('input_text', '在坐标 (x, y) 处输入文本（先点击聚焦输入框再调用）。',
    '{"type":"object","required":["x","y","text"],"properties":{"x":' + NUM + ',"y":' + NUM + ',"text":' + STR + '}}'),
  tool('list_apps', '列出已安装应用的包名（共 480+ 个，可用 filter 过滤）。',
    '{"type":"object","properties":{"filter":' + STR + '}}'),
  tool('launch_app', '启动应用到前台。ability 可省略（自动查应用主 Ability，如计算器 com.huawei.hmos.calculator → CalculatorAbility）。',
    '{"type":"object","required":["bundle"],"properties":{"bundle":' + STR + ',"ability":' + STR + '}}'),
  tool('stop_app', '强制停止应用。', '{"type":"object","required":["bundle"],"properties":{"bundle":' + STR + '}}'),
  tool('current_app', '获取当前前台应用（包名 / Ability）。', '{"type":"object","properties":{}}'),
  tool('run_script', '执行多行步骤脚本（每行一条）：tap x y | long x y | double x y | swipe x1 y1 x2 y2 [速度] | back | home | delay ms | ' +
    'start bundle ability | kill bundle | shell 命令。返回每行执行结果。',
    '{"type":"object","required":["script"],"properties":{"script":' + STR + '}}'),
  tool('wait', '等待指定毫秒（≤10000），用于等待动画/页面加载。', '{"type":"object","properties":{"ms":' + NUM + '}}'),
  tool('shell', '执行任意 hdc shell 命令并返回输出（功能强大，谨慎使用）。例如 param get const.product.model',
    '{"type":"object","required":["command"],"properties":{"command":' + STR + '}}')
];

class HttpReq {
  method: string = '';
  path: string = '';
  query: string = '';
  headers: Map<string, string> = new Map<string, string>();
  body: string = '';
  total: number = 0;
  keepAlive: boolean = false;

  header(name: string): string {
    const v: string | undefined = this.headers.get(name);
    return v === undefined ? '' : v;
  }

  queryParam(name: string): string {
    const parts: string[] = this.query.split('&');
    for (const p of parts) {
      const eq: number = p.indexOf('=');
      if (eq > 0 && p.substring(0, eq) === name) {
        return decodeURIComponent(p.substring(eq + 1));
      }
    }
    return '';
  }
}

class Conn {
  sock: socket.TCPSocketConnection;
  buf: Uint8Array = new Uint8Array(0);
  busy: boolean = false;
  closed: boolean = false;

  constructor(s: socket.TCPSocketConnection) {
    this.sock = s;
  }
}

class ToolOut {
  text: string = '';
  imageB64: string = '';
  isError: boolean = false;
}

function clip(s: string, max: number): string {
  if (s.length <= max) {
    return s;
  }
  return s.substring(0, max) + '\n…(已截断，共 ' + s.length + ' 字符)';
}

function argNum(a: JsonVal | null, key: string, def: number): number {
  if (a === null || a.type !== JT_OBJ) {
    return def;
  }
  const v: JsonVal | null = a.get(key);
  if (v === null) {
    return def;
  }
  if (v.type === JT_NUM) {
    return v.num;
  }
  if (v.type === JT_STR) {
    const n: number = parseFloat(v.str);
    return isNaN(n) ? def : n;
  }
  return def;
}

function argStr(a: JsonVal | null, key: string, def: string): string {
  if (a === null || a.type !== JT_OBJ) {
    return def;
  }
  const v: JsonVal | null = a.get(key);
  if (v === null) {
    return def;
  }
  if (v.type === JT_STR) {
    return v.str;
  }
  if (v.type === JT_NUM) {
    return String(v.num);
  }
  return def;
}

export class McpServer {
  private srv: socket.TCPSocketServer | null = null;
  private conns: Conn[] = [];
  private dev: Device;
  private ctx: common.UIAbilityContext;
  private token: string = '';
  private sessionId: string = '';
  private encoder: util.TextEncoder = new util.TextEncoder();
  private decoder: util.TextDecoder = util.TextDecoder.create('utf-8', { fatal: false });
  port: number = 8899;
  running: boolean = false;
  bgRunning: boolean = false;
  reqCount: number = 0;
  callCount: number = 0;
  lastCalls: string[] = [];
  screenW: number = 0;
  screenH: number = 0;
  onLog: ((line: string) => void) | null = null;
  /** 工具执行前确保 hdc 已连接（页面负责自动重连） */
  ensureConnected: (() => Promise<boolean>) | null = null;

  constructor(dev: Device, ctx: common.UIAbilityContext) {
    this.dev = dev;
    this.ctx = ctx;
  }

  tokenCode(): string {
    return this.token;
  }

  setToken(code: string): void {
    this.token = code;
  }

  url(): string {
    const ip: string = lanIp();
    return 'http://' + (ip.length > 0 ? ip : '手机IP') + ':' + this.port + '/mcp';
  }

  private log(line: string): void {
    if (this.onLog !== null) {
      this.onLog(line);
    }
  }

  // ---------------- 生命周期 ----------------

  async start(port: number): Promise<void> {
    if (this.running) {
      await this.stop();
    }
    const s: socket.TCPSocketServer = socket.constructTCPSocketServerInstance();
    const addr: socket.NetAddress = { address: '0.0.0.0', port: port };
    await s.listen(addr);
    s.on('connect', (c: socket.TCPSocketConnection) => {
      this.onConnect(c);
    });
    this.srv = s;
    this.port = port;
    this.running = true;
    const bg: string = await this.startBackground();
    this.log('MCP 服务已启动 ' + this.url() + (bg.length === 0 ? '' : '（后台保活失败: ' + bg + '）'));
  }

  async stop(): Promise<void> {
    const conns: Conn[] = this.conns.slice();
    this.conns = [];
    for (const c of conns) {
      await this.closeConn(c);
    }
    if (this.srv !== null) {
      try {
        await this.srv.close();
      } catch (e) {
        // ignore
      }
      this.srv = null;
    }
    this.running = false;
    await this.stopBackground();
    this.log('MCP 服务已停止');
  }

  /** 长时任务：HdcCtl 退到后台（AI 去操作其他应用）时不被系统冻结 */
  private async startBackground(): Promise<string> {
    try {
      const w: Want = {
        bundleName: this.ctx.abilityInfo.bundleName,
        abilityName: 'EntryAbility'
      };
      const info: wantAgent.WantAgentInfo = {
        wants: [w],
        actionType: wantAgent.OperationType.START_ABILITY,
        requestCode: 0
      };
      const agent: WantAgent = await wantAgent.getWantAgent(info);
      await backgroundTaskManager.startBackgroundRunning(this.ctx, backgroundTaskManager.BackgroundMode.DATA_TRANSFER,
        agent);
      this.bgRunning = true;
      return '';
    } catch (e) {
      return errText(e);
    }
  }

  private async stopBackground(): Promise<void> {
    if (!this.bgRunning) {
      return;
    }
    try {
      await backgroundTaskManager.stopBackgroundRunning(this.ctx);
    } catch (e) {
      // ignore
    }
    this.bgRunning = false;
  }

  // ---------------- HTTP / TCP ----------------

  private onConnect(c: socket.TCPSocketConnection): void {
    const conn: Conn = new Conn(c);
    this.conns.push(conn);
    c.on('message', (v: socket.SocketMessageInfo) => {
      if (conn.closed) {
        return;
      }
      const incoming: Uint8Array = new Uint8Array(v.message);
      const merged: Uint8Array = new Uint8Array(conn.buf.length + incoming.length);
      merged.set(conn.buf, 0);
      merged.set(incoming, conn.buf.length);
      conn.buf = merged;
      this.tryProcess(conn).catch((e: Error) => {
        this.log('MCP 处理异常: ' + e.message);
      });
    });
    c.on('close', () => {
      conn.closed = true;
      this.removeConn(conn);
    });
  }

  private removeConn(conn: Conn): void {
    const idx: number = this.conns.indexOf(conn);
    if (idx >= 0) {
      this.conns.splice(idx, 1);
    }
  }

  private async closeConn(conn: Conn): Promise<void> {
    if (conn.closed) {
      return;
    }
    conn.closed = true;
    this.removeConn(conn);
    try {
      await conn.sock.close();
    } catch (e) {
      // ignore
    }
  }

  private async tryProcess(conn: Conn): Promise<void> {
    if (conn.busy || conn.closed) {
      return;
    }
    conn.busy = true;
    try {
      for (;;) {
        if (conn.closed) {
          break;
        }
        const r: HttpReq | null = this.parseRequest(conn.buf);
        if (r === null) {
          if (conn.buf.length > MAX_BODY) {
            await this.send(conn, this.http(413, '{"error":"payload too large"}', 'application/json', '', false));
            await this.closeConn(conn);
          }
          break;
        }
        conn.buf = conn.buf.slice(r.total);
        const resp: string = await this.handle(r);
        await this.send(conn, resp);
        if (!r.keepAlive) {
          await this.closeConn(conn);
          break;
        }
      }
    } catch (e) {
      this.log('MCP 连接处理失败: ' + errText(e));
      await this.closeConn(conn);
    }
    conn.busy = false;
    if (!conn.closed && conn.buf.length > 0) {
      this.tryProcess(conn).catch((e: Error) => {
        this.log('MCP 处理异常: ' + e.message);
      });
    }
  }

  private bytesToStr(b: Uint8Array): string {
    if (b.length === 0) {
      return '';
    }
    return this.decoder.decodeToString(b);
  }

  /** 从缓冲区解析一条完整 HTTP 请求；不完整返回 null */
  private parseRequest(buf: Uint8Array): HttpReq | null {
    const headMax: number = Math.min(buf.length, 32768);
    const headText: string = this.bytesToStr(buf.subarray(0, headMax));
    const headEnd: number = headText.indexOf('\r\n\r\n');
    if (headEnd < 0) {
      return null;
    }
    const lines: string[] = headText.substring(0, headEnd).split('\r\n');
    const first: string[] = lines[0].split(' ');
    if (first.length < 3) {
      return null;
    }
    const r: HttpReq = new HttpReq();
    r.method = first[0].toUpperCase();
    const q: number = first[1].indexOf('?');
    r.path = q >= 0 ? first[1].substring(0, q) : first[1];
    r.query = q >= 0 ? first[1].substring(q + 1) : '';
    for (let i: number = 1; i < lines.length; i++) {
      const colon: number = lines[i].indexOf(':');
      if (colon > 0) {
        r.headers.set(lines[i].substring(0, colon).trim().toLowerCase(), lines[i].substring(colon + 1).trim());
      }
    }
    const cl: number = parseInt(r.header('content-length'));
    const contentLen: number = isNaN(cl) ? 0 : cl;
    r.total = headEnd + 4 + contentLen;
    if (contentLen > MAX_BODY || buf.length < r.total) {
      return null;
    }
    r.body = this.bytesToStr(buf.subarray(headEnd + 4, r.total));
    const connHdr: string = r.header('connection').toLowerCase();
    const http11: boolean = first[2].indexOf('1.1') >= 0;
    r.keepAlive = connHdr.length > 0 ? connHdr.indexOf('close') < 0 : http11;
    return r;
  }

  private http(status: number, body: string, contentType: string, extraHeaders: string, keepAlive: boolean): string {
    let reason: string = 'OK';
    if (status === 202) {
      reason = 'Accepted';
    } else if (status === 204) {
      reason = 'No Content';
    } else if (status === 400) {
      reason = 'Bad Request';
    } else if (status === 401) {
      reason = 'Unauthorized';
    } else if (status === 404) {
      reason = 'Not Found';
    } else if (status === 405) {
      reason = 'Method Not Allowed';
    } else if (status === 413) {
      reason = 'Payload Too Large';
    } else if (status === 500) {
      reason = 'Internal Server Error';
    }
    const len: number = body.length === 0 ? 0 : this.encoder.encode(body).length;
    let head: string = 'HTTP/1.1 ' + status + ' ' + reason + '\r\n';
    if (contentType.length > 0) {
      head += 'Content-Type: ' + contentType + '\r\n';
    }
    head += 'Content-Length: ' + len + '\r\nConnection: ' + (keepAlive ? 'keep-alive' : 'close') + '\r\n';
    if (extraHeaders.length > 0) {
      head += extraHeaders;
    }
    return head + '\r\n' + body;
  }

  private async send(conn: Conn, text: string): Promise<void> {
    const opts: socket.TCPSendOptions = { data: text, encoding: 'utf-8' };
    await conn.sock.send(opts);
  }

  private checkAuth(r: HttpReq): boolean {
    if (this.token.length === 0) {
      return true;
    }
    const auth: string = r.header('authorization');
    if (auth.length > 0) {
      if (auth.toLowerCase().startsWith('bearer ') && auth.substring(7).trim() === this.token) {
        return true;
      }
      if (auth.trim() === this.token) {
        return true;
      }
    }
    const keys: string[] = ['token', 'code', 'key'];
    for (const k of keys) {
      if (r.queryParam(k) === this.token) {
        return true;
      }
    }
    return false;
  }

  private async handle(r: HttpReq): Promise<string> {
    this.reqCount++;
    const cors: string = 'Access-Control-Allow-Origin: *\r\nAccess-Control-Allow-Headers: *\r\n' +
      'Access-Control-Allow-Methods: GET, POST, DELETE, OPTIONS\r\nAccess-Control-Expose-Headers: Mcp-Session-Id\r\n';
    if (r.method === 'OPTIONS') {
      return this.http(204, '', '', cors, r.keepAlive);
    }
    const authed: boolean = this.checkAuth(r);
    if (r.method === 'GET' && r.path === '/') {
      return this.http(200, this.indexHtml(authed), 'text/html; charset=utf-8', cors, r.keepAlive);
    }
    if (!authed) {
      return this.http(401, '{"error":"unauthorized: 需要 Authorization: Bearer <配对码>"}', 'application/json',
        cors + 'WWW-Authenticate: Bearer\r\n', r.keepAlive);
    }
    if (r.method === 'GET' && (r.path === '/health' || r.path === '/status')) {
      return this.http(200, '{"ok":true,"server":"HdcCtl","port":' + this.port + ',"ip":' + jsonStr(lanIp()) +
        ',"url":' + jsonStr(this.url()) + ',"tools":' + TOOLS.length + ',"reqCount":' + this.reqCount +
        ',"callCount":' + this.callCount + ',"background":' + this.bgRunning + '}', 'application/json', cors, r.keepAlive);
    }
    if (r.path !== '/mcp') {
      return this.http(404, '{"error":"not found, MCP 端点为 /mcp"}', 'application/json', cors, r.keepAlive);
    }
    if (r.method === 'DELETE') {
      this.sessionId = '';
      return this.http(200, '{}', 'application/json', cors, r.keepAlive);
    }
    if (r.method === 'GET') {
      return this.http(405, '{"error":"本服务不提供 SSE 上行通道（GET /mcp），请使用 POST"}', 'application/json',
        cors + 'Allow: POST, DELETE, OPTIONS\r\n', r.keepAlive);
    }
    if (r.method !== 'POST') {
      return this.http(405, '{"error":"method not allowed"}', 'application/json',
        cors + 'Allow: POST, DELETE, OPTIONS\r\n', r.keepAlive);
    }
    const sessionHdr: string = this.sessionId.length > 0 ? 'Mcp-Session-Id: ' + this.sessionId + '\r\n' : '';
    let rpc: string = '';
    try {
      rpc = await this.rpc(r.body);
    } catch (e) {
      this.log('MCP RPC 异常: ' + errText(e));
      rpc = '{"jsonrpc":"2.0","id":null,"error":{"code":-32603,"message":' + jsonStr(errText(e)) + '}}';
    }
    if (rpc.length === 0) {
      return this.http(202, '', '', cors + sessionHdr, r.keepAlive);
    }
    return this.http(200, rpc, 'application/json', cors + sessionHdr, r.keepAlive);
  }

  private indexHtml(authed: boolean): string {
    let cfg: string = '';
    if (authed) {
      cfg = '<h3>Claude Code</h3><pre>claude mcp add --transport http hdcctl ' + this.url() +
        ' --header "Authorization: Bearer ' + this.token + '"</pre>' +
        '<h3>Cursor / Cherry Studio / 通用 JSON</h3><pre>' + this.clientJson() + '</pre>';
    }
    return '<!doctype html><html><head><meta charset="utf-8"><title>HdcCtl MCP</title>' +
      '<meta name="viewport" content="width=device-width,initial-scale=1">' +
      '<style>body{font-family:system-ui;background:#121418;color:#eee;padding:24px}code{color:#4FC3F7}' +
      'pre{background:#1e2229;padding:12px;border-radius:8px;white-space:pre-wrap}</style></head><body>' +
      '<h2>HdcCtl MCP Server</h2><p>Endpoint: <code>' + this.url() + '</code></p>' +
      (authed ? '<p>Authorization: <code>Bearer ' + this.token + '</code></p>' :
        '<p>配对码请在手机 HdcCtl 的 MCP 页查看</p>') +
      '<p>工具数: ' + TOOLS.length + ' · 请求 ' + this.reqCount + ' · 调用 ' + this.callCount + '</p>' + cfg +
      '</body></html>';
  }

  /** 生成通用客户端配置 JSON（Cursor / Cherry Studio / Claude Desktop 等） */
  clientJson(): string {
    return '{"mcpServers":{"hdcctl":{"type":"http","url":' + jsonStr(this.url()) +
      ',"headers":{"Authorization":' + jsonStr('Bearer ' + this.token) + '}}}}';
  }

  /** DeepSeek Harness (@deepseek-ai/dsh-mcp-client / dsh-mcp-center) 的 YAML 片段 */
  harnessYaml(): string {
    return '- insert:\n' +
      '    - id: mcp-hdcctl\n' +
      '      name: "@deepseek-ai/dsh-mcp-client"\n' +
      '      config:\n' +
      '        serverName: hdcctl\n' +
      '        transport: streamable-http\n' +
      '        url: ' + this.url() + '\n' +
      '        headers:\n' +
      '          Authorization: ' + jsonStr('Bearer ' + this.token) + '\n';
  }

  /** Claude Code 一行命令 */
  claudeCmd(): string {
    return 'claude mcp add --transport http hdcctl ' + this.url() + ' --header "Authorization: Bearer ' + this.token + '"';
  }

  // ---------------- JSON-RPC ----------------

  private idRepr(idv: JsonVal | null): string {
    if (idv === null || idv.type === JT_NULL) {
      return 'null';
    }
    if (idv.type === JT_STR) {
      return jsonStr(idv.str);
    }
    if (idv.type === JT_NUM) {
      return String(idv.num);
    }
    return 'null';
  }

  private hasId(idv: JsonVal | null): boolean {
    return idv !== null && idv.type !== JT_NULL;
  }

  private rpcResult(idv: JsonVal | null, resultJson: string): string {
    return '{"jsonrpc":"2.0","id":' + this.idRepr(idv) + ',"result":' + resultJson + '}';
  }

  private rpcError(idv: JsonVal | null, code: number, message: string): string {
    return '{"jsonrpc":"2.0","id":' + this.idRepr(idv) + ',"error":{"code":' + code + ',"message":' + jsonStr(message) + '}}';
  }

  private toolsListJson(): string {
    const parts: string[] = [];
    for (const t of TOOLS) {
      parts.push('{"name":' + jsonStr(t.name) + ',"description":' + jsonStr(t.desc) + ',"inputSchema":' + t.schema + '}');
    }
    return '[' + parts.join(',') + ']';
  }

  private async rpc(body: string): Promise<string> {
    if (body.trim().length === 0) {
      return this.rpcError(null, -32600, 'invalid request: empty body');
    }
    const parser: JsonParser = new JsonParser();
    const root: JsonVal = parser.parse(body);
    if (!parser.valid() || root.type !== JT_OBJ) {
      return this.rpcError(null, -32700, 'parse error');
    }
    const idv: JsonVal | null = root.get('id');
    const method: string = root.getStr('method');
    if (method.length === 0) {
      return this.rpcError(idv, -32600, 'invalid request: missing method');
    }
    if (!this.hasId(idv)) {
      // notifications/initialized、notifications/cancelled 等：无需响应
      return '';
    }
    const params: JsonVal | null = root.get('params');
    if (method === 'initialize') {
      const wanted: string = params !== null && params.type === JT_OBJ ? params.getStr('protocolVersion') : '';
      const version: string = (wanted === '2024-11-05' || wanted === '2025-03-26' || wanted === '2025-06-18') ?
        wanted : PROTOCOL_DEFAULT;
      this.sessionId = 'hdcctl-' + Date.now().toString(36) + '-' + Math.floor(Math.random() * 1e9).toString(36);
      const result: string = '{"protocolVersion":' + jsonStr(version) +
        ',"capabilities":{"tools":{"listChanged":false}},"serverInfo":{"name":' + jsonStr(SERVER_NAME) +
        ',"version":' + jsonStr(SERVER_VERSION) +
        '},"instructions":"这是 HarmonyOS 手机 HdcCtl 内置的 MCP 服务。操作流程：device_info 看分辨率 → ' +
        'screenshot / get_ui_tree 定位控件 → tap/swipe/input_text/press_key 操作 → 再 screenshot 确认。坐标为屏幕像素。"}';
      this.log('MCP initialize ' + version);
      return this.rpcResult(idv, result);
    }
    if (method === 'ping') {
      return this.rpcResult(idv, '{}');
    }
    if (method === 'tools/list') {
      return this.rpcResult(idv, '{"tools":' + this.toolsListJson() + '}');
    }
    if (method === 'resources/list') {
      return this.rpcResult(idv, '{"resources":[]}');
    }
    if (method === 'prompts/list') {
      return this.rpcResult(idv, '{"prompts":[]}');
    }
    if (method === 'tools/call') {
      const name: string = params !== null && params.type === JT_OBJ ? params.getStr('name') : '';
      const args: JsonVal | null = params !== null && params.type === JT_OBJ ? params.get('arguments') : null;
      if (name.length === 0) {
        return this.rpcError(idv, -32602, 'invalid params: missing tool name');
      }
      const t0: number = Date.now();
      const out: ToolOut = await this.callTool(name, args);
      const cost: number = Date.now() - t0;
      this.callCount++;
      const brief: string = name + ' ' + (out.isError ? '✗ ' : '✓ ') + cost + 'ms ' +
        out.text.substring(0, 80).replace(/\n/g, ' ');
      this.lastCalls.unshift(brief);
      if (this.lastCalls.length > 30) {
        this.lastCalls.splice(30, this.lastCalls.length - 30);
      }
      this.log('MCP tools/call ' + brief);
      let content: string = '';
      if (out.imageB64.length > 0) {
        content += '{"type":"image","data":' + jsonStr(out.imageB64) + ',"mimeType":"image/jpeg"},';
      }
      content += '{"type":"text","text":' + jsonStr(out.text) + '}';
      return this.rpcResult(idv, '{"content":[' + content + '],"isError":' + (out.isError ? 'true' : 'false') + '}');
    }
    return this.rpcError(idv, -32601, 'method not found: ' + method);
  }

  // ---------------- 工具实现 ----------------

  private async ensureHdc(): Promise<void> {
    if (this.dev.raw().isReady()) {
      return;
    }
    if (this.ensureConnected !== null) {
      const ok: boolean = await this.ensureConnected();
      if (!ok) {
        throw new Error('hdc 未连接，请先在 HdcCtl 屏幕页连接无线调试');
      }
      return;
    }
    throw new Error('hdc 未连接');
  }

  private async screenshotB64(scale: number): Promise<string> {
    const shot: ScreenShot = await this.dev.screenShot();
    const pm: image.PixelMap | null = shot.pixelMap;
    if (pm === null) {
      throw new Error('截屏失败：无图像数据');
    }
    this.screenW = shot.width;
    this.screenH = shot.height;
    const s: number = scale < 0.25 ? 0.25 : (scale > 1 ? 1 : scale);
    if (s < 0.999) {
      await pm.scale(s, s);
    }
    const packer: image.ImagePacker = image.createImagePacker();
    const opt: image.PackingOption = { format: 'image/jpeg', quality: 85 };
    const ab: ArrayBuffer = await packer.packing(pm, opt);
    packer.release();
    pm.release();
    const bytes: Uint8Array = new Uint8Array(ab);
    return new util.Base64Helper().encodeToStringSync(bytes);
  }

  private formatTree(nodes: UiNode[], filter: string, maxNodes: number): string {
    const f: string = filter.toLowerCase();
    const lines: string[] = [];
    for (const n of nodes) {
      if (lines.length >= maxNodes) {
        break;
      }
      const hasText: boolean = n.text.length > 0;
      if (!hasText && !n.clickable && n.id.length === 0 && n.key.length === 0) {
        continue;
      }
      if (f.length > 0 && n.text.toLowerCase().indexOf(f) < 0 && n.id.toLowerCase().indexOf(f) < 0 &&
        n.key.toLowerCase().indexOf(f) < 0 && n.type.toLowerCase().indexOf(f) < 0) {
        continue;
      }
      let line: string = '[' + lines.length + '] ' + n.type + (n.clickable ? ' ●' : '');
      if (n.id.length > 0) {
        line += ' #' + n.id;
      }
      if (n.key.length > 0) {
        line += ' @' + n.key;
      }
      if (hasText) {
        line += ' "' + n.text.replace(/\s+/g, ' ').substring(0, 120) + '"';
      }
      line += ' (' + n.x1 + ',' + n.y1 + ')-(' + n.x2 + ',' + n.y2 + ') c=(' + n.cx() + ',' + n.cy() + ')';
      lines.push(line);
    }
    const size: string = this.screenW > 0 ? '屏幕 ' + this.screenW + '×' + this.screenH + '；' : '';
    return size + lines.length + ' 个节点（●=可点击，c=中心坐标）\n' + lines.join('\n');
  }

  private toolNames(): string {
    const names: string[] = [];
    for (const t of TOOLS) {
      names.push(t.name);
    }
    return names.join(', ');
  }

  private async callTool(name: string, args: JsonVal | null): Promise<ToolOut> {
    const out: ToolOut = new ToolOut();
    try {
      if (name === 'wait') {
        const ms: number = Math.min(10000, Math.max(0, argNum(args, 'ms', 500)));
        await new Promise<void>((resolve: () => void) => {
          setTimeout(resolve, ms);
        });
        out.text = 'waited ' + ms + 'ms';
        return out;
      }
      await this.ensureHdc();
      if (name === 'screenshot') {
        const t0: number = Date.now();
        const b64: string = await this.screenshotB64(argNum(args, 'scale', 1));
        out.imageB64 = b64;
        out.text = '截屏 ' + this.screenW + '×' + this.screenH + ' JPEG ' + Math.round(b64.length * 0.75 / 1024) + 'KB ' +
          (Date.now() - t0) + 'ms';
        return out;
      }
      if (name === 'get_ui_tree') {
        const nodes: UiNode[] = await this.dev.uiTree();
        const sz: number[] = screenSize();
        if (sz[0] > 0) {
          this.screenW = sz[0];
          this.screenH = sz[1];
        }
        out.text = clip(this.formatTree(nodes, argStr(args, 'filter', ''),
          Math.round(argNum(args, 'max_nodes', 200))), MAX_OUT);
        return out;
      }
      if (name === 'device_info') {
        const info: string = await this.dev.deviceInfo();
        const sz2: number[] = screenSize();
        if (sz2[0] > 0) {
          this.screenW = sz2[0];
          this.screenH = sz2[1];
        }
        out.text = 'hdc: ' + this.dev.raw().getStateMessage() + '\n' + info.trim() + (this.screenW > 0 ?
          '\nscreen=' + this.screenW + 'x' + this.screenH : '') + '\nmcp=' + this.url();
        return out;
      }
      if (name === 'tap' || name === 'long_press' || name === 'double_tap') {
        const x: number = Math.round(argNum(args, 'x', -1));
        const y: number = Math.round(argNum(args, 'y', -1));
        if (x < 0 || y < 0) {
          throw new Error('参数 x/y 必填');
        }
        if (name === 'tap') {
          await this.dev.click(x, y);
        } else if (name === 'long_press') {
          await this.dev.longClick(x, y);
        } else {
          await this.dev.doubleClick(x, y);
        }
        out.text = name + ' ' + x + ',' + y + ' OK';
        return out;
      }
      if (name === 'swipe') {
        const v: number = argNum(args, 'velocity', 600);
        await this.dev.swipe(Math.round(argNum(args, 'x1', 0)), Math.round(argNum(args, 'y1', 0)),
          Math.round(argNum(args, 'x2', 0)), Math.round(argNum(args, 'y2', 0)), v > 0 ? v : 600);
        out.text = 'swipe OK';
        return out;
      }
      if (name === 'press_key') {
        const key: string = argStr(args, 'key', '');
        if (key.length === 0) {
          throw new Error('参数 key 必填（Back / Home）');
        }
        await this.dev.keyEvent(key);
        out.text = 'key ' + key + ' OK';
        return out;
      }
      if (name === 'input_text') {
        const text: string = argStr(args, 'text', '');
        if (text.length === 0) {
          throw new Error('参数 text 必填');
        }
        await this.dev.inputText(Math.round(argNum(args, 'x', 0)), Math.round(argNum(args, 'y', 0)), text);
        out.text = 'input_text OK (' + text.length + ' 字符)';
        return out;
      }
      if (name === 'list_apps') {
        const apps: string[] = await this.dev.listApps();
        const f: string = argStr(args, 'filter', '').toLowerCase();
        const picked: string[] = [];
        for (const a of apps) {
          if (f.length === 0 || a.toLowerCase().indexOf(f) >= 0) {
            picked.push(a);
          }
        }
        out.text = clip('共 ' + apps.length + ' 个应用' + (f.length > 0 ? '，匹配 ' + picked.length + ' 个' : '') + '\n' +
          picked.join('\n'), MAX_OUT);
        return out;
      }
      if (name === 'launch_app') {
        const bundle: string = argStr(args, 'bundle', '');
        if (bundle.length === 0) {
          throw new Error('参数 bundle 必填');
        }
        out.text = clip(await this.dev.startApp(bundle, argStr(args, 'ability', '')), 2000);
        return out;
      }
      if (name === 'stop_app') {
        const bundle2: string = argStr(args, 'bundle', '');
        if (bundle2.length === 0) {
          throw new Error('参数 bundle 必填');
        }
        out.text = clip(await this.dev.stopApp(bundle2), 2000);
        return out;
      }
      if (name === 'current_app') {
        const fg: ForegroundApp = await this.dev.foreground();
        out.text = '前台应用: ' + fg.bundle + ' / ' + fg.ability;
        return out;
      }
      if (name === 'run_script') {
        const script: string = argStr(args, 'script', '');
        if (script.trim().length === 0) {
          throw new Error('参数 script 必填');
        }
        const results: ScriptResult[] = await execScript(this.dev, script, (): boolean => false);
        const lines: string[] = [];
        let allOk: boolean = true;
        for (let i: number = 0; i < results.length; i++) {
          lines.push('[' + (i + 1) + '] ' + results[i].line + (results[i].ok ? ' ✓' : ' ✗ ' + results[i].error));
          if (!results[i].ok) {
            allOk = false;
          }
        }
        out.text = clip((allOk ? '脚本完成 ' : '脚本中断 ') + lines.length + ' 行\n' + lines.join('\n'), MAX_OUT);
        out.isError = !allOk;
        return out;
      }
      if (name === 'shell') {
        const cmd: string = argStr(args, 'command', '');
        if (cmd.trim().length === 0) {
          throw new Error('参数 command 必填');
        }
        out.text = clip(await this.dev.raw().shell(cmd, 60000), MAX_OUT);
        return out;
      }
      out.isError = true;
      out.text = '未知工具: ' + name + '。可用: ' + this.toolNames();
      return out;
    } catch (e) {
      out.isError = true;
      out.text = name + ' 失败: ' + errText(e);
      return out;
    }
  }
}
