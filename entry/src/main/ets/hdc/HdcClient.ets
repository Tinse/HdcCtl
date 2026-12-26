/**
 * 纯 ArkTS 实现的 hdc 客户端（host 侧角色），通过 TCP 连接本机 hdcd（无线调试端口）。
 *
 * 流程（对应 developtools_hdc: src/common/session.cpp WorkThreadStartSession/WorkThreadInitSession，
 * src/daemon/daemon.cpp DaemonSessionHandshake/HandDaemonAuth*）：
 *   TCP 直连 hdcd 时没有 108 字节 ChannelHandShake（那只是 PC 本机 hdc client↔server 之间用的），
 *   连接建立后由客户端立刻先发会话握手：
 *   1. 发 CMD_KERNEL_HANDSHAKE(1) channelId=0，SessionHandShake{banner, authType=AUTH_NONE, sessionId,
 *      connectKey, buf=TLV(authtype=1), version}
 *   2. 守护进程回 AUTH_PUBLICKEY → 发 hostname\f PEM公钥（未知主机时手机弹“允许调试”）
 *   3. 守护进程回 AUTH_SIGNATURE → buf=token，用 RSA3072-PSS-SHA512 签名后 base64 回传
 *   4. 守护进程回 AUTH_OK → 可执行命令
 *   5. 命令：CMD_UNITY_EXECUTE(1001) payload="cmd\n"，输出经 CMD_KERNEL_ECHO_RAW(10) 回传，
 *      结束时守护进程发 CMD_KERNEL_CHANNEL_CLOSE(2)
 */
import { socket } from '@kit.NetworkKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { common } from '@kit.AbilityKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import {
  ByteBuf,
  HdcFrame,
  SessionHandshake,
  buildFrame,
  concatAll,
  tryParseFrame,
  toHex,
  tlvAppend,
  tlvToMap,
  utf8Decode,
  utf8Encode
} from './HdcProto';
import {
  AUTH_FAIL,
  AUTH_NONE,
  AUTH_OK,
  AUTH_PUBLICKEY,
  AUTH_SIGNATURE,
  CMD_HEARTBEAT_MSG,
  CMD_KERNEL_CHANNEL_CLOSE,
  CMD_KERNEL_ECHO,
  CMD_KERNEL_ECHO_RAW,
  CMD_KERNEL_HANDSHAKE,
  CMD_UNITY_EXECUTE,
  HDC_VERSION
} from './HdcProto';
import { HdcAuth } from './HdcAuth';

export enum HdcState {
  Idle = 0,
  Connecting = 1,
  Handshaking = 2,
  Authenticating = 3,
  Ready = 4,
  Error = 5
}

export class PendingCommand {
  guard: (() => void) | null = null;
  sentAudit: ((channelId: number) => Promise<void>) | null = null;
  connectionGeneration: number = 0;
  sendReady: boolean = false;
  channelClosed: boolean = false;
  settled: boolean = false;
  command: number = CMD_UNITY_EXECUTE;
  channelId: number = 0;
  payload: Uint8Array = new Uint8Array(0);
  chunks: Uint8Array[] = [];
  received: number = 0;
  progress: ((received: number) => void) | null = null;
  timer: number = -1;
  resolve: (out: Uint8Array) => void = (_out: Uint8Array) => {
  };
  reject: (err: Error) => void = (_err: Error) => {
  };
}

export function errText(e: Object): string {
  if (e instanceof Error) {
    return e.message;
  }
  return String(e);
}

function randomU32(): number {
  return (Math.floor(Math.random() * 0x10000) * 0x10000 + Math.floor(Math.random() * 0x10000)) >>> 0;
}

export class HdcClient {
  /** Captured by each command so a late callback cannot inherit a new run's lease. */
  commandGuard: (() => void) | null = null;
  /** Captured alongside commandGuard. Records actual successful socket.send, not dispatch intent. */
  commandSentAudit: ((channelId: number) => Promise<void>) | null = null;
  private connectionGeneration: number = 0;
  private tcp: socket.TCPSocket | null = null;
  private rx: ByteBuf = new ByteBuf();
  private state: HdcState = HdcState.Idle;
  private stateMsg: string = '未连接';
  private sessionId: number = 0;
  private daemonVersion: string = '';
  private daemonName: string = '';
  private keyPair: cryptoFramework.KeyPair | null = null;
  private hostName: string = 'HdcCtl';
  private pending: PendingCommand | null = null;
  private queue: PendingCommand[] = [];
  private nextChannel: number = 1000;
  private readyWaiter: ((ok: boolean, msg: string) => void) | null = null;
  private connectStr: string = '';

  /** 状态回调 */
  onState: (state: HdcState, msg: string) => void = (_s: HdcState, _m: string) => {
  };
  /** 提示信息回调（鉴权弹窗提示、异步输出等） */
  onNotice: (msg: string) => void = (_m: string) => {
  };
  onTraffic: (rxBytes: number, txBytes: number) => void = (_r: number, _t: number) => {
  };

  rxBytes: number = 0;
  txBytes: number = 0;

  getState(): HdcState {
    return this.state;
  }

  getStateMessage(): string {
    return this.stateMsg;
  }

  isReady(): boolean {
    return this.state === HdcState.Ready;
  }

  getDaemonVersion(): string {
    return this.daemonVersion;
  }

  getDaemonName(): string {
    return this.daemonName;
  }

  getFingerprint(): string {
    return this.keyPair === null ? '' : HdcAuth.fingerprint(this.keyPair);
  }

  getPendingCount(): number {
    return this.queue.length + (this.pending === null ? 0 : 1);
  }

  setHostName(name: string): void {
    this.hostName = name;
  }

  private setState(s: HdcState, msg: string): void {
    this.state = s;
    this.stateMsg = msg;
    if (this.readyWaiter !== null && (s === HdcState.Ready || s === HdcState.Error || s === HdcState.Idle)) {
      const waiter = this.readyWaiter;
      this.readyWaiter = null;
      waiter(s === HdcState.Ready, msg);
    }
    this.onState(s, msg);
  }

  /** 连接本机 hdcd；成功时 state=Ready，失败抛出 Error */
  async connect(ctx: common.Context, port: number, timeoutMs: number = 25000, allowGenerateKey: boolean = true): Promise<void> {
    await this.disconnect();
    this.rx.clear();
    this.rxBytes = 0;
    this.txBytes = 0;
    this.connectStr = '127.0.0.1:' + port;
    this.daemonName = '';
    this.daemonVersion = '';
    this.setState(HdcState.Connecting, '正在连接 ' + this.connectStr + ' …');
    try {
      this.keyPair = await HdcAuth.ensureKeyPair(ctx, allowGenerateKey);
    } catch (e) {
      this.setState(HdcState.Error, '读取/生成 RSA 密钥失败: ' + errText(e));
      throw new Error(this.stateMsg);
    }
    const tcp: socket.TCPSocket = socket.constructTCPSocketInstance();
    this.tcp = tcp;
    tcp.on('message', (info: socket.SocketMessageInfo) => {
      if (this.tcp !== tcp) { return; }
      this.onData(info.message);
    });
    tcp.on('error', (err: BusinessError) => {
      if (this.tcp !== tcp) { return; }
      this.failConnection('网络错误，已发送命令结果未知: ' + err.message);
    });
    tcp.on('close', () => {
      if (this.tcp !== tcp) { return; }
      if (this.state !== HdcState.Idle) {
        this.failConnection('连接已断开，已发送命令结果未知');
      }
    });
    try {
      const local: socket.NetAddress = { address: '0.0.0.0', port: 0 };
      await tcp.bind(local);
    } catch (e) {
      // bind 为可选步骤，失败忽略
    }
    try {
      const remote: socket.NetAddress = { address: '127.0.0.1', port: port };
      const opts: socket.TCPConnectOptions = { address: remote, timeout: 8000 };
      await tcp.connect(opts);
    } catch (e) {
      this.setState(HdcState.Error, 'TCP 连接 ' + this.connectStr + ' 失败: ' + errText(e));
      throw new Error(this.stateMsg);
    }
    this.onNotice('TCP 已连接 ' + this.connectStr);
    // 会话握手第一步：客户端先发（TCP 直连 hdcd 没有 108 字节通道握手）
    this.sessionId = randomU32();
    this.sendSessionHandshake(0, AUTH_NONE, utf8Encode(tlvAppend('', 'authtype', '1')));
    this.setState(HdcState.Handshaking, 'TCP 已连接，已发送会话握手，等待 hdcd 应答…');
    const ok: boolean = await this.waitReady(timeoutMs);
    if (!ok) {
      if (this.state !== HdcState.Error) {
        this.setState(HdcState.Error, '握手/鉴权超时（最后状态: ' + this.stateMsg + '）');
      }
      throw new Error(this.stateMsg);
    }
  }

  private waitReady(timeoutMs: number): Promise<boolean> {
    return new Promise<boolean>((resolve: (ok: boolean) => void) => {
      if (this.state === HdcState.Ready) {
        resolve(true);
        return;
      }
      const timer: number = setTimeout(() => {
        this.readyWaiter = null;
        resolve(false);
      }, timeoutMs);
      this.readyWaiter = (ok: boolean, _msg: string) => {
        clearTimeout(timer);
        resolve(ok);
      };
    });
  }

  async disconnect(): Promise<void> {
    this.connectionGeneration++;
    this.rejectAll(new Error('连接已关闭'));
    const waiter = this.readyWaiter;
    this.readyWaiter = null;
    if (waiter !== null) {
      waiter(false, '已取消');
    }
    const tcp = this.tcp;
    this.tcp = null;
    if (tcp !== null) {
      try {
        tcp.off('message');
      } catch (e) {
        // ignore
      }
      try {
        await tcp.close();
      } catch (e) {
        // ignore
      }
    }
    this.setState(HdcState.Idle, '未连接');
  }

  private rejectAll(err: Error): void {
    const p = this.pending;
    this.pending = null;
    if (p !== null) {
      if (p.timer >= 0) {
        clearTimeout(p.timer);
      }
      if (!p.settled) { p.settled = true; p.reject(err); }
    }
    while (this.queue.length > 0) {
      const q: PendingCommand = this.queue[0];
      this.queue.splice(0, 1);
      if (q.timer >= 0) {
        clearTimeout(q.timer);
      }
      if (!q.settled) { q.settled = true; q.reject(err); }
    }
  }

  private failConnection(message: string): void {
    // No queued command may cross a failed audit or an uncertain transport boundary.
    try { this.setState(HdcState.Error, message); }
    finally { this.rejectAll(new Error(message)); }
  }

  // ---------------- 收发 ----------------

  private async sendRaw(bytes: Uint8Array): Promise<void> {
    const tcp: socket.TCPSocket | null = this.tcp;
    if (tcp === null) { throw new Error('连接已关闭'); }
    const generation: number = this.connectionGeneration;
    const ab: ArrayBuffer = bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
    const opt: socket.TCPSendOptions = { data: ab };
    await tcp.send(opt);
    if (generation === this.connectionGeneration) {
      this.txBytes += bytes.length;
      try { this.onTraffic(this.rxBytes, this.txBytes); }
      catch (_) { /* A metrics observer cannot suppress the successful-send audit. */ }
    }
  }

  private onData(ab: ArrayBuffer): void {
    const u: Uint8Array = new Uint8Array(ab);
    this.rxBytes += u.length;
    this.rx.push(u);
    this.onTraffic(this.rxBytes, this.txBytes);
    if (this.state === HdcState.Connecting || this.state === HdcState.Handshaking) {
      // 首包必须是 "HW" 帧头；否则说明目标端口不是 hdcd
      if (this.rx.getLength() >= 2 && (this.rx.readU8(0) !== 0x48 || this.rx.readU8(1) !== 0x57)) {
        this.setState(HdcState.Error, '目标端口不是 hdcd 服务: 收到 ' + toHex(this.rx.bytes(0, Math.min(16, this.rx.getLength()))));
        return;
      }
    }
    for (;;) {
      let f: HdcFrame | null = null;
      try {
        f = tryParseFrame(this.rx);
      } catch (e) {
        this.setState(HdcState.Error, '帧解析异常: ' + errText(e));
        return;
      }
      if (f === null) {
        break;
      }
      try {
        this.dispatch(f);
      } catch (e) {
        this.setState(HdcState.Error, '处理响应异常(cmd=' + f.command + '): ' + errText(e));
        return;
      }
    }
  }

  /** 发送会话握手包（CMD_KERNEL_HANDSHAKE，protobuf SessionHandShake） */
  private sendSessionHandshake(channelId: number, authType: number, buf: Uint8Array): void {
    const hs: SessionHandshake = new SessionHandshake();
    hs.authType = authType;
    hs.sessionId = this.sessionId;
    hs.connectKey = authType === AUTH_NONE ? this.connectStr : '';
    hs.buf = buf;
    hs.version = HDC_VERSION;
    const generation: number = this.connectionGeneration;
    this.sendRaw(buildFrame(channelId, CMD_KERNEL_HANDSHAKE, hs.encode())).catch((error: Error): void => {
      if (generation === this.connectionGeneration) { this.failConnection('握手发送失败: ' + errText(error)); }
    });
  }

  private dispatch(f: HdcFrame): void {
    if (f.command === CMD_KERNEL_HANDSHAKE) {
      const hs: SessionHandshake = SessionHandshake.decode(f.payload);
      if (hs.banner !== 'OHOS HDC') {
        this.setState(HdcState.Error, '握手响应异常: banner=' + hs.banner + ' 原始=' + toHex(f.payload, 48));
        return;
      }
      this.onNotice('收到握手 authType=' + hs.authType + ' version=' + hs.version + ' bufLen=' + hs.buf.length);
      this.handleAuth(hs, f.channelId);
      return;
    }
    if (f.command === CMD_KERNEL_CHANNEL_CLOSE) {
      const p = this.pending;
      if (p !== null && p.channelId === f.channelId) {
        // A daemon can reply before the local send Promise resolves. Do not let
        // that close acknowledge the command until its sent audit is durable.
        p.channelClosed = true;
        this.completeCommand(p);
      }
      return;
    }
    if (f.command === CMD_KERNEL_ECHO || f.command === CMD_KERNEL_ECHO_RAW || f.command === CMD_UNITY_EXECUTE) {
      const p = this.pending;
      if (p !== null && p.channelId === f.channelId) {
        if (f.payload.length > 0) {
          p.chunks.push(f.payload);
          p.received += f.payload.length;
          if (p.progress !== null) {
            try { p.progress(p.received); } catch (_) { /* Notification failures must not break the channel. */ }
          }
        }
      } else if (f.payload.length > 0) {
        const text: string = utf8Decode(f.payload);
        this.onNotice('异步输出(ch=' + f.channelId + '): ' + text.substring(0, 300));
      }
      return;
    }
    // 心跳及其他控制帧忽略
    if (f.command === CMD_HEARTBEAT_MSG) {
      return;
    }
  }

  private handleAuth(hs: SessionHandshake, channelId: number): void {
    if (hs.version.length > 0) {
      this.daemonVersion = hs.version.trim();
    }
    if (hs.authType === AUTH_OK) {
      const m: Map<string, string> = tlvToMap(utf8Decode(hs.buf));
      const dev: string | undefined = m.get('devname');
      if (dev !== undefined && dev.trim().length > 0) {
        this.daemonName = dev.trim();
      }
      const status: string | undefined = m.get('daemonauthstatus');
      if (status !== undefined && status.indexOf('UNAUTH') >= 0) {
        const emg: string | undefined = m.get('emgmsg');
        const msg: string = emg === undefined ? '' : emg.trim();
        if (msg.indexOf('E000003') >= 0) {
          this.setState(HdcState.Error, '你在手机上拒绝了调试授权 (E000003)。请重新连接并在弹窗中点“允许”');
          return;
        }
        this.onNotice(msg.length > 0 ? msg.substring(0, 160) : '等待设备确认…');
        this.setState(HdcState.Authenticating, '请在手机弹窗中允许调试（主机名 ' + this.hostName + '）');
        return;
      }
      this.setState(HdcState.Ready, '已连接 ' + (this.daemonName.length > 0 ? this.daemonName : 'hdcd') + ' (' +
      this.daemonVersion + ')');
      this.pump();
      return;
    }
    if (hs.authType === AUTH_PUBLICKEY) {
      const m: Map<string, string> = tlvToMap(utf8Decode(hs.buf));
      const at: string | undefined = m.get('authtype');
      if (at !== undefined && at.trim() !== '' && at.trim() !== '1') {
        this.setState(HdcState.Error, 'hdcd 仅支持旧版 RSA 加密鉴权(authtype=' + at.trim() + ')，当前未实现');
        return;
      }
      const kp = this.keyPair;
      if (kp === null) {
        this.setState(HdcState.Error, '密钥未就绪');
        return;
      }
      // 守护进程 GetHostPubkeyInfo：以 \f 分隔 hostname 与 PEM 公钥
      this.sendSessionHandshake(channelId, AUTH_PUBLICKEY, utf8Encode(this.hostName + '\x0C' + HdcAuth.publicPem(kp)));
      this.setState(HdcState.Authenticating, '已发送公钥，等待设备确认…');
      this.onNotice('若手机弹出“是否允许调试”，请点“允许”（建议勾选永久允许）');
      return;
    }
    if (hs.authType === AUTH_SIGNATURE) {
      const kp = this.keyPair;
      if (kp === null) {
        this.setState(HdcState.Error, '密钥未就绪');
        return;
      }
      const token: Uint8Array = hs.buf;
      HdcAuth.signPSS(kp, token).then((sig: string) => {
        this.sendSessionHandshake(channelId, AUTH_SIGNATURE, utf8Encode(sig));
        this.setState(HdcState.Authenticating, '已签名，等待鉴权结果…');
      }).catch((e: Error) => {
        this.setState(HdcState.Error, '签名失败: ' + e.message);
      });
      return;
    }
    if (hs.authType === AUTH_FAIL) {
      this.setState(HdcState.Error, '设备拒绝了调试授权 (AUTH_FAIL)。请在手机 开发人员选项 中关闭再开启“无线调试”后重试');
    }
  }

  // ---------------- 命令 ----------------

  /** 执行 shell 命令，返回原始字节 */
  shellBytes(cmd: string, timeoutMs: number = 30000,
    progress: ((received: number) => void) | null = null): Promise<Uint8Array> {
    return this.send(CMD_UNITY_EXECUTE, utf8Encode(cmd + '\n'), timeoutMs, progress);
  }

  /** 执行 shell 命令，返回文本 */
  shell(cmd: string, timeoutMs: number = 30000): Promise<string> {
    return new Promise<string>((resolve: (s: string) => void, reject: (e: Error) => void) => {
      this.shellBytes(cmd, timeoutMs).then((u: Uint8Array) => {
        resolve(utf8Decode(u));
      }).catch((e: Error) => {
        reject(e);
      });
    });
  }

  /** 发送任意命令帧并等待 CHANNEL_CLOSE */
  send(command: number, payload: Uint8Array, timeoutMs: number = 30000,
    progress: ((received: number) => void) | null = null): Promise<Uint8Array> {
    return new Promise<Uint8Array>((resolve: (u: Uint8Array) => void, reject: (e: Error) => void) => {
      if (!this.isReady()) {
        reject(new Error('hdc 未连接: ' + this.stateMsg));
        return;
      }
      const p: PendingCommand = new PendingCommand();
      p.guard = this.commandGuard;
      p.sentAudit = this.commandSentAudit;
      p.connectionGeneration = this.connectionGeneration;
      p.command = command;
      p.payload = payload;
      p.progress = progress;
      p.channelId = this.nextChannel++;
      p.resolve = resolve;
      p.reject = reject;
      p.timer = setTimeout(() => {
        if (p.settled) { return; }
        if (this.pending === p) {
          this.sendRaw(buildFrame(p.channelId, CMD_KERNEL_CHANNEL_CLOSE, new Uint8Array([1]))).catch((): void => {});
          this.failConnection('命令超时(' + timeoutMs + 'ms)，结果未知，已停止后续排队命令: ' + utf8Decode(payload).substring(0, 80));
        } else {
          const idx: number = this.queue.indexOf(p);
          if (idx >= 0) {
            this.queue.splice(idx, 1);
          }
          p.settled = true;
          reject(new Error('命令排队超时(' + timeoutMs + 'ms)'));
        }
      }, timeoutMs);
      this.queue.push(p);
      this.pump();
    });
  }

  private pump(): void {
    if (this.pending !== null || this.queue.length === 0 || !this.isReady()) {
      return;
    }
    const p: PendingCommand = this.queue[0];
    this.queue.splice(0, 1);
    try { if (p.guard !== null) { p.guard(); } }
    catch (error) {
      clearTimeout(p.timer);
      p.settled = true;
      p.reject(error instanceof Error ? error : new Error('运行已结束'));
      this.pump();
      return;
    }
    if (p.connectionGeneration !== this.connectionGeneration || !this.isReady()) {
      clearTimeout(p.timer); p.settled = true;
      p.reject(new Error('连接代际已变更，命令未发送')); this.pump(); return;
    }
    this.pending = p;
    this.sendCommand(p);
  }

  private async sendCommand(p: PendingCommand): Promise<void> {
    let sent: boolean = false;
    try {
      await this.sendRaw(buildFrame(p.channelId, p.command, p.payload));
      sent = true;
      // Use the captured owner even if disconnect/cancellation happened during send.
      // A successful physical send must still have an audit attempt for that owner.
      if (p.sentAudit !== null) { await p.sentAudit(p.channelId); }
      p.sendReady = true;
      this.completeCommand(p);
    } catch (error) {
      if (p.connectionGeneration !== this.connectionGeneration || p.settled) { return; }
      this.failConnection((sent ? '发送审计失败' : '命令发送失败') + '，已发送命令结果未知，已停止后续排队命令: ' + errText(error));
    }
  }

  private completeCommand(p: PendingCommand): void {
    if (p.settled || this.pending !== p || p.connectionGeneration !== this.connectionGeneration || !p.channelClosed || !p.sendReady) { return; }
    p.settled = true;
    if (p.timer >= 0) { clearTimeout(p.timer); }
    this.pending = null;
    p.resolve(concatAll(p.chunks));
    this.pump();
  }
}
