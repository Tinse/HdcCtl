import { common } from '@kit.AbilityKit';
import { SavedScript, SCRIPT_MAX_LENGTH, SCRIPT_NAME_MAX_LENGTH } from '../hdc/ScriptStore';
import { ScriptRepository } from '../hdc/ScriptRepository';
import { errText } from '../hdc/HdcClient';

/** Local script library; editing never requires an HDC connection. */
@Component
export struct ScriptWorkspace {
  @Link scriptText: string;
  @Prop @Watch('onRunningChanged') running: boolean = false;
  @Prop connected: boolean = false;
  @Prop busy: boolean = false;
  @Prop runIndex: number = -1;
  onRun: () => void = () => {};
  onStop: () => void = () => {};
  @State private scripts: SavedScript[] = [];
  @State private currentId: string = '';
  @State private nameText: string = '计算器示例';
  @State private baselineName: string = '';
  @State private baselineContent: string = '';
  @State private libraryVisible: boolean = false;
  @State private saving: boolean = false;
  @State private loaded: boolean = false;
  @State private message: string = '';
  @State private messageError: boolean = false;
  @State private renameId: string = '';
  @State private renameText: string = '';
  @State private renameOriginalName: string = '';
  @State private renameProblem: string = '';
  @State private baselineUpdatedAt: number = 0;
  @State private conflict: boolean = false;
  private renameVersion: number = 0;
  private repository: ScriptRepository | null = null;
  private unsubscribe: (() => void) | null = null;

  aboutToAppear(): void {
    this.repository = ScriptRepository.forContext(getContext(this) as common.UIAbilityContext);
    this.unsubscribe = this.repository.subscribe(() => { this.syncLibrary(); });
    this.loadLibrary();
  }

  aboutToDisappear(): void {
    if (this.unsubscribe !== null) { this.unsubscribe(); this.unsubscribe = null; }
  }

  private onRunningChanged(): void {
    if (!this.running) { this.syncLibrary(); }
  }

  private loadLibrary(): void {
    try {
      if (this.repository === null) { return; }
      this.scripts = this.repository.list();
      this.loaded = true;
      this.message = '';
      if (this.scripts.length > 0) { this.open(this.scripts[0]); }
    } catch (e) {
      this.loaded = false;
      this.feedback('脚本库读取失败，已保留原文件：' + errText(e), true);
    }
  }

  private clearEditor(): void {
    this.currentId = '';
    this.nameText = '';
    this.scriptText = '';
    this.baselineName = '';
    this.baselineContent = '';
    this.baselineUpdatedAt = 0;
    this.conflict = false;
  }

  private syncLibrary(): void {
    if (this.repository === null) { return; }
    try {
      this.scripts = this.repository.list();
      this.loaded = true;
      // Own writes are reconciled from their returned item. Refresh again after
      // the write finishes, in case another queued writer has already committed.
      if (this.saving) { return; }
      if (this.renameId.length > 0) {
        const renameTarget: SavedScript | undefined = this.scripts.find((s: SavedScript) => s.id === this.renameId);
        this.renameProblem = renameTarget === undefined ?
          '此脚本已被删除，待定名称已保留。请取消重命名后选择其他脚本。' :
          (renameTarget.updatedAt !== this.renameVersion ?
            '此脚本已被修改，待定名称已保留。请取消重命名后重新选择脚本。' : '');
      }
      if (this.currentId.length === 0) { return; }
      const current: SavedScript | undefined = this.scripts.find((s: SavedScript) => s.id === this.currentId);
      if (current !== undefined && current.updatedAt === this.baselineUpdatedAt) { return; }
      if (this.dirty() || this.running) {
        this.conflict = true;
        this.feedback(current === undefined ? '此脚本已被 AI 或其他客户端删除，当前内容已保留。' :
          '此脚本已被 AI 或其他客户端修改，当前内容已保留。', true);
      } else if (current === undefined) {
        this.clearEditor();
        this.feedback('当前脚本已被删除');
      } else {
        const wasLibrary: boolean = this.libraryVisible;
        this.open(current);
        this.libraryVisible = wasLibrary;
        this.feedback('已同步脚本的最新修改');
      }
    } catch (e) {
      this.feedback('同步脚本库失败：' + errText(e), true);
    }
  }

  private reloadCurrent(): void {
    this.guardDraft(() => {
      if (this.repository === null) { return; }
      const latest: SavedScript | undefined = this.repository.list().find((s: SavedScript) => s.id === this.currentId);
      if (latest === undefined) { this.clearEditor(); this.feedback('脚本已删除，编辑器已清空'); }
      else { this.open(latest); }
    });
  }

  private keepAsNew(): void {
    if (!this.editable()) { return; }
    this.currentId = '';
    this.baselineName = '';
    this.baselineContent = '';
    this.baselineUpdatedAt = 0;
    this.conflict = false;
    this.libraryVisible = false;
    this.feedback('已保留为新草稿，请使用不重复的名称后保存');
  }

  private editable(): boolean { return this.loaded && !this.saving && !this.running; }
  private dirty(): boolean {
    return this.nameText !== this.baselineName || this.scriptText !== this.baselineContent;
  }
  private feedback(text: string, error: boolean = false): void {
    this.message = text;
    this.messageError = error;
  }
  private validName(name: string, exceptId: string): boolean {
    if (name.length === 0 || name.length > SCRIPT_NAME_MAX_LENGTH) {
      this.feedback('请输入 1–40 字的脚本名称', true); return false;
    }
    if (this.scripts.some((s: SavedScript) => s.id !== exceptId && s.name === name)) {
      this.feedback('已有同名脚本，请换一个名称', true); return false;
    }
    return true;
  }
  private open(item: SavedScript): void {
    this.currentId = item.id;
    this.nameText = item.name;
    this.scriptText = item.content;
    this.baselineName = item.name;
    this.baselineContent = item.content;
    this.baselineUpdatedAt = item.updatedAt;
    this.conflict = false;
    this.libraryVisible = false;
    this.message = '';
  }
  private guardDraft(action: () => void): void {
    if (!this.editable()) { return; }
    if (!this.dirty()) { action(); return; }
    AlertDialog.show({
      title: '有未保存的修改',
      message: '继续会放弃当前修改。你也可以取消，先保存脚本。',
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: { value: '放弃修改', fontColor: '#F3A998', action: action }
    });
  }
  private newScript(): void {
    this.guardDraft(() => {
      this.clearEditor();
      this.libraryVisible = false;
      this.message = '';
    });
  }
  private selectScript(item: SavedScript): void {
    if (item.id === this.currentId) { this.libraryVisible = false; return; }
    this.guardDraft(() => { this.open(item); });
  }
  private async saveScript(): Promise<void> {
    if (!this.editable()) { return; }
    const name: string = this.nameText.trim();
    if (!this.validName(name, this.currentId)) { return; }
    if (this.scriptText.trim().length === 0) {
      this.feedback('脚本内容不能为空', true); return;
    }
    if (this.scriptText.length > SCRIPT_MAX_LENGTH) {
      this.feedback('脚本内容不能超过 60000 字', true); return;
    }
    if (this.repository === null) { return; }
    if (this.conflict) {
      this.feedback('请先重新读取最新版本，或将当前内容另存为新脚本', true);
      return;
    }
    this.saving = true;
    try {
      const item: SavedScript = this.currentId.length === 0 ?
        await this.repository.create(name, this.scriptText) :
        await this.repository.update(this.currentId, name, this.scriptText, this.baselineUpdatedAt);
      this.open(item);
      this.feedback('已保存到本机');
    } catch (e) {
      this.feedback('保存失败，修改仍保留在编辑器中：' + errText(e), true);
    } finally {
      this.saving = false;
      this.syncLibrary();
    }
  }
  private beginRename(item: SavedScript): void {
    this.renameId = item.id;
    this.renameText = item.name;
    this.renameOriginalName = item.name;
    this.renameVersion = item.updatedAt;
    this.renameProblem = '';
    this.message = '';
  }
  private cancelRename(): void {
    this.renameId = '';
    this.renameText = '';
    this.renameOriginalName = '';
    this.renameVersion = 0;
    this.renameProblem = '';
  }
  private async renameScript(): Promise<void> {
    if (!this.editable() || this.repository === null || this.renameId.length === 0) { return; }
    const targetId: string = this.renameId;
    const name: string = this.renameText.trim();
    if (!this.validName(name, targetId)) { return; }
    this.saving = true;
    try {
      const expectedVersion: number = this.renameVersion;
      const replacement: SavedScript = await this.repository.update(targetId, name, undefined, expectedVersion);
      if (this.currentId === targetId && this.baselineUpdatedAt === expectedVersion) {
        // A name-only change may safely advance this editor's version while
        // preserving its pending content changes. Never advance an older draft.
        if (this.nameText === this.baselineName) { this.nameText = name; }
        this.baselineName = name;
        this.baselineUpdatedAt = replacement.updatedAt;
      }
      this.cancelRename();
      this.feedback('脚本已重命名');
    } catch (e) {
      this.feedback('重命名失败：' + errText(e), true);
    } finally {
      this.saving = false;
      this.syncLibrary();
    }
  }
  private confirmDelete(item: SavedScript): void {
    if (!this.editable()) { return; }
    AlertDialog.show({
      title: '删除脚本？',
      message: '将永久删除「' + item.name + '」。' +
        (this.currentId === item.id && this.dirty() ? '当前未保存的修改也会被丢弃。' : '此操作无法撤销。'),
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: { value: '删除', fontColor: '#F3A998', action: () => { this.deleteScript(item); } }
    });
  }
  private async deleteScript(item: SavedScript): Promise<void> {
    if (!this.editable() || this.repository === null) { return; }
    this.saving = true;
    try {
      await this.repository.delete(item.id, item.updatedAt);
      if (this.currentId === item.id) { this.clearEditor(); }
      this.feedback('脚本已删除');
    } catch (e) {
      this.feedback('删除失败：' + errText(e), true);
    } finally {
      this.saving = false;
      this.syncLibrary();
    }
  }
  private updatedLabel(item: SavedScript): string {
    const d: Date = new Date(item.updatedAt);
    return '更新于 ' + (d.getMonth() + 1) + '/' + d.getDate() + ' ' +
      d.getHours().toString().padStart(2, '0') + ':' + d.getMinutes().toString().padStart(2, '0') +
      ' · ' + item.content.split('\n').length + ' 行';
  }

  build() {
    Column({ space: 12 }) {
      Row({ space: 8 }) {
        Button('编辑器').id('script-editor-tab').layoutWeight(1).height(42).fontSize(14)
          .fontColor(this.libraryVisible ? '#98AABD' : '#72DCC6')
          .backgroundColor(this.libraryVisible ? '#17222E' : '#1B353C').borderRadius(12)
          .onClick(() => { this.libraryVisible = false; this.message = ''; })
        Button('脚本库 · ' + this.scripts.length).id('script-library-tab').layoutWeight(1).height(42).fontSize(14)
          .fontColor(this.libraryVisible ? '#72DCC6' : '#98AABD')
          .backgroundColor(this.libraryVisible ? '#1B353C' : '#17222E').borderRadius(12)
          .onClick(() => { this.libraryVisible = true; this.message = ''; })
      }.width('100%')
      if (this.message.length > 0) {
        Text(this.message).id('script-feedback').fontSize(13).fontColor(this.messageError ? '#F3A998' : '#72DCC6')
          .width('100%')
      }
      if (this.conflict) {
        Column({ space: 8 }) {
          Text('存在更新版本，保存不会覆盖其他操作。').fontSize(13).fontColor('#F3A998').width('100%')
          Row({ space: 8 }) {
            Button('重新读取').id('script-reload').fontSize(13).height(42).backgroundColor('#28394B')
              .enabled(this.editable()).onClick(() => { this.reloadCurrent(); })
            Button('另存为新脚本').id('script-save-as-new').fontSize(13).height(42).backgroundColor('#247D74')
              .enabled(this.editable()).onClick(() => { this.keepAsNew(); })
          }.width('100%')
        }.width('100%')
      }
      if (!this.loaded) {
        Text('脚本库暂不可用，请重试读取后再保存。').fontSize(14).fontColor('#F3A998').width('100%')
        Button('重试读取').onClick(() => { this.loadLibrary(); })
      }
      if (this.libraryVisible) {
        Row() {
          Text('保存在本机').fontSize(13).fontColor('#98AABD')
          Blank()
          Button('新建脚本').id('library-new').fontSize(13).height(42).fontColor('#72DCC6')
            .backgroundColor('#202E3D').enabled(this.editable()).onClick(() => { this.newScript(); })
        }.width('100%')
        if (this.renameId.length > 0) {
          Column({ space: 12 }) {
            Text('重命名「' + this.renameOriginalName + '」').fontSize(14).fontColor('#EDF3F8').width('100%')
            if (this.renameProblem.length > 0) {
              Text(this.renameProblem).id('script-rename-feedback').fontSize(13).fontColor('#F3A998').width('100%')
            }
            TextInput({ text: this.renameText, placeholder: '新脚本名称' }).id('script-rename-input')
              .maxLength(SCRIPT_NAME_MAX_LENGTH).fontSize(14).height(44).fontColor('#EDF3F8')
              .placeholderColor('#98AABD').backgroundColor('#202E3D').enabled(this.editable())
              .onChange((v: string) => { this.renameText = v; })
            Row({ space: 8 }) {
              Button('确认名称').id('script-rename-confirm').fontSize(13).height(42).backgroundColor('#247D74')
                .enabled(this.editable()).onClick(() => { this.renameScript(); })
              Button('取消重命名').id('script-rename-cancel').fontSize(13).height(42).backgroundColor('#28394B')
                .enabled(!this.saving).onClick(() => { this.cancelRename(); })
            }.width('100%')
          }.width('100%').padding(16).backgroundColor('#17222E').borderRadius(16)
        }
        if (this.scripts.length === 0) {
          Column({ space: 8 }) {
            Text('还没有保存的脚本').fontSize(18).fontColor('#EDF3F8')
            Text('在编辑器中填写名称和内容，点击保存。').fontSize(13).fontColor('#98AABD')
          }.width('100%').padding({ top: 32, bottom: 32 }).backgroundColor('#17222E').borderRadius(16)
        }
        ForEach(this.scripts, (item: SavedScript) => {
          Column({ space: 12 }) {
            Row({ space: 8 }) {
              Text(item.name).fontSize(17).fontWeight(FontWeight.Medium).fontColor('#EDF3F8')
                .layoutWeight(1).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
              if (item.id === this.currentId) {
                Text('当前').fontSize(12).fontColor('#72DCC6')
              }
            }.width('100%')
            Text(this.updatedLabel(item)).fontSize(12).fontColor('#98AABD').width('100%')
            Text(item.content).fontSize(12).fontFamily('monospace').fontColor('#B9C7D5')
              .width('100%').maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
            Row({ space: 8 }) {
              Button('编辑').id('script-open-' + item.id).layoutWeight(1).fontSize(13).height(42)
                .backgroundColor('#247D74').enabled(this.editable()).onClick(() => { this.selectScript(item); })
              Button('重命名').id('script-rename-' + item.id).layoutWeight(1).fontSize(13).height(42)
                .backgroundColor('#28394B').enabled(this.editable())
                .onClick(() => { this.beginRename(item); })
              Button('删除').id('script-delete-' + item.id).layoutWeight(1).fontSize(13).height(42)
                .backgroundColor('#402A33').fontColor('#F3A998').enabled(this.editable())
                .onClick(() => { this.confirmDelete(item); })
            }.width('100%')
          }.width('100%').padding(16).backgroundColor('#17222E').borderRadius(16)
        }, (item: SavedScript) => item.id + '_' + item.updatedAt)
      } else {
        Row() {
          Text(this.currentId.length === 0 ? '新脚本 · 未保存' : (this.dirty() ? '有未保存的修改' : '已保存'))
            .id('script-save-status').fontSize(12).fontColor(this.dirty() ? '#EAC58A' : '#98AABD')
          Blank()
          Button('新建').id('script-new').height(38).fontSize(13).backgroundColor('#202E3D')
            .enabled(this.editable()).onClick(() => { this.newScript(); })
          Button(this.saving ? '保存中…' : '保存').id('script-save').height(38).fontSize(13)
            .backgroundColor('#247D74').margin({ left: 8 }).enabled(this.editable())
            .onClick(() => { this.saveScript(); })
        }.width('100%')
        TextInput({ text: this.nameText, placeholder: '脚本名称（最多 40 字）' }).id('script-name')
          .maxLength(SCRIPT_NAME_MAX_LENGTH).fontSize(14).height(44).fontColor('#EDF3F8')
          .placeholderColor('#98AABD').backgroundColor('#202E3D').borderRadius(12).enabled(this.editable())
          .onChange((v: string) => { this.nameText = v; this.message = ''; })
        TextArea({ text: this.scriptText, placeholder: '每行一条指令，例如：tap 100 200' }).id('script-content')
          .maxLength(SCRIPT_MAX_LENGTH).fontSize(13).fontFamily('monospace').fontColor('#EDF3F8')
          .placeholderColor('#98AABD').backgroundColor('#17222E').borderRadius(12).height(220).width('100%')
          .enabled(this.editable()).onChange((v: string) => { this.scriptText = v; this.message = ''; })
        Row({ space: 8 }) {
          Button(this.running ? '运行中 · 第' + (this.runIndex + 1) + '行' : '运行脚本')
            .fontSize(14).height(44).backgroundColor('#247D74').layoutWeight(1)
            .enabled(this.connected && !this.running && !this.busy && !this.saving && this.scriptText.trim().length > 0)
            .onClick(() => { this.onRun(); })
          Button('停止').fontSize(14).height(44).backgroundColor('#8D4048')
            .enabled(this.running).onClick(() => { this.onStop(); })
        }.width('100%')
        Text('tap / long / double / swipe / back / home / delay / text / start / kill / screen / shell')
          .fontSize(12).fontColor('#98AABD').width('100%')
      }
    }.width('100%')
  }
}
