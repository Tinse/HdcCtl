import { common } from '@kit.AbilityKit';
import { pasteboard } from '@kit.BasicServicesKit';
import { fileIo, picker } from '@kit.CoreFileKit';
import { ChatService } from '../chat/ChatService';
import { ChatModel, ChatSession, chatStateLabel } from '../chat/ChatTypes';
import { AiMessage, ToolCall } from '../hdc/AiAgent';
import { errText } from '../hdc/HdcClient';

class ChatBlock {
  code: boolean = false;
  language: string = '';
  text: string = '';
}
function messageBlocks(text: string): ChatBlock[] {
  const result: ChatBlock[] = [];
  const parts: string[] = text.split('```');
  for (let i: number = 0; i < parts.length; i++) {
    const block: ChatBlock = new ChatBlock(); block.code = i % 2 === 1;
    if (block.code) {
      const line: number = parts[i].indexOf('\n');
      block.language = line >= 0 ? parts[i].slice(0, line).trim() : '';
      block.text = line >= 0 ? parts[i].slice(line + 1) : parts[i];
    } else { block.text = parts[i]; }
    if (block.text.trim().length > 0) { result.push(block); }
  }
  return result;
}
function copyChatText(text: string): void {
  pasteboard.getSystemPasteboard().setData(pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text)).catch((): void => {});
}
/** Stable observable row identity is required by ForEach. Replacing plain
 * snapshots with the same key leaves its retained child reading the old object. */
@Observed
class ChatDisplayMessage {
  id: string = '';
  state: string = '';
  role: string = '';
  content: string = '';
  contentRevision: number = 0;
  toolCalls: ToolCall[] = [];
  toolCallId: string = '';
  name: string = '';
  imageB64: string = '';
  time: number = 0;
  durationMs: number = 0;
  isError: boolean = false;

  update(message: AiMessage): void {
    if (this.content !== message.content) { this.content = message.content; this.contentRevision++; }
    this.id = message.id; this.state = message.state; this.role = message.role;
    this.toolCalls = message.toolCalls.slice(); this.toolCallId = message.toolCallId;
    this.name = message.name; this.imageB64 = message.imageB64;
    this.time = message.time; this.durationMs = message.durationMs; this.isError = message.isError;
  }
}

@Component
struct ChatMessageCard {
  @ObjectLink message: ChatDisplayMessage;
  @State expanded: boolean = false;
  onBranch: (id: string, text: string) => void = () => {};
  onSaveScript: ((source: string, language: string) => void) | null = null;

  build() {
    Column({ space: 8 }) {
      if (this.message.role === 'tool') {
        Row({ space: 8 }) {
          Text(this.message.isError ? '!' : '↗').fontColor(this.message.isError ? $r('app.color.v2_error') : $r('app.color.v2_accent'))
          Text(this.message.name).fontSize(13).fontWeight(FontWeight.Medium).layoutWeight(1)
          Text(this.message.state === 'running' ? '执行中' : this.message.state === 'completed' ? '已完成 · ' + this.message.durationMs + ' ms' : chatStateLabel(this.message.state))
            .id('chat-tool-state-' + this.message.toolCallId)
            .fontSize(11).fontColor($r('app.color.v2_muted'))
          Button(this.expanded ? '收起' : '详情').backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).height(40).fontSize(12).onClick(() => { this.expanded = !this.expanded; })
        }.width('100%')
        if (this.expanded) {
          Text(this.message.content).fontSize(12).copyOption(CopyOptions.LocalDevice).width('100%')
          if (this.message.imageB64.length > 0) { Image('data:image/jpeg;base64,' + this.message.imageB64).width('100%').constraintSize({ maxHeight: 380 }).objectFit(ImageFit.Contain) }
          Button('复制完整结果').backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).height(40).fontSize(12).onClick(() => copyChatText(this.message.content))
        }
      } else {
        Row() {
          Text(this.message.role === 'user' ? '你' : 'HdcCtl').fontSize(12).fontWeight(FontWeight.Medium)
          Blank()
          Text(this.message.time > 0 ? new Date(this.message.time).toLocaleTimeString() : '').fontSize(10).fontColor($r('app.color.v2_muted'))
        }.width('100%')
        ForEach(messageBlocks(this.message.content), (block: ChatBlock, index: number) => {
          if (block.code) {
            Column({ space: 7 }) {
              Row() {
                Text(block.language || '代码').fontSize(11).fontColor($r('app.color.v2_muted'))
                Blank()
                Button('复制').backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).height(40).fontSize(11).onClick(() => copyChatText(block.text))
                if (this.onSaveScript !== null) {
                  Button('保存为脚本').backgroundColor($r('app.color.v2_accent')).fontColor($r('app.color.v2_accent_text')).height(48).fontSize(11).onClick(() => { if (this.onSaveScript !== null) { this.onSaveScript(block.text, block.language); } })
                }
              }.width('100%')
              Text(block.text).fontFamily('monospace').fontSize(12).copyOption(CopyOptions.LocalDevice).width('100%')
            }.width('100%').padding(10).borderRadius(10).backgroundColor($r('app.color.v2_bg'))
          } else {
            Text(block.text).fontSize(15).lineHeight(23).copyOption(CopyOptions.LocalDevice).width('100%')
          }
        }, (_block: ChatBlock, index: number): string => this.message.id + ':' + index + ':' + this.message.contentRevision)
        if (this.message.content.length === 0 && this.message.state === 'streaming') { Text('正在生成…').fontSize(13).fontColor($r('app.color.v2_muted')) }
        if (this.message.toolCalls.length > 0) {
          Text('调用 ' + this.message.toolCalls.map((call: ToolCall): string => call.name).join('、')).fontSize(12).fontColor($r('app.color.v2_accent'))
          if (this.expanded) {
            ForEach(this.message.toolCalls, (call: ToolCall) => { Text(call.name + '\n' + call.args).fontSize(12).fontFamily('monospace').copyOption(CopyOptions.LocalDevice) }, (call: ToolCall): string => call.id)
          }
          Button(this.expanded ? '收起参数' : '查看参数').backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).height(40).fontSize(11).onClick(() => { this.expanded = !this.expanded; })
        }
        Row({ space: 10 }) {
          Button('复制').backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).height(40).fontSize(11).onClick(() => copyChatText(this.message.content))
          if (this.message.role === 'user') { Button('编辑并分支').backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).height(40).fontSize(11).onClick(() => this.onBranch(this.message.id, this.message.content)) }
          if (this.message.state !== 'completed') { Text(chatStateLabel(this.message.state)).fontSize(11).fontColor($r('app.color.v2_muted')) }
        }.width('100%')
      }
    }.width('100%').alignItems(HorizontalAlign.Start).padding(14).borderRadius(16)
      .backgroundColor(this.message.role === 'user' ? $r('app.color.v2_card') : $r('app.color.v2_surface'))
      .foregroundColor($r('app.color.v2_text'))
  }
}

@Component
export struct ChatWorkspace {
  service: ChatService = ChatService.existing();
  @Prop dark: boolean = false;
  onSaveScript: ((source: string, language: string) => void) | null = null;
  @State private sessions: ChatSession[] = [];
  @State private messages: ChatDisplayMessage[] = [];
  @State private title: string = '新对话';
  @State private draft: string = '';
  @State private currentId: string = '';
  @State private currentState: string = 'idle';
  @State private deleted: boolean = false;
  @State private currentBusy: boolean = false;
  @State private activeTitle: string = '';
  @State private status: string = '';
  @State private feedback: string = '';
  @State private historyOpen: boolean = false;
  @State private menuOpen: boolean = false;
  @State private modelOpen: boolean = false;
  @State private query: string = '';
  @State private scope: string = 'recent';
  @State private renameText: string = '';
  @State private models: ChatModel[] = [];
  @State private modelName: string = '';
  @State private modelIndex: number = 0;
  @State private editModelId: string = '';
  @State private editName: string = '';
  @State private editBase: string = '';
  @State private editModel: string = '';
  @State private editKey: string = '';
  @State private editVision: boolean = false;
  @State private editTools: boolean = true;
  @State private editBudget: string = '48000';
  @State private editSteps: string = '15';
  @State private branchId: string = '';
  @State private branchText: string = '';
  @State private visibleCount: number = 60;
  @State private hasEarlier: boolean = false;
  @State private newContent: boolean = false;
  private following: boolean = true;
  private scroller: Scroller = new Scroller();
  private unsubscribe: (() => void) | null = null;
  private searchTimer: number = -1;
  private displayed: Map<string, ChatDisplayMessage> = new Map<string, ChatDisplayMessage>();

  aboutToAppear(): void {
    this.unsubscribe = this.service.subscribe((): void => this.sync());
    this.service.initialize().then((): void => this.sync()).catch((error: Error): void => { this.feedback = errText(error); });
    this.sync();
  }
  aboutToDisappear(): void {
    if (this.unsubscribe !== null) { this.unsubscribe(); this.unsubscribe = null; }
    if (this.searchTimer !== -1) { clearTimeout(this.searchTimer); }
    this.service.flushDraft().catch((): void => {});
  }
  private sync(): void {
    this.sessions = this.service.sessions.slice(); this.models = this.service.models.slice();
    this.currentId = this.service.current === null ? '' : this.service.current.id;
    this.title = this.service.current === null ? '新对话' : this.service.current.title;
    this.currentState = this.service.current === null ? 'idle' : this.service.current.state;
    this.deleted = this.service.current !== null && this.service.current.deletedAt > 0;
    this.currentBusy = this.currentId.length > 0 && this.service.isBusy(this.currentId);
    this.activeTitle = this.service.activeTitle(); this.status = this.service.status;
    this.draft = this.service.draft;
    this.hasEarlier = this.service.messages.length > this.visibleCount;
    const visible: ChatDisplayMessage[] = [];
    const retained: Map<string, ChatDisplayMessage> = new Map<string, ChatDisplayMessage>();
    for (const message of this.service.messages.slice(-this.visibleCount)) {
      let row: ChatDisplayMessage | undefined = this.displayed.get(message.id);
      if (row === undefined) { row = new ChatDisplayMessage(); }
      row.update(message); visible.push(row); retained.set(message.id, row);
    }
    this.displayed = retained; this.messages = visible;
    this.modelIndex = Math.max(0, this.models.findIndex((model: ChatModel): boolean => model.id === this.service.selectedModelId));
    this.modelName = this.models.length > 0 ? this.models[this.modelIndex].name : '配置模型';
    if (this.service.error) { this.feedback = this.service.error; }
    if (this.following) { setTimeout((): void => { this.scroller.scrollEdge(Edge.Bottom); }, 20); }
    else if (this.currentBusy) { this.newContent = true; }
  }
  private work(action: () => Promise<void>): void {
    this.feedback = '';
    action().then((): void => this.sync()).catch((error: Error): void => { this.feedback = errText(error); });
  }
  private openSession(id: string): void {
    this.historyOpen = false; this.menuOpen = false; this.visibleCount = 60; this.following = true;
    this.work(async (): Promise<void> => { await this.service.select(id); });
  }
  private search(): void {
    if (this.searchTimer !== -1) { clearTimeout(this.searchTimer); }
    this.searchTimer = setTimeout((): void => { this.work(async (): Promise<void> => { await this.service.refresh(this.query, this.scope); }); }, 250);
  }
  private editProfile(fresh: boolean = false): void {
    const model: ChatModel = !fresh && this.models.length > 0 ? this.models[this.modelIndex] : new ChatModel();
    this.editModelId = model.id; this.editName = model.name; this.editBase = model.baseUrl; this.editModel = model.model;
    this.editKey = ''; this.editVision = model.vision; this.editTools = model.tools;
    this.editBudget = model.contextChars.toString(); this.editSteps = model.maxSteps.toString(); this.modelOpen = true;
  }
  private profile(): ChatModel {
    const model: ChatModel = new ChatModel(); model.id = this.editModelId; model.name = this.editName.trim();
    model.baseUrl = this.editBase.trim(); model.model = this.editModel.trim(); model.vision = this.editVision;
    model.tools = this.editTools; model.contextChars = Number(this.editBudget); model.maxSteps = Number(this.editSteps); return model;
  }
  private confirmTrash(): void {
    const id: string = this.currentId; const busy: boolean = this.currentBusy;
    AlertDialog.show({ title: busy ? '停止并删除此会话？' : '移入回收站？',
      message: busy ? '先停止此会话并等待在途操作结束，再移入回收站。' : '历史记录会保留在回收站，可恢复或永久删除。',
      primaryButton: { value: '取消', action: (): void => {} },
      secondaryButton: { value: busy ? '停止后删除' : '移入回收站', action: (): void => { this.menuOpen = false; this.work(async (): Promise<void> => { await this.service.trash(id, busy); }); } }
    });
  }
  private async exportFile(format: string): Promise<void> {
    const text: string = await this.service.exportConversation(this.currentId, format);
    const options: picker.DocumentSaveOptions = new picker.DocumentSaveOptions();
    options.newFileNames = [this.title.replace(/[\\/:*?"<>|]/g, '_') + '.' + (format === 'json' ? 'json' : 'md')];
    const paths: string[] = await new picker.DocumentViewPicker(getContext(this) as common.UIAbilityContext).save(options);
    if (paths.length === 0) { return; }
    const file: fileIo.File = fileIo.openSync(paths[0], fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
    try { fileIo.writeSync(file.fd, text); } finally { fileIo.closeSync(file); }
    this.feedback = '已导出正文；密钥、工具原始参数和截图不包含在内。';
  }

  @Builder
  private HistoryPanel() {
    Column({ space: 10 }) {
      TextInput({ text: this.query, placeholder: '搜索标题与消息正文' }).backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).placeholderColor($r('app.color.v2_muted')).id('history-search').onChange((value: string): void => { this.query = value; this.search(); })
      Row({ space: 8 }) {
        Button('最近').backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).height(40).id('history-recent').onClick(() => { this.scope = 'recent'; this.search(); })
        Button('归档').backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).height(40).id('history-archive').onClick(() => { this.scope = 'archive'; this.search(); })
        Button('回收站').backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).height(40).id('history-trash').onClick(() => { this.scope = 'trash'; this.search(); })
      }
      List({ space: 7 }) {
        ForEach(this.sessions, (session: ChatSession) => {
          ListItem() {
            Column({ space: 5 }) {
              Row() { Text((session.pinnedAt > 0 ? '置顶 · ' : '') + session.title).fontSize(15).maxLines(1).layoutWeight(1); Text(chatStateLabel(session.state)).fontSize(10).fontColor($r('app.color.v2_muted')) }.width('100%')
              Text(session.preview || '暂无回复').fontSize(12).maxLines(2).fontColor($r('app.color.v2_muted')).width('100%')
            }.width('100%').padding(14).backgroundColor($r('app.color.v2_surface')).borderRadius(12).id('history-item-' + session.id).onClick(() => this.openSession(session.id))
          }
        }, (session: ChatSession): string => session.id)
        if (this.sessions.length === 0) { ListItem() { Text('这里还没有会话').fontColor($r('app.color.v2_muted')).padding(25) } }
        if (this.service.hasMoreSessions) { ListItem() { Button('加载更多').backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).height(40).onClick(() => this.work(async (): Promise<void> => { await this.service.refresh(this.query, this.scope, true); })) } }
      }.layoutWeight(1).width('100%')
    }.width('100%').layoutWeight(1)
  }

  @Builder
  private ModelPanel() {
    Scroll() {
      Column({ space: 12 }) {
        Row() { Text('模型配置').fontSize(18).fontWeight(FontWeight.Bold); Blank(); Button('关闭').backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).height(40).id('model-close').onClick(() => { this.modelOpen = false; }) }.width('100%')
        TextInput({ text: this.editName, placeholder: '配置名称' }).backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).placeholderColor($r('app.color.v2_muted')).id('model-name').onChange((v: string) => { this.editName = v; })
        TextInput({ text: this.editBase, placeholder: 'Base URL' }).backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).placeholderColor($r('app.color.v2_muted')).id('model-base').onChange((v: string) => { this.editBase = v; })
        TextInput({ text: this.editModel, placeholder: '服务商模型 ID' }).backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).placeholderColor($r('app.color.v2_muted')).id('model-id').onChange((v: string) => { this.editModel = v; })
        TextInput({ text: this.editKey, placeholder: 'API Key（留空保留已有密钥）' }).backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).placeholderColor($r('app.color.v2_muted')).id('model-key').type(InputType.Password).onChange((v: string) => { this.editKey = v; })
        Text('密钥保存在系统安全存储。模型能力请按供应商说明选择，更改仅影响下一轮。').fontSize(12).fontColor($r('app.color.v2_muted'))
        Row() { Text('支持视觉').layoutWeight(1); Toggle({ type: ToggleType.Switch, isOn: this.editVision }).id('model-vision').selectedColor($r('app.color.v2_accent')).onChange((v: boolean) => { this.editVision = v; }) }.width('100%')
        Row() { Text('支持工具调用 / 操作设备').layoutWeight(1); Toggle({ type: ToggleType.Switch, isOn: this.editTools }).id('model-tools').selectedColor($r('app.color.v2_accent')).onChange((v: boolean) => { this.editTools = v; }) }.width('100%')
        Text('上下文字符预算').fontSize(12).fontColor($r('app.color.v2_muted')).width('100%')
        TextInput({ text: this.editBudget, placeholder: '上下文字符预算' }).backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).placeholderColor($r('app.color.v2_muted')).id('model-budget').type(InputType.Number).onChange((v: string) => { this.editBudget = v; })
        Text('每轮最大步骤数').fontSize(12).fontColor($r('app.color.v2_muted')).width('100%')
        TextInput({ text: this.editSteps, placeholder: '每轮最大步骤数' }).backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).placeholderColor($r('app.color.v2_muted')).id('model-steps').type(InputType.Number).onChange((v: string) => { this.editSteps = v; })
        Row({ space: 8 }) {
          Button('保存配置').backgroundColor($r('app.color.v2_accent')).fontColor($r('app.color.v2_accent_text')).height(48).id('model-save').onClick(() => this.work(async (): Promise<void> => { await this.service.saveModel(this.profile(), this.editKey); this.editKey = ''; this.modelOpen = false; }))
          Button('测试连接').backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).height(40).id('model-test').onClick(() => this.work(async (): Promise<void> => { this.feedback = await this.service.testModel(this.profile(), this.editKey); }))
          Button('新增').backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).height(40).id('model-new').onClick(() => this.editProfile(true))
        }
        if (this.editModelId.length > 0 && this.models.length > 1) { Button('删除此配置').backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).height(40).id('model-delete').onClick(() => this.work(async (): Promise<void> => { await this.service.deleteModel(this.editModelId); this.modelOpen = false; })) }
      }.width('100%').padding(4)
    }.layoutWeight(1).width('100%')
  }

  @Builder
  private ConversationMenu() {
    Column({ space: 9 }) {
      if (this.deleted) {
        Button('恢复会话').backgroundColor($r('app.color.v2_accent')).fontColor($r('app.color.v2_accent_text')).height(48).id('chat-restore').onClick(() => this.work(async (): Promise<void> => { await this.service.restore(this.currentId); this.menuOpen = false; }))
        Button('永久删除').backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).height(40).id('chat-purge').onClick(() => {
          AlertDialog.show({ title: '永久删除此会话？', message: '正文、工具记录及草稿将无法恢复。',
            primaryButton: { value: '取消', action: (): void => {} },
            secondaryButton: { value: '永久删除', action: (): void => { this.work(async (): Promise<void> => { await this.service.purge(this.currentId); this.menuOpen = false; }); } } });
        })
      } else {
        Row({ space: 6 }) {
          TextInput({ text: this.renameText, placeholder: '会话标题' }).backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).placeholderColor($r('app.color.v2_muted')).id('chat-rename-input').layoutWeight(1).onChange((v: string) => { this.renameText = v; })
          Button('重命名').backgroundColor($r('app.color.v2_accent')).fontColor($r('app.color.v2_accent_text')).height(48).id('chat-rename').onClick(() => this.work(async (): Promise<void> => { await this.service.rename(this.currentId, this.renameText); }))
        }.width('100%')
        Row({ space: 6 }) {
          Button(this.service.current !== null && this.service.current.pinnedAt > 0 ? '取消置顶' : '置顶').backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).height(40).id('chat-pin').onClick(() => this.work(async (): Promise<void> => { await this.service.pin(this.currentId); }))
          Button(this.service.current !== null && this.service.current.archivedAt > 0 ? '取消归档' : '归档').backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).height(40).id('chat-archive').enabled(!this.currentBusy).onClick(() => this.work(async (): Promise<void> => { await this.service.archive(this.currentId); this.menuOpen = false; }))
          Button('删除').backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).height(40).id('chat-delete').onClick(() => this.confirmTrash())
        }
      }
      Row({ space: 8 }) { Button('导出 Markdown').backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).height(40).id('chat-export-markdown').onClick(() => this.work(async (): Promise<void> => { await this.exportFile('md'); })); Button('导出 JSON').backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).height(40).id('chat-export-json').onClick(() => this.work(async (): Promise<void> => { await this.exportFile('json'); })) }
    }.width('100%').padding(12).backgroundColor($r('app.color.v2_surface')).borderRadius(14)
  }

  build() {
    Column({ space: 10 }) {
      Row({ space: 8 }) {
        Button(this.historyOpen ? '返回' : '历史').backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).height(40).id('chat-history').fontSize(13).onClick(() => { this.historyOpen = !this.historyOpen; this.modelOpen = false; this.menuOpen = false; if (this.historyOpen) { this.search(); } })
        Text(this.title).fontSize(19).fontWeight(FontWeight.Bold).maxLines(1).layoutWeight(1)
        Button('新建').backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).height(40).id('chat-new').fontSize(13).onClick(() => { this.historyOpen = false; this.menuOpen = false; this.following = true; this.work(async (): Promise<void> => { await this.service.newChat(); }); })
        if (this.currentId.length > 0 && !this.historyOpen) { Button('更多').backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).height(40).id('chat-more').fontSize(13).onClick(() => { this.renameText = this.title; this.menuOpen = !this.menuOpen; }) }
      }.width('100%')
      if (this.feedback.length > 0) { Text(this.feedback).fontSize(12).fontColor($r('app.color.v2_warning')).width('100%').onClick(() => { this.feedback = ''; }) }
      if (this.modelOpen) { this.ModelPanel() }
      else if (this.historyOpen) { this.HistoryPanel() }
      else {
        if (this.menuOpen) { this.ConversationMenu() }
        if (this.activeTitle.length > 0) {
          Row({ space: 6 }) {
            Text(this.service.activeSessionId() === this.currentId ? this.status || '准备执行…' : '正在处理：' + this.activeTitle).fontSize(12).layoutWeight(1).maxLines(1)
            if (this.service.activeSessionId() !== this.currentId) { Button('查看').backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).height(40).fontSize(11).onClick(() => this.openSession(this.service.activeSessionId())) }
          }.width('100%').padding(8).borderRadius(10).backgroundColor($r('app.color.v2_card'))
        }
        List({ space: 10, scroller: this.scroller }) {
          if (this.hasEarlier) { ListItem() { Button('加载更早消息').backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).height(40).onClick(() => { this.following = false; this.visibleCount += 60; this.sync(); }) } }
          if (this.messages.length === 0) {
            ListItem() { Column({ space: 12 }) { Text('从一句话开始').fontSize(24).fontWeight(FontWeight.Bold); Text('对话会自动保存。你可以随时切换历史，正在执行的任务会继续。').fontSize(14).fontColor($r('app.color.v2_muted')).textAlign(TextAlign.Center) }.width('100%').padding({ top: 70, bottom: 50, left: 25, right: 25 }) }
          }
          ForEach(this.messages, (message: ChatDisplayMessage) => {
            ListItem() { ChatMessageCard({ message: message, onSaveScript: this.onSaveScript, onBranch: (id: string, text: string): void => { this.branchId = id; this.branchText = text; } }) }
          }, (message: ChatDisplayMessage): string => message.id)
          if (!this.currentBusy && this.currentState !== 'idle' && this.currentState !== 'completed') {
            ListItem() { Text(chatStateLabel(this.currentState) + '。继续前请检查当前状态。').fontSize(12).fontColor($r('app.color.v2_warning')).padding(10) }
          }
        }.layoutWeight(1).width('100%').onTouch((event: TouchEvent) => { if (event.type === TouchType.Down) { this.following = false; } }).onReachEnd(() => { this.following = true; this.newContent = false; })
        if (this.newContent) { Button('↓ 有新内容').backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).height(40).fontSize(12).onClick(() => { this.following = true; this.newContent = false; this.scroller.scrollEdge(Edge.Bottom); }) }
        if (this.branchId.length > 0) {
          TextArea({ text: this.branchText, placeholder: '编辑后保存到新分支，原会话保持不变' }).backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).placeholderColor($r('app.color.v2_muted')).id('chat-branch-input').height(95).onChange((v: string) => { this.branchText = v; })
          Row({ space: 8 }) { Button('取消编辑').backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).height(40).onClick(() => { this.branchId = ''; }); Button('创建分支草稿').backgroundColor($r('app.color.v2_accent')).fontColor($r('app.color.v2_accent_text')).height(48).id('chat-create-branch').onClick(() => this.work(async (): Promise<void> => { await this.service.branch(this.branchId, this.branchText); this.branchId = ''; })) }
        } else if (!this.deleted) {
          Row({ space: 6 }) {
            Select(this.models.map((model: ChatModel): SelectOption => { return { value: model.name }; })).backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).id('chat-model-selector').selected(this.modelIndex).value(this.modelName).font({ size: 12 }).layoutWeight(1).onSelect((index: number) => this.work(async (): Promise<void> => { await this.service.chooseModel(this.models[index].id); }))
            Button('模型设置').backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).height(40).id('chat-model-settings').fontSize(12).onClick(() => this.editProfile())
          }.width('100%')
          TextArea({ text: this.draft, placeholder: this.currentBusy ? '先记录下一步，当前任务结束后发送' : '描述问题或希望完成的操作…' }).backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).placeholderColor($r('app.color.v2_muted')).id('chat-input').height(88).fontSize(14).onChange((value: string) => { this.draft = value; this.service.updateDraft(value); })
          Row() {
            Text(this.currentBusy ? chatStateLabel(this.currentState) : '草稿自动保存').fontSize(11).fontColor($r('app.color.v2_muted')).layoutWeight(1)
            if (this.currentBusy) { Button(this.currentState === 'queued' ? '取消排队' : '停止').backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).height(40).id('chat-stop').onClick(() => this.work(async (): Promise<void> => { await this.service.stop(this.currentId); })) }
            else { Button(this.activeTitle.length > 0 ? '加入队列' : '发送').backgroundColor($r('app.color.v2_accent')).fontColor($r('app.color.v2_accent_text')).height(48).id('chat-send').enabled(this.draft.trim().length > 0).onClick(() => { this.following = true; this.work(async (): Promise<void> => { await this.service.send(); }); }) }
          }.width('100%')
        } else { Button('从回收站恢复后继续').backgroundColor($r('app.color.v2_accent')).fontColor($r('app.color.v2_accent_text')).height(48).onClick(() => this.work(async (): Promise<void> => { await this.service.restore(this.currentId); })) }
      }
    }.width('100%').height('100%').padding({ left: 14, right: 14, top: 8, bottom: 10 }).backgroundColor($r('app.color.v2_bg')).foregroundColor($r('app.color.v2_text'))
  }
}
