import { JsonParser, JsonVal, JT_OBJ, JT_ARR, JT_STR, JT_NUM, JT_BOOL, JT_NULL } from '../hdc/Json';

export function parseScriptJson(text: string): JsonVal {
  JSON.parse(text);
  const parser: JsonParser = new JsonParser();
  const value: JsonVal = parser.parse(text);
  if (!parser.valid()) { throw new Error('SCRIPT_INVALID_JSON: JSON 格式无效'); }
  checkJsonValue(value, 0);
  return value;
}

function checkJsonValue(value: JsonVal, depth: number): void {
  if (depth > 32) { throw new Error('SCRIPT_INVALID_JSON: JSON 嵌套超过 32 层'); }
  if (value.type === JT_NUM && !Number.isFinite(value.num)) { throw new Error('SCRIPT_INVALID_JSON: 数值超出有限范围，请使用字符串'); }
  value.arr.forEach((child: JsonVal) => checkJsonValue(child, depth + 1));
  value.obj.forEach((child: JsonVal) => checkJsonValue(child, depth + 1));
}

export function scriptJson(value: JsonVal): string {
  if (value.type === JT_STR) { return JSON.stringify(value.str); }
  if (value.type === JT_NUM) { return JSON.stringify(value.num); }
  if (value.type === JT_BOOL) { return value.bool ? 'true' : 'false'; }
  if (value.type === JT_ARR) { return '[' + value.arr.map((v: JsonVal): string => scriptJson(v)).join(',') + ']'; }
  if (value.type === JT_OBJ) {
    const parts: string[] = [];
    value.obj.forEach((v: JsonVal, key: string) => { parts.push(JSON.stringify(key) + ':' + scriptJson(v)); });
    return '{' + parts.join(',') + '}';
  }
  return 'null';
}

/** Bounded, explicit JSON Schema subset. Unsupported keywords fail rather than being silently ignored. */
export class ScriptInputs {
  static validateSchema(text: string): string {
    if (text.length > 16000) { throw new Error('SCRIPT_SCHEMA_LIMIT: 参数定义超过 16000 字符'); }
    const schema: JsonVal = parseScriptJson(text);
    if (schema.getStr('type') !== 'object') { throw new Error('SCRIPT_SCHEMA: 参数定义根类型须为 object'); }
    ScriptInputs.schemaNode(schema, 0);
    return scriptJson(schema);
  }

  private static schemaNode(schema: JsonVal, depth: number): void {
    if (schema.type !== JT_OBJ || depth > 8) { throw new Error('SCRIPT_SCHEMA: 参数定义不是对象或层级超过 8'); }
    const type: string = schema.getStr('type');
    if (!['object', 'array', 'string', 'integer', 'number', 'boolean'].includes(type)) {
      throw new Error('SCRIPT_SCHEMA: 不支持参数类型 ' + type);
    }
    const allowed: string[] = ['type', 'title', 'description', 'properties', 'required', 'additionalProperties',
      'items', 'enum', 'default', 'minimum', 'maximum', 'minLength', 'maxLength', 'minItems', 'maxItems', 'format'];
    schema.obj.forEach((_value: JsonVal, key: string) => {
      if (!allowed.includes(key)) { throw new Error('SCRIPT_SCHEMA: 不支持参数定义 ' + key); }
    });
    const format: string = schema.getStr('format');
    if (format !== '' && (type !== 'string' || !['decimal', 'secret-reference'].includes(format))) {
      throw new Error('SCRIPT_SCHEMA: format 仅支持字符串 decimal / secret-reference');
    }
    ['minimum', 'maximum', 'minLength', 'maxLength', 'minItems', 'maxItems'].forEach((key: string) => {
      const value: JsonVal | null = schema.get(key);
      if (value !== null && (value.type !== JT_NUM || !Number.isFinite(value.num))) {
        throw new Error('SCRIPT_SCHEMA: ' + key + ' 必须为有限数字');
      }
      if (value !== null && key !== 'minimum' && key !== 'maximum' && (!Number.isInteger(value.num) || value.num < 0)) {
        throw new Error('SCRIPT_SCHEMA: ' + key + ' 必须为非负整数');
      }
      if (value !== null && ((key === 'minimum' || key === 'maximum') ? !['number', 'integer'].includes(type) :
        (key === 'minLength' || key === 'maxLength') ? type !== 'string' : type !== 'array')) {
        throw new Error('SCRIPT_SCHEMA: ' + key + ' 不适用于 ' + type);
      }
    });
    ['minimum', 'minLength', 'minItems'].forEach((key: string, index: number) => {
      const low: JsonVal | null = schema.get(key); const high: JsonVal | null = schema.get(['maximum', 'maxLength', 'maxItems'][index]);
      if (low !== null && high !== null && low.num > high.num) { throw new Error('SCRIPT_SCHEMA: 下限不能大于上限'); }
    });
    const properties: JsonVal | null = schema.get('properties');
    if (properties !== null) {
      if (type !== 'object' || properties.type !== JT_OBJ || properties.obj.size > 64) {
        throw new Error('SCRIPT_SCHEMA: properties 仅支持最多 64 项的对象');
      }
      properties.obj.forEach((child: JsonVal, key: string) => {
        if (key === '__proto__' || key === 'constructor' || key === 'prototype') { throw new Error('SCRIPT_SCHEMA: 参数名不允许'); }
        ScriptInputs.schemaNode(child, depth + 1);
      });
    }
    const required: JsonVal | null = schema.get('required');
    if (required !== null && (type !== 'object' || required.type !== JT_ARR || required.arr.some((v: JsonVal): boolean =>
      v.type !== JT_STR || properties === null || properties.get(v.str) === null))) {
      throw new Error('SCRIPT_SCHEMA: required 必须引用已定义的属性');
    }
    const additional: JsonVal | null = schema.get('additionalProperties');
    if (additional !== null && (type !== 'object' || additional.type !== JT_BOOL)) {
      throw new Error('SCRIPT_SCHEMA: additionalProperties 必须为布尔值');
    }
    const items: JsonVal | null = schema.get('items');
    if (type === 'array') {
      if (items === null) { throw new Error('SCRIPT_SCHEMA: 数组必须定义 items'); }
      ScriptInputs.schemaNode(items, depth + 1);
    } else if (items !== null) { throw new Error('SCRIPT_SCHEMA: items 仅可用于数组'); }
    const values: JsonVal | null = schema.get('enum');
    if (values !== null && (values.type !== JT_ARR || values.arr.length === 0 || values.arr.length > 100)) {
      throw new Error('SCRIPT_SCHEMA: enum 须有 1–100 个值');
    }
    const fallback: JsonVal | null = schema.get('default');
    if (fallback !== null) { ScriptInputs.valueNode(schema, fallback, '$default', depth); }
  }

  static validate(schemaText: string, inputsText: string = '{}'): string {
    if (inputsText.length > 32000) { throw new Error('SCRIPT_INPUT_LIMIT: 参数超过 32000 字符'); }
    const schema: JsonVal = parseScriptJson(ScriptInputs.validateSchema(schemaText));
    const value: JsonVal = parseScriptJson(inputsText);
    ScriptInputs.valueNode(schema, value, '$', 0);
    return scriptJson(value);
  }

  private static valueNode(schema: JsonVal, value: JsonVal, path: string, depth: number): void {
    if (depth > 8) { throw new Error('SCRIPT_INPUT: 参数层级超过 8'); }
    const type: string = schema.getStr('type');
    const good: boolean = type === 'object' ? value.type === JT_OBJ : type === 'array' ? value.type === JT_ARR :
      type === 'string' ? value.type === JT_STR : type === 'boolean' ? value.type === JT_BOOL :
      value.type === JT_NUM && Number.isFinite(value.num) && (type !== 'integer' || Number.isSafeInteger(value.num));
    if (!good) { throw new Error('SCRIPT_INPUT: ' + path + ' 应为 ' + type); }
    const values: JsonVal | null = schema.get('enum');
    if (values !== null && !values.arr.some((v: JsonVal): boolean => scriptJson(v) === scriptJson(value))) {
      throw new Error('SCRIPT_INPUT: ' + path + ' 不在枚举范围');
    }
    const minimum: JsonVal | null = schema.get('minimum'); const maximum: JsonVal | null = schema.get('maximum');
    if (value.type === JT_NUM && ((minimum !== null && value.num < minimum.num) || (maximum !== null && value.num > maximum.num))) {
      throw new Error('SCRIPT_INPUT: ' + path + ' 超出数值范围');
    }
    const length: number = value.type === JT_STR ? value.str.length : value.type === JT_ARR ? value.arr.length : 0;
    const min: JsonVal | null = schema.get(value.type === JT_STR ? 'minLength' : 'minItems');
    const max: JsonVal | null = schema.get(value.type === JT_STR ? 'maxLength' : 'maxItems');
    if ((value.type === JT_STR || value.type === JT_ARR) && ((min !== null && length < min.num) || (max !== null && length > max.num))) {
      throw new Error('SCRIPT_INPUT: ' + path + ' 长度超出范围');
    }
    if (value.type === JT_STR && schema.getStr('format') === 'decimal' && !/^-?(0|[1-9][0-9]*)(\.[0-9]+)?$/.test(value.str)) {
      throw new Error('SCRIPT_INPUT: ' + path + ' 应为十进制字符串，如 "406.31"');
    }
    if (value.type === JT_STR && schema.getStr('format') === 'secret-reference' && !/^secret:\/\/[A-Za-z0-9_-]{1,128}$/.test(value.str)) {
      throw new Error('SCRIPT_INPUT: ' + path + ' 只接受 secret:// 引用，不能保存密钥');
    }
    if (value.type === JT_OBJ) {
      const properties: JsonVal | null = schema.get('properties');
      const required: JsonVal | null = schema.get('required');
      if (properties !== null) {
        properties.obj.forEach((child: JsonVal, key: string) => {
          let input: JsonVal | null = value.get(key);
          if (input === null) {
            const fallback: JsonVal | null = child.get('default');
            if (fallback !== null) { input = parseScriptJson(scriptJson(fallback)); value.obj.set(key, input); }
          }
          if (input !== null) { ScriptInputs.valueNode(child, input, path + '.' + key, depth + 1); }
          else if (required !== null && required.arr.some((v: JsonVal): boolean => v.str === key)) {
            throw new Error('SCRIPT_INPUT: 缺少必填参数 ' + path + '.' + key);
          }
        });
      }
      const extra: JsonVal | null = schema.get('additionalProperties');
      value.obj.forEach((_child: JsonVal, key: string) => {
        if ((properties === null || properties.get(key) === null) && (extra === null || !extra.bool)) {
          throw new Error('SCRIPT_INPUT: 未定义参数 ' + path + '.' + key);
        }
      });
    }
    if (value.type === JT_ARR) {
      const items: JsonVal | null = schema.get('items');
      if (items !== null) { value.arr.forEach((child: JsonVal, i: number) => ScriptInputs.valueNode(items, child, path + '[' + i + ']', depth + 1)); }
    }
  }
}
