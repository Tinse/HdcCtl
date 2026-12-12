import { util } from '@kit.ArkTS';
import { JsonParser, JsonVal, JT_OBJ, JT_STR, JT_NUM } from './Json';
import { jsonValueText } from './ToolValidation';

export const MODERN_MCP_VERSION: string = '2026-07-28';
export const MCP_VERSIONS: string[] = [MODERN_MCP_VERSION, '2025-06-18', '2025-03-26', '2024-11-05'];

export class ProtocolCheck {
  modern: boolean = false;
  status: number = 200;
  errorJson: string = '';
  method: string = '';
}

/** Stateless 2026 binding; legacy sessions remain in their separate adapter.
 * References: specification/2026-07-28/basic/transports/streamable-http,
 * basic/index, server/discover, server/utilities/caching. */
export class McpProtocol {
  static validate(body: string, header: (name: string) => string): ProtocolCheck {
    const result: ProtocolCheck = new ProtocolCheck();
    const versionHeader: string = header('mcp-protocol-version');
    result.modern = versionHeader !== '' && MCP_VERSIONS.slice(1).indexOf(versionHeader) < 0;
    let root: JsonVal;
    try { JSON.parse(body); root = new JsonParser().parse(body); }
    catch (error) { if (result.modern) { McpProtocol.fail(result, null, -32700, 'Parse error'); } return result; }
    const id: JsonVal | null = root.get('id');
    result.method = root.getStr('method');
    const params: JsonVal | null = root.get('params');
    const meta: JsonVal | null = params === null ? null : params.get('_meta');
    const declared: string = meta === null ? '' : meta.getStr('io.modelcontextprotocol/protocolVersion');
    if (declared) { result.modern = true; }
    if (!result.modern) { return result; }
    if (root.type !== JT_OBJ || root.getStr('jsonrpc') !== '2.0' || !result.method ||
      id === null || (id.type !== JT_STR && (id.type !== JT_NUM || !Number.isSafeInteger(id.num)))) {
      McpProtocol.fail(result, id, -32600, 'A modern HTTP request requires jsonrpc, method and a string/integer id'); return result;
    }
    if (meta === null || meta.type !== JT_OBJ || !declared || meta.get('io.modelcontextprotocol/clientCapabilities')?.type !== JT_OBJ) {
      McpProtocol.fail(result, id, -32602, 'Required per-request metadata is missing'); return result;
    }
    const clientInfo: JsonVal | null = meta.get('io.modelcontextprotocol/clientInfo');
    if (clientInfo !== null && (clientInfo.type !== JT_OBJ || !clientInfo.getStr('name') || !clientInfo.getStr('version'))) {
      McpProtocol.fail(result, id, -32602, 'clientInfo must include a name and version'); return result;
    }
    if (!versionHeader || versionHeader !== declared || header('mcp-method') !== result.method) {
      McpProtocol.fail(result, id, -32020, 'Header mismatch: MCP-Protocol-Version or Mcp-Method'); return result;
    }
    if (declared !== MODERN_MCP_VERSION) {
      McpProtocol.fail(result, id, -32022, 'Unsupported protocol version', '{"supported":' + JSON.stringify(MCP_VERSIONS) + ',"requested":' + JSON.stringify(declared) + '}'); return result;
    }
    const accept: string = header('accept');
    if (!accept.includes('application/json') || !accept.includes('text/event-stream')) {
      McpProtocol.fail(result, id, -32602, 'Accept must include application/json and text/event-stream'); return result;
    }
    if (['tools/call', 'prompts/get', 'resources/read'].indexOf(result.method) >= 0) {
      const expected: string = params === null ? '' : params.getStr(result.method === 'resources/read' ? 'uri' : 'name');
      let actual: string = header('mcp-name');
      try {
        if (actual.startsWith('=?base64?') && actual.endsWith('?=')) {
          actual = util.TextDecoder.create('utf-8', { fatal: true }).decodeToString(new util.Base64Helper().decodeSync(actual.substring(9, actual.length - 2)));
        } else if (!/^[\x20-\x7e]*$/.test(actual) || actual !== actual.trim()) { throw new Error('Invalid header'); }
      } catch (error) { McpProtocol.fail(result, id, -32020, 'Malformed Mcp-Name header'); return result; }
      if (!expected || actual !== expected) { McpProtocol.fail(result, id, -32020, 'Header mismatch: Mcp-Name'); return result; }
    }
    if (params !== null && (params.get('task') !== null || params.get('requestState') !== null || params.get('inputResponses') !== null)) {
      McpProtocol.fail(result, id, -32602, 'This server does not advertise Tasks or input-required flows; use execute_script for durable runs');
    }
    return result;
  }

  private static fail(result: ProtocolCheck, id: JsonVal | null, code: number, message: string, data: string = ''): void {
    result.status = code === -32601 ? 404 : 400;
    result.errorJson = '{"jsonrpc":"2.0"' + (id === null ? '' : ',"id":' + jsonValueText(id)) +
      ',"error":{"code":' + code + ',"message":' + JSON.stringify(message) + (data ? ',"data":' + data : '') + '}}';
  }

  static result(response: string, method: string, serverName: string, serverVersion: string): string {
    if (!response) { return response; }
    const parsed: JsonVal = new JsonParser().parse(response);
    const result: JsonVal | null = parsed.get('result');
    if (result === null) { return response; }
    result.obj.set('resultType', new JsonParser().parse('"complete"'));
    result.obj.set('_meta', new JsonParser().parse('{"io.modelcontextprotocol/serverInfo":{"name":' + JSON.stringify(serverName) + ',"version":' + JSON.stringify(serverVersion) + '}}'));
    if (['server/discover', 'tools/list', 'prompts/list', 'resources/list', 'resources/templates/list', 'resources/read'].indexOf(method) >= 0) {
      result.obj.set('ttlMs', new JsonParser().parse('0'));
      result.obj.set('cacheScope', new JsonParser().parse('"private"'));
    }
    return jsonValueText(parsed);
  }

  static status(response: string): number {
    const error: JsonVal | null = new JsonParser().parse(response).get('error');
    if (error === null) { return 200; }
    const code: JsonVal | null = error.get('code');
    return code?.num === -32601 ? 404 : (code?.num === -32603 ? 500 : 400);
  }
}
