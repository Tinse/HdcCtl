import { pasteboard } from '@kit.BasicServicesKit';
import { McpServer, jsonStr } from '../hdc/McpServer';
import { JsonParser, JsonVal, JT_ARR, JT_OBJ, JT_NUM } from '../hdc/Json';
import { jsonValueText } from '../hdc/ToolValidation';

class CatalogTool {
  name: string = '';
  description: string = '';
  schema: string = '{}';
  example: string = '';
  required: string = '';
}

/** A request template, never an execution plan. Values come from the actual schema. */
function sampleValue(schema: JsonVal, depth: number = 0): string {
  const preset: JsonVal | null = schema.get('default');
  if (preset !== null) { return jsonValueText(preset); }
  const choices: JsonVal | null = schema.get('enum');
  if (choices !== null && choices.type === JT_ARR && choices.arr.length > 0) { return jsonValueText(choices.arr[0]); }
  const type: string = schema.getStr('type');
  if (type === 'object') {
    if (depth >= 8) { return '{}'; }
    const properties: JsonVal | null = schema.get('properties');
    const required: JsonVal | null = schema.get('required');
    const fields: string[] = [];
    if (properties !== null && required !== null && required.type === JT_ARR) {
      for (const key of required.arr) {
        const child: JsonVal | null = properties.get(key.str);
        if (child !== null) { fields.push(jsonStr(key.str) + ':' + sampleValue(child, depth + 1)); }
      }
    }
    return '{' + fields.join(',') + '}';
  }
  if (type === 'array') {
    const items: JsonVal | null = schema.get('items');
    const minimum: JsonVal | null = schema.get('minItems');
    if (depth >= 8 || items === null || minimum === null || minimum.type !== JT_NUM || minimum.num < 1) { return '[]'; }
    const values: string[] = [];
    for (let i: number = 0; i < Math.min(8, minimum.num); i++) { values.push(sampleValue(items, depth + 1)); }
    return '[' + values.join(',') + ']';
  }
  if (type === 'boolean') { return 'false'; }
  if (type === 'integer' || type === 'number') {
    const minimum: JsonVal | null = schema.get('minimum');
    return minimum !== null && minimum.type === JT_NUM ? String(type === 'integer' ? Math.ceil(minimum.num) : minimum.num) : '0';
  }
  if (type === 'string') { return jsonStr('请填写'); }
  return 'null';
}

function formatJson(text: string): string { return JSON.stringify(JSON.parse(text) as Object, null, 2); }

/** Read-only catalog backed by the same definitions advertised to AI and MCP. */
@Component
export struct McpToolCatalog {
  server: McpServer | null = null;
  @State private tools: CatalogTool[] = [];
  @State private query: string = '';
  @State private selected: string = '';
  @State private feedback: string = '';

  aboutToAppear(): void { this.refresh(); }

  private refresh(): void {
    if (this.server === null) { this.feedback = '工具服务尚未就绪'; return; }
    try {
      const parser: JsonParser = new JsonParser();
      const definitions: JsonVal = parser.parse(this.server.toolsJsonForLlm());
      if (!parser.valid() || definitions.type !== JT_ARR) { throw new Error('工具目录格式无效'); }
      const entries: CatalogTool[] = [];
      for (const definition of definitions.arr) {
        const fn: JsonVal | null = definition.get('function');
        if (fn === null || fn.type !== JT_OBJ) { continue; }
        const parameters: JsonVal | null = fn.get('parameters');
        if (parameters === null || parameters.type !== JT_OBJ || fn.getStr('name').length === 0) { continue; }
        const entry: CatalogTool = new CatalogTool();
        entry.name = fn.getStr('name'); entry.description = fn.getStr('description');
        entry.schema = formatJson(jsonValueText(parameters));
        const required: JsonVal | null = parameters.get('required');
        entry.required = required !== null && required.type === JT_ARR ? required.arr.map((key: JsonVal): string => key.str).join('、') : '';
        entry.example = formatJson('{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":' +
          jsonStr(entry.name) + ',"arguments":' + sampleValue(parameters) + '}}');
        entries.push(entry);
      }
      this.tools = entries; this.feedback = '';
    } catch (error) { this.feedback = '读取工具目录失败：' + (error as Error).message; }
  }

  private visible(): CatalogTool[] {
    const query: string = this.query.trim().toLowerCase();
    return this.tools.filter((tool: CatalogTool): boolean => !query || tool.name.toLowerCase().includes(query) || tool.description.toLowerCase().includes(query));
  }

  private async copy(text: string, label: string): Promise<void> {
    try {
      await pasteboard.getSystemPasteboard().setData(pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text));
      this.feedback = '已复制' + label;
    } catch (error) { this.feedback = '复制失败：' + (error as Error).message; }
  }

  build() {
    Column({ space: 10 }) {
      Row() {
        Text('工具目录').fontSize(19).fontWeight(FontWeight.Bold).fontColor($r('app.color.v2_text')).layoutWeight(1)
        Text(this.visible().length + ' / ' + this.tools.length).fontSize(12).fontColor($r('app.color.v2_muted'))
      }.width('100%')
      TextInput({ text: this.query, placeholder: '搜索工具名称或用途' }).id('mcp-tool-search')
        .height(48).backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).placeholderColor($r('app.color.v2_muted'))
        .onChange((value: string): void => { this.query = value; })
      if (this.feedback.length > 0) { Text(this.feedback).fontSize(12).fontColor($r('app.color.v2_muted')).width('100%') }
      ForEach(this.visible(), (tool: CatalogTool) => {
        Column({ space: 9 }) {
          Row({ space: 8 }) {
            Text(tool.name).fontSize(14).fontFamily('monospace').fontWeight(FontWeight.Medium).fontColor($r('app.color.v2_text')).layoutWeight(1)
            Button(this.selected === tool.name ? '收起' : '参数').id('mcp-tool-expand-' + tool.name).height(48)
              .backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text'))
              .onClick((): void => { this.selected = this.selected === tool.name ? '' : tool.name; })
          }.width('100%')
          Text(tool.description).fontSize(13).lineHeight(20).fontColor($r('app.color.v2_muted')).width('100%')
          if (this.selected === tool.name) {
            Text(tool.required.length > 0 ? '必填：' + tool.required : '无必填参数').fontSize(12).fontColor($r('app.color.v2_accent')).width('100%')
            Text(tool.schema).fontSize(12).fontFamily('monospace').fontColor($r('app.color.v2_text')).copyOption(CopyOptions.LocalDevice)
              .padding(10).width('100%').borderRadius(10).backgroundColor($r('app.color.v2_bg'))
            Text('调用示例 · 复制后请按实际目标填写参数').fontSize(12).fontColor($r('app.color.v2_muted')).width('100%')
            Text(tool.example).fontSize(12).fontFamily('monospace').fontColor($r('app.color.v2_text')).copyOption(CopyOptions.LocalDevice)
              .padding(10).width('100%').borderRadius(10).backgroundColor($r('app.color.v2_bg'))
            Button('复制调用示例').id('mcp-tool-copy-' + tool.name).height(48)
              .backgroundColor($r('app.color.v2_accent')).fontColor($r('app.color.v2_accent_text'))
              .onClick((): void => { this.copy(tool.example, '调用示例'); })
          }
        }.id('mcp-tool-' + tool.name).width('100%').padding(14).borderRadius(14).backgroundColor($r('app.color.v2_surface'))
      }, (tool: CatalogTool): string => tool.name)
      if (this.visible().length === 0) { Text(this.tools.length === 0 ? '暂无可用工具' : '没有匹配的工具').fontSize(14).fontColor($r('app.color.v2_muted')).padding(20) }
    }.width('100%').alignItems(HorizontalAlign.Start)
  }
}
