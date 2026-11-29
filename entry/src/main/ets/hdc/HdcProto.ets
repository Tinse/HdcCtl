/**
 * hdc 线协议工具：字节缓冲、protobuf 编解码、TLV、帧封装。
 * 协议来源：openharmony/developtools_hdc (src/common/channel.h, session.h, serial_struct.h, define.h)
 */
import { util } from '@kit.ArkTS';

const GROW: number = 4096;

/** 可增长的字节缓冲 */
export class ByteBuf {
  private data: Uint8Array = new Uint8Array(GROW);
  private length: number = 0;

  getLength(): number {
    return this.length;
  }

  push(bytes: Uint8Array): void {
    if (bytes.length === 0) {
      return;
    }
    this.ensure(this.length + bytes.length);
    this.data.set(bytes, this.length);
    this.length += bytes.length;
  }

  private ensure(need: number): void {
    if (need <= this.data.length) {
      return;
    }
    let cap: number = this.data.length;
    while (cap < need) {
      cap *= 2;
    }
    const nd: Uint8Array = new Uint8Array(cap);
    nd.set(this.data.subarray(0, this.length), 0);
    this.data = nd;
  }

  readU8(off: number): number {
    return this.data[off];
  }

  readU16BE(off: number): number {
    return this.data[off] * 256 + this.data[off + 1];
  }

  readU32BE(off: number): number {
    return ((this.data[off] * 256 + this.data[off + 1]) * 256 + this.data[off + 2]) * 256 + this.data[off + 3];
  }

  /** 拷贝切片 */
  bytes(start: number, end: number): Uint8Array {
    return this.data.slice(start, end);
  }

  consume(n: number): void {
    if (n <= 0) {
      return;
    }
    const rest: number = this.length - n;
    if (rest > 0) {
      this.data.copyWithin(0, n, this.length);
    }
    this.length = rest > 0 ? rest : 0;
  }

  clear(): void {
    this.length = 0;
  }
}

export function utf8Encode(s: string): Uint8Array {
  // ArkTS TextEncoder.encodeInto 对空串返回 undefined，需要兜底
  if (s.length === 0) {
    return new Uint8Array(0);
  }
  const r: Uint8Array = new util.TextEncoder().encodeInto(s);
  return r === undefined ? new Uint8Array(0) : r;
}

export function utf8Decode(u: Uint8Array): string {
  return util.TextDecoder.create('utf-8', { fatal: false }).decodeWithStream(u);
}

export function concat(a: Uint8Array, b: Uint8Array): Uint8Array {
  const r: Uint8Array = new Uint8Array(a.length + b.length);
  r.set(a, 0);
  r.set(b, a.length);
  return r;
}

export function concatAll(parts: Uint8Array[]): Uint8Array {
  let total: number = 0;
  for (const p of parts) {
    total += p.length;
  }
  const r: Uint8Array = new Uint8Array(total);
  let off: number = 0;
  for (const p of parts) {
    r.set(p, off);
    off += p.length;
  }
  return r;
}

// ---------------- protobuf ----------------

export function pbVarint(v: number): Uint8Array {
  const out: number[] = [];
  let n: number = v >>> 0;
  while (n > 0x7f) {
    out.push((n & 0x7f) | 0x80);
    n = n >>> 7;
  }
  out.push(n);
  return Uint8Array.from(out);
}

class VarintResult {
  ok: boolean = false;
  value: number = 0;
  next: number = 0;
}

function readVarint(d: Uint8Array, start: number): VarintResult {
  const r: VarintResult = new VarintResult();
  let shift: number = 0;
  let val: number = 0;
  let i: number = start;
  while (i < d.length && shift < 64) {
    const b: number = d[i++];
    val += (b & 0x7f) * Math.pow(2, shift);
    if ((b & 0x80) === 0) {
      r.ok = true;
      r.value = val;
      r.next = i;
      return r;
    }
    shift += 7;
  }
  return r;
}

export function pbVarintField(field: number, value: number): Uint8Array {
  return concat(pbVarint(field * 8), pbVarint(value));
}

export function pbBytesField(field: number, value: Uint8Array): Uint8Array {
  const v: Uint8Array = value === undefined || value === null ? new Uint8Array(0) : value;
  return concatAll([pbVarint(field * 8 + 2), pbVarint(v.length), v]);
}

/** protobuf 字段值：要么是 varint 数字，要么是 length-delimited 字节 */
export class PbValue {
  isNum: boolean = false;
  num: number = 0;
  bytes: Uint8Array = new Uint8Array(0);
}

export function pbParse(data: Uint8Array): Map<number, PbValue> {
  const m: Map<number, PbValue> = new Map<number, PbValue>();
  let i: number = 0;
  while (i < data.length) {
    const tag: VarintResult = readVarint(data, i);
    if (!tag.ok) {
      break;
    }
    i = tag.next;
    const field: number = Math.floor(tag.value / 8);
    const wire: number = tag.value % 8;
    if (wire === 0) {
      const v: VarintResult = readVarint(data, i);
      if (!v.ok) {
        break;
      }
      i = v.next;
      const pv: PbValue = new PbValue();
      pv.isNum = true;
      pv.num = v.value;
      m.set(field, pv);
    } else if (wire === 2) {
      const l: VarintResult = readVarint(data, i);
      if (!l.ok) {
        break;
      }
      i = l.next;
      const end: number = i + l.value;
      if (end > data.length) {
        break;
      }
      const pv: PbValue = new PbValue();
      pv.bytes = data.slice(i, end);
      m.set(field, pv);
      i = end;
    } else if (wire === 5) {
      i += 4;
    } else if (wire === 1) {
      i += 8;
    } else {
      break;
    }
  }
  return m;
}

// ---------------- TLV (tag 右补空格到16字节, 长度右补空格到16字节, 再接值) ----------------

export function tlvAppend(tlv: string, tag: string, val: string): string {
  return tlv + tag.padEnd(16, ' ') + String(val.length).padEnd(16, ' ') + val;
}

export function tlvToMap(buf: string): Map<string, string> {
  const m: Map<string, string> = new Map<string, string>();
  let i: number = 0;
  while (i + 32 <= buf.length) {
    const tag: string = buf.substring(i, i + 16).trim();
    i += 16;
    const lenStr: string = buf.substring(i, i + 16).trim();
    i += 16;
    const len: number = parseInt(lenStr);
    if (isNaN(len)) {
      break;
    }
    m.set(tag, buf.substring(i, i + len));
    i += len;
  }
  return m;
}

// ---------------- hdc 会话握手 (SessionHandShake protobuf) ----------------

export const AUTH_NONE: number = 0;
export const AUTH_TOKEN: number = 1;
export const AUTH_SIGNATURE: number = 2;
export const AUTH_PUBLICKEY: number = 3;
export const AUTH_OK: number = 4;
export const AUTH_FAIL: number = 5;

export class SessionHandshake {
  banner: string = 'OHOS HDC';
  authType: number = 0;
  sessionId: number = 0;
  connectKey: string = '';
  buf: Uint8Array = new Uint8Array(0);
  version: string = '';

  encode(): Uint8Array {
    return concatAll([
      pbBytesField(1, utf8Encode(this.banner)),
      pbVarintField(2, this.authType),
      pbVarintField(3, this.sessionId),
      pbBytesField(4, utf8Encode(this.connectKey)),
      pbBytesField(5, this.buf),
      pbBytesField(6, utf8Encode(this.version))
    ]);
  }

  static decode(data: Uint8Array): SessionHandshake {
    const m: Map<number, PbValue> = pbParse(data);
    const h: SessionHandshake = new SessionHandshake();
    const f1: PbValue | undefined = m.get(1);
    if (f1 !== undefined) {
      h.banner = utf8Decode(f1.bytes);
    }
    const f2: PbValue | undefined = m.get(2);
    if (f2 !== undefined) {
      h.authType = f2.num;
    }
    const f3: PbValue | undefined = m.get(3);
    if (f3 !== undefined) {
      h.sessionId = f3.num;
    }
    const f4: PbValue | undefined = m.get(4);
    if (f4 !== undefined) {
      h.connectKey = utf8Decode(f4.bytes);
    }
    const f5: PbValue | undefined = m.get(5);
    if (f5 !== undefined) {
      h.buf = f5.bytes;
    }
    const f6: PbValue | undefined = m.get(6);
    if (f6 !== undefined) {
      h.version = utf8Decode(f6.bytes);
    }
    return h;
  }
}

// ---------------- 帧封装 (PayloadHead + PayloadProtect) ----------------

export const CMD_KERNEL_HANDSHAKE: number = 1;
export const CMD_KERNEL_CHANNEL_CLOSE: number = 2;
export const CMD_KERNEL_ECHO: number = 9;
export const CMD_KERNEL_ECHO_RAW: number = 10;
export const CMD_UNITY_EXECUTE: number = 1001;
export const CMD_HEARTBEAT_MSG: number = 5000;

export const HDC_VERSION: string = 'Ver: 3.2.0f';
export const HDC_BANNER: string = 'OHOS HDC';

export class HdcFrame {
  channelId: number = 0;
  command: number = 0;
  payload: Uint8Array = new Uint8Array(0);
}

/**
 * 108 字节通道握手包：banner[12] | channelId(u32 BE)|connectKey[32] | version[64]
 * 客户端回写时原样带回 banner（含特性标记），connectKey 填连接串，version 填本端版本。
 */
export function buildChannelHandshake(banner: Uint8Array, channelId: number, connectKey: string,
  version: string): Uint8Array {
  const b: Uint8Array = new Uint8Array(108);
  b.set(banner.subarray(0, 12), 0);
  b[12] = (channelId >>> 24) & 0xff;
  b[13] = (channelId >>> 16) & 0xff;
  b[14] = (channelId >>> 8) & 0xff;
  b[15] = channelId & 0xff;
  const key: Uint8Array = utf8Encode(connectKey);
  b.set(key.subarray(0, Math.min(32, key.length)), 16);
  const v: Uint8Array = utf8Encode(version);
  const n: number = Math.min(64, v.length);
  b.set(v.subarray(0, n), 44);
  return b;
}

export function buildFrame(channelId: number, command: number, payload: Uint8Array): Uint8Array {
  const protect: Uint8Array = concatAll([
    pbVarintField(1, channelId),
    pbVarintField(2, command),
    pbVarintField(3, 0),
    pbVarintField(4, 0x09)
  ]);
  const head: Uint8Array = new Uint8Array(11);
  head[0] = 0x48; // 'H'
  head[1] = 0x57; // 'W'
  head[2] = 0;
  head[3] = 0;
  head[4] = 0x01; // VER_PROTOCOL
  head[5] = (protect.length >> 8) & 0xff;
  head[6] = protect.length & 0xff;
  const ds: number = payload.length;
  head[7] = (ds >>> 24) & 0xff;
  head[8] = (ds >>> 16) & 0xff;
  head[9] = (ds >>> 8) & 0xff;
  head[10] = ds & 0xff;
  return concatAll([head, protect, payload]);
}

/**
 * 尝试从缓冲区解析一帧完整数据；不完整返回 null（不消费），完整则消费并返回帧。
 */
export function tryParseFrame(rx: ByteBuf): HdcFrame | null {
  if (rx.getLength() < 11) {
    return null;
  }
  if (rx.readU8(0) !== 0x48 || rx.readU8(1) !== 0x57) {
    // 帧头不对，丢弃一个字节重新同步
    rx.consume(1);
    return null;
  }
  const headSize: number = rx.readU16BE(5);
  const dataSize: number = rx.readU32BE(7);
  const total: number = 11 + headSize + dataSize;
  if (rx.getLength() < total) {
    return null;
  }
  const protect: Uint8Array = rx.bytes(11, 11 + headSize);
  const payload: Uint8Array = rx.bytes(11 + headSize, total);
  rx.consume(total);
  const m: Map<number, PbValue> = pbParse(protect);
  const f: HdcFrame = new HdcFrame();
  const c: PbValue | undefined = m.get(1);
  if (c !== undefined) {
    f.channelId = c.num;
  }
  const cmd: PbValue | undefined = m.get(2);
  if (cmd !== undefined) {
    f.command = cmd.num;
  }
  f.payload = payload;
  return f;
}

export function toHex(u: Uint8Array, max: number = 64): string {
  const n: number = Math.min(u.length, max);
  let s: string = '';
  for (let i: number = 0; i < n; i++) {
    const h: string = u[i].toString(16);
    s += (h.length < 2 ? '0' : '') + h + ' ';
  }
  return s.trim();
}
