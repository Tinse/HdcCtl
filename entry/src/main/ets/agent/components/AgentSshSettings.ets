/* SPDX-License-Identifier: Apache-2.0. Native-only SSH configuration; secrets never become chat input. */
import { common } from '@kit.AbilityKit';
import { AgentSshConfig, AgentSshService } from '../AgentSshService';

@Component
export struct AgentSshSettings {
  @State private sshEnabled: boolean = false;
  @State private hostText: string = '';
  @State private portText: string = '22';
  @State private usernameText: string = '';
  @State private fingerprintText: string = '';
  @State private cwdText: string = '';
  @State private useKey: boolean = false;
  @State private passwordText: string = '';
  @State private keyText: string = '';
  @State private passphraseText: string = '';
  @State private credentialReady: boolean = false;
  @State private busy: boolean = false;
  @State private message: string = '';
  @State private failed: boolean = false;
  private service: AgentSshService = AgentSshService.getInstance();

  aboutToAppear(): void {
    try {
      this.service.init(getContext(this) as common.UIAbilityContext);
      const config: AgentSshConfig = this.service.getConfig();
      this.sshEnabled = config.enabled;
      this.hostText = config.host;
      this.portText = config.port.toString();
      this.usernameText = config.username;
      this.fingerprintText = config.fingerprint;
      this.cwdText = config.defaultCwd;
      this.credentialReady = this.service.hasCredentials();
      if (this.service.getLastError().length > 0) { this.feedback(this.service.getLastError(), true); }
    } catch (error) { this.feedback('读取 SSH 设置失败：' + (error as Error).message, true); }
  }

  aboutToDisappear(): void { this.clearInputs(); }

  private clearInputs(): void {
    this.passwordText = '';
    this.keyText = '';
    this.passphraseText = '';
  }

  private feedback(text: string, failed: boolean = false): void { this.message = text; this.failed = failed; }

  private async saveSettings(): Promise<void> {
    this.busy = true;
    try {
      const config: AgentSshConfig = new AgentSshConfig();
      config.enabled = this.sshEnabled;
      config.host = this.hostText.trim();
      config.port = Number(this.portText.trim());
      config.username = this.usernameText.trim();
      config.fingerprint = this.fingerprintText.trim().replace(/=+$/, '');
      config.defaultCwd = this.cwdText.trim();
      await this.service.save(config);
      this.credentialReady = this.service.hasCredentials();
      this.feedback(this.credentialReady ? '服务器设置已保存，本次凭据仍可用' : '服务器设置已保存；请设置本次连接凭据');
    } catch (error) { this.feedback('保存失败：' + (error as Error).message, true); }
    finally { this.busy = false; }
  }

  private setCredentials(): void {
    try {
      const saved: AgentSshConfig = this.service.getConfig();
      if (!saved.enabled || saved.host !== this.hostText.trim() || saved.port !== Number(this.portText.trim()) ||
        saved.username !== this.usernameText.trim() || saved.fingerprint !== this.fingerprintText.trim().replace(/=+$/, '')) {
        throw new Error('请先保存并启用当前服务器设置，再设置本次凭据');
      }
      this.service.setCredentials(this.useKey ? '' : this.passwordText,
        this.useKey ? this.keyText : '', this.useKey ? this.passphraseText : '');
      this.clearInputs();
      this.credentialReady = true;
      this.feedback('凭据已存入本次应用内存；重启应用后需重新输入');
    } catch (error) { this.feedback((error as Error).message, true); }
  }

  build() {
    Scroll() {
      Column({ space: 12 }) {
        Text('远程 SSH 设置').fontSize(22).fontWeight(FontWeight.Bold).fontColor('#EDF3F8')
        Text('仅对已配置服务器运行非交互命令；不依赖手机安装 ssh 或 Bash。').fontSize(13).fontColor('#98AABD')
        Row() {
          Text('启用远程 SSH').layoutWeight(1).fontColor('#EDF3F8')
          Toggle({ type: ToggleType.Switch, isOn: this.sshEnabled }).selectedColor('#72DCC6').onChange((value: boolean) => { this.sshEnabled = value; })
        }
        TextInput({ placeholder: '主机名或 IP', text: this.hostText }).backgroundColor('#202E3D').fontColor('#EDF3F8').placeholderColor('#98AABD').onChange((value: string) => { this.hostText = value; })
        TextInput({ placeholder: '端口（默认 22）', text: this.portText }).type(InputType.Number).backgroundColor('#202E3D').fontColor('#EDF3F8').placeholderColor('#98AABD').onChange((value: string) => { this.portText = value; })
        TextInput({ placeholder: 'SSH 用户名', text: this.usernameText }).backgroundColor('#202E3D').fontColor('#EDF3F8').placeholderColor('#98AABD').onChange((value: string) => { this.usernameText = value; })
        TextInput({ placeholder: 'SHA256: 主机指纹（必填）', text: this.fingerprintText }).backgroundColor('#202E3D').fontColor('#EDF3F8').placeholderColor('#98AABD').onChange((value: string) => { this.fingerprintText = value; })
        Text('先向服务器管理员核实 SHA256 主机指纹。指纹不符会在发送凭据前拒绝连接，不会自动信任新主机。').fontSize(12).fontColor('#98AABD')
        TextInput({ placeholder: '远程默认目录（可选，POSIX 路径）', text: this.cwdText }).backgroundColor('#202E3D').fontColor('#EDF3F8').placeholderColor('#98AABD').onChange((value: string) => { this.cwdText = value; })
        Button('保存服务器设置').backgroundColor('#72DCC6').fontColor('#111C27').enabled(!this.busy).onClick(() => { this.saveSettings(); })
        Divider().color('#202E3D')
        Text(this.credentialReady ? '本次凭据：已设置' : '本次凭据：未设置').fontSize(16).fontColor('#EDF3F8')
        Text('凭据不会写入工作区、设置文件或聊天记录。退出设置页会清空尚未提交的输入；已提交凭据仅保留至应用进程结束或手动清除。').fontSize(12).fontColor('#98AABD')
        Row() {
          Text('使用私钥认证').layoutWeight(1).fontColor('#EDF3F8')
          Toggle({ type: ToggleType.Switch, isOn: this.useKey }).selectedColor('#72DCC6').onChange((value: boolean) => { this.useKey = value; this.clearInputs(); })
        }
        if (this.useKey) {
          TextArea({ placeholder: '完整 PEM / OpenSSH 私钥（仅本次内存）', text: this.keyText })
            .height(150).backgroundColor('#202E3D').fontColor('#EDF3F8').placeholderColor('#98AABD').onChange((value: string) => { this.keyText = value; })
          TextInput({ placeholder: '私钥口令（如有）', text: this.passphraseText }).type(InputType.Password)
            .backgroundColor('#202E3D').fontColor('#EDF3F8').placeholderColor('#98AABD').onChange((value: string) => { this.passphraseText = value; })
        } else {
          TextInput({ placeholder: 'SSH 密码（仅本次内存）', text: this.passwordText }).type(InputType.Password)
            .backgroundColor('#202E3D').fontColor('#EDF3F8').placeholderColor('#98AABD').onChange((value: string) => { this.passwordText = value; })
        }
        Row({ space: 12 }) {
          Button('设置本次凭据').backgroundColor('#72DCC6').fontColor('#111C27').enabled(!this.busy).onClick(() => { this.setCredentials(); })
          Button('清除本次凭据').backgroundColor('#202E3D').fontColor('#EDF3F8').enabled(!this.busy).onClick(() => {
            this.service.clearCredentials(); this.clearInputs(); this.credentialReady = false;
            this.feedback('本次凭据已清除；已经发出的远程命令不会因此撤销');
          })
        }
        Text('保存设置并提交凭据后，可在 Agent 聊天中使用 phone_ssh。停止命令会关闭连接并尝试发送 TERM，远端副作用或脱离会话的进程仍可能继续。').fontSize(12).fontColor('#98AABD')
        if (this.message.length > 0) { Text(this.message).fontSize(13).fontColor(this.failed ? '#FCA5A5' : '#72DCC6') }
      }.padding(16).width('100%').alignItems(HorizontalAlign.Start).backgroundColor('#111C27')
    }.width('100%').height('100%').backgroundColor('#111C27')
  }
}
