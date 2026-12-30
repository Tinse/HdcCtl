import { JsonVal, JsonParser, JT_ARR, JT_OBJ, JT_NUM, JT_STR, JT_BOOL } from './Json';

// Only the static registry supplies schemas. Never retain request arguments.
const schemaCache: Map<string, JsonVal> = new Map<string, JsonVal>();

export function validateToolArguments(schemaText: string, args: JsonVal | null): void {
  let schema: JsonVal | undefined = schemaCache.get(schemaText);
  if (schema === undefined) {
    schema = new JsonParser().parse(schemaText);
    if (schemaCache.size < 128) { schemaCache.set(schemaText, schema); }
  }
  const value: JsonVal = args === null ? new JsonParser().parse('{}') : args;
  validate(schema, value, 'arguments');
}

function validate(schema: JsonVal, value: JsonVal, path: string): void {
  const type: string = schema.getStr('type');
  if ((type === 'object' && value.type !== JT_OBJ) || (type === 'array' && value.type !== JT_ARR) ||
    (type === 'string' && value.type !== JT_STR) || (type === 'boolean' && value.type !== JT_BOOL) ||
    ((type === 'integer' || type === 'number') && (value.type !== JT_NUM || !Number.isFinite(value.num)))) {
    throw new Error('INVALID_ARGUMENT: ' + path + ' 必须为 ' + type);
  }
  if (type === 'integer' && !Number.isSafeInteger(value.num)) { throw new Error('INVALID_ARGUMENT: ' + path + ' 必须为安全整数'); }
  if (type === 'string') {
    const minLength: JsonVal | null = schema.get('minLength'); const maxLength: JsonVal | null = schema.get('maxLength');
    if ((minLength !== null && value.str.length < minLength.num) || (maxLength !== null && value.str.length > maxLength.num)) {
      throw new Error('INVALID_ARGUMENT: ' + path + ' 长度超出范围');
    }
  }
  if (type === 'array') {
    const minItems: JsonVal | null = schema.get('minItems'); const maxItems: JsonVal | null = schema.get('maxItems');
    if ((minItems !== null && value.arr.length < minItems.num) || (maxItems !== null && value.arr.length > maxItems.num)) {
      throw new Error('INVALID_ARGUMENT: ' + path + ' 数量超出范围');
    }
    const items: JsonVal | null = schema.get('items');
    if (items !== null) { for (let index: number = 0; index < value.arr.length; index++) { validate(items, value.arr[index], path + '[' + index + ']'); } }
  }
  const min: JsonVal | null = schema.get('minimum');
  const max: JsonVal | null = schema.get('maximum');
  if ((min !== null && value.num < min.num) || (max !== null && value.num > max.num)) { throw new Error('INVALID_ARGUMENT: ' + path + ' 超出范围'); }
  const choices: JsonVal | null = schema.get('enum');
  if (choices !== null && !choices.arr.some((item: JsonVal): boolean => item.type === value.type && (value.type === JT_STR ? item.str === value.str : item.num === value.num))) {
    throw new Error('INVALID_ARGUMENT: ' + path + ' 取值无效');
  }
  if (type !== 'object') { return; }
  const required: JsonVal | null = schema.get('required');
  if (required !== null) {
    for (const key of required.arr) { if (value.get(key.str) === null) { throw new Error('INVALID_ARGUMENT: 缺少 ' + path + '.' + key.str); } }
  }
  const properties: JsonVal | null = schema.get('properties');
  const additional: JsonVal | null = schema.get('additionalProperties');
  for (const entry of value.obj.entries()) {
    const child: JsonVal | null = properties === null ? null : properties.get(entry[0]);
    if (child === null) {
      if (additional !== null && !additional.bool) { throw new Error('INVALID_ARGUMENT: 未知参数 ' + path + '.' + entry[0]); }
    } else { validate(child, entry[1], path + '.' + entry[0]); }
  }
}
