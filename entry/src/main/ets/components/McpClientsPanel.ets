import { McpServer } from '../hdc/McpServer';
import { McpClient, CreatedMcpClient } from '../hdc/McpAccess';
import { pasteboard } from '@kit.BasicServicesKit';

@Component
export struct McpClientsPanel {
  server: McpServer | null = null;
  @Prop running: boolean = false;
  @State private expanded: boolean = false;
  @State private clients: McpClient[] = [];
  @State private nameText: string = '';
  @State private appsText: string = '';
  @State private scopeIndex: number = 0;
  @State private configuration: string = '';
  @State private errorText: string = '';
  @State private saving: boolean = false;
  aboutToAppear(): void { this.refresh(); }
  private async refresh(): Promise<void> {
    if (this.server === null) { return; }
    try { this.clients = await this.server.listClients(); }
    catch (error) { this.errorText = (error as Error).message; }
  }
  private async createCredential(): Promise<void> {
    if (this.server === null || this.saving) { return; }
    this.saving = true; this.errorText = '';
    try {
      const scopes: string[] = this.scopeIndex === 0 ? ['observe'] : this.scopeIndex === 1 ?
        ['observe', 'control', 'scripts', 'apps'] : ['observe', 'control', 'scripts', 'apps', 'files', 'shell'];
      const apps: string[] = this.appsText.split(/[\s,]+/).filter((s: string): boolean => s.length > 0);
      const result: CreatedMcpClient = await this.server.createClient(this.nameText, scopes, apps);
      this.configuration = '{"mcpServers":{"hdcctl":{"type":"http","url":' + JSON.stringify(this.server.url()) +
        ',"headers":{"Authorization":' + JSON.stringify('Bearer ' + result.token) + '}}}}';
      this.nameText = ''; await this.refresh();
    } catch (error) { this.errorText = (error as Error).message; }
    finally { this.saving = false; }
  }
  private async revoke(id: string): Promise<void> {
    if (this.server === null) { return; }
    try { await this.server.revokeClient(id); await this.refresh(); }
    catch (error) { this.errorText = (error as Error).message; }
  }
  private async copy(): Promise<void> {
    try {
      await pasteboard.getSystemPasteboard().setData(pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, this.configuration));
      this.getUIContext().getPromptAction().showToast({ message: '配置已复制' });
    } catch (error) { this.errorText = (error as Error).message; }
  }
  build() {
    Column({ space: 10 }) {
      Row() {
        Text('客户端授权').fontSize(17).fontWeight(FontWeight.Medium).fontColor($r('app.color.v2_text'))
        Blank()
        Button(this.expanded ? '收起' : '管理').height(48).backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text'))
          .onClick((): void => { this.expanded = !this.expanded; this.refresh(); })
      }.width('100%')
      if (this.expanded) {
        Text('为每个客户端创建独立凭证，有效期 30 天；撤销时停止该客户端的运行。').fontSize(12).fontColor($r('app.color.v2_muted')).width('100%')
        TextInput({ text: this.nameText, placeholder: '客户端名称，例如电脑助手' }).height(48)
          .backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).onChange((s: string): void => { this.nameText = s; })
        Select([{ value: '观察：截屏与读取界面' }, { value: '自动化：控制界面、脚本、应用' }, { value: '高级：另含文件与 Shell' }])
          .selected(this.scopeIndex).onSelect((index: number): void => { this.scopeIndex = index; })
        TextInput({ text: this.appsText, placeholder: '允许的应用包名，留空表示全部' }).height(48)
          .backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).onChange((s: string): void => { this.appsText = s; })
        Button(this.running ? '创建授权' : '请先启动 MCP 服务').height(48).backgroundColor($r('app.color.v2_accent')).fontColor($r('app.color.v2_accent_text'))
          .enabled(this.running && !this.saving && this.nameText.trim().length > 0).onClick((): void => { this.createCredential(); })
        if (this.configuration) {
          Text('凭证仅在此显示一次，请复制保存。').fontSize(12).fontColor($r('app.color.v2_muted')).width('100%')
          Text(this.configuration).fontSize(11).fontFamily('monospace').fontColor($r('app.color.v2_text')).copyOption(CopyOptions.InApp).width('100%')
          Row({ space: 8 }) {
            Button('复制配置').height(48).onClick((): void => { this.copy(); })
            Button('已保存，隐藏').height(48).onClick((): void => { this.configuration = ''; })
          }
        }
        if (this.errorText) { Text(this.errorText).fontColor($r('app.color.v2_error')).width('100%') }
        ForEach(this.clients, (client: McpClient) => {
          Row({ space: 8 }) {
            Column({ space: 4 }) {
              Text(client.name).fontColor($r('app.color.v2_text')).width('100%')
              Text(client.revokedAt ? '已撤销' : client.expiresAt < Date.now() ? '已过期' : client.scopes.join(' · '))
                .fontSize(11).fontColor($r('app.color.v2_muted')).width('100%')
            }.layoutWeight(1)
            if (!client.revokedAt && client.expiresAt > Date.now()) {
              Button('撤销').height(48).backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_error'))
                .onClick((): void => { this.revoke(client.id); })
            }
          }.width('100%').padding({ top: 8, bottom: 8 })
        }, (client: McpClient): string => client.id + ':' + client.revokedAt)
      }
    }.padding(14).width('100%').backgroundColor($r('app.color.v2_surface')).borderRadius(16)
  }
}
