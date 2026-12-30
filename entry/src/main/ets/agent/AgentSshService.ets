/* SPDX-License-Identifier: Apache-2.0. SSH metadata is persistent; credentials are process-memory only. */
import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { util } from '@kit.ArkTS';

export class AgentSshConfig {
  enabled: boolean = false;
  host: string = '';
  port: number = 22;
  username: string = '';
  fingerprint: string = '';
  defaultCwd: string = '';
}

class AgentSshSessionProfile extends AgentSshConfig {
  password: string = '';
  privateKey: string = '';
  passphrase: string = '';
}

/** Never puts credential strings into Preferences, AppStorage, status text or logs. */
export class AgentSshService {
  private static instance: AgentSshService = new AgentSshService();
  private store: preferences.Preferences | null = null;
  private config: AgentSshConfig = new AgentSshConfig();
  private password: string = '';
  private privateKey: string = '';
  private passphrase: string = '';
  private saving: boolean = false;
  private initializationError: string = '';

  static getInstance(): AgentSshService { return AgentSshService.instance; }

  init(ctx: common.UIAbilityContext): void {
    if (this.store !== null) { return; }
    try {
      this.store = preferences.getPreferencesSync(ctx, { name: 'hdcctl_agent_ssh' });
    } catch (_) {
      this.config = new AgentSshConfig();
      this.initializationError = 'SSH 设置存储暂不可用，其余 Agent 功能仍可使用';
      this.clearCredentials();
      return;
    }
    try {
      const saved = this.store.getSync('config', '');
      if (typeof saved !== 'string') { throw new Error('Unsupported SSH settings'); }
      if (saved.length > 0) {
        const parsed: AgentSshConfig = JSON.parse(saved) as AgentSshConfig;
        this.validateConfig(parsed);
        this.config = this.copyConfig(parsed);
      }
      this.initializationError = '';
    } catch (_) {
      // Leave the original preference untouched so a failed optional feature
      // cannot block the Agent or silently overwrite the user's prior settings.
      this.config = new AgentSshConfig();
      this.initializationError = 'SSH 设置损坏或版本不兼容，已禁用 SSH；请在此重新保存服务器设置';
      this.clearCredentials();
    }
    this.publish();
  }

  getConfig(): AgentSshConfig { return this.copyConfig(this.config); }
  hasCredentials(): boolean { return this.password.length > 0 || this.privateKey.length > 0; }
  getLastError(): string { return this.initializationError; }

  async save(config: AgentSshConfig): Promise<void> {
    if (this.store === null) { throw new Error('SSH 设置未初始化'); }
    if (this.saving) { throw new Error('SSH 设置正在保存，请稍后重试'); }
    this.validateConfig(config);
    const next: AgentSshConfig = this.copyConfig(config);
    const previous = this.store.getSync('config', '');
    this.saving = true;
    try {
      this.store.putSync('config', JSON.stringify(next));
      await this.store.flush();
      // Credentials are bound to a host/account/key. Changing the destination
      // must never silently send credentials intended for another server.
      if (!next.enabled || next.host !== this.config.host || next.port !== this.config.port ||
        next.username !== this.config.username || next.fingerprint !== this.config.fingerprint) {
        this.clearCredentials();
      }
      this.config = next;
      this.initializationError = '';
      this.publish();
    } catch (error) {
      this.store.putSync('config', previous);
      throw error as Error;
    } finally { this.saving = false; }
  }

  setCredentials(password: string, privateKey: string, passphrase: string): void {
    if (this.saving) { throw new Error('请等待服务器设置保存完成后再设置凭据'); }
    const encoder: util.TextEncoder = new util.TextEncoder();
    if (password.indexOf('\u0000') >= 0 || privateKey.indexOf('\u0000') >= 0 || passphrase.indexOf('\u0000') >= 0 ||
      encoder.encodeInto(password).length > 4096 || encoder.encodeInto(passphrase).length > 4096 ||
      encoder.encodeInto(privateKey).length > 16384) { throw new Error('凭据格式无效或超过长度限制'); }
    if ((password.length === 0 && privateKey.length === 0) || (password.length > 0 && privateKey.length > 0)) {
      throw new Error('请选择密码或私钥中的一种认证方式');
    }
    if (privateKey.length === 0 && passphrase.length > 0) { throw new Error('私钥口令只能与私钥一起设置'); }
    if (privateKey.length > 0 && privateKey.indexOf('PRIVATE KEY-----') < 0) { throw new Error('请输入完整 PEM / OpenSSH 私钥'); }
    this.password = password;
    this.privateKey = privateKey;
    this.passphrase = passphrase;
    this.publish();
  }

  clearCredentials(): void {
    this.password = '';
    this.privateKey = '';
    this.passphrase = '';
    this.publish();
  }

  /** Only the authenticated internal bridge calls this; never expose as an LLM tool. */
  profileJson(): string {
    if (this.store === null || this.saving) { throw new Error('SSH 设置尚未就绪'); }
    this.validateConfig(this.config);
    if (!this.config.enabled) { throw new Error('SSH 未启用，请在手机 Agent 的 SSH 设置中配置'); }
    if (!this.hasCredentials()) { throw new Error('本次应用运行尚未设置 SSH 凭据，重启后请重新输入'); }
    const profile: AgentSshSessionProfile = new AgentSshSessionProfile();
    profile.enabled = this.config.enabled;
    profile.host = this.config.host;
    profile.port = this.config.port;
    profile.username = this.config.username;
    profile.fingerprint = this.config.fingerprint;
    profile.defaultCwd = this.config.defaultCwd;
    profile.password = this.password;
    profile.privateKey = this.privateKey;
    profile.passphrase = this.passphrase;
    return JSON.stringify(profile);
  }

  private validateConfig(config: AgentSshConfig): void {
    if (typeof config.enabled !== 'boolean' || typeof config.host !== 'string' || typeof config.username !== 'string' ||
      typeof config.fingerprint !== 'string' || typeof config.defaultCwd !== 'string' ||
      !Number.isInteger(config.port) || config.port < 1 || config.port > 65535) { throw new Error('SSH 设置格式无效'); }
    if (config.host.length > 253 || /[\s\u0000-\u001f]/.test(config.host) || config.username.length > 128 ||
      /[\u0000-\u001f]/.test(config.username) || config.defaultCwd.length > 1024 || config.defaultCwd.indexOf('\u0000') >= 0) {
      throw new Error('SSH 地址、用户名或目录格式无效');
    }
    if (config.enabled && (config.host.length === 0 || config.username.length === 0 ||
      !/^SHA256:[A-Za-z0-9+/]{43}$/.test(config.fingerprint))) {
      throw new Error('启用 SSH 必须填写地址、用户名和已核实的 SHA256 主机指纹');
    }
    if (config.fingerprint.length > 0 && !/^SHA256:[A-Za-z0-9+/]{43}$/.test(config.fingerprint)) {
      throw new Error('主机指纹格式应为 SHA256: 后接 43 位 Base64 字符');
    }
  }

  private copyConfig(input: AgentSshConfig): AgentSshConfig {
    const output: AgentSshConfig = new AgentSshConfig();
    output.enabled = input.enabled;
    output.host = input.host;
    output.port = input.port;
    output.username = input.username;
    output.fingerprint = input.fingerprint;
    output.defaultCwd = input.defaultCwd;
    return output;
  }

  private publish(): void {
    AppStorage.setOrCreate<boolean>('agentSshEnabled', this.config.enabled);
    AppStorage.setOrCreate<boolean>('agentSshCredentialsReady', this.hasCredentials());
    AppStorage.setOrCreate<string>('agentSshError', this.initializationError);
  }
}
