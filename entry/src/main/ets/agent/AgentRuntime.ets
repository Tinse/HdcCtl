import { common, Want } from '@kit.AbilityKit';
import { url, util } from '@kit.ArkTS';
import { BusinessError, deviceInfo, zlib } from '@kit.BasicServicesKit';
import { fileIo as fs, statfs } from '@kit.CoreFileKit';
import { resourceManager } from '@kit.LocalizationKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { McpServer } from '../hdc/McpServer';
import { AgentToolBridge } from './bridge/AgentToolBridge';
import {
  DshHostSnapshot, DshHostStartOptions, DshHostStartResult,
  dshHostGetSnapshotNative, dshHostStartNative, dshHostStopNative, dshHostCancelTasksNative
} from './native/AgentNative';

interface RuntimeManifest {
  schemaVersion: number;
  runtimeVersion: string;
  archiveSha256: string;
  dshVersion: string;
  files: number;
  uncompressedBytes: number;
}

const ARCHIVE_RESOURCE: string = 'agent-runtime.zip';
const MANIFEST_RESOURCE: string = 'agent-runtime-manifest.json';
const INSTALL_MARKER: string = '.hdcctl-installed.json';
const COPY_CHUNK: number = 256 * 1024;
const REQUIRED_FILES: string[] = [
  'bridge/hdcctl-host.mjs',
  'node_modules/@deepseek-ai/dsh/lib/bin.js',
  'node_modules/@deepseek-ai/dsh-web-frontend/dist/index.html'
];

function pause(ms: number): Promise<void> {
  return new Promise<void>((resolve: () => void) => { setTimeout(resolve, ms); });
}

/**
 * Installs the bundled, hash-verified DSH distribution and owns its native host.
 * Persistent home/workspaces are siblings of the immutable versioned runtime.
 * The bridge owns active-task background leases; an idle engine owns none.
 */
export class AgentRuntime {
  private static instance: AgentRuntime = new AgentRuntime();
  private context: common.UIAbilityContext | null = null;
  private mcp: McpServer | null = null;
  private bridge: AgentToolBridge = AgentToolBridge.getInstance();
  private root: string = '';
  private workspace: string = '';
  private home: string = '';
  private runtimeParent: string = '';
  private initialized: boolean = false;
  private initPromise: Promise<void> | null = null;
  private startPromise: Promise<void> | null = null;
  private stopPromise: Promise<void> | null = null;
  private epoch: number = 0;
  private monitorTimer: number = -1;
  private state: string = 'idle';
  private error: string = '';
  private launchUrl: string = '';
  private secretToken: string = '';

  static getInstance(): AgentRuntime {
    return AgentRuntime.instance;
  }

  workspacePath(): string {
    return this.workspace;
  }

  async init(ctx: common.UIAbilityContext, mcp: McpServer): Promise<void> {
    if (this.initialized && this.context !== null && this.context.filesDir === ctx.filesDir && this.mcp === mcp) {
      this.context = ctx;
      this.publish();
      return;
    }
    if (this.initPromise !== null) { return this.initPromise; }
    const pending: Promise<void> = this.initialize(ctx, mcp);
    this.initPromise = pending;
    try { await pending; } finally { this.initPromise = null; }
  }

  private async initialize(ctx: common.UIAbilityContext, mcp: McpServer): Promise<void> {
    this.context = ctx;
    this.mcp = mcp;
    this.root = ctx.filesDir + '/agent';
    this.workspace = this.root + '/workspaces/default';
    this.home = this.root + '/home';
    this.runtimeParent = this.root + '/runtime';
    try {
      this.ensureDirectory(this.root);
      this.ensureDirectory(this.workspace);
      this.ensureDirectory(this.home);
      this.ensureDirectory(this.runtimeParent);
      // Writes the real MCP schema without enabling its external HTTP listener.
      await this.bridge.init(ctx, mcp);
      this.initialized = true;
      if (!this.supportedAbi()) {
        this.setState('unsupported', '当前构建仅提供 arm64 的嵌入式 Node。此设备仍可使用 HDC、MCP 和脚本。');
        return;
      }
      const snapshot: DshHostSnapshot = dshHostGetSnapshotNative();
      if (snapshot.phase === 'running' && !snapshot.stopRequested) {
        this.bridge.start();
        this.applyRunning(snapshot);
        this.scheduleMonitor();
      } else if (snapshot.restartRequired) {
        this.setState('error', this.snapshotError(snapshot));
      } else {
        this.setState('idle', '');
      }
    } catch (error) {
      this.setState('error', this.errorText(error as BusinessError));
      throw new Error(this.errorText(error as BusinessError));
    }
  }

  async start(): Promise<void> {
    if (this.initPromise !== null) { await this.initPromise; }
    if (this.startPromise !== null) { return this.startPromise; }
    if (this.stopPromise !== null) { await this.stopPromise; }
    if (this.startPromise !== null) { return this.startPromise; }
    if (!this.initialized || this.context === null) {
      this.setState('error', 'Agent 尚未初始化，请重新打开应用。');
      return;
    }
    if (!this.supportedAbi()) {
      this.setState('unsupported', '当前设备 ABI 没有可运行的嵌入式 Node，需使用 arm64 设备。');
      return;
    }
    const snapshot: DshHostSnapshot = dshHostGetSnapshotNative();
    if (snapshot.phase === 'running' && !snapshot.stopRequested) {
      this.bridge.start();
      this.applyRunning(snapshot);
      this.scheduleMonitor();
      return;
    }
    if (snapshot.restartRequired || snapshot.phase === 'stopping') {
      this.setState('error', this.snapshotError(snapshot));
      return;
    }
    const generation: number = ++this.epoch;
    const pending: Promise<void> = this.startInner(generation);
    this.startPromise = pending;
    try { await pending; } finally { if (this.startPromise === pending) { this.startPromise = null; } }
  }

  private async startInner(generation: number): Promise<void> {
    let invoked: boolean = false;
    try {
      this.setState('preparing', '');
      const runtime: string = await this.installRuntime(generation);
      this.assertCurrent(generation);
      this.bridge.start();
      this.setState('starting', '');
      const env: Record<string, string> = {
        'DSH_HOME': this.home,
        'HDCCTL_AGENT_ROOT': this.root,
        'HDCCTL_WORKSPACE_ROOT': this.workspace,
        'HDCCTL_TOOL_MANIFEST': this.bridge.manifestPath()
      };
      const options: DshHostStartOptions = { runtimeRoot: runtime, workspaceRoot: this.workspace, env: env };
      const started: DshHostStartResult = dshHostStartNative(options);
      if (!started.ok) { throw new Error(started.error || '无法启动嵌入式 Node。'); }
      invoked = true;
      const deadline: number = Date.now() + 65000;
      while (Date.now() < deadline) {
        this.assertCurrent(generation);
        const snapshot: DshHostSnapshot = dshHostGetSnapshotNative();
        this.secretToken = snapshot.token || this.secretToken;
        if (snapshot.phase === 'running' && !snapshot.stopRequested) {
          this.applyRunning(snapshot);
          this.scheduleMonitor();
          return;
        }
        if (this.terminal(snapshot)) { throw new Error(this.snapshotError(snapshot)); }
        await pause(200);
      }
      throw new Error('运行时未在启动期限内就绪，请查看引擎错误并重新打开应用。');
    } catch (error) {
      if (generation !== this.epoch) { return; }
      if (invoked) { try { await dshHostStopNative(); } catch (_) {} }
      try { await this.bridge.stop(); } catch (_) {}
      this.setState('error', this.errorText(error as BusinessError));
    }
  }

  /** Stop current Agent work without destroying the one-shot embedded engine. */
  cancelTasks(): void {
    const snapshot: DshHostSnapshot = dshHostGetSnapshotNative();
    if (snapshot.phase !== 'running' || snapshot.stopRequested) { return; }
    dshHostCancelTasksNative();
  }

  /** Invoked only by the user's explicit restart button while focused. */
  async restartApp(): Promise<void> {
    const context: common.UIAbilityContext | null = this.context;
    if (context === null || Number(deviceInfo.sdkApiVersion) < 22) {
      throw new Error('请从最近任务中关闭 HdcCtl，再重新打开应用。');
    }
    await this.stop();
    const want: Want = { bundleName: context.abilityInfo.bundleName,
      abilityName: context.abilityInfo.name, moduleName: context.abilityInfo.moduleName };
    await context.restartApp(want);
  }

  async stop(): Promise<void> {
    if (this.stopPromise !== null) { return this.stopPromise; }
    ++this.epoch;
    this.clearMonitor();
    const pendingStart: Promise<void> | null = this.startPromise;
    const pending: Promise<void> = this.stopInner(pendingStart);
    this.stopPromise = pending;
    try { await pending; } finally { if (this.stopPromise === pending) { this.stopPromise = null; } }
  }

  private async stopInner(pendingStart: Promise<void> | null): Promise<void> {
    try {
      const before: DshHostSnapshot = dshHostGetSnapshotNative();
      const hadNative: boolean = before.phase !== 'idle' && this.supportedAbi();
      // Native cancellation first; stop bridge polling only after claims have
      // been cancelled, then release only the bridge's active-run owners.
      if (hadNative) { await dshHostStopNative(); }
      await this.bridge.stop();
      if (pendingStart !== null) { await pendingStart; }
      if (!this.supportedAbi()) {
        this.setState('unsupported', '当前构建仅提供 arm64 的嵌入式 Node。');
        return;
      }
      if (!hadNative) {
        this.setState('idle', '');
        return;
      }
      const deadline: number = Date.now() + 16500;
      while (Date.now() < deadline) {
        const snapshot: DshHostSnapshot = dshHostGetSnapshotNative();
        this.secretToken = snapshot.token || this.secretToken;
        if (this.terminal(snapshot)) {
          this.setState('error', snapshot.phase === 'exited' && snapshot.exitCode === 0 ?
            'Agent 已停止。嵌入式 Node 不能在同一进程中再次启动，请重新打开应用。' : this.snapshotError(snapshot));
          return;
        }
        if (snapshot.phase === 'idle') { this.setState('idle', ''); return; }
        await pause(200);
      }
      this.setState('error', 'Agent 停机尚未完成，请重新打开应用；未将仍在退出的引擎标记为空闲。');
    } catch (error) {
      this.setState('error', this.errorText(error as BusinessError));
      try { await this.bridge.stop(); } catch (_) {}
    }
  }

  private supportedAbi(): boolean {
    const abis: string[] = deviceInfo.abiList.toLowerCase().split(/[\s,;]+/);
    return abis.some((abi: string): boolean => abi === 'arm64-v8a' || abi === 'aarch64' || abi === 'arm64');
  }

  private terminal(snapshot: DshHostSnapshot): boolean {
    return snapshot.phase === 'error' || snapshot.phase === 'restart_required' || snapshot.phase === 'exited';
  }

  private snapshotError(snapshot: DshHostSnapshot): string {
    this.secretToken = snapshot.token || this.secretToken;
    let message: string = snapshot.errorMessage ||
      (snapshot.phase === 'stopping' ? 'Agent 正在停止，请等待退出后重新打开应用。' :
        'Agent 引擎已退出（' + snapshot.exitCode + '）。');
    if (snapshot.errorCode.length > 0) { message = snapshot.errorCode + ': ' + message; }
    if (snapshot.restartRequired) { message += '\n需要重新打开应用才能再次启动。'; }
    return this.sanitize(message);
  }

  private applyRunning(snapshot: DshHostSnapshot): void {
    const address: url.URL = new url.URL(snapshot.baseUrl);
    if (address.protocol !== 'http:' ||
      (address.hostname !== '127.0.0.1' && address.hostname !== 'localhost' && address.hostname !== '[::1]') ||
      Number(address.port) !== snapshot.port || snapshot.port <= 0 ||
      address.username.length > 0 || address.password.length > 0 || snapshot.token.length === 0) {
      throw new Error('运行时就绪信息缺少有效的本机地址或身份验证。');
    }
    this.secretToken = snapshot.token;
    const existingToken: string | null = address.searchParams.get('token');
    if (existingToken !== null && existingToken !== snapshot.token) {
      throw new Error('运行时地址与身份验证信息不一致。');
    }
    address.searchParams.set('token', snapshot.token);
    this.launchUrl = address.href;
    this.setState('running', '');
  }

  private scheduleMonitor(): void {
    this.clearMonitor();
    this.monitorTimer = setTimeout(() => {
      this.monitorTimer = -1;
      try {
        const snapshot: DshHostSnapshot = dshHostGetSnapshotNative();
        if (snapshot.phase === 'running' && !snapshot.stopRequested) {
          this.applyRunning(snapshot);
          this.scheduleMonitor();
        } else {
          this.setState('error', this.snapshotError(snapshot));
          this.bridge.stop().catch(() => {});
        }
      } catch (error) {
        this.setState('error', this.errorText(error as BusinessError));
        this.bridge.stop().catch(() => {});
      }
    }, 1000);
  }

  private clearMonitor(): void {
    if (this.monitorTimer !== -1) { clearTimeout(this.monitorTimer); this.monitorTimer = -1; }
  }

  private assertCurrent(generation: number): void {
    if (generation !== this.epoch) { throw new Error('运行环境准备已取消。'); }
  }

  private ensureDirectory(path: string): void {
    if (fs.accessSync(path)) {
      const info: fs.Stat = fs.lstatSync(path);
      if (!info.isDirectory() || info.isSymbolicLink()) { throw new Error('工作目录不是普通文件夹。'); }
    } else {
      fs.mkdirSync(path, true);
    }
  }

  private async manifest(): Promise<RuntimeManifest> {
    if (this.context === null) { throw new Error('应用上下文不可用。'); }
    const bytes: Uint8Array = await this.context.resourceManager.getRawFileContent(MANIFEST_RESOURCE);
    if (bytes.length > 65536) { throw new Error('运行包清单过大。'); }
    const decoder: util.TextDecoder = util.TextDecoder.create('utf-8', { fatal: true });
    const value: RuntimeManifest = JSON.parse(decoder.decodeToString(bytes)) as RuntimeManifest;
    if (value.schemaVersion !== 1 || typeof value.runtimeVersion !== 'string' || value.runtimeVersion.length === 0 ||
      typeof value.dshVersion !== 'string' || value.dshVersion.length === 0 ||
      typeof value.archiveSha256 !== 'string' || !/^[a-fA-F0-9]{64}$/.test(value.archiveSha256) ||
      !Number.isSafeInteger(value.files) || value.files < 1 ||
      !Number.isSafeInteger(value.uncompressedBytes) || value.uncompressedBytes < 1) {
      throw new Error('运行包清单无效或版本不受支持。');
    }
    value.archiveSha256 = value.archiveSha256.toLowerCase();
    return value;
  }

  private async installRuntime(generation: number): Promise<string> {
    const manifest: RuntimeManifest = await this.manifest();
    this.assertCurrent(generation);
    const target: string = this.runtimeParent + '/' + manifest.archiveSha256;
    if (this.validInstalled(target, manifest)) { return target; }
    const suffix: string = manifest.archiveSha256 + '-' + Date.now() + '-' + generation;
    let stage: string = this.runtimeParent + '/.stage-' + suffix;
    const archive: string = this.runtimeParent + '/.archive-' + suffix + '.zip';
    try {
      this.ensureDirectory(stage);
      await this.copyArchive(archive, manifest, generation);
      this.assertCurrent(generation);
      await zlib.decompressFile(archive, stage);
      this.assertCurrent(generation);
      await this.verifyTree(stage, manifest, generation);
      await this.writeMarker(stage, manifest);
      this.assertCurrent(generation);
      if (fs.accessSync(target)) {
        // Preserve an incomplete older installation for diagnosis rather than
        // recursively deleting any directory that might contain user changes.
        fs.renameSync(target, this.runtimeParent + '/.incomplete-' + suffix);
      }
      fs.renameSync(stage, target);
      stage = '';
      return target;
    } finally {
      await this.removeInstallTemporary(archive, false);
      if (stage.length > 0) { await this.removeInstallTemporary(stage, true); }
    }
  }

  private validInstalled(target: string, expected: RuntimeManifest): boolean {
    try {
      const info: fs.Stat = fs.lstatSync(target);
      if (!info.isDirectory() || info.isSymbolicLink()) { return false; }
      const markerInfo: fs.Stat = fs.lstatSync(target + '/' + INSTALL_MARKER);
      if (!markerInfo.isFile() || markerInfo.isSymbolicLink() || markerInfo.size > 65536) { return false; }
      const text: string = fs.readTextSync(target + '/' + INSTALL_MARKER);
      const saved: RuntimeManifest = JSON.parse(text) as RuntimeManifest;
      return saved.schemaVersion === 1 && saved.archiveSha256 === expected.archiveSha256 &&
        saved.runtimeVersion === expected.runtimeVersion && saved.dshVersion === expected.dshVersion &&
        saved.files === expected.files && saved.uncompressedBytes === expected.uncompressedBytes && this.requiredFiles(target);
    } catch (_) { return false; }
  }

  private requiredFiles(root: string): boolean {
    for (const path of REQUIRED_FILES) {
      const info: fs.Stat = fs.lstatSync(root + '/' + path);
      if (!info.isFile() || info.isSymbolicLink() || info.size <= 0) { return false; }
    }
    return true;
  }

  private async copyArchive(path: string, manifest: RuntimeManifest, generation: number): Promise<void> {
    if (this.context === null) { throw new Error('应用上下文不可用。'); }
    const manager: resourceManager.ResourceManager = this.context.resourceManager;
    const raw: resourceManager.RawFileDescriptor = await manager.getRawFd(ARCHIVE_RESOURCE);
    let output: fs.File | null = null;
    try {
      if (raw.length <= 0) { throw new Error('运行包为空。'); }
      const free: number = await statfs.getFreeSize(this.root);
      if (free < raw.length + manifest.uncompressedBytes + 32 * 1024 * 1024) {
        throw new Error('存储空间不足，无法安全安装 Agent 运行环境。');
      }
      output = await fs.open(path, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      const digest: cryptoFramework.Md = cryptoFramework.createMd('SHA256');
      const chunk: ArrayBuffer = new ArrayBuffer(COPY_CHUNK);
      // Raw resources may share an archive descriptor with a nonzero offset.
      // Seek once, then use sequential reads/writes; ReadOptions.offset is
      // documented relative to the current pointer, not an absolute position.
      fs.lseek(raw.fd, raw.offset, fs.WhenceType.SEEK_SET);
      let position: number = 0;
      let iterations: number = 0;
      while (position < raw.length) {
        this.assertCurrent(generation);
        const requested: number = Math.min(COPY_CHUNK, raw.length - position);
        const count: number = await fs.read(raw.fd, chunk, { length: requested });
        if (count <= 0 || count > requested) { throw new Error('运行包读取不完整。'); }
        await digest.update({ data: new Uint8Array(chunk, 0, count) });
        let written: number = 0;
        while (written < count) {
          const size: number = await fs.write(output.fd, chunk.slice(written, count));
          if (size <= 0 || size > count - written) { throw new Error('运行包写入不完整。'); }
          written += size;
        }
        position += count;
        if (++iterations % 16 === 0) { await pause(0); }
      }
      await fs.fsync(output.fd);
      const hash: cryptoFramework.DataBlob = await digest.digest();
      let actual: string = '';
      for (const byte of hash.data) { actual += byte.toString(16).padStart(2, '0'); }
      if (actual !== manifest.archiveSha256) { throw new Error('Agent 运行包 SHA-256 校验失败，已拒绝解压。'); }
    } finally {
      try { if (output !== null) { await fs.close(output); } }
      finally { await manager.closeRawFd(ARCHIVE_RESOURCE); }
    }
  }

  private async verifyTree(root: string, manifest: RuntimeManifest, generation: number): Promise<void> {
    const directories: string[] = [root];
    let files: number = 0;
    let bytes: number = 0;
    while (directories.length > 0) {
      this.assertCurrent(generation);
      const directory: string = directories.pop() as string;
      const entries: string[] = await fs.listFile(directory);
      for (let offset: number = 0; offset < entries.length; offset += 32) {
        this.assertCurrent(generation);
        const batch: string[] = entries.slice(offset, offset + 32);
        for (const name of batch) {
          if (name === '.' || name === '..' || name.includes('/') || name.includes('\\')) {
            throw new Error('运行包包含无效文件路径。');
          }
        }
        const stats: fs.Stat[] = await Promise.all(batch.map((name: string): Promise<fs.Stat> => fs.lstat(directory + '/' + name)));
        for (let i: number = 0; i < batch.length; i++) {
          const stat: fs.Stat = stats[i];
          if (stat.isSymbolicLink()) { throw new Error('运行包不能包含符号链接。'); }
          if (stat.isDirectory()) { directories.push(directory + '/' + batch[i]); }
          else if (stat.isFile()) { files++; bytes += stat.size; }
          else { throw new Error('运行包包含非普通文件。'); }
        }
        if (files > manifest.files || bytes > manifest.uncompressedBytes) {
          throw new Error('运行包解压结果超过清单范围。');
        }
        await pause(0);
      }
    }
    if (files !== manifest.files || bytes !== manifest.uncompressedBytes || !this.requiredFiles(root)) {
      throw new Error('运行包文件数量、大小或必需入口校验失败。');
    }
  }

  private async writeMarker(root: string, manifest: RuntimeManifest): Promise<void> {
    const data: Uint8Array = new util.TextEncoder().encodeInto(JSON.stringify(manifest));
    const path: string = root + '/' + INSTALL_MARKER;
    const file: fs.File = await fs.open(path + '.tmp', fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
    try {
      let position: number = 0;
      while (position < data.length) {
        const count: number = await fs.write(file.fd, data.buffer.slice(data.byteOffset + position, data.byteOffset + data.length));
        if (count <= 0) { throw new Error('安装标记写入失败。'); }
        position += count;
      }
      await fs.fsync(file.fd);
    } finally { await fs.close(file); }
    fs.renameSync(path + '.tmp', path);
  }

  private async removeInstallTemporary(path: string, directory: boolean): Promise<void> {
    // Never accept a workspace/home path or a caller-supplied recursive target.
    const prefix: string = this.runtimeParent + '/';
    if (!path.startsWith(prefix)) { return; }
    const name: string = path.substring(prefix.length);
    if (!/^\.(?:stage|archive)-[a-f0-9]{64}-\d+-\d+(?:\.zip)?$/.test(name)) { return; }
    try {
      const stat: fs.Stat = await fs.lstat(path);
      if (stat.isSymbolicLink()) { return; }
      if (directory && stat.isDirectory()) { await fs.rmdir(path); }
      else if (!directory && stat.isFile()) { await fs.unlink(path); }
    } catch (_) {
      // A cleanup failure must not hide the install/start error. Versioned
      // private temporary paths are never treated as valid installations.
    }
  }

  private errorText(error: BusinessError): string {
    return this.sanitize(error.message || String(error));
  }

  private sanitize(text: string): string {
    let clean: string = text;
    if (this.secretToken.length > 0) { clean = clean.split(this.secretToken).join('[隐藏]'); }
    if (this.launchUrl.length > 0) { clean = clean.split(this.launchUrl).join('[本地运行地址]'); }
    return clean.replace(/https?:\/\/(?:127\.0\.0\.1|localhost|\[::1\])(?::\d+)?[^\s"'<>]*/gi,
      '[本地运行地址]').replace(/([?&](?:token|access_token|auth|key)=)[^&#\s]*/gi, '$1[隐藏]')
      .replace(/Bearer\s+[^\s"']+/gi, 'Bearer [隐藏]')
      .replace(/((?:api[_-]?key|token|authorization)\s*[:=]\s*["']?)[^\s"',;}]+/gi, '$1[隐藏]')
      .replace(/\bsk-[A-Za-z0-9_-]{8,}/g, '[隐藏]').slice(0, 2048);
  }

  private setState(state: string, error: string): void {
    this.state = state;
    this.error = this.sanitize(error);
    if (state !== 'running') { this.launchUrl = ''; }
    this.publish();
  }

  private publish(): void {
    let restartRequired: boolean = false;
    try { restartRequired = dshHostGetSnapshotNative().restartRequired; } catch (_) {}
    AppStorage.setOrCreate('agentRuntimeState', this.state);
    AppStorage.setOrCreate('agentRuntimeRestartRequired', restartRequired);
    AppStorage.setOrCreate('agentRuntimeUrl', this.launchUrl);
    AppStorage.setOrCreate('agentRuntimeError', this.error);
    AppStorage.setOrCreate('agentWorkspacePath', this.workspace);
  }
}
