/**
 * 极简 JSON 解析器（ArkTS 友好，避免 any/Record 互操作问题）。
 */

export const JT_NULL: number = 0;
export const JT_BOOL: number = 1;
export const JT_NUM: number = 2;
export const JT_STR: number = 3;
export const JT_ARR: number = 4;
export const JT_OBJ: number = 5;

export class JsonVal {
  type: number = JT_NULL;
  bool: boolean = false;
  num: number = 0;
  str: string = '';
  arr: JsonVal[] = [];
  obj: Map<string, JsonVal> = new Map<string, JsonVal>();

  get(key: string): JsonVal | null {
    const v: JsonVal | undefined = this.obj.get(key);
    return v === undefined ? null : v;
  }

  getStr(key: string): string {
    const v: JsonVal | null = this.get(key);
    return v !== null && v.type === JT_STR ? v.str : '';
  }

}

export class JsonParser {
  private s: string = '';
  private i: number = 0;
  private ok: boolean = true;

  parse(text: string): JsonVal {
    this.s = text;
    this.i = 0;
    this.ok = true;
    const v: JsonVal = this.value();
    return v;
  }

  valid(): boolean {
    return this.ok;
  }

  private ws(): void {
    while (this.i < this.s.length) {
      const c: string = this.s[this.i];
      if (c === ' ' || c === '\n' || c === '\r' || c === '\t') {
        this.i++;
      } else {
        break;
      }
    }
  }

  private value(): JsonVal {
    this.ws();
    const v: JsonVal = new JsonVal();
    if (this.i >= this.s.length) {
      this.ok = false;
      return v;
    }
    const c: string = this.s[this.i];
    if (c === '{') {
      return this.object();
    }
    if (c === '[') {
      return this.array();
    }
    if (c === '"') {
      v.type = JT_STR;
      v.str = this.string();
      return v;
    }
    if (c === 't' && this.s.startsWith('true', this.i)) {
      v.type = JT_BOOL;
      v.bool = true;
      this.i += 4;
      return v;
    }
    if (c === 'f' && this.s.startsWith('false', this.i)) {
      v.type = JT_BOOL;
      v.bool = false;
      this.i += 5;
      return v;
    }
    if (c === 'n' && this.s.startsWith('null', this.i)) {
      v.type = JT_NULL;
      this.i += 4;
      return v;
    }
    // number
    const start: number = this.i;
    if (this.s[this.i] === '-' || this.s[this.i] === '+') {
      this.i++;
    }
    while (this.i < this.s.length) {
      const ch: string = this.s[this.i];
      if ((ch >= '0' && ch <= '9') || ch === '.' || ch === 'e' || ch === 'E' || ch === '-' || ch === '+') {
        this.i++;
      } else {
        break;
      }
    }
    if (this.i === start) {
      this.ok = false;
      return v;
    }
    v.type = JT_NUM;
    v.num = parseFloat(this.s.substring(start, this.i));
    return v;
  }

  private string(): string {
    // 调用时 s[i] === '"'
    this.i++;
    let out: string = '';
    while (this.i < this.s.length) {
      const c: string = this.s[this.i++];
      if (c === '"') {
        return out;
      }
      if (c === '\\') {
        const e: string = this.i < this.s.length ? this.s[this.i++] : '';
        if (e === 'n') {
          out += '\n';
        } else if (e === 't') {
          out += '\t';
        } else if (e === 'r') {
          out += '\r';
        } else if (e === 'b') {
          out += '\b';
        } else if (e === 'f') {
          out += '\f';
        } else if (e === 'u') {
          const hex: string = this.s.substring(this.i, this.i + 4);
          out += String.fromCharCode(parseInt(hex, 16));
          this.i += 4;
        } else {
          out += e;
        }
      } else {
        out += c;
      }
    }
    this.ok = false;
    return out;
  }

  private array(): JsonVal {
    const v: JsonVal = new JsonVal();
    v.type = JT_ARR;
    this.i++; // '['
    this.ws();
    if (this.s[this.i] === ']') {
      this.i++;
      return v;
    }
    for (;;) {
      const item: JsonVal = this.value();
      v.arr.push(item);
      if (!this.ok) {
        return v;
      }
      this.ws();
      const c: string = this.s[this.i];
      if (c === ',') {
        this.i++;
        continue;
      }
      if (c === ']') {
        this.i++;
        return v;
      }
      this.ok = false;
      return v;
    }
  }

  private object(): JsonVal {
    const v: JsonVal = new JsonVal();
    v.type = JT_OBJ;
    this.i++; // '{'
    this.ws();
    if (this.s[this.i] === '}') {
      this.i++;
      return v;
    }
    for (;;) {
      this.ws();
      if (this.s[this.i] !== '"') {
        this.ok = false;
        return v;
      }
      const key: string = this.string();
      this.ws();
      if (this.s[this.i] !== ':') {
        this.ok = false;
        return v;
      }
      this.i++;
      const val: JsonVal = this.value();
      v.obj.set(key, val);
      if (!this.ok) {
        return v;
      }
      this.ws();
      const c: string = this.s[this.i];
      if (c === ',') {
        this.i++;
        continue;
      }
      if (c === '}') {
        this.i++;
        return v;
      }
      this.ok = false;
      return v;
    }
  }
}

/** 解析 "[x1,y1][x2,y2]" */
export function parseBounds(b: string, out: number[]): boolean {
  // out 长度 4
  const m: RegExpMatchArray | null = b.match(/\[(-?\d+),(-?\d+)\]\[(-?\d+),(-?\d+)\]/);
  if (m === null) {
    return false;
  }
  out[0] = parseInt(m[1]);
  out[1] = parseInt(m[2]);
  out[2] = parseInt(m[3]);
  out[3] = parseInt(m[4]);
  return true;
}

export function jsonValueText(value: JsonVal): string {
  if (value.type === JT_OBJ) {
    const parts: string[] = [];
    for (const entry of value.obj.entries()) { parts.push(JSON.stringify(entry[0]) + ':' + jsonValueText(entry[1])); }
    return '{' + parts.join(',') + '}';
  }
  if (value.type === JT_ARR) { return '[' + value.arr.map((item: JsonVal): string => jsonValueText(item)).join(',') + ']'; }
  if (value.type === JT_STR) { return JSON.stringify(value.str); }
  if (value.type === JT_NUM) { return JSON.stringify(value.num); }
  if (value.type === JT_BOOL) { return value.bool ? 'true' : 'false'; }
  return 'null';
}
