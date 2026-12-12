/**
 * hdcd 鉴权所需：RSA-3072 密钥对（本地持久化）、X.509 PEM 公钥导出、RSA-PSS/SHA-512 签名。
 * 对应 hdc host 侧 auth.cpp：GenerateKeyPair / GetPublicKeyinfo / RsaSignAndBase64。
 */
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { util } from '@kit.ArkTS';
import { fileIo as fs } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';

const KEY_ALG: string = 'RSA3072';
// cryptoFramework 要求 PSS 显式指定 MGF1 摘要（"Use pss padding, but mgf1md is NULL"），
// 不同系统版本算法串格式可能不同，按候选顺序尝试并缓存第一个成功的
const SIGN_ALG_CANDIDATES: string[] = [
  'RSA3072|PSS|SHA512|MGF1|SHA512',
  'RSA3072|PSS|SHA512|MGF1_SHA512',
  'RSA3072|PSS|SHA512|SHA512',
  'RSA3072|PSS|SHA512'
];
const PUB_FILE: string = '/hdckey.pub.b64';
const PRI_FILE: string = '/hdckey.b64';

export class HdcAuth {
  private static keyPair: cryptoFramework.KeyPair | null = null;
  private static workedSignAlg: string = '';

  static hasKey(): boolean {
    return HdcAuth.keyPair !== null;
  }

  /** 读取本地密钥，没有则生成一对新密钥 */
  static async ensureKeyPair(ctx: common.Context, allowGenerate: boolean = true): Promise<cryptoFramework.KeyPair> {
    // A headless process may outlive a foreground key reset. Re-read the files
    // for every background connection instead of reusing a stale process cache.
    if (allowGenerate && HdcAuth.keyPair !== null) {
      return HdcAuth.keyPair;
    }
    const pubPath: string = ctx.filesDir + PUB_FILE;
    const priPath: string = ctx.filesDir + PRI_FILE;
    const generator: cryptoFramework.AsyKeyGenerator = cryptoFramework.createAsyKeyGenerator(KEY_ALG);
    if (fs.accessSync(pubPath) && fs.accessSync(priPath)) {
      try {
        const b64: util.Base64Helper = new util.Base64Helper();
        const pubBlob: cryptoFramework.DataBlob = { data: b64.decodeSync(readTextFile(pubPath).trim()) };
        const priBlob: cryptoFramework.DataBlob = { data: b64.decodeSync(readTextFile(priPath).trim()) };
        HdcAuth.keyPair = await generator.convertKey(pubBlob, priBlob);
        return HdcAuth.keyPair;
      } catch (e) {
        if (!allowGenerate) { throw new Error('已有调试密钥不可读取，后台任务不会重置密钥'); }
        // 保留既有前台行为；后台任务不能自动重置授权。
      }
    }
    if (!allowGenerate) { throw new Error('未找到完整的调试密钥，请先在前台连接并授权'); }
    const kp: cryptoFramework.KeyPair = await generator.generateKeyPair();
    const b64: util.Base64Helper = new util.Base64Helper();
    writeTextFile(pubPath, b64.encodeToStringSync(kp.pubKey.getEncoded().data));
    writeTextFile(priPath, b64.encodeToStringSync(kp.priKey.getEncoded().data));
    HdcAuth.keyPair = kp;
    return kp;
  }

  /** 删除本地密钥（下次连接会重新生成，手机需重新允许调试） */
  static resetKey(ctx: common.Context): void {
    HdcAuth.keyPair = null;
    const pubPath: string = ctx.filesDir + PUB_FILE;
    const priPath: string = ctx.filesDir + PRI_FILE;
    if (fs.accessSync(pubPath)) {
      fs.unlinkSync(pubPath);
    }
    if (fs.accessSync(priPath)) {
      fs.unlinkSync(priPath);
    }
  }

  /** 等价于 OpenSSL PEM_write_PUBKEY：64 字符一行，RSA3072 公钥恰好 625 字节 */
  static publicPem(kp: cryptoFramework.KeyPair): string {
    const b64: string = new util.Base64Helper().encodeToStringSync(kp.pubKey.getEncoded().data);
    let body: string = '';
    for (let i: number = 0; i < b64.length; i += 64) {
      body += b64.substring(i, Math.min(i + 64, b64.length)) + '\n';
    }
    return '-----BEGIN PUBLIC KEY-----\n' + body + '-----END PUBLIC KEY-----\n';
  }

  /** RSA-PSS (salt=64) + SHA-512 签名，返回 base64 */
  static async signPSS(kp: cryptoFramework.KeyPair, data: Uint8Array): Promise<string> {
    const input: cryptoFramework.DataBlob = { data: data };
    let lastErr: string = '';
    const algs: string[] = HdcAuth.workedSignAlg.length > 0 ? [HdcAuth.workedSignAlg] : SIGN_ALG_CANDIDATES;
    for (const alg of algs) {
      try {
        const signer: cryptoFramework.Sign = cryptoFramework.createSign(alg);
        await signer.init(kp.priKey);
        try {
          signer.setSignSpec(cryptoFramework.SignSpecItem.PSS_SALT_LEN_NUM, 64);
        } catch (e) {
          // 个别版本不支持设置 salt 长度，使用默认值
        }
        const out: cryptoFramework.DataBlob = await signer.sign(input);
        HdcAuth.workedSignAlg = alg;
        return new util.Base64Helper().encodeToStringSync(out.data);
      } catch (e) {
        lastErr = alg + ' => ' + JSON.stringify(e);
      }
    }
    throw new Error('RSA-PSS 签名失败: ' + lastErr);
  }

  /** 公钥 SHA-256 指纹（hex），用于界面展示 */
  static fingerprint(kp: cryptoFramework.KeyPair): string {
    const der: Uint8Array = kp.pubKey.getEncoded().data;
    return sha256Hex(der);
  }
}

function readTextFile(path: string): string {
  return fs.readTextSync(path);
}

function writeTextFile(path: string, text: string): void {
  const file: fs.File = fs.openSync(path, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
  fs.writeSync(file.fd, text);
  fs.closeSync(file);
}

function sha256Hex(data: Uint8Array): string {
  // 纯 ArkTS SHA-256 实现（仅用于展示指纹）
  const k: number[] = [
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2
  ];
  const msg: Uint8Array = new Uint8Array(((data.length + 9 + 63) >> 6) << 6);
  msg.set(data, 0);
  msg[data.length] = 0x80;
  const bitLen: number = data.length * 8;
  const dv: DataView = new DataView(msg.buffer);
  dv.setUint32(msg.length - 4, bitLen >>> 0, false);
  dv.setUint32(msg.length - 8, Math.floor(bitLen / 0x100000000), false);
  const h: number[] = [
    0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19
  ];
  const w: number[] = new Array<number>(64);
  for (let off: number = 0; off < msg.length; off += 64) {
    for (let i: number = 0; i < 16; i++) {
      w[i] = dv.getUint32(off + i * 4, false);
    }
    for (let i: number = 16; i < 64; i++) {
      const s0: number = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >>> 3);
      const s1: number = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >>> 10);
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) >>> 0;
    }
    let a: number = h[0];
    let b: number = h[1];
    let c: number = h[2];
    let d: number = h[3];
    let e: number = h[4];
    let f: number = h[5];
    let g: number = h[6];
    let hh: number = h[7];
    for (let i: number = 0; i < 64; i++) {
      const S1: number = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25);
      const ch: number = (e & f) ^ (~e & g);
      const t1: number = (hh + S1 + ch + k[i] + w[i]) >>> 0;
      const S0: number = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22);
      const maj: number = (a & b) ^ (a & c) ^ (b & c);
      const t2: number = (S0 + maj) >>> 0;
      hh = g;
      g = f;
      f = e;
      e = (d + t1) >>> 0;
      d = c;
      c = b;
      b = a;
      a = (t1 + t2) >>> 0;
    }
    h[0] = (h[0] + a) >>> 0;
    h[1] = (h[1] + b) >>> 0;
    h[2] = (h[2] + c) >>> 0;
    h[3] = (h[3] + d) >>> 0;
    h[4] = (h[4] + e) >>> 0;
    h[5] = (h[5] + f) >>> 0;
    h[6] = (h[6] + g) >>> 0;
    h[7] = (h[7] + hh) >>> 0;
  }
  let out: string = '';
  for (const v of h) {
    out += v.toString(16).padStart(8, '0');
  }
  return out;
}

function rotr(x: number, n: number): number {
  return ((x >>> n) | (x << (32 - n))) >>> 0;
}
