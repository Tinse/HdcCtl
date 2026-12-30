/**
 * 内置 MCP Server（Model Context Protocol，Streamable HTTP 传输：JSON-RPC 2.0 over POST /mcp）。
 * 工具与参数定义统一维护在 McpRegistry.ets，客户端可用列表由授权范围决定。
 *
 * 协议要点（MCP 2025-03-26 / 2025-06-18 Streamable HTTP）：
 *  - POST /mcp  JSON-RPC：initialize → notifications/initialized → tools/list → tools/call
 *  - 服务端对 request 返回 application/json，对 notification 返回 202 Accepted
 *  - initialize 响应头带 Mcp-Session-Id；GET /mcp（SSE 上行通道）本服务不需要 → 405；DELETE /mcp → 200
 */
import { TOOLS, LLM_TOOLS, ToolDef, findTool } from './McpRegistry';
import { socket } from '@kit.NetworkKit';
import { util } from '@kit.ArkTS';
import { image } from '@kit.ImageKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { common } from '@kit.AbilityKit';
import { BackgroundGuard } from '../runtime/BackgroundGuard';
import { ExecutionCapsule } from '../runtime/ExecutionCapsule';
import { RunService, RunRequest, RunControl, RunRecord, RunExecutionResult, validJavaScriptTimeout } from '../runtime/RunService';
import { McpAccess, McpClient, CreatedMcpClient } from './McpAccess';
import { validateToolArguments } from './ToolValidation';
import { wifiManager } from '@kit.ConnectivityKit';
import { display } from '@kit.ArkUI';
import { pasteboard } from '@kit.BasicServicesKit';
import { JT_ARR, JT_BOOL, JT_NULL, JT_NUM, JT_OBJ, JT_STR, JsonParser, JsonVal, jsonValueText } from './Json';
import { Device, ForegroundApp, ScreenShot, UiNode, shellQuote } from './Device';
import { errText } from './HdcClient';
import { execScript, parseScript, ScriptResult, sleepMs } from './Script';
import { ScriptRepository } from './ScriptRepository';
import { SavedScript, ScriptWriteInput, ScriptLanguage, ScriptState } from './ScriptStore';
import { ScriptInputs } from '../script/ScriptInputs';
import { observeDevice, actAndWait } from './AutomationTools';
import { McpProtocol, ProtocolCheck, MCP_VERSIONS } from './McpProtocol';
import { ScheduleTools } from './ScheduleTools';
import { OcrOptions, ScreenOcr, ScreenOcrResult, screenOcrOptions } from './ScreenOcr';
import { matchScreen, MatchOutput } from './ScreenMatch';

const SERVER_NAME: string = 'HdcCtl';
const SERVER_VERSION: string = '2.0.0';
const PROTOCOL_DEFAULT: string = '2025-06-18';
const MAX_HEADER: number = 32768;
const MAX_BODY: number = 8 * 1024 * 1024;
const MAX_OUT: number = 20000;
const OUTPUT_SCHEMA: string = '{"type":"object","required":["ok","run_id","code","message","retryable","effect_status","data"],"properties":{' +
  '"ok":{"type":"boolean"},"run_id":{"type":"string"},"code":{"type":"string"},"message":{"type":"string"},' +
  '"retryable":{"type":"boolean"},"effect_status":{"type":"string","enum":["none","partial","confirmed","unknown"]},"data":{}}}';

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
  return JSON.stringify(s);
}

class HttpReq {
  method: string = '';
  path: string = '';
  headers: Map<string, string> = new Map<string, string>();
  body: string = '';
  headerBytes: number = 0;
  total: number = 0;
  keepAlive: boolean = false;
  principalId: string = '';
  responseSessionId: string = '';
  modern: boolean = false;
  disconnected: () => boolean = (): boolean => false;

  header(name: string): string {
    const v: string | undefined = this.headers.get(name);
    return v === undefined ? '' : v;
  }

}

class Conn {
  sock: socket.TCPSocketConnection;
  lifecycleEpoch: number = 0;
  buf: Uint8Array = new Uint8Array(0);
  used: number = 0;
  scanned: number = 0;
  pending: HttpReq | null = null;
  busy: boolean = false;
  closed: boolean = false;

  constructor(s: socket.TCPSocketConnection) {
    this.sock = s;
  }

  append(incoming: Uint8Array): boolean {
    const size: number = this.used + incoming.length;
    if (size > MAX_BODY + MAX_HEADER) { return false; }
    if (size > this.buf.length) {
      const capacity: number = Math.min(MAX_BODY + MAX_HEADER, Math.max(4096, size, this.buf.length * 2));
      const next: Uint8Array = new Uint8Array(capacity);
      next.set(this.buf.subarray(0, this.used));
      this.buf = next;
    }
    this.buf.set(incoming, this.used);
    this.used = size;
    return true;
  }

  // Scan the HTTP delimiter in bytes. A UTF-8 header may span socket messages.
  headerLength(): number {
    const end: number = Math.min(this.used, MAX_HEADER);
    for (let i: number = Math.max(3, this.scanned); i < end; i++) {
      if (this.buf[i - 3] === 13 && this.buf[i - 2] === 10 && this.buf[i - 1] === 13 && this.buf[i] === 10) {
        return i + 1;
      }
    }
    this.scanned = end;
    if (this.used >= MAX_HEADER) { throw new Error('HTTP header too large'); }
    return 0;
  }

  consume(count: number): void {
    this.used -= count;
    this.pending = null;
    this.scanned = 0;
    // Drop large backing stores after the body is decoded, even on keep-alive.
    if (this.buf.length > 65536 && this.used < this.buf.length / 4) {
      this.buf = this.buf.slice(count, count + this.used);
    } else if (this.used > 0) {
      this.buf.copyWithin(0, count, count + this.used);
    }
  }
}

export class ToolOut {
  text: string = '';
  imageB64: string = '';
  isError: boolean = false;
  runId: string = '';
  code: string = '';
  effectStatus: string = 'none';
  structuredContent: string = '';
}

class McpSession {
  id: string = '';
  principalId: string = '';
  version: string = PROTOCOL_DEFAULT;
}

class RpcOperation {
  key: string = '';
  runId: string = '';
  cancelled: boolean = false;
}

function clip(s: string, max: number): string {
  if (s.length <= max) {
    return s;
  }
  return s.substring(0, max) + '\n…(已截断，共 ' + s.length + ' 字符)';
}

function tailLines(s: string, n: number): string {
  const lines: string[] = s.split('\n');
  if (lines.length <= n) {
    return s;
  }
  return lines.slice(lines.length - n).join('\n');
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

function javaScriptTimeout(args: JsonVal | null): number {
  const ms: number = argNum(args, 'timeout_ms', 0);
  if (!validJavaScriptTimeout(ms)) { throw new Error('INVALID_ARGUMENT: timeout_ms 必须为 0 或 100–2147483647 的整数'); }
  return ms;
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

function argBool(a: JsonVal | null, key: string, def: boolean): boolean {
  if (a === null || a.type !== JT_OBJ) {
    return def;
  }
  const v: JsonVal | null = a.get(key);
  if (v === null) {
    return def;
  }
  if (v.type === JT_NUM) {
    return v.num !== 0;
  }
  if (v.type === JT_STR) {
    return v.str === 'true' || v.str === '1';
  }
  if (v.type === JT_NULL) {
    return def;
  }
  return v.type === JT_BOOL && v.bool;
}

/** Script tools deliberately validate types instead of coercing malformed arguments. */
function scriptString(args: JsonVal | null, key: string): string {
  const value: JsonVal | null = args !== null && args.type === JT_OBJ ? args.get(key) : null;
  if (value === null || value.type !== JT_STR) { throw new Error('参数 ' + key + ' 必须为字符串'); }
  return value.str;
}

function scriptRevision(args: JsonVal | null): number {
  const value: JsonVal | null = args !== null && args.type === JT_OBJ ? args.get('expected_updated_at') : null;
  if (value === null || value.type !== JT_NUM || !Number.isSafeInteger(value.num) || value.num < 0) {
    throw new Error('参数 expected_updated_at 必须为读取脚本时返回的整数版本');
  }
  return value.num;
}

function scriptJson(item: SavedScript, includeContent: boolean = false): string {
  return '{"id":' + jsonStr(item.id) + ',"name":' + jsonStr(item.name) +
    ',"updated_at":' + item.updatedAt + ',"revision":' + item.revision + ',"language":' + jsonStr(item.language) +
    ',"deleted_at":' + item.deletedAt + ',"input_schema":' + item.inputSchema + ',"char_count":' + item.content.length +
    (includeContent ? ',"content":' + jsonStr(item.content) : '') + '}';
}

function stateJson(state: ScriptState | null, id: string = '', key: string = ''): string {
  if (state === null) { return '{"script_id":' + jsonStr(id) + ',"key":' + jsonStr(key) + ',"value":null,"version":0,"updated_at":0}'; }
  return '{"script_id":' + jsonStr(state.scriptId) + ',"key":' + jsonStr(state.key) + ',"value":' + state.valueJson +
    ',"version":' + state.version + ',"updated_at":' + state.updatedAt + '}';
}

function runJson(record: RunRecord, includeSource: boolean): string {
  if (includeSource) { return JSON.stringify(record); }
  const result: JsonVal = new JsonParser().parse(JSON.stringify(record));
  const request: JsonVal | null = result.get('request');
  if (request !== null) {
    request.obj.delete('source');
    request.obj.set('sourceLength', new JsonParser().parse(String(record.request.source.length)));
    request.obj.set('sourceOmitted', new JsonParser().parse('true'));
  }
  return jsonValueText(result);
}

export function isScriptLibraryTool(name: string): boolean {
  return name === 'list_scripts' || name === 'get_script' || name === 'create_script' ||
    name === 'update_script' || name === 'delete_script';
}

export class McpServer {
  private static ownerSerial: number = 0;
  private srv: socket.TCPSocketServer | null = null;
  private conns: Conn[] = [];
  private dev: Device;
  private ctx: common.Context;
  private token: string = '';
  private sessions: Map<string, McpSession> = new Map<string, McpSession>();
  private operations: Map<string, RpcOperation> = new Map<string, RpcOperation>();
  private access: McpAccess;
  private scheduleTools: ScheduleTools | null = null;
  private authFailures: number = 0;
  private authWindow: number = 0;
  private executionEpoch: number = 0;
  private lifecycleEpoch: number = 0;
  private lifecycleQueue: Promise<void> = Promise.resolve();
  private backgroundOwner: string = '';
  private encoder: util.TextEncoder = new util.TextEncoder();
  private decoder: util.TextDecoder = util.TextDecoder.create('utf-8', { fatal: false });
  port: number = 8899;
  running: boolean = false;
  get bgRunning(): boolean { return BackgroundGuard.getInstance().isRunning(); }
  reqCount: number = 0;
  callCount: number = 0;
  lastCalls: string[] = [];
  screenW: number = 0;
  screenH: number = 0;
  onLog: ((line: string) => void) | null = null;
  /** 工具执行前确保 hdc 已连接（页面负责自动重连） */
  ensureConnected: (() => Promise<boolean>) | null = null;
  runService: RunService;
  runJavaScript: ((source: string, timeoutMs: number, stopFlag: () => boolean, control?: RunControl) => Promise<string>) | null = null;
  checkJavaScript: ((source: string) => Promise<string>) | null = null;

  constructor(dev: Device, ctx: common.Context) {
    this.dev = dev;
    this.ctx = ctx;
    this.runService = RunService.get(ctx);
    this.access = new McpAccess(ctx);
  }

  createClient(name: string, scopes: string[], allowedApps: string[] = [], ttlMs: number = 2592000000): Promise<CreatedMcpClient> {
    return this.access.create(name, scopes, allowedApps, ttlMs);
  }
  listClients(): Promise<McpClient[]> { return this.access.list(); }
  async revokeClient(id: string): Promise<void> {
    await this.access.revoke(id);
    await this.runService.cancelPrincipal(id);
    for (const entry of this.sessions.entries()) { if (entry[1].principalId === id) { this.sessions.delete(entry[0]); } }
  }

  // Retain the six-digit legacy format. Reject the incomplete final range
  // so every possible code has the same number of random inputs.
  async newPairingCode(): Promise<string> {
    const rng: cryptoFramework.Random = cryptoFramework.createRandom();
    for (let attempt: number = 0; attempt < 16; attempt++) {
      const bytes: Uint8Array = (await rng.generateRandom(3)).data;
      const value: number = bytes[0] * 65536 + bytes[1] * 256 + bytes[2];
      if (value < 18 * 900000) {
        const code: string = String(100000 + value % 900000);
        if (code !== this.token) { return code; }
      }
    }
    throw new Error('无法生成新配对码，请重试');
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

  toolCount(): number {
    return TOOLS.length;
  }

  /** OpenAI / DeepSeek `tools` 参数（JSON 数组字符串），供 AI Agent 直接使用 */
  toolsJsonForLlm(): string {
    return LLM_TOOLS;
  }

  /** 供 AI Agent 直接调用工具（与 MCP tools/call 同一实现） */
  async callToolPublic(name: string, args: JsonVal | null, stopFlag: () => boolean = (): boolean => false,
    control?: RunControl): Promise<ToolOut> {
    return this.dispatch(name, args, stopFlag, control, control === undefined ? 'local' : control.principalId);
  }

  private structured(out: ToolOut): ToolOut {
    if (!out.code) { out.code = out.isError ? 'TOOL_FAILED' : 'OK'; }
    let data: string = 'null';
    try { JSON.parse(out.text); data = out.text; } catch (error) { /* plain-text compatibility result */ }
    out.structuredContent = '{"ok":' + !out.isError + ',"run_id":' + jsonStr(out.runId) +
      ',"code":' + jsonStr(out.code) + ',"message":' + jsonStr(out.text) +
      ',"retryable":false,"effect_status":' + jsonStr(out.effectStatus) + ',"data":' + data + '}';
    return out;
  }

  private managementTool(name: string): boolean {
    return ScheduleTools.supports(name) || isScriptLibraryTool(name) || ['get_run', 'list_runs', 'cancel_run', 'read_run_events', 'list_script_versions',
      'restore_script', 'purge_script', 'copy_script', 'export_script', 'import_script', 'get_script_state',
      'set_script_state', 'delete_script_state', 'validate_script', 'get_script_docs', 'check_javascript',
      'get_capabilities', 'get_tool_help', 'trash_script', 'list_script_revisions', 'get_script_revision',
      'restore_script_revision', 'apply_script_patch', 'list_script_state'].indexOf(name) >= 0;
  }

  private scopeFor(name: string): string {
    if (['get_run', 'list_runs', 'cancel_run', 'read_run_events', 'get_capabilities', 'get_tool_help'].indexOf(name) >= 0) { return ''; }
    if (this.managementTool(name) || name === 'execute_script' || name === 'run_script' || name === 'run_javascript') { return 'scripts'; }
    if (name === 'shell') { return 'shell'; }
    if (['list_dir', 'read_file', 'write_file', 'delete_file', 'file_stat'].indexOf(name) >= 0) { return 'files'; }
    if (['install_app', 'uninstall_app', 'clear_app_data'].indexOf(name) >= 0) { return 'apps'; }
    if (['tap', 'long_press', 'double_tap', 'swipe', 'drag', 'fling', 'press_key', 'input_text', 'tap_text',
      'clipboard_set', 'wake_up', 'lock_screen', 'screen_timeout', 'launch_app', 'stop_app', 'act_and_wait'].indexOf(name) >= 0) { return 'control'; }
    return 'observe';
  }

  private isObservation(name: string, args: JsonVal | null): boolean {
    return this.scopeFor(name) === 'observe' &&
      !(name === 'screenshot' && argStr(args, 'save_path', '').length > 0) &&
      !(name === 'hilog' && argBool(args, 'clear', false));
  }

  private async authorize(name: string, args: JsonVal | null, principal: string, control?: RunControl): Promise<void> {
    if (control !== undefined && control.request.kind === 'script' && ['get_script_state', 'set_script_state', 'delete_script_state', 'list_script_state'].indexOf(name) >= 0) {
      if (!control.request.scriptId || argStr(args, 'script_id', '') !== control.request.scriptId) { throw new Error('SCRIPT_STATE_NAMESPACE_DENIED'); }
    }
    if (principal === 'local' || principal === 'mcp:legacy') { return; }
    const client: McpClient | null = await this.access.get(principal);
    if (client === null) { throw new Error('CLIENT_REVOKED_OR_EXPIRED'); }
    const scope: string = this.scopeFor(name);
    if (scope && client.scopes.indexOf(scope) < 0) { throw new Error('PERMISSION_DENIED: ' + scope); }
    if (name === 'hilog' && argBool(args, 'clear', false) && client.scopes.indexOf('shell') < 0) { throw new Error('PERMISSION_DENIED: 清空日志需要shell权限'); }
    if (name === 'screenshot' && argStr(args, 'save_path', '') && (client.scopes.indexOf('files') < 0 || client.allowedApps.length > 0)) {
      throw new Error('PERMISSION_DENIED: 保存截图需要不限应用的files权限');
    }
    if (!client.allowedApps.length) { return; }
    if (name === 'shell' || name === 'run_script' || name === 'install_app') { throw new Error('PERMISSION_DENIED: 限定应用的客户端不能调用此工具'); }
    const bundle: string = argStr(args, 'bundle', '');
    if (bundle && client.allowedApps.indexOf(bundle) < 0) { throw new Error('APP_NOT_ALLOWED'); }
    const expected: string = argStr(args, 'expected_bundle', '');
    if (expected && client.allowedApps.indexOf(expected) < 0) { throw new Error('APP_NOT_ALLOWED'); }
    const uiTools: string[] = ['screenshot', 'screen_ocr', 'find_image', 'get_ui_tree', 'tap', 'long_press', 'double_tap',
      'swipe', 'drag', 'fling', 'press_key', 'input_text', 'tap_text', 'wait_for_text', 'clipboard_get', 'clipboard_set', 'observe'];
    if (control !== undefined && uiTools.indexOf(name) >= 0) {
      await control.refresh(); await this.ensureHdc();
      const foreground: ForegroundApp = await this.dev.foreground();
      if (client.allowedApps.indexOf(foreground.bundle) < 0) { throw new Error('APP_NOT_ALLOWED: 当前前台应用不在授权范围'); }
    }
  }

  private async dispatch(name: string, args: JsonVal | null, stopFlag: () => boolean, control?: RunControl,
    principal: string = 'local', operation?: RpcOperation): Promise<ToolOut> {
    const previousDispatches: number = control === undefined ? 0 : control.dispatchCount();
    try {
      const definition: ToolDef | undefined = findTool(name);
      if (definition === undefined) { throw new Error('UNKNOWN_TOOL: ' + name); }
      validateToolArguments(definition.schema, args);
      if (stopFlag()) { throw new Error('RUN_CANCELLED'); }
      if (control !== undefined) { await control.refresh(); }
      this.validateRanges(name, args);
      await this.authorize(name, args, principal, control);
      const managed: ToolOut | null = await this.callManagement(name, args, principal, control);
      if (managed !== null) {
        if (control !== undefined) { control.recordEffect(managed.effectStatus); }
        return this.structured(managed);
      }
      if (control !== undefined) {
        await control.refresh();
        await control.append('dispatch_intent', name);
        const changesData: boolean = !this.isObservation(name, args);
        if (['wait', 'run_script', 'run_javascript', 'check_javascript', 'act_and_wait'].indexOf(name) < 0 && changesData) { control.markDispatched(); }
        if (name === 'run_script') { await this.authorizeSteps(scriptString(args, 'script'), principal); }
        const out: ToolOut = await this.callTool(name, args, (): boolean => stopFlag() || control.isCancelled(), control);
        out.runId = control.runId;
        // Each JS device call has already recorded its own outcome, including
        // failed writes caught by JS. Do not upgrade a later read error to an unknown write.
        out.effectStatus = control.dispatchCount() > previousDispatches ?
          (name === 'run_javascript' ? control.effectStatus() : (out.isError ? 'unknown' : 'confirmed')) : 'none';
        control.recordEffect(out.effectStatus);
        await control.append('tool_result', name + ': ' + out.text.substring(0, 2000));
        return this.structured(out);
      }
      if (name === 'current_app' && this.runService.deviceBusy()) {
        throw new Error('DEVICE_BUSY: 运行中无法独立查询前台应用，请用 get_run 或 read_run_events 查询进度');
      }
      const request: RunRequest = new RunRequest();
      request.principalId = principal; request.origin = principal === 'local' ? 'app' : 'mcp';
      request.kind = name === 'run_script' || name === 'run_javascript' ? 'script' : 'tool';
      request.readOnly = this.isObservation(name, args);
      request.title = name; request.language = name === 'run_script' ? 'steps-v1' : 'javascript';
      request.source = request.kind === 'script' ? scriptString(args, 'script') : '';
      request.timeoutMs = name === 'run_javascript' ? javaScriptTimeout(args) : 360000;
      let actual: ToolOut | null = null;
      const record: RunRecord = await this.runService.start(request, async (_request: RunRequest, owned: RunControl): Promise<RunExecutionResult> => {
        owned.setStopObserver(stopFlag);
        const out: ToolOut = await this.dispatch(name, args, stopFlag, owned, principal);
        actual = out;
        const result: RunExecutionResult = new RunExecutionResult();
        // Standalone screenshots are transient observations, not durable image archives.
        result.text = out.text; result.imageB64 = name === 'screenshot' ? '' : out.imageB64;
        result.isError = out.isError; result.code = out.code; result.effectStatus = out.effectStatus;
        return result;
      });
      if (operation !== undefined) { operation.runId = record.id; if (operation.cancelled) { await this.runService.cancel(record.id, principal); } }
      const finished: RunRecord = await this.runService.wait(record.id, principal);
      const out: ToolOut = actual === null ? new ToolOut() : actual;
      out.text = finished.result.text;
      if (name !== 'screenshot' || actual === null) { out.imageB64 = finished.result.imageB64; }
      out.isError = finished.result.isError;
      out.code = finished.result.code; out.runId = finished.id; out.effectStatus = finished.result.effectStatus;
      return this.structured(out);
    } catch (error) {
      const out: ToolOut = new ToolOut(); out.isError = true;
      out.text = error instanceof Error ? error.message : String(error);
      out.code = out.text.split(':')[0];
      if (control !== undefined) {
        out.runId = control.runId;
        out.effectStatus = control.dispatchCount() > previousDispatches || (control.hasAuditFailure() && control.didDispatch()) ? 'unknown' : 'none';
        control.recordEffect(out.effectStatus);
      }
      return this.structured(out);
    }
  }

  private validateRanges(name: string, args: JsonVal | null): void {
    if (name === 'get_ui_tree' && (argNum(args, 'offset', 0) < 0 || argNum(args, 'max_nodes', 200) < 1 ||
      (argNum(args, 'offset', 0) > 0 && !argBool(args, 'raw', false) && argStr(args, 'mode', '') !== 'unfiltered'))) {
      throw new Error('INVALID_ARGUMENT: max_nodes 须为正数，offset 仅支持原始 JSON，且不能为负');
    }
    const velocity: number = argNum(args, 'velocity', 600);
    if (velocity < 1 || velocity > 40000) { throw new Error('INVALID_ARGUMENT: velocity 必须为1–40000'); }
    if (name === 'wait' && argNum(args, 'ms', 500) > 10000) { throw new Error('INVALID_ARGUMENT: ms 不得超过10000'); }
    if (name === 'fling' && argNum(args, 'direction', 0) > 3) { throw new Error('INVALID_ARGUMENT: direction必须为0–3'); }
    if (name === 'screenshot' && (argNum(args, 'scale', 1) < 0.25 || argNum(args, 'scale', 1) > 1)) { throw new Error('INVALID_ARGUMENT: scale必须为0.25–1'); }
    if (name === 'screenshot' && argStr(args, 'if_hash', '') && !/^[0-9a-f]{64}$/.test(argStr(args, 'if_hash', ''))) {
      throw new Error('INVALID_ARGUMENT: if_hash必须为64位SHA256十六进制或空串');
    }
    if (name === 'shell' && (argNum(args, 'timeout_ms', 60000) < 1000 || argNum(args, 'timeout_ms', 60000) > 300000)) { throw new Error('INVALID_ARGUMENT: timeout_ms必须为1000–300000'); }
    if (name === 'wait_for_text' && (argNum(args, 'timeout_ms', 10000) < 100 || argNum(args, 'timeout_ms', 10000) > 60000)) { throw new Error('INVALID_ARGUMENT: timeout_ms必须为100–60000'); }
    if (name === 'screen_timeout' && ['set', 'restore'].indexOf(argStr(args, 'action', '')) < 0) { throw new Error('INVALID_ARGUMENT: action必须为set或restore'); }
    if (name === 'screen_timeout' && (argNum(args, 'ms', 600000) < 1 || argNum(args, 'ms', 600000) > 2147483647)) {
      throw new Error('INVALID_ARGUMENT: ms必须为1–2147483647的整数');
    }
    if (name === 'press_key' && !/^([A-Za-z][A-Za-z0-9_]{0,63}|[0-9]{1,9})$/.test(argStr(args, 'key', ''))) {
      throw new Error('INVALID_ARGUMENT: key必须为系统键名或非负键码');
    }
  }

  private async authorizeSteps(source: string, principal: string): Promise<void> {
    const steps: string[] = parseScript(source);
    if (principal === 'local' || principal === 'mcp:legacy') { return; }
    const client: McpClient | null = await this.access.get(principal);
    if (client === null || client.allowedApps.length) { throw new Error('PERMISSION_DENIED: steps-v1 需要不限应用的授权'); }
    if (client.scopes.indexOf('control') < 0 || (steps.some((line: string): boolean => /^shell\s/i.test(line)) && client.scopes.indexOf('shell') < 0)) {
      throw new Error('PERMISSION_DENIED: 步骤脚本所需权限不足');
    }
    if (steps.some((line: string): boolean => /^screen$/i.test(line)) && client.scopes.indexOf('observe') < 0) {
      throw new Error('PERMISSION_DENIED: 步骤截图需要observe权限');
    }
  }

  private async scriptRequest(args: JsonVal | null, principal: string): Promise<RunRequest> {
    const request: RunRequest = new RunRequest();
    request.principalId = principal; request.origin = principal === 'local' ? 'app' : 'mcp';
    request.kind = 'script'; request.scriptId = argStr(args, 'script_id', '');
    request.idempotencyKey = argStr(args, 'idempotency_key', '');
    const parameters: JsonVal | null = args === null ? null : args.get('parameters');
    request.parametersJson = parameters === null ? '{}' : jsonValueText(parameters);
    if (request.scriptId) {
      if (args !== null && (args.get('source') !== null || args.get('language') !== null)) { throw new Error('INVALID_ARGUMENT: 保存脚本与内联源码互斥'); }
      const repo: ScriptRepository = ScriptRepository.forContext(this.ctx); await repo.refresh();
      const current: SavedScript = repo.get(request.scriptId);
      if (current.deletedAt) { throw new Error('SCRIPT_TRASHED'); }
      const selected: SavedScript = args !== null && args.get('revision') !== null ?
        await repo.getRevision(current.id, argNum(args, 'revision', 0)) : current;
      request.source = selected.content; request.language = selected.language; request.revision = selected.revision; request.title = selected.name;
      request.parametersJson = ScriptInputs.validate(selected.inputSchema, request.parametersJson);
    } else {
      if (args !== null && args.get('revision') !== null) { throw new Error('INVALID_ARGUMENT: revision 需要 script_id'); }
      request.source = scriptString(args, 'source'); request.language = scriptString(args, 'language'); request.title = '内联脚本';
    }
    if (request.language !== 'javascript' && request.language !== 'steps-v1') { throw new Error('SCRIPT_LANGUAGE_REQUIRED'); }
    if (!request.source.trim() || request.source.length > 60000) { throw new Error('INVALID_ARGUMENT: 源码不能为空且不得超过60000字符'); }
    if (request.language === 'steps-v1') {
      request.timeoutMs = argNum(args, 'timeout_ms', 120000);
      if (request.timeoutMs < 100 || request.timeoutMs > 120000) { throw new Error('INVALID_ARGUMENT: 步骤脚本 timeout_ms 必须为100–120000'); }
      await this.authorizeSteps(request.source, principal);
    } else {
      request.timeoutMs = javaScriptTimeout(args);
    }
    return request;
  }

  private async executeSnapshot(request: RunRequest, control: RunControl): Promise<RunExecutionResult> {
    if (request.scriptId) {
      const repo: ScriptRepository = ScriptRepository.forContext(this.ctx); await repo.refresh();
      repo.get(request.scriptId); // Reject a script trashed while this run was queued; keep its selected immutable revision.
    }
    const args: JsonVal = new JsonParser().parse('{"script":' + jsonStr(request.source) + ',"timeout_ms":' + request.timeoutMs + '}');
    if (request.language === 'steps-v1') { args.obj.delete('timeout_ms'); }
    const out: ToolOut = await this.dispatch(request.language === 'javascript' ? 'run_javascript' : 'run_script', args,
      (): boolean => control.isCancelled(), control, request.principalId);
    const result: RunExecutionResult = new RunExecutionResult();
    result.text = out.text; result.isError = out.isError; result.imageB64 = out.imageB64; result.code = out.code; result.effectStatus = out.effectStatus;
    return result;
  }

  private async callManagement(name: string, args: JsonVal | null, principal: string, control?: RunControl): Promise<ToolOut | null> {
    const out: ToolOut = new ToolOut();
    if (name === 'get_capabilities' || name === 'get_tool_help') {
      const available: JsonVal = new JsonParser().parse(await this.toolsListJson(principal));
      if (name === 'get_tool_help') {
        const selected: string = scriptString(args, 'name');
        const definition: JsonVal | undefined = available.arr.find((item: JsonVal): boolean => item.getStr('name') === selected);
        if (definition === undefined) { throw new Error('TOOL_NOT_AVAILABLE: 工具不存在或当前客户端无此权限'); }
        out.text = jsonValueText(definition);
      } else {
        const names: string[] = available.arr.map((item: JsonVal): string => item.getStr('name'));
        out.text = '{"server":' + jsonStr(SERVER_NAME) + ',"version":' + jsonStr(SERVER_VERSION) +
          ',"protocol_versions":' + JSON.stringify(MCP_VERSIONS) + ',"tool_count":' + names.length + ',"tools":' + JSON.stringify(names) +
          ',"script_languages":["javascript","steps-v1"],"javascript_runner_ready":' + (this.runJavaScript !== null) +
          ',"script_features":["immutable_revisions","atomic_exact_patch","input_schema","persistent_json_state_cas","trash_restore","import_export"],' +
          '"run_features":["durable_run_id","principal_isolation","idempotency_key","event_cursor","single_run_cancel","unknown_effect_review_guard"],' +
          '"limits":{"script_source_chars":60000,"async_script_timeout_ms":0,"javascript_timeout_default_ms":0,"javascript_timeout_zero_unlimited":true,' +
          '"javascript_explicit_timeout_max_ms":2147483647,"steps_v1_async_timeout_ms":120000,"active_runs_per_client":32,"patches_per_update":100,"state_value_bytes":16384},' +
          '"scheduling":' + this.scheduling().capabilities() + ',' +
          '"unsupported":["official_tasks_extension","subscriptions_listen","sse_progress_stream","nested_javascript_execution","external_script_resources","recurring_schedules"],' +
          '"compatibility":{"delete_script":"permanent","trash_script":"recoverable","list_script_revisions":"alias_of_list_script_versions","list_script_state":"get_script_state_without_key"}}';
      }
      return out;
    }
    if (ScheduleTools.supports(name)) {
      const value: string | null = await this.scheduling().call(name, args, principal);
      if (value === null) { throw new Error('UNKNOWN_TOOL: ' + name); }
      out.text = value; return out;
    }
    if (name === 'execute_script') {
      const request: RunRequest = await this.scriptRequest(args, principal);
      if (control !== undefined) {
        // Nested scripts share the root lease; do not wait on a child queued behind its owner.
        const previous: RunRequest = control.request;
        try {
          control.request = request;
          const result: RunExecutionResult = await this.executeSnapshot(request, control);
          out.text = result.text; out.imageB64 = result.imageB64; out.isError = result.isError;
          out.code = result.code; out.effectStatus = result.effectStatus; out.runId = control.runId;
        } finally { control.request = previous; }
      } else {
        const record: RunRecord = await this.runService.start(request, (snapshot: RunRequest, owned: RunControl): Promise<RunExecutionResult> => this.executeSnapshot(snapshot, owned));
        out.runId = record.id; out.text = JSON.stringify(record);
      }
      return out;
    }
    if (name === 'get_run' || name === 'cancel_run' || name === 'read_run_events') {
      const id: string = scriptString(args, 'run_id'); out.runId = id;
      if (name === 'get_run') { out.text = runJson(await this.runService.get(id, principal), argBool(args, 'include_source', false)); }
      else if (name === 'cancel_run') { out.text = JSON.stringify(await this.runService.cancel(id, principal)); }
      else { out.text = JSON.stringify(await this.runService.events(id, argNum(args, 'after', 0), argNum(args, 'limit', 100), principal)); }
      return out;
    }
    if (name === 'list_runs') {
      const records: RunRecord[] = await this.runService.list(principal, argNum(args, 'limit', 50), argNum(args, 'before', 0));
      out.text = '[' + records.map((record: RunRecord): string => runJson(record, argBool(args, 'include_source', false))).join(',') + ']';
      return out;
    }
    if (name === 'get_script_docs') {
      out.text = '脚本语言 javascript（推荐）或 steps-v1（逐行命令）；unknown须先确定语言。JavaScript支持变量、数值、循环、条件、函数；await deviceCall(name,args)调用本机工具；console.log输出运行日志。hdc.inputs为JSON输入，hdc.runId为根运行，hdc.scriptId为保存脚本ID。hdc.state.get(key)/set(key,value,expected_version)/delete(key,expected_version)持久保存JSON变量；更新需版本CAS。金额建议十进制字符串，避免浮点精度损失。执行已保存脚本用execute_script(script_id,revision?,parameters?)；保存、修改、语法检查均不执行。独立execute_script异步返回run_id；当前AI运行内调用时继承根运行同步返回结果。get_run/read_run_events查看状态，cancel_run只取消指定运行。旧run_script/run_javascript同步等待并返回run_id。取消不会撤销外部应用已完成的操作。步骤脚本在首次操作前完整解析，首错停止；delay可取消。';
      return out;
    }
    if (name === 'check_javascript') { return this.callTool(name, args, (): boolean => control !== undefined && control.isCancelled(), control); }
    if (name === 'validate_script') {
      const language: string = scriptString(args, 'language'); const source: string = scriptString(args, 'source');
      if (language === 'steps-v1') { out.text = '{"ok":true,"steps":' + parseScript(source).length + '}'; }
      else if (language === 'javascript' && this.checkJavaScript !== null) { out.text = await this.checkJavaScript(source); }
      else { throw new Error('SCRIPT_LANGUAGE_OR_CHECKER_UNAVAILABLE'); }
      return out;
    }
    if (!this.managementTool(name)) { return null; }
    const repo: ScriptRepository = ScriptRepository.forContext(this.ctx); await repo.refresh();
    if (isScriptLibraryTool(name)) { return this.callTool(name, args, (): boolean => control !== undefined && control.isCancelled(), control); }
    const id: string = argStr(args, 'id', '');
    const revision: number = argNum(args, 'expected_revision', 0);
    if (name === 'list_script_versions' || name === 'list_script_revisions') {
      out.text = '[' + (await repo.listVersions(id)).map((item: SavedScript): string => scriptJson(item, true)).join(',') + ']';
    }
    else if (name === 'get_script_revision') { out.text = scriptJson(await repo.getRevision(id, argNum(args, 'revision', 0)), true); }
    else if (name === 'restore_script_revision') { out.text = scriptJson(await repo.restoreRevision(id, argNum(args, 'revision', 0), revision), true); }
    else if (name === 'apply_script_patch') { out.text = scriptJson(await this.applyScriptPatch(repo, id, revision, args), true); }
    else if (name === 'trash_script') { out.text = scriptJson(await repo.trash(id, revision)); }
    else if (name === 'restore_script') { out.text = scriptJson(await repo.restore(id, revision), true); }
    else if (name === 'purge_script') { await repo.purge(id, revision); out.text = '{"deleted":true}'; }
    else if (name === 'copy_script') { out.text = scriptJson(await repo.copy(id, scriptString(args, 'name')), true); }
    else if (name === 'export_script') { out.text = repo.exportScript(id); }
    else if (name === 'import_script') {
      out.text = scriptJson(await repo.importScript(scriptString(args, 'text'), args?.get('name') === null ? undefined : argStr(args, 'name', ''),
        args?.get('language') === null ? undefined : argStr(args, 'language', '') as ScriptLanguage), true);
    } else if (name === 'get_script_state' || name === 'list_script_state') {
      const scriptId: string = scriptString(args, 'script_id'); const key: string = argStr(args, 'key', '');
      out.text = key ? stateJson(await repo.getState(scriptId, key), scriptId, key) :
        '[' + (await repo.listState(scriptId)).map((state: ScriptState): string => stateJson(state)).join(',') + ']';
    } else if (name === 'set_script_state') {
      const value: JsonVal | null = args === null ? null : args.get('value');
      if (value === null) { throw new Error('INVALID_ARGUMENT: value required'); }
      out.text = stateJson(await repo.setState(scriptString(args, 'script_id'), scriptString(args, 'key'), jsonValueText(value),
        args !== null && args.get('expected_version') !== null ? argNum(args, 'expected_version', 0) : undefined));
    } else if (name === 'delete_script_state') {
      await repo.deleteState(scriptString(args, 'script_id'), scriptString(args, 'key'), argNum(args, 'expected_version', 0)); out.text = '{"deleted":true}';
    }
    return out;
  }

  private scheduling(): ScheduleTools {
    if (this.scheduleTools === null) { this.scheduleTools = new ScheduleTools(this.ctx); }
    return this.scheduleTools;
  }

  private async applyScriptPatch(repo: ScriptRepository, id: string, revision: number, args: JsonVal | null): Promise<SavedScript> {
    const current: SavedScript = repo.get(id);
    if (revision < 1 || current.revision !== revision) { throw new Error('SCRIPT_CONFLICT: 请先重新读取当前revision'); }
    const patches: JsonVal | null = args === null ? null : args.get('patches');
    if (patches === null || patches.type !== JT_ARR || !patches.arr.length || patches.arr.length > 100) { throw new Error('INVALID_ARGUMENT: patches需包含1–100个修改'); }
    let source: string = current.content;
    for (let index: number = 0; index < patches.arr.length; index++) {
      const patch: JsonVal = patches.arr[index];
      const oldText: string = scriptString(patch, 'old_text');
      const newText: string = scriptString(patch, 'new_text');
      if (!oldText) { throw new Error('PATCH_EMPTY_MATCH: old_text不能为空'); }
      const position: number = source.indexOf(oldText);
      if (position < 0) { throw new Error('PATCH_NOT_FOUND: 第' + (index + 1) + '项old_text不存在'); }
      if (source.indexOf(oldText, position + 1) >= 0) { throw new Error('PATCH_AMBIGUOUS: 第' + (index + 1) + '项old_text不唯一'); }
      source = source.substring(0, position) + newText + source.substring(position + oldText.length);
      if (source.length > 60000) { throw new Error('SCRIPT_LIMIT: 修改后源码超过60000字符'); }
    }
    const input: ScriptWriteInput = new ScriptWriteInput(); input.content = source;
    return repo.updateScript(id, input, revision);
  }

  private log(line: string): void {
    if (this.onLog !== null) {
      this.onLog(line);
    }
  }

  // ---------------- 生命周期 ----------------

  async start(port: number): Promise<void> {
    // Invalidate the previous run before waiting on native calls. A late listen
    // or permission result must never revive a service stopped by the user.
    const epoch: number = ++this.lifecycleEpoch;
    this.executionEpoch++;
    this.running = false;
    await this.enqueueLifecycle(async (): Promise<void> => {
      await this.stopResources();
      if (epoch !== this.lifecycleEpoch) {
        return;
      }
      const s: socket.TCPSocketServer = socket.constructTCPSocketServerInstance();
      const addr: socket.NetAddress = { address: '0.0.0.0', port: port };
      let completed: boolean = false;
      try {
        await s.listen(addr);
        if (epoch !== this.lifecycleEpoch) {
          return;
        }
        s.on('connect', (c: socket.TCPSocketConnection): void => {
          if (epoch !== this.lifecycleEpoch || !this.running) {
            c.close().catch((_error: Error): void => {});
            return;
          }
          this.onConnect(c, epoch);
        });
        this.srv = s;
        this.port = port;
        this.running = true;
        const owner: string = 'mcp-' + (++McpServer.ownerSerial);
        this.backgroundOwner = owner;
        const bg: string = await this.startBackground(owner, epoch);
        if (epoch !== this.lifecycleEpoch) {
          return;
        }
        completed = true;
        this.log('MCP 服务已启动 ' + this.url() + '（' + TOOLS.length + ' 个工具）' +
          (bg.length === 0 ? '' : '（后台保活失败: ' + bg + '）'));
      } finally {
        if (!completed) {
          // A socket is still local when listen fails or is cancelled in flight.
          if (this.srv === s) {
            await this.stopResources();
          } else {
            try { await s.close(); } catch (_error) {}
          }
        }
      }
    });
  }

  async stop(): Promise<void> {
    this.lifecycleEpoch++;
    this.executionEpoch++;
    this.running = false;
    await this.enqueueLifecycle(async (): Promise<void> => {
      await this.stopResources();
      this.log('MCP 服务已停止');
    });
  }

  private enqueueLifecycle(action: () => Promise<void>): Promise<void> {
    const pending: Promise<void> = this.lifecycleQueue.then(action);
    // Preserve the caller's error while allowing later start/stop to recover.
    this.lifecycleQueue = pending.catch((_error: Error): void => {});
    return pending;
  }

  private async stopResources(): Promise<void> {
    const conns: Conn[] = this.conns.slice();
    this.conns = [];
    const server: socket.TCPSocketServer | null = this.srv;
    const owner: string = this.backgroundOwner;
    this.srv = null;
    this.backgroundOwner = '';
    this.running = false;
    try {
      for (const c of conns) {
        await this.closeConn(c);
      }
      if (server !== null) {
        try { await server.close(); } catch (_error) {}
      }
    } finally {
      await this.stopBackground(owner);
    }
  }

  private async startBackground(owner: string, epoch: number): Promise<string> {
    await BackgroundGuard.getInstance().acquire(owner);
    if (epoch !== this.lifecycleEpoch) {
      return '';
    }
    await ExecutionCapsule.getInstance().acquire(owner);
    return BackgroundGuard.getInstance().isRunning() ? '' : BackgroundGuard.getInstance().statusText();
  }

  private async stopBackground(owner: string): Promise<void> {
    if (owner.length === 0) {
      return;
    }
    try { await ExecutionCapsule.getInstance().release(owner); }
    finally { await BackgroundGuard.getInstance().release(owner); }
  }

  // ---------------- HTTP / TCP ----------------

  private onConnect(c: socket.TCPSocketConnection, epoch: number): void {
    if (this.conns.length >= 16) {
      c.close().catch((): void => {});
      return;
    }
    const conn: Conn = new Conn(c);
    conn.lifecycleEpoch = epoch;
    this.conns.push(conn);
    c.on('message', (v: socket.SocketMessageInfo) => {
      if (conn.closed || epoch !== this.lifecycleEpoch || !this.running) {
        return;
      }
      if (!conn.append(new Uint8Array(v.message))) {
        this.closeConn(conn).catch((): void => {});
        return;
      }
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
    if (conn.busy || conn.closed || conn.lifecycleEpoch !== this.lifecycleEpoch || !this.running) {
      return;
    }
    conn.busy = true;
    try {
      for (;;) {
        if (conn.closed || conn.lifecycleEpoch !== this.lifecycleEpoch || !this.running) {
          break;
        }
        if (conn.pending === null) {
          const headerBytes: number = conn.headerLength();
          if (!headerBytes) { break; }
          conn.pending = this.parseHeader(conn.buf.subarray(0, headerBytes));
        }
        const r: HttpReq = conn.pending;
        if (conn.used < r.total) { break; }
        r.body = this.bytesToStr(conn.buf.subarray(r.headerBytes, r.total));
        conn.consume(r.total);
        r.disconnected = (): boolean => conn.closed;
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
    // An incomplete packet must wait for the next socket message. Recursing on
    // the same buffered bytes spins until stack overflow (headers/body often
    // arrive separately). Bytes arriving during an await are drained by the loop.
  }

  private bytesToStr(b: Uint8Array): string {
    if (b.length === 0) {
      return '';
    }
    return this.decoder.decodeToString(b);
  }

  private parseHeader(buf: Uint8Array): HttpReq {
    const lines: string[] = this.bytesToStr(buf.subarray(0, buf.length - 4)).split('\r\n');
    const first: string[] = lines[0].split(' ');
    if (first.length < 3) { throw new Error('Invalid HTTP request line'); }
    const r: HttpReq = new HttpReq();
    r.method = first[0].toUpperCase();
    const q: number = first[1].indexOf('?');
    r.path = q >= 0 ? first[1].substring(0, q) : first[1];
    for (let i: number = 1; i < lines.length; i++) {
      const colon: number = lines[i].indexOf(':');
      if (colon > 0) {
        const key: string = lines[i].substring(0, colon).trim().toLowerCase();
        if (r.headers.has(key) && ['content-length', 'authorization', 'transfer-encoding', 'origin', 'host', 'mcp-session-id', 'mcp-protocol-version'].indexOf(key) >= 0) { throw new Error('Duplicate HTTP header'); }
        r.headers.set(key, lines[i].substring(colon + 1).trim());
      }
    }
    if (r.header('transfer-encoding')) { throw new Error('HTTP transfer-encoding is unsupported'); }
    const lengthText: string = r.header('content-length');
    if (lengthText && !/^\d+$/.test(lengthText)) { throw new Error('Invalid Content-Length'); }
    const contentLen: number = lengthText ? Number(lengthText) : 0;
    if (!Number.isSafeInteger(contentLen) || contentLen > MAX_BODY) { throw new Error('HTTP payload too large'); }
    r.headerBytes = buf.length;
    r.total = buf.length + contentLen;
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
    } else if (status === 403) {
      reason = 'Forbidden';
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

  private async checkAuth(r: HttpReq): Promise<string> {
    const auth: string = r.header('authorization');
    if (!auth.toLowerCase().startsWith('bearer ')) { return ''; }
    const token: string = auth.substring(7).trim();
    if (!token) { return ''; }
    if (token.startsWith('hdc_')) {
      const client: McpClient | null = await this.access.authenticate(token);
      return client === null ? '' : client.id;
    }
    if (Date.now() - this.authWindow > 60000) { this.authWindow = Date.now(); this.authFailures = 0; }
    if (this.authFailures >= 5) { return ''; }
    if (this.token && token === this.token) { return 'mcp:legacy'; }
    this.authFailures++;
    return '';
  }

  private async handle(r: HttpReq): Promise<string> {
    this.reqCount++;
    const cors: string = 'Access-Control-Expose-Headers: Mcp-Session-Id\r\n';
    const origin: string = r.header('origin');
    if (origin && origin !== 'http://' + lanIp() + ':' + this.port && origin !== 'http://127.0.0.1:' + this.port) {
      return this.http(403, '{"error":"origin not allowed"}', 'application/json', '', false);
    }
    if (r.method === 'OPTIONS') {
      return this.http(204, '', '', cors, r.keepAlive);
    }
    r.principalId = await this.checkAuth(r);
    const authed: boolean = r.principalId.length > 0;
    if (r.method === 'GET' && r.path === '/') {
      return this.http(200, this.indexHtml(), 'text/html; charset=utf-8', cors, r.keepAlive);
    }
    if (!authed) {
      return this.http(401, '{"error":"unauthorized: 需要 Authorization: Bearer <配对码>"}', 'application/json',
        cors + 'WWW-Authenticate: Bearer\r\n', r.keepAlive);
    }
    if (r.method === 'GET' && (r.path === '/health' || r.path === '/status')) {
      return this.http(200, '{"ok":true,"server":"HdcCtl","port":' + this.port + ',"ip":' + jsonStr(lanIp()) +
        ',"url":' + jsonStr(this.url()) + ',"tools":' + TOOLS.length + ',"reqCount":' + this.reqCount +
        ',"callCount":' + this.callCount + ',"background":' + this.bgRunning +
        ',"backgroundDetails":' + BackgroundGuard.getInstance().diagnosticsJson() + '}', 'application/json', cors, r.keepAlive);
    }
    if (r.path !== '/mcp') {
      return this.http(404, '{"error":"not found, MCP 端点为 /mcp"}', 'application/json', cors, r.keepAlive);
    }
    if (r.method === 'DELETE') {
      if (r.header('mcp-protocol-version') === '2026-07-28') { return this.http(405, '{"error":"modern MCP has no sessions"}', 'application/json', cors, r.keepAlive); }
      const session: McpSession | undefined = this.sessions.get(r.header('mcp-session-id'));
      if (session === undefined || session.principalId !== r.principalId) { return this.http(404, '{}', 'application/json', cors, r.keepAlive); }
      this.sessions.delete(session.id);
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
    if (r.header('content-type').toLowerCase().indexOf('application/json') < 0) {
      return this.http(400, '{"error":"Content-Type must be application/json"}', 'application/json', cors, r.keepAlive);
    }
    const requestedSession: string = r.header('mcp-session-id');
    const protocolCheck: ProtocolCheck = McpProtocol.validate(r.body, (name: string): string => r.header(name));
    r.modern = protocolCheck.modern;
    if (protocolCheck.errorJson) { return this.http(protocolCheck.status, protocolCheck.errorJson, 'application/json', cors, r.keepAlive); }
    if (requestedSession && !r.modern) {
      const session: McpSession | undefined = this.sessions.get(requestedSession);
      if (session === undefined || session.principalId !== r.principalId) { return this.http(404, '{"error":"session not found"}', 'application/json', cors, r.keepAlive); }
    }
    const protocol: string = r.header('mcp-protocol-version');
    if (protocol && MCP_VERSIONS.indexOf(protocol) < 0) {
      return this.http(400, '{"error":"unsupported protocol version","supported":["2024-11-05","2025-03-26","2025-06-18"]}', 'application/json', cors, r.keepAlive);
    }
    let rpc: string = '';
    try {
      rpc = await this.rpc(r.body, r);
      if (r.modern) { rpc = McpProtocol.result(rpc, protocolCheck.method, SERVER_NAME, SERVER_VERSION); }
    } catch (e) {
      this.log('MCP RPC 异常: ' + errText(e));
      rpc = '{"jsonrpc":"2.0","id":null,"error":{"code":-32603,"message":' + jsonStr(errText(e)) + '}}';
    }
    const sessionHdr: string = r.responseSessionId ? 'Mcp-Session-Id: ' + r.responseSessionId + '\r\n' : '';
    if (rpc.length === 0) {
      return this.http(202, '', '', cors + sessionHdr, r.keepAlive);
    }
    return this.http(r.modern ? McpProtocol.status(rpc) : 200, rpc, 'application/json', cors + sessionHdr, r.keepAlive);
  }

  private indexHtml(): string {
    let tools: string = '';
    for (const t of TOOLS) {
      tools += '<li><code>' + t.name + '</code> ' + t.desc + '</li>';
    }
    return '<!doctype html><html><head><meta charset="utf-8"><title>HdcCtl MCP</title>' +
      '<meta name="viewport" content="width=device-width,initial-scale=1">' +
      '<style>body{font-family:system-ui;background:#121418;color:#eee;padding:24px;max-width:900px;margin:auto}code{color:#4FC3F7}' +
      'pre{background:#1e2229;padding:12px;border-radius:8px;white-space:pre-wrap}li{margin:4px 0;font-size:13px}</style></head><body>' +
      '<h2>HdcCtl MCP Server</h2><p>Endpoint: <code>' + this.url() + '</code></p>' +
      '<p>配对码请在手机 HdcCtl 的 MCP 页查看</p>' +
      '<p>工具数: ' + TOOLS.length + ' · 请求 ' + this.reqCount + ' · 调用 ' + this.callCount + '</p>' +
      '<h3>工具</h3><ul>' + tools + '</ul></body></html>';
  }

  /** 生成通用客户端配置 JSON（Cursor / Cherry Studio / Claude Desktop 等） */
  clientJson(): string {
    return '{"mcpServers":{"hdcctl":{"type":"http","url":' + jsonStr(this.url()) +
      ',"headers":{"Authorization":' + jsonStr('Bearer ' + this.token) + '}}}}';
  }

  /** DeepSeek Harness（@deepseek-ai/dsh-mcp-client / dsh-mcp-center）的 YAML 片段 */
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

  private async toolsListJson(principal: string = 'local'): Promise<string> {
    const parts: string[] = [];
    const client: McpClient | null = principal === 'local' || principal === 'mcp:legacy' ? null : await this.access.get(principal);
    if (client === null && principal !== 'local' && principal !== 'mcp:legacy') { return '[]'; }
    for (const t of TOOLS) {
      const scope: string = this.scopeFor(t.name);
      if (client !== null && scope && client.scopes.indexOf(scope) < 0) { continue; }
      if (client !== null && client.allowedApps.length && ['shell', 'run_script', 'install_app'].indexOf(t.name) >= 0) { continue; }
      const readonly: boolean = (scope === 'observe' && t.name !== 'hilog' && t.name !== 'screenshot') || ['get_script', 'list_scripts', 'get_run', 'list_runs', 'read_run_events', 'get_script_state', 'get_script_docs', 'list_script_versions',
        'get_capabilities', 'get_tool_help', 'list_script_revisions', 'get_script_revision', 'list_script_state',
        'get_schedule', 'list_schedules', 'list_occurrences'].indexOf(t.name) >= 0;
      parts.push('{"name":' + jsonStr(t.name) + ',"description":' + jsonStr(t.desc) + ',"inputSchema":' + t.schema +
        ',"outputSchema":' + OUTPUT_SCHEMA + ',"annotations":{"readOnlyHint":' + readonly + ',"destructiveHint":' + !readonly + ',"idempotentHint":' + readonly + ',"openWorldHint":false}}');
    }
    return '[' + parts.join(',') + ']';
  }

  private async rpc(body: string, request: HttpReq): Promise<string> {
    if (body.trim().length === 0) {
      return this.rpcError(null, -32600, 'invalid request: empty body');
    }
    const parser: JsonParser = new JsonParser();
    try { JSON.parse(body); } catch (error) { return this.rpcError(null, -32700, 'parse error'); }
    const root: JsonVal = parser.parse(body);
    if (!parser.valid() || root.type !== JT_OBJ) {
      return this.rpcError(null, -32700, 'parse error');
    }
    const idv: JsonVal | null = root.get('id');
    const method: string = root.getStr('method');
    if (root.getStr('jsonrpc') !== '2.0') { return this.rpcError(idv, -32600, 'jsonrpc must be 2.0'); }
    if (method.length === 0) {
      return this.rpcError(idv, -32600, 'invalid request: missing method');
    }
    const params: JsonVal | null = root.get('params');
    if (!this.hasId(idv)) {
      if (method === 'notifications/cancelled' && params !== null) {
        const key: string = request.principalId + '|' + request.header('mcp-session-id') + '|' + this.idRepr(params.get('requestId'));
        const operation: RpcOperation | undefined = this.operations.get(key);
        if (operation !== undefined) {
          operation.cancelled = true;
          if (operation.runId) { await this.runService.cancel(operation.runId, request.principalId); }
        }
      }
      return '';
    }
    if (idv !== null && idv.type !== JT_STR && idv.type !== JT_NUM) { return this.rpcError(null, -32600, 'invalid request id'); }
    if (method === 'server/discover') {
      return this.rpcResult(idv, '{"supportedVersions":' + JSON.stringify(MCP_VERSIONS) + ',"capabilities":{"tools":{"listChanged":false}},' +
        '"instructions":"HdcCtl provides durable execute_script/get_run/read_run_events/cancel_run. Tools are filtered by client grants. Tasks and subscription extensions are not advertised."}');
    }
    if (method === 'initialize') {
      if (request.modern) { return this.rpcError(idv, -32601, 'Modern MCP is stateless; use server/discover'); }
      const wanted: string = params !== null && params.type === JT_OBJ ? params.getStr('protocolVersion') : '';
      const version: string = (wanted === '2024-11-05' || wanted === '2025-03-26' || wanted === '2025-06-18') ?
        wanted : PROTOCOL_DEFAULT;
      const session: McpSession = new McpSession(); session.id = util.generateRandomUUID();
      session.principalId = request.principalId; session.version = version;
      this.sessions.set(session.id, session); request.responseSessionId = session.id;
      const result: string = '{"protocolVersion":' + jsonStr(version) +
        ',"capabilities":{"tools":{"listChanged":false}},"serverInfo":{"name":' + jsonStr(SERVER_NAME) +
        ',"version":' + jsonStr(SERVER_VERSION) +
        '},"instructions":"这是 HarmonyOS 手机上 HdcCtl 内置的 MCP 服务（等价于一个 hdc shell + uitest 自动化通道）。' +
        '操作流程：device_info 看分辨率 → screenshot / get_ui_tree 定位控件（或直接 tap_text 按文本点击）→ ' +
        'tap/swipe/input_text/press_key 操作 → wait_for_text 等待 → screenshot 确认。坐标为屏幕像素。' +
        '其余能力：shell（任意 hdc shell 命令）、hilog、文件读写、应用安装/卸载/清数据、run_script。"}';
      this.log('MCP initialize ' + version);
      return this.rpcResult(idv, result);
    }
    if (method === 'ping') {
      return this.rpcResult(idv, '{}');
    }
    if (method === 'tools/list') {
      if (params !== null && params.getStr('cursor')) { return this.rpcError(idv, -32602, 'Invalid cursor: this server returns the complete tool catalogue'); }
      return this.rpcResult(idv, '{"tools":' + await this.toolsListJson(request.principalId) + '}');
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
      const epoch: number = this.executionEpoch;
      const operation: RpcOperation = new RpcOperation();
      operation.key = request.principalId + '|' + request.header('mcp-session-id') + '|' + this.idRepr(idv);
      if (this.operations.has(operation.key)) { return this.rpcError(idv, -32600, 'request id is already in flight'); }
      this.operations.set(operation.key, operation);
      let out: ToolOut;
      try {
        out = await this.dispatch(name, args, (): boolean => operation.cancelled || epoch !== this.executionEpoch || request.disconnected(),
          undefined, request.principalId, operation);
      } finally { this.operations.delete(operation.key); }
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
      return this.rpcResult(idv, '{"content":[' + content + '],"structuredContent":' + out.structuredContent + ',"isError":' + (out.isError ? 'true' : 'false') + '}');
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

  private async screenshotB64(scale: number, savePath: string): Promise<string> {
    const shot: ScreenShot = await this.dev.screenShot(savePath, !savePath);
    const pm: image.PixelMap | null = shot.pixelMap;
    if (pm === null) {
      throw new Error('截屏失败：无图像数据');
    }
    this.screenW = shot.width;
    this.screenH = shot.height;
    const s: number = scale < 0.25 ? 0.25 : (scale > 1 ? 1 : scale);
    let packer: image.ImagePacker | null = null;
    try {
      if (s < 0.999) { await pm.scale(s, s); }
      packer = image.createImagePacker();
      const opt: image.PackingOption = { format: 'image/jpeg', quality: 85 };
      const ab: ArrayBuffer = await packer.packing(pm, opt);
      if (ab.byteLength > 8 * 1024 * 1024) { throw new Error('SCREENSHOT_TOO_LARGE'); }
      return new util.Base64Helper().encodeToStringSync(new Uint8Array(ab));
    } finally {
      if (packer !== null) { try { await packer.release(); } catch (_) {} }
      try { await pm.release(); } catch (_) {}
    }
  }

  private rawTree(nodes: UiNode[], args: JsonVal | null, mode: string): string {
    const rows: string[] = [];
    const limit: number = Math.min(500, argNum(args, 'max_nodes', 200));
    const filter: string = argStr(args, 'filter', '').toLowerCase();
    let cursor: number = argNum(args, 'offset', 0);
    let length: number = 0;
    for (; cursor < nodes.length; cursor++) {
      const node: UiNode = nodes[cursor];
      const attrs: string = jsonValueText(node.attributes);
      if (filter && !attrs.toLowerCase().includes(filter)) { continue; }
      const row: string = '{"index":' + cursor + ',"window_index":' + node.windowIndex + ',"parent_index":' + node.parentIndex +
        ',"depth":' + node.depth + ',"visible":' + node.visible + ',"attributes":' + attrs + '}';
      if (row.length > 48000) {
        if (rows.length) { break; }
        throw new Error('TREE_NODE_TOO_LARGE: 节点 ' + cursor + ' 过大，请使用 offset 跳过该节点');
      }
      if (length + row.length > 48000 || rows.length >= limit) { break; }
      rows.push(row);
      length += row.length;
    }
    return '{"mode":' + jsonStr(mode) + ',"screen_width":' + this.screenW + ',"screen_height":' + this.screenH +
      ',"total_nodes":' + nodes.length + ',"next_offset":' + (cursor < nodes.length ? String(cursor) : 'null') +
      ',"nodes":[' + rows.join(',') + ']}';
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

  /** 按文本查找节点（exact=完全相等；index=第几个匹配） */
  private async findText(text: string, exact: boolean, index: number, unique: boolean = false): Promise<UiNode | null> {
    const nodes: UiNode[] = await this.dev.uiTree();
    const matches: UiNode[] = [];
    for (const n of nodes) {
      if (n.visible === false) { continue; }
      const hit: boolean = exact ? n.text === text : n.text.indexOf(text) >= 0;
      if (hit) {
        matches.push(n);
      }
    }
    if (unique && matches.length > 1) { throw new Error('AMBIGUOUS_TARGET: 有' + matches.length + '个文本匹配，请先查看UI树并显式选择index'); }
    return index < matches.length ? matches[index] : null;
  }

  private async shell(cmd: string, timeoutMs: number): Promise<string> {
    const t: number = Math.min(300000, Math.max(1000, timeoutMs));
    return this.dev.raw().shell(cmd, t);
  }

  private async callTool(name: string, args: JsonVal | null, stopFlag: () => boolean = (): boolean => false,
    control?: RunControl): Promise<ToolOut> {
    const out: ToolOut = new ToolOut();
    try {
      // App-private script management does not depend on wireless debugging.
      if (isScriptLibraryTool(name)) {
        if (args !== null && args.type !== JT_OBJ) { throw new Error('arguments 必须为对象'); }
        const repository: ScriptRepository = ScriptRepository.forContext(this.ctx);
        await repository.refresh();
        if (name === 'list_scripts') {
          const items: SavedScript[] = repository.list(argBool(args, 'include_deleted', false));
          out.text = '{"scripts":[' + items.map((item: SavedScript) => scriptJson(item)).join(',') +
            '],"count":' + items.length + '}';
        } else if (name === 'get_script') {
          const id: string = scriptString(args, 'id');
          out.text = scriptJson(args !== null && args.get('revision') !== null ? await repository.getRevision(id, argNum(args, 'revision', 0)) : repository.get(id), true);
        } else if (name === 'create_script') {
          if (args !== null && args.get('language') !== null) {
            const input: ScriptWriteInput = new ScriptWriteInput(); input.name = scriptString(args, 'name'); input.content = scriptString(args, 'content');
            input.language = scriptString(args, 'language') as ScriptLanguage;
            const schema: JsonVal | null = args.get('input_schema'); if (schema !== null) { input.inputSchema = jsonValueText(schema); }
            out.text = scriptJson(await repository.createScript(input));
          } else {
            const input: ScriptWriteInput = new ScriptWriteInput(); input.name = scriptString(args, 'name'); input.content = scriptString(args, 'content');
            input.language = 'steps-v1'; // Preserve the original MCP create_script contract for old clients.
            const schema: JsonVal | null = args === null ? null : args.get('input_schema'); if (schema !== null) { input.inputSchema = jsonValueText(schema); }
            out.text = scriptJson(await repository.createScript(input));
          }
        } else if (name === 'update_script') {
          const newName: string | undefined = args !== null && args.get('name') !== null ? scriptString(args, 'name') : undefined;
          const newContent: string | undefined = args !== null && args.get('content') !== null ? scriptString(args, 'content') : undefined;
          if (args !== null && args.get('expected_revision') !== null) {
            if (args.get('expected_updated_at') !== null) { throw new Error('INVALID_ARGUMENT: 只传一种版本'); }
            const input: ScriptWriteInput = new ScriptWriteInput(); input.name = newName; input.content = newContent;
            if (args.get('language') !== null) { input.language = scriptString(args, 'language') as ScriptLanguage; }
            const schema: JsonVal | null = args.get('input_schema'); if (schema !== null) { input.inputSchema = jsonValueText(schema); }
            out.text = scriptJson(await repository.updateScript(scriptString(args, 'id'), input, argNum(args, 'expected_revision', 0)));
          } else {
            if (args !== null && (args.get('language') !== null || args.get('input_schema') !== null)) { throw new Error('INVALID_ARGUMENT: 修改格式或参数定义需使用expected_revision'); }
            if (newName === undefined && newContent === undefined) { throw new Error('请提供 name 或 content'); }
            out.text = scriptJson(await repository.update(scriptString(args, 'id'), newName, newContent, scriptRevision(args)));
          }
        } else {
          const id: string = scriptString(args, 'id');
          if (args !== null && args.get('expected_revision') !== null) {
            if (args.get('expected_updated_at') !== null) { throw new Error('INVALID_ARGUMENT: 只传一种版本'); }
            await repository.purge(id, argNum(args, 'expected_revision', 0));
          } else { await repository.delete(id, scriptRevision(args)); }
          out.text = '{"deleted":true,"id":' + jsonStr(id) + '}';
        }
        return out;
      }
      if (name === 'check_javascript') {
        const source: string = scriptString(args, 'script');
        if (source.trim().length === 0) { throw new Error('参数 script 不能为空'); }
        if (this.checkJavaScript === null) { throw new Error('JavaScript 检查器尚未初始化'); }
        if (stopFlag()) { throw new Error('脚本检查已取消'); }
        out.text = await this.checkJavaScript(source);
        return out;
      }
      if (name === 'run_javascript') {
        const source: string = scriptString(args, 'script');
        if (source.trim().length === 0) { throw new Error('参数 script 不能为空'); }
        const timeout: number = javaScriptTimeout(args);
        if (this.runJavaScript === null) { throw new Error('JavaScript 执行器尚未初始化'); }
        if (stopFlag()) { throw new Error('脚本请求已取消'); }
        out.text = await this.runJavaScript(source, timeout, stopFlag, control);
        return out;
      }
      if (name === 'wait') {
        const ms: number = Math.min(10000, Math.max(0, argNum(args, 'ms', 500)));
        const deadline: number = Date.now() + ms;
        while (Date.now() < deadline) {
          if (stopFlag()) { throw new Error('等待已取消'); }
          await sleepMs(Math.min(100, Math.max(0, deadline - Date.now())));
        }
        if (stopFlag()) { throw new Error('等待已取消'); }
        out.text = 'waited ' + ms + 'ms';
        return out;
      }
      if (name === 'clipboard_set') {
        const text: string = argStr(args, 'text', '');
        const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
        await pasteboard.getSystemPasteboard().setData(data);
        out.text = 'clipboard set (' + text.length + ' 字符)';
        return out;
      }
      if (name === 'clipboard_get') {
        const d: pasteboard.PasteData = await pasteboard.getSystemPasteboard().getData();
        let t: string | undefined = d.getPrimaryText();
        if (t === undefined || t === null || t.length === 0) {
          // 非纯文本记录时尝试把首条记录转成文本
          try {
            if (d.getRecordCount() > 0) {
              t = await d.getRecordAt(0).convertToText();
            }
          } catch (e2) {
            t = '';
          }
        }
        if (t === undefined || t === null) {
          t = '';
        }
        out.text = t.length > 0 ? t : '(剪贴板为空，或系统隐私策略禁止当前应用读取剪贴板)';
        return out;
      }
      if (name === 'screen_ocr') {
        const options: OcrOptions = screenOcrOptions(args);
        if (stopFlag()) { throw new Error('屏幕 OCR 已取消。'); }
        await this.ensureHdc();
        const result: ScreenOcrResult = await ScreenOcr.getInstance().recognize(this.dev, options, stopFlag);
        this.screenW = result.screen_width;
        this.screenH = result.screen_height;
        // Keep valid structured JSON intact; the OCR service bounds text/lines.
        out.text = JSON.stringify(result);
        return out;
      }
      if (name === 'find_image') {
        if (stopFlag()) { throw new Error('图像匹配已取消'); }
        await this.ensureHdc();
        const matched: MatchOutput = await matchScreen(this.dev, args, stopFlag);
        out.text = JSON.stringify(matched);
        return out;
      }
      await this.ensureHdc();

      if (name === 'observe' || name === 'act_and_wait') {
        if (args === null || control === undefined) { throw new Error('RUN_CONTEXT_REQUIRED'); }
        const refresh = async (): Promise<void> => { await control.refresh(); if (stopFlag()) { throw new Error('RUN_CANCELLED'); } };
        if (name === 'observe') { out.text = await observeDevice(this.dev, args, refresh); }
        else {
          out.text = await actAndWait(this.dev, args, async (action: string, input: JsonVal): Promise<string> => {
            const result: ToolOut = await this.dispatch(action, input, stopFlag, control, control.principalId);
            if (result.isError) { throw new Error(result.text); }
            return result.text;
          }, refresh);
        }
        return out;
      }

      // ---------------- 设备 / 系统 ----------------
      if (name === 'device_info') {
        const info: string = await this.dev.deviceInfo();
        const sz2: number[] = screenSize();
        if (sz2[0] > 0) {
          this.screenW = sz2[0];
          this.screenH = sz2[1];
        }
        out.text = 'hdc: ' + this.dev.raw().getStateMessage() + '\n' + info.trim() + (this.screenW > 0 ?
          '\nscreen=' + this.screenW + 'x' + this.screenH : '') + '\nmcp=' + this.url() +
          '\ntools=' + TOOLS.length;
        return out;
      }
      if (name === 'shell') {
        const cmd: string = argStr(args, 'command', '');
        if (cmd.trim().length === 0) {
          throw new Error('参数 command 必填');
        }
        out.text = clip(await this.shell(cmd, argNum(args, 'timeout_ms', 60000)), MAX_OUT);
        return out;
      }
      if (name === 'hilog') {
        if (argBool(args, 'clear', false)) {
          out.text = clip(await this.shell('hilog -r', 20000), 2000);
          return out;
        }
        let cmd2: string = 'hilog -x -t ' + shellQuote(argStr(args, 'type', 'app'));
        const level: string = argStr(args, 'level', '');
        const tag: string = argStr(args, 'tag', '');
        const regex: string = argStr(args, 'regex', '');
        const pid: number = argNum(args, 'pid', 0);
        if (level.length > 0) {
          cmd2 += ' -L ' + shellQuote(level);
        }
        if (tag.length > 0) {
          cmd2 += ' -T ' + shellQuote(tag);
        }
        if (pid > 0) {
          cmd2 += ' -P ' + pid;
        }
        if (regex.length > 0) {
          cmd2 += ' -e ' + shellQuote(regex);
        }
        const raw: string = await this.shell(cmd2, 60000);
        out.text = clip(tailLines(raw, Math.round(argNum(args, 'lines', 200))), MAX_OUT);
        return out;
      }
      if (name === 'get_param') {
        const pn: string = argStr(args, 'name', '');
        out.text = clip(await this.shell(pn.length > 0 ? 'param get ' + shellQuote(pn) : 'param get', 20000), MAX_OUT);
        return out;
      }
      if (name === 'list_processes') {
        const f: string = argStr(args, 'filter', '').toLowerCase();
        const raw2: string = await this.shell('ps -ef', 20000);
        const lines: string[] = [];
        for (const l of raw2.split('\n')) {
          if (f.length === 0 || l.toLowerCase().indexOf(f) >= 0) {
            lines.push(l);
          }
        }
        out.text = clip(lines.length + ' 行\n' + lines.join('\n'), MAX_OUT);
        return out;
      }
      if (name === 'wake_up') {
        out.text = clip(await this.shell('power-shell wakeup', 10000), 500);
        return out;
      }
      if (name === 'lock_screen') {
        out.text = clip(await this.shell('power-shell suspend', 10000), 500);
        return out;
      }
      if (name === 'screen_timeout') {
        const action: string = argStr(args, 'action', 'set');
        const ms: number = argNum(args, 'ms', 600000);
        out.text = clip(await this.shell(action === 'restore' ? 'power-shell timeout -r' :
          'power-shell timeout -o ' + Math.round(ms), 10000), 500);
        return out;
      }

      // ---------------- UI / 输入 ----------------
      if (name === 'screenshot') {
        const t0: number = Date.now();
        const savePath: string = argStr(args, 'save_path', '');
        const b64: string = await this.screenshotB64(argNum(args, 'scale', 1), savePath);
        out.imageB64 = b64;
        out.text = '截屏 ' + this.screenW + '×' + this.screenH + ' JPEG ' + Math.round(b64.length * 0.75 / 1024) + 'KB ' +
          (Date.now() - t0) + 'ms' + (savePath.length > 0 ? ' 已保存 ' + savePath : '');
        if (args !== null && args.get('if_hash') !== null) {
          const md: cryptoFramework.Md = cryptoFramework.createMd('SHA256');
          await md.update({ data: new util.TextEncoder().encodeInto(b64) });
          const digest: cryptoFramework.DataBlob = await md.digest();
          const hash: string = Array.from(digest.data).map((value: number): string => value.toString(16).padStart(2, '0')).join('');
          out.text += '\nimage_hash=' + hash;
          if (hash === argStr(args, 'if_hash', '')) { out.imageB64 = ''; out.text += '\nunchanged=true'; }
        }
        return out;
      }
      if (name === 'get_ui_tree') {
        const mode: string = argStr(args, 'mode', 'default');
        const nodes: UiNode[] = await this.dev.uiTree(mode);
        const sz: number[] = screenSize();
        if (sz[0] > 0) {
          this.screenW = sz[0];
          this.screenH = sz[1];
        }
        if (mode === 'unfiltered' || argBool(args, 'raw', false)) {
          out.text = this.rawTree(nodes, args, mode);
          return out;
        }
        out.text = clip(this.formatTree(nodes, argStr(args, 'filter', ''),
          Math.round(argNum(args, 'max_nodes', 200))), MAX_OUT);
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
      if (name === 'swipe' || name === 'drag') {
        const v: number = argNum(args, 'velocity', 600);
        const x1: number = Math.round(argNum(args, 'x1', 0));
        const y1: number = Math.round(argNum(args, 'y1', 0));
        const x2: number = Math.round(argNum(args, 'x2', 0));
        const y2: number = Math.round(argNum(args, 'y2', 0));
        if (name === 'swipe') {
          await this.dev.swipe(x1, y1, x2, y2, v > 0 ? v : 600);
        } else {
          await this.dev.drag(x1, y1, x2, y2, v > 0 ? v : 600);
        }
        out.text = name + ' ' + x1 + ',' + y1 + ' → ' + x2 + ',' + y2 + ' OK';
        return out;
      }
      if (name === 'fling') {
        const dir: number = Math.round(argNum(args, 'direction', 3));
        const fv: number = argNum(args, 'velocity', 600);
        await this.dev.fling(dir, fv > 0 ? fv : 600);
        out.text = 'fling direction=' + dir + ' OK';
        return out;
      }
      if (name === 'press_key') {
        const key: string = argStr(args, 'key', '');
        if (key.length === 0) {
          throw new Error('参数 key 必填（Back / Home / Power …）');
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
      if (name === 'tap_text' || name === 'wait_for_text') {
        const text: string = argStr(args, 'text', '');
        if (text.length === 0) {
          throw new Error('参数 text 必填');
        }
        const exact: boolean = argBool(args, 'exact', false);
        const index: number = Math.round(argNum(args, 'index', 0));
        const before: ForegroundApp | null = name === 'tap_text' ? await this.dev.foreground() : null;
        let node: UiNode | null = await this.findText(text, exact, index, name === 'tap_text' && (args === null || args.get('index') === null));
        if (name === 'wait_for_text') {
          const deadline: number = Date.now() + Math.min(60000, Math.max(500, argNum(args, 'timeout_ms', 10000)));
          while (node === null && Date.now() < deadline) {
            if (control !== undefined) { await control.refresh(); }
            await sleepMs(500, stopFlag);
            node = await this.findText(text, exact, index);
          }
          if (node === null) {
            throw new Error('等待超时：界面上未出现文本 "' + text + '"');
          }
          out.text = '出现 "' + text + '" (' + node.x1 + ',' + node.y1 + ')-(' + node.x2 + ',' + node.y2 + ') c=(' +
            node.cx() + ',' + node.cy() + ')';
          return out;
        }
        if (node === null) {
          throw new Error('界面上未找到文本 "' + text + '"（可用 get_ui_tree 查看当前节点）');
        }
        if (control !== undefined) { await control.refresh(); await this.authorize(name, args, control.principalId, control); }
        const after: ForegroundApp = await this.dev.foreground();
        if (before !== null && (before.bundle !== after.bundle || before.ability !== after.ability)) { throw new Error('APP_CHANGED: 查找控件后应用已切换'); }
        await this.dev.click(node.cx(), node.cy());
        out.text = 'tap_text "' + text + '" at (' + node.cx() + ',' + node.cy() + ') OK';
        return out;
      }

      // ---------------- 应用 ----------------
      if (name === 'list_apps') {
        const apps: string[] = await this.dev.listApps();
        const f3: string = argStr(args, 'filter', '').toLowerCase();
        const picked: string[] = [];
        for (const a of apps) {
          if (f3.length === 0 || a.toLowerCase().indexOf(f3) >= 0) {
            picked.push(a);
          }
        }
        out.text = clip('共 ' + apps.length + ' 个应用' + (f3.length > 0 ? '，匹配 ' + picked.length + ' 个' : '') + '\n' +
          picked.join('\n'), MAX_OUT);
        return out;
      }
      if (name === 'app_info') {
        const b: string = argStr(args, 'bundle', '');
        if (b.length === 0) {
          throw new Error('参数 bundle 必填');
        }
        const raw3: string = await this.shell('bm dump -n ' + shellQuote(b), 20000);
        const keep: RegExp = /"(versionName|versionCode|vendor|mainAbility|mainElementName|mainName|installTime|updateTime|label|name|debug|appProvisionType|minApiVersion|targetVersion|hapPath|moduleName|enabled|exported)"\s*:/;
        const lines2: string[] = [];
        for (const l of raw3.split('\n')) {
          if (keep.test(l)) {
            lines2.push(l.trim());
          }
        }
        out.text = clip('共 ' + lines2.length + ' 项\n' + lines2.join('\n'), MAX_OUT);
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
        out.text = 'bundle=' + fg.bundle + '\nability=' + fg.ability +
          (fg.raw.length > 0 ? '\n' + clip(fg.raw, 700) : '');
        return out;
      }
      if (name === 'clear_app_data') {
        const bundle3: string = argStr(args, 'bundle', '');
        if (bundle3.length === 0) {
          throw new Error('参数 bundle 必填');
        }
        out.text = clip(await this.shell('bm clean -n ' + shellQuote(bundle3) + (argBool(args, 'cache_only', false) ? ' -c' : ' -d'),
          30000), 2000);
        return out;
      }
      if (name === 'install_app') {
        const p: string = argStr(args, 'path', '');
        if (p.length === 0) {
          throw new Error('参数 path 必填（设备上的 hap/hsp 路径）');
        }
        out.text = clip(await this.shell('bm install -p ' + shellQuote(p) + (argBool(args, 'replace', true) ? ' -r' : ''),
          300000), 4000);
        return out;
      }
      if (name === 'uninstall_app') {
        const bundle4: string = argStr(args, 'bundle', '');
        if (bundle4.length === 0) {
          throw new Error('参数 bundle 必填');
        }
        out.text = clip(await this.shell('bm uninstall -n ' + shellQuote(bundle4), 60000), 2000);
        return out;
      }

      // ---------------- 文件 ----------------
      if (name === 'list_dir') {
        const p2: string = argStr(args, 'path', '/data/local/tmp');
        out.text = clip(await this.shell('ls -la ' + shellQuote(p2), 20000), MAX_OUT);
        return out;
      }
      if (name === 'read_file') {
        const p3: string = argStr(args, 'path', '');
        if (p3.length === 0) {
          throw new Error('参数 path 必填');
        }
        out.text = clip(await this.shell('cat ' + shellQuote(p3), 30000), Math.round(argNum(args, 'max_chars', 20000)));
        return out;
      }
      if (name === 'write_file') {
        const p4: string = argStr(args, 'path', '');
        const content: string = argStr(args, 'content', '');
        if (p4.length === 0) {
          throw new Error('参数 path 必填');
        }
        if (content.length > 48000) {
          throw new Error('内容过长（≤48KB）');
        }
        const bytes: Uint8Array = this.encoder.encode(content);
        const b64: string = new util.Base64Helper().encodeToStringSync(bytes);
        out.text = clip(await this.shell('echo ' + b64 + ' | base64 -d > ' + shellQuote(p4) + ' && ls -l ' + shellQuote(p4), 30000),
          1000);
        return out;
      }
      if (name === 'delete_file') {
        const p5: string = argStr(args, 'path', '');
        if (p5.length < 2 || p5.charAt(0) !== '/') {
          throw new Error('参数 path 必须是绝对路径');
        }
        out.text = clip(await this.shell('rm -rf ' + shellQuote(p5) + ' && echo deleted', 30000), 500);
        return out;
      }
      if (name === 'file_stat') {
        const p6: string = argStr(args, 'path', '');
        if (p6.length === 0) {
          throw new Error('参数 path 必填');
        }
        out.text = clip(await this.shell('ls -ld ' + shellQuote(p6), 20000), 1000);
        return out;
      }

      // ---------------- 脚本 / 流程 ----------------
      if (name === 'run_script') {
        const script: string = argStr(args, 'script', '');
        if (script.trim().length === 0) {
          throw new Error('参数 script 必填');
        }
        const results: ScriptResult[] = await execScript(this.dev, script, stopFlag,
          async (): Promise<void> => { out.imageB64 = await this.screenshotB64(1, ''); },
          async (line: string): Promise<void> => {
            if (control !== undefined) {
              await control.refresh(); await this.authorizeSteps(line, control.principalId); await control.append('dispatch_intent', line);
              if (!/^(delay|wait|screen)(\s|$)/i.test(line)) { control.markDispatched(); }
            }
          }, control === undefined ? null : (ms: number): Promise<void> => control.sleep(ms));
        const lines3: string[] = [];
        let allOk: boolean = true;
        for (let i: number = 0; i < results.length; i++) {
          lines3.push('[' + (i + 1) + '] ' + results[i].line + (results[i].ok ? ' ✓' : ' ✗ ' + results[i].error));
          if (!results[i].ok) {
            allOk = false;
          }
        }
        out.text = clip((allOk ? '脚本完成 ' : '脚本中断 ') + lines3.length + ' 行\n' + lines3.join('\n'), MAX_OUT);
        out.isError = !allOk;
        return out;
      }
      out.isError = true;
      out.text = '未知工具: ' + name;
      return out;
    } catch (e) {
      out.isError = true;
      out.text = name + ' 失败: ' + errText(e);
      return out;
    }
  }
}
