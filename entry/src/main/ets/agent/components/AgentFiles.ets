import { common } from '@kit.AbilityKit';
import { picker } from '@kit.CoreFileKit';
import { AgentFileStore, AgentFileEntry, AgentTextDocument, AGENT_TEXT_LIMIT } from '../workspace/AgentFileStore';

class WorkbenchDraft {
  workspace: string = '';
  directory: string = '';
  document: AgentTextDocument | null = null;
  text: string = '';
}

/** Independent native file entry; shares the real DSH default workspace. */
@Component
export struct AgentFiles {
  @Prop @Watch('workspaceChanged') workspacePath: string = '';
  @State private directory: string = '';
  @State private entries: AgentFileEntry[] = [];
  @State private selectedPath: string = '';
  @State private editorText: string = '';
  @State private baselineText: string = '';
  @State private editorVisible: boolean = false;
  @State private busy: boolean = false;
  @State private ready: boolean = false;
  @State private message: string = '';
  @State private error: boolean = false;
  @State private action: string = '';
  @State private nameText: string = '';
  private ctx: common.UIAbilityContext | null = null;
  private store: AgentFileStore | null = null;
  private document: AgentTextDocument | null = null;
  private renameEntry: AgentFileEntry | null = null;
  private importUri: string = '';

  aboutToAppear(): void {
    this.ctx = getContext(this) as common.UIAbilityContext;
    this.initialize();
    const draft: WorkbenchDraft | undefined = AppStorage.get<WorkbenchDraft>('agentWorkbenchDraft');
    if (this.ready && draft !== undefined && draft.workspace === this.workspacePath && draft.document !== null) {
      this.directory = draft.directory;
      this.document = draft.document;
      this.selectedPath = draft.document.path;
      this.baselineText = draft.document.text;
      this.editorText = draft.text;
      this.editorVisible = true;
      this.refresh();
      this.feedback(this.dirty() ? '已恢复本次应用运行中的未保存草稿' : '已恢复文件编辑器');
    }
  }

  aboutToDisappear(): void { this.rememberDraft(); }

  private rememberDraft(): void {
    const draft: WorkbenchDraft = new WorkbenchDraft();
    draft.workspace = this.workspacePath;
    draft.directory = this.directory;
    draft.document = this.document;
    draft.text = this.editorText;
    AppStorage.setOrCreate<WorkbenchDraft>('agentWorkbenchDraft', draft);
  }

  private workspaceChanged(): void {
    this.rememberDraft();
    this.clearEditor();
    this.directory = '';
    this.initialize();
  }

  private initialize(): void {
    this.ready = false;
    if (this.ctx === null || this.workspacePath.length === 0) {
      this.feedback('Agent 工作目录尚未准备好', true); return;
    }
    try {
      this.store = new AgentFileStore(this.ctx.filesDir, this.workspacePath);
      this.ready = true;
      this.refresh();
    } catch (e) { this.feedback('工作台未能打开：' + (e as Error).message, true); }
  }

  private refresh(): void {
    if (this.store === null) { return; }
    try { this.entries = this.store.list(this.directory); }
    catch (e) { this.feedback('读取目录失败：' + (e as Error).message, true); }
  }

  private feedback(text: string, error: boolean = false): void { this.message = text; this.error = error; }
  private dirty(): boolean { return this.editorText !== this.baselineText; }
  private canEdit(): boolean { return this.ready && !this.busy; }

  private clearEditor(): void {
    this.document = null;
    this.selectedPath = '';
    this.editorText = '';
    this.baselineText = '';
    this.editorVisible = false;
  }

  private guardDraft(action: () => void): void {
    if (!this.canEdit()) { return; }
    if (!this.dirty()) { action(); return; }
    AlertDialog.show({
      title: '有未保存的草稿',
      message: '继续会放弃「' + this.selectedPath + '」的修改。也可以取消，先保存或另存为新文件。',
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: { value: '放弃修改并继续', fontColor: '#F3A998', action: action }
    });
  }

  private enter(directory: string): void {
    this.guardDraft(() => {
      this.directory = directory;
      this.clearEditor();
      this.cancelAction();
      this.refresh();
      this.rememberDraft();
    });
  }

  private parentDirectory(): string {
    const index: number = this.directory.lastIndexOf('/');
    return index < 0 ? '' : this.directory.slice(0, index);
  }

  private open(entry: AgentFileEntry): void {
    if (entry.blocked) { this.feedback('链接和特殊文件不能在工作台中打开', true); return; }
    if (entry.directory) { this.enter(entry.path); return; }
    if (entry.path === this.selectedPath) { this.editorVisible = true; return; }
    this.guardDraft(() => { this.load(entry.path); });
  }

  private load(relative: string): void {
    if (this.store === null) { return; }
    try {
      const snapshot: AgentTextDocument = this.store.readText(relative);
      this.accept(snapshot);
      this.feedback('已读取完整 UTF-8 文本');
    } catch (e) { this.feedback((e as Error).message, true); }
  }

  private accept(snapshot: AgentTextDocument): void {
    this.document = snapshot;
    this.selectedPath = snapshot.path;
    this.editorText = snapshot.text;
    this.baselineText = snapshot.text;
    this.editorVisible = true;
    this.rememberDraft();
  }

  private save(): void {
    if (!this.canEdit() || this.store === null || this.document === null) { return; }
    try {
      this.accept(this.store.saveText(this.document, this.editorText));
      this.refresh();
      this.feedback('已保存，DSH 可直接读取此文件');
    } catch (e) { this.feedback('未覆盖文件，草稿已保留：' + (e as Error).message, true); }
  }

  private begin(action: string, item: AgentFileEntry | null = null): void {
    if (!this.canEdit()) { return; }
    this.action = action;
    this.renameEntry = item;
    this.nameText = item === null ? '' : item.name;
    if (action === 'file') { this.nameText = '新文件.md'; }
    if (action === 'saveas') { this.nameText = '草稿副本.md'; }
  }

  private cancelAction(): void {
    this.action = '';
    this.renameEntry = null;
    this.importUri = '';
    this.nameText = '';
  }

  private actionTitle(): string {
    if (this.action === 'folder') { return '新建目录'; }
    if (this.action === 'rename') { return '重命名「' + (this.renameEntry === null ? '' : this.renameEntry.name) + '」'; }
    if (this.action === 'import') { return '导入为新文件（同名不会覆盖）'; }
    if (this.action === 'saveas') { return '将当前草稿另存为新文件'; }
    return '新建文件';
  }

  private confirmAction(): void {
    if (!this.canEdit() || this.store === null) { return; }
    if (this.action === 'file' || this.action === 'rename') {
      this.guardDraft(() => { this.performAction(); });
    } else { this.performAction(); }
  }

  private async performAction(): Promise<void> {
    if (!this.canEdit() || this.store === null) { return; }
    this.busy = true;
    try {
      const name: string = this.nameText.trim();
      if (this.action === 'file' || this.action === 'saveas') {
        const content: string = this.action === 'saveas' ? this.editorText : '';
        this.accept(this.store.createFile(this.directory, name, content));
      } else if (this.action === 'folder') {
        this.store.createDirectory(this.directory, name);
      } else if (this.action === 'rename' && this.renameEntry !== null) {
        const oldPath: string = this.renameEntry.path;
        const renamed: string = this.store.rename(this.renameEntry, name);
        if (oldPath === this.selectedPath) { this.load(renamed); }
      } else if (this.action === 'import') {
        await this.store.importDocument(this.importUri, this.directory, name);
      }
      this.cancelAction();
      this.refresh();
      this.feedback('操作完成');
      this.rememberDraft();
    } catch (e) { this.feedback('操作失败：' + (e as Error).message, true); }
    finally { this.busy = false; }
  }

  private confirmDelete(entry: AgentFileEntry): void {
    if (!this.canEdit() || entry.blocked) { return; }
    AlertDialog.show({
      title: entry.directory ? '删除空目录？' : '删除文件？',
      message: '将永久删除「' + entry.name + '」。' + (entry.directory ? '目录必须为空。' : '此操作无法撤销。') +
        (entry.path === this.selectedPath && this.dirty() ? '当前未保存草稿也会被丢弃。' : ''),
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: { value: '删除', fontColor: '#F3A998', action: () => {
        if (this.store === null || !this.canEdit()) { return; }
        try {
          this.store.delete(entry);
          if (entry.path === this.selectedPath) { this.clearEditor(); }
          this.refresh(); this.rememberDraft(); this.feedback('已删除');
        } catch (e) { this.feedback('未能删除：' + (e as Error).message, true); }
      } }
    });
  }

  private async importDocument(): Promise<void> {
    if (!this.canEdit() || this.ctx === null || this.store === null) { return; }
    this.busy = true;
    try {
      const options: picker.DocumentSelectOptions = new picker.DocumentSelectOptions();
      options.maxSelectNumber = 1;
      const selected: string[] = await new picker.DocumentViewPicker(this.ctx).select(options);
      if (selected.length === 0) { return; }
      this.importUri = selected[0];
      this.nameText = this.store.documentName(this.importUri);
      this.action = 'import';
      this.feedback('已选择文档，确认文件名后导入当前目录');
    } catch (e) { this.feedback('文档选择未完成：' + (e as Error).message, true); }
    finally { this.busy = false; }
  }

  private async exportDocument(entry: AgentFileEntry): Promise<void> {
    if (!this.canEdit() || this.ctx === null || this.store === null || entry.directory || entry.blocked) { return; }
    if (entry.path === this.selectedPath && this.dirty()) {
      this.feedback('当前文件有未保存草稿，请先保存或另存，再导出', true); return;
    }
    this.busy = true;
    try {
      const options: picker.DocumentSaveOptions = new picker.DocumentSaveOptions();
      options.newFileNames = [entry.name];
      const selected: string[] = await new picker.DocumentViewPicker(this.ctx).save(options);
      if (selected.length === 0) { return; }
      await this.store.exportDocument(entry, selected[0]);
      this.feedback('已导出到系统选择的位置');
    } catch (e) { this.feedback('导出未完成：' + (e as Error).message, true); }
    finally { this.busy = false; }
  }

  private entryLabel(entry: AgentFileEntry): string {
    if (entry.blocked) { return '链接或特殊文件 · 已禁止操作'; }
    return (entry.directory ? '目录' : (entry.size < 1024 ? entry.size + ' B' : (entry.size / 1024).toFixed(1) + ' KiB')) +
      ' · ' + new Date(entry.modifiedAt).toLocaleString();
  }

  build() {
    Column({ space: 10 }) {
      Row({ space: 8 }) {
        Text('本机工作台').fontSize(20).fontWeight(FontWeight.Medium).fontColor('#EDF3F8').layoutWeight(1)
        Button('刷新').id('agent-files-refresh').fontSize(13).height(36).backgroundColor('#28394B')
          .enabled(!this.busy).onClick(() => { if (this.ready) { this.refresh(); } else { this.initialize(); } })
      }.width('100%')
      Text('与 DSH 共用工作目录 · 文本编辑 ≤ 256 KiB · 导入导出 ≤ 64 MiB')
        .fontSize(11).fontColor('#98AABD').width('100%')
      Text('记忆：.hdcctl/memory.json · 技能：.dsh/skills/<名称>/SKILL.md')
        .fontSize(11).fontColor('#98AABD').width('100%')
      Row({ space: 8 }) {
        Button('上一级').fontSize(12).height(34).backgroundColor('#28394B')
          .enabled(this.canEdit() && this.directory.length > 0).onClick(() => { this.enter(this.parentDirectory()); })
        Text('/' + this.directory).fontSize(12).fontColor('#B9C7D5').layoutWeight(1).maxLines(2)
      }.width('100%')
      Row({ space: 8 }) {
        Button('新建文件').id('agent-files-new').fontSize(12).height(36).backgroundColor('#247D74').layoutWeight(1)
          .enabled(this.canEdit()).onClick(() => { this.begin('file'); })
        Button('新建目录').fontSize(12).height(36).backgroundColor('#28394B').layoutWeight(1)
          .enabled(this.canEdit()).onClick(() => { this.begin('folder'); })
        Button('导入文档').id('agent-files-import').fontSize(12).height(36).backgroundColor('#28394B').layoutWeight(1)
          .enabled(this.canEdit()).onClick(() => { this.importDocument(); })
      }.width('100%')
      if (this.message.length > 0) {
        Text(this.message).id('agent-files-feedback').fontSize(12).fontColor(this.error ? '#F3A998' : '#72DCC6').width('100%')
      }
      if (this.action.length > 0) {
        Column({ space: 8 }) {
          Text(this.actionTitle()).fontSize(14).fontColor('#EDF3F8').width('100%')
          TextInput({ text: this.nameText, placeholder: '文件或目录名称' }).id('agent-files-name')
            .maxLength(120).height(42).fontColor('#EDF3F8').backgroundColor('#202E3D').enabled(!this.busy)
            .onChange((value: string) => { this.nameText = value; })
          Row({ space: 8 }) {
            Button(this.busy ? '处理中…' : '确认').id('agent-files-confirm').height(34).fontSize(12)
              .backgroundColor('#247D74').enabled(this.canEdit()).onClick(() => { this.confirmAction(); })
            Button('取消').height(34).fontSize(12).backgroundColor('#28394B').enabled(!this.busy)
              .onClick(() => { this.cancelAction(); })
          }.width('100%')
        }.width('100%').padding(12).backgroundColor('#17222E').borderRadius(12)
      }
      if (this.selectedPath.length > 0) {
        Row({ space: 8 }) {
          Button(this.editorVisible ? '查看文件列表' : '返回编辑器').fontSize(12).height(34).backgroundColor('#28394B')
            .onClick(() => { this.editorVisible = !this.editorVisible; })
          Text(this.dirty() ? '● 有未保存草稿' : '已保存').id('agent-files-draft-status')
            .fontSize(12).fontColor(this.dirty() ? '#EAC58A' : '#98AABD').layoutWeight(1)
        }.width('100%')
      }
      if (this.editorVisible) {
        Text(this.selectedPath).fontSize(13).fontColor('#EDF3F8').width('100%').maxLines(2)
        TextArea({ text: this.editorText, placeholder: 'UTF-8 文本内容' }).id('agent-files-content')
          .layoutWeight(1).width('100%').fontSize(13).fontFamily('monospace').fontColor('#EDF3F8')
          .backgroundColor('#17222E').maxLength(AGENT_TEXT_LIMIT).enabled(this.canEdit())
          .onChange((value: string) => { this.editorText = value; this.rememberDraft(); })
        Row({ space: 8 }) {
          Button('保存').id('agent-files-save').layoutWeight(1).fontSize(13).height(40).backgroundColor('#247D74')
            .enabled(this.canEdit()).onClick(() => { this.save(); })
          Button('另存为').id('agent-files-save-as').layoutWeight(1).fontSize(13).height(40).backgroundColor('#28394B')
            .enabled(this.canEdit()).onClick(() => { this.begin('saveas'); })
          Button('重新读取').layoutWeight(1).fontSize(13).height(40).backgroundColor('#28394B')
            .enabled(this.canEdit()).onClick(() => { this.guardDraft(() => { this.load(this.selectedPath); }); })
        }.width('100%')
        Text('切换页面会保留本次运行中的草稿；退出应用前请保存。文件被 DSH 修改后会拒绝覆盖。')
          .fontSize(11).fontColor('#98AABD').width('100%')
      } else {
        Scroll() {
          Column({ space: 10 }) {
            if (this.entries.length === 0) {
              Text(this.ready ? '当前目录为空' : '工作目录暂不可用').fontSize(14).fontColor('#98AABD').padding(24)
            }
            ForEach(this.entries, (entry: AgentFileEntry) => {
              Column({ space: 8 }) {
                Text((entry.directory ? '▸ ' : '') + entry.name).fontSize(16).fontColor('#EDF3F8').width('100%').maxLines(2)
                Text(this.entryLabel(entry)).fontSize(11).fontColor('#98AABD').width('100%')
                Row({ space: 6 }) {
                  Button(entry.directory ? '打开' : '编辑').fontSize(12).height(34).layoutWeight(1).backgroundColor('#247D74')
                    .enabled(this.canEdit() && !entry.blocked).onClick(() => { this.open(entry); })
                  Button('重命名').fontSize(12).height(34).layoutWeight(1).backgroundColor('#28394B')
                    .enabled(this.canEdit() && !entry.blocked).onClick(() => { this.begin('rename', entry); })
                  if (!entry.directory) {
                    Button('导出').fontSize(12).height(34).layoutWeight(1).backgroundColor('#28394B')
                      .enabled(this.canEdit() && !entry.blocked).onClick(() => { this.exportDocument(entry); })
                  }
                  Button('删除').fontSize(12).height(34).layoutWeight(1).backgroundColor('#402A33').fontColor('#F3A998')
                    .enabled(this.canEdit() && !entry.blocked).onClick(() => { this.confirmDelete(entry); })
                }.width('100%')
              }.width('100%').padding(12).backgroundColor('#17222E').borderRadius(12)
            }, (entry: AgentFileEntry): string => entry.path + ':' + entry.version)
          }.width('100%')
        }.layoutWeight(1).width('100%')
      }
    }.width('100%').height('100%').padding(12)
  }
}
