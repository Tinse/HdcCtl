import { common } from '@kit.AbilityKit';
import { SavedScript, ScriptDraft, ScriptLanguage, ScriptWriteInput, EMPTY_INPUT_SCHEMA, SCRIPT_MAX_LENGTH, SCRIPT_NAME_MAX_LENGTH } from '../hdc/ScriptStore';
import { ScriptInputs } from '../script/ScriptInputs';
import { ScriptParameterForm } from '../script/ScriptParameterForm';
import { picker, fileIo as fs } from '@kit.CoreFileKit';
import { ScriptRepository } from '../hdc/ScriptRepository';
import { errText } from '../hdc/HdcClient';
import { util } from '@kit.ArkTS';
import { ScriptSchedule } from '../hdc/ScriptSchedulePolicy';
import { ScriptScheduleRepository } from '../hdc/ScriptScheduleRepository';
import { RdbScheduleStorage } from '../hdc/RdbScheduleStorage';
import { SystemSchedule } from '../hdc/SystemSchedule';

/** Local script library; editing never requires an HDC connection. */
@Component
export struct ScriptWorkspace {
  @Link scriptText: string;
  @Prop @Watch('onRunningChanged') running: boolean = false;
  @Prop connected: boolean = false;
  @Prop busy: boolean = false;
  @Prop runIndex: number = -1;
  @Prop debugPaused: boolean = false;
  @Prop debugSnapshot: string = '';
  @Prop hdcPort: string = '';
  @Prop runStatus: string = '';
  @Prop runFailed: boolean = false;
  onRun: (source: string, name: string) => void = () => {};
  onRunJavaScript: (source: string, name: string) => void = () => {};
  onRunSaved: ((item: SavedScript, inputsJson: string) => void) | null = null;
  onRunDraft: ((item: SavedScript, inputsJson: string) => void) | null = null;
  onCheckJavaScript: (source: string) => Promise<string> = async (_source: string): Promise<string> => '';
  onContinueDebug: () => void = () => {};
  onStop: () => void = () => {};
  @State private scripts: SavedScript[] = [];
  @State private currentId: string = '';
  @State private nameText: string = '计算器示例';
  @State private baselineName: string = '';
  @State private baselineContent: string = '';
  @State private libraryVisible: boolean = false;
  @State private saving: boolean = false;
  @State private checking: boolean = false;
  @State private loaded: boolean = false;
  @State private message: string = '';
  @State private messageError: boolean = false;
  @State private renameId: string = '';
  @State private renameText: string = '';
  @State private renameOriginalName: string = '';
  @State private renameProblem: string = '';
  @State private baselineUpdatedAt: number = 0;
  @State private conflict: boolean = false;
  @State private language: ScriptLanguage = 'javascript';
  @State private baselineLanguage: ScriptLanguage = 'javascript';
  @State private revision: number = 0;
  @State private draftBaseRevision: number = 0;
  @State private inputSchema: string = EMPTY_INPUT_SCHEMA;
  @State private baselineSchema: string = EMPTY_INPUT_SCHEMA;
  @State private inputsJson: string = '{}';
  @State private draftStatus: string = '';
  @State private showParameters: boolean = false;
  @State private showTrash: boolean = false;
  @State private showArchived: boolean = false;
  @State private searchText: string = '';
  @State private versions: SavedScript[] = [];
  @State private versionScriptId: string = '';
  @State private parameterTarget: SavedScript | null = null;
  @State private parameterDraft: boolean = false;
  @State private importText: string = '';
  @State private importName: string = '';
  @State private importLanguage: ScriptLanguage = 'unknown';
  private draftTimer: number = -1;
  @State private scheduleMinutes: string = '5';
  @State private schedules: ScriptSchedule[] = [];
  @State private systemWorks: number[] = [];
  @State private systemWorksKnown: boolean = false;
  @State private scheduling: boolean = false;
  private scheduleRepo: ScriptScheduleRepository | null = null;
  private scheduler: SystemSchedule | null = null;
  private renameVersion: number = 0;
  private repository: ScriptRepository | null = null;
  private unsubscribe: (() => void) | null = null;

  aboutToAppear(): void {
    const context: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
    this.repository = ScriptRepository.forContext(context);
    this.scheduleRepo = new ScriptScheduleRepository(new RdbScheduleStorage(context));
    this.scheduler = new SystemSchedule(this.scheduleRepo, context.abilityInfo.bundleName);
    this.refreshSchedules();
    this.unsubscribe = this.repository.subscribe(() => { this.syncLibrary(); });
    this.loadLibrary();
  }

  aboutToDisappear(): void {
    this.persistDraft();
    if (this.unsubscribe !== null) { this.unsubscribe(); this.unsubscribe = null; }
  }

  private onRunningChanged(): void {
    if (!this.running) { this.syncLibrary(); }
  }

  private async loadLibrary(): Promise<void> {
    try {
      if (this.repository === null) { return; }
      await this.repository.initialize();
      this.scripts = this.repository.list(true);
      this.loaded = true;
      this.message = '';
      this.clearEditor();
      if (this.scripts.length > 0) {
        const first: SavedScript | undefined = this.scripts.find((item: SavedScript): boolean => item.deletedAt === 0);
        if (first !== undefined) { this.open(first); }
        this.libraryVisible = true;
      }
      const newDraft: ScriptDraft | null = await this.repository.getDraft();
      if (newDraft !== null) { this.clearEditor(); this.applyDraft(newDraft); this.libraryVisible = false; }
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
    this.revision = 0; this.draftBaseRevision = 0; this.language = 'javascript'; this.baselineLanguage = 'javascript';
    this.inputSchema = EMPTY_INPUT_SCHEMA; this.baselineSchema = EMPTY_INPUT_SCHEMA;
    this.draftStatus = ''; this.versions = []; this.inputsJson = '{}';
    this.conflict = false;
  }

  private syncLibrary(): void {
    if (this.repository === null) { return; }
    try {
      this.scripts = this.repository.list(true);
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
      const current: SavedScript | undefined = this.scripts.find((s: SavedScript) => s.id === this.currentId && s.deletedAt === 0);
      if (current !== undefined && current.updatedAt === this.baselineUpdatedAt) { return; }
      if (this.dirty()) {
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
    AlertDialog.show({ title: '重新读取已保存版本？', message: '将放弃当前编辑草稿。需要保留时请先另存为新脚本。',
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: { value: '重新读取', action: () => { this.discardAndReload(); } } });
  }
  private async discardAndReload(): Promise<void> {
    if (this.repository === null) { return; }
    if (this.draftTimer >= 0) { clearTimeout(this.draftTimer); this.draftTimer = -1; }
    try {
      await this.repository.deleteDraft(this.currentId || 'new'); await this.repository.refresh();
      const latest: SavedScript | undefined = this.repository.list().find((s: SavedScript) => s.id === this.currentId);
      if (latest === undefined) { this.clearEditor(); this.feedback('脚本已删除，编辑器已清空'); }
      else { this.open(latest); }
    } catch (error) { this.feedback(errText(error), true); }
  }

  private keepAsNew(): void {
    if (!this.editable()) { return; }
    this.currentId = '';
    this.baselineName = '';
    this.baselineContent = '';
    this.baselineUpdatedAt = 0;
    this.revision = 0;
    this.draftBaseRevision = 0;
    this.conflict = false;
    this.libraryVisible = false;
    this.feedback('已保留为新草稿，请使用不重复的名称后保存');
    this.changed();
  }

  private editable(): boolean { return this.loaded && !this.saving && !this.checking; }
  private async checkSyntax(): Promise<void> {
    if (!this.editable() || this.busy || this.scriptText.trim().length === 0) { return; }
    this.checking = true;
    try { await this.onCheckJavaScript(this.scriptText); this.feedback('语法检查通过；脚本未执行'); }
    catch (error) { this.feedback('语法检查失败：' + errText(error), true); }
    finally { this.checking = false; }
  }
  private async refreshSchedules(): Promise<void> {
    if (this.scheduleRepo === null) { return; }
    try {
      this.schedules = await this.scheduleRepo.list();
      if (this.scheduler !== null) {
        try { this.systemWorks = await this.scheduler.registeredWorkIds(); this.systemWorksKnown = true; }
        catch (_) { this.systemWorks = []; this.systemWorksKnown = false; }
      }
    }
    catch (e) { this.feedback('读取定时任务失败：' + errText(e), true); }
  }
  private async scheduleCurrent(): Promise<void> {
    if (this.scheduler === null || this.repository === null || this.scheduling) { return; }
    if (this.currentId.length === 0 || this.dirty() || this.conflict) {
      this.feedback('请先保存当前脚本，并确认没有版本冲突', true); return;
    }
    if (this.language !== 'javascript') { this.feedback('定时任务目前只支持已确认的 JavaScript 脚本', true); return; }
    const item: SavedScript | undefined = this.repository.list().find((s: SavedScript): boolean => s.id === this.currentId);
    const minutes: number = Number(this.scheduleMinutes);
    const port: number = Number(this.hdcPort);
    if (item === undefined || item.updatedAt !== this.baselineUpdatedAt) { this.feedback('脚本已变化，请重新读取', true); return; }
    if (!Number.isInteger(minutes) || minutes < 1 || minutes > 43200 || !Number.isInteger(port) || port < 1 || port > 65535) {
      this.feedback('请输入 1–43200 分钟和有效的无线调试端口', true); return;
    }
    const task: ScriptSchedule = new ScriptSchedule();
    task.id = util.generateRandomUUID(); task.name = item.name; task.scriptId = item.id; task.scriptVersion = item.revision;
    task.language = item.language;
    try { task.parametersJson = ScriptInputs.validate(item.inputSchema, this.inputsJson); }
    catch (error) { this.feedback(errText(error), true); return; }
    task.scriptContent = item.content; task.hdcPort = port; task.workId = Math.floor(Math.random() * 2147483646) + 1;
    task.dueAt = Date.now() + minutes * 60000; task.expiresAt = task.dueAt + 15 * 60000;
    task.state = 'registering';
    this.scheduling = true;
    try { await this.scheduler.register(task); this.feedback('定时任务已提交系统，实际执行时间可能延迟'); }
    catch (e) { this.feedback('提交定时任务失败：' + errText(e) + '；请刷新检查任务状态', true); }
    finally { this.scheduling = false; await this.refreshSchedules(); }
  }
  private async cancelSchedule(task: ScriptSchedule): Promise<void> {
    if (this.scheduler === null || this.scheduling) { return; }
    this.scheduling = true;
    try { this.feedback(await this.scheduler.cancel(task) ? '已取消任务' : '任务已开始或状态已变化，无法取消'); }
    catch (e) { this.feedback('取消状态未确认：' + errText(e), true); }
    finally { this.scheduling = false; await this.refreshSchedules(); }
  }
  private async removeSchedule(task: ScriptSchedule): Promise<void> {
    if (this.scheduler === null || this.scheduling) { return; }
    this.scheduling = true;
    try { await this.scheduler.removeFinished(task); }
    catch (e) { this.feedback('清理任务失败：' + errText(e), true); }
    finally { this.scheduling = false; await this.refreshSchedules(); }
  }
  private dirty(): boolean {
    return this.nameText !== this.baselineName || this.scriptText !== this.baselineContent ||
      this.language !== this.baselineLanguage || this.inputSchema !== this.baselineSchema;
  }
  private feedback(text: string, error: boolean = false): void {
    this.message = text;
    this.messageError = error;
  }
  private validName(name: string, exceptId: string): boolean {
    if (name.length === 0 || name.length > SCRIPT_NAME_MAX_LENGTH) {
      this.feedback('请输入 1–40 字的脚本名称', true); return false;
    }
    if (this.scripts.some((s: SavedScript) => s.deletedAt === 0 && s.id !== exceptId && s.name === name)) {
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
    this.revision = item.revision; this.draftBaseRevision = item.revision;
    this.language = item.language; this.baselineLanguage = item.language;
    this.inputSchema = item.inputSchema; this.baselineSchema = item.inputSchema; this.draftStatus = '';
    this.versions = []; this.inputsJson = '{}';
    this.conflict = false;
    this.libraryVisible = false;
    this.message = '';
    this.restoreDraft(item.id);
  }
  private async guardDraft(action: () => void): Promise<void> {
    if (!this.editable()) { return; }
    if (this.dirty() && !await this.persistDraft()) { return; }
    action();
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
  private runSaved(item: SavedScript): void {
    if (!this.editable() || this.running || this.busy || this.repository === null) { return; }
    try {
      const saved: SavedScript = this.repository.get(item.id);
      if (saved.updatedAt !== item.updatedAt) {
        this.feedback('脚本刚刚更新，请从列表重新选择运行', true);
        return;
      }
      this.prepareRun(saved, false);
    } catch (e) {
      this.feedback('无法读取要运行的脚本：' + errText(e), true);
    }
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
      if (this.draftTimer >= 0) { clearTimeout(this.draftTimer); this.draftTimer = -1; }
      const draftId: string = this.currentId.length === 0 ? 'new' : this.currentId;
      const input: ScriptWriteInput = new ScriptWriteInput(); input.name = name; input.content = this.scriptText;
      input.language = this.language; input.inputSchema = this.inputSchema;
      const item: SavedScript = this.currentId.length === 0 ?
        await this.repository.createScript(input) : await this.repository.updateScript(this.currentId, input, this.draftBaseRevision);
      await this.repository.deleteDraft(draftId);
      this.open(item);
      this.feedback('已保存版本 v' + item.revision);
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
        this.revision = replacement.revision;
        this.draftBaseRevision = replacement.revision;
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
      title: '移入回收站？',
      message: '「' + item.name + '」将停止后续计划并移入回收站，可在回收站恢复。运行中的脚本须先停止。',
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: { value: '删除', fontColor: $r('app.color.v2_error'), action: () => { this.deleteScript(item); } }
    });
  }
  private async deleteScript(item: SavedScript): Promise<void> {
    if (!this.editable() || this.repository === null) { return; }
    this.saving = true;
    try {
      await this.repository.trash(item.id, item.revision);
      if (this.currentId === item.id) { this.clearEditor(); }
      this.feedback('脚本已移入回收站');
    } catch (e) {
      this.feedback('删除失败：' + errText(e), true);
    } finally {
      this.saving = false;
      this.syncLibrary();
    }
  }
  private applyDraft(draft: ScriptDraft): void {
    this.nameText = draft.name; this.scriptText = draft.content; this.language = draft.language;
    this.inputSchema = draft.inputSchema; this.draftStatus = '已恢复本机草稿';
    this.draftBaseRevision = draft.baseRevision;
    if (this.currentId.length > 0 && draft.baseRevision !== this.revision) {
      this.conflict = true; this.feedback('草稿基于 v' + draft.baseRevision + '，已保存版本为 v' + this.revision + '。请另存或重新读取。', true);
    }
  }
  private async restoreDraft(id: string): Promise<void> {
    if (this.repository === null) { return; }
    try {
      const draft: ScriptDraft | null = await this.repository.getDraft(id);
      if (draft !== null && this.currentId === id && !this.dirty()) { this.applyDraft(draft); }
    } catch (error) { this.feedback('恢复草稿失败：' + errText(error), true); }
  }
  private changed(): void {
    this.message = ''; this.draftStatus = '草稿待保存';
    if (this.draftTimer >= 0) { clearTimeout(this.draftTimer); }
    this.draftTimer = setTimeout(() => { this.persistDraft(); }, 500);
  }
  private async persistDraft(): Promise<boolean> {
    if (this.draftTimer >= 0) { clearTimeout(this.draftTimer); this.draftTimer = -1; }
    if (this.repository === null || !this.loaded || !this.dirty()) { return true; }
    const draft: ScriptDraft = new ScriptDraft(); draft.scriptId = this.currentId.length > 0 ? this.currentId : 'new';
    draft.baseRevision = this.draftBaseRevision; draft.name = this.nameText; draft.content = this.scriptText;
    draft.language = this.language; draft.inputSchema = this.inputSchema;
    try { await this.repository.saveDraft(draft); this.draftStatus = '草稿已保存到本机'; return true; }
    catch (error) { this.draftStatus = '草稿未保存'; this.feedback(errText(error), true); return false; }
  }
  private visibleScripts(): SavedScript[] {
    const query: string = this.searchText.trim().toLowerCase();
    return this.scripts.filter((item: SavedScript): boolean =>
      (this.showTrash ? item.deletedAt > 0 : item.deletedAt === 0 && item.archived === this.showArchived) &&
      (query.length === 0 || item.name.toLowerCase().includes(query) || item.content.toLowerCase().includes(query)))
      .sort((a: SavedScript, b: SavedScript): number => Number(b.favorite) - Number(a.favorite) || b.updatedAt - a.updatedAt);
  }
  private languageLabel(language: ScriptLanguage): string {
    return language === 'javascript' ? 'JavaScript' : language === 'steps-v1' ? '步骤 v1' : '待确认格式';
  }
  private draftSnapshot(): SavedScript {
    const item: SavedScript = new SavedScript(); item.id = this.currentId; item.name = this.nameText || '未命名草稿';
    item.content = this.scriptText; item.language = this.language; item.inputSchema = this.inputSchema; item.revision = this.draftBaseRevision;
    return item;
  }
  private prepareRun(item: SavedScript, draft: boolean): void {
    if (this.running || this.busy) { return; }
    if (item.language === 'unknown') { this.feedback('请在编辑器确认脚本格式并保存后运行', true); return; }
    try { ScriptInputs.validateSchema(item.inputSchema); }
    catch (error) { this.feedback(errText(error), true); return; }
    this.inputsJson = '{}'; this.parameterTarget = item; this.parameterDraft = draft;
    if (item.inputSchema === EMPTY_INPUT_SCHEMA) { this.confirmRun(); }
  }
  private confirmRun(): void {
    const item: SavedScript | null = this.parameterTarget;
    if (item === null || this.running || this.busy) { return; }
    try {
      const inputs: string = ScriptInputs.validate(item.inputSchema, this.inputsJson);
      if (this.parameterDraft && this.onRunDraft !== null) { this.onRunDraft(item, inputs); }
      else if (!this.parameterDraft && this.onRunSaved !== null) { this.onRunSaved(item, inputs); }
      else if (item.language === 'javascript') { this.onRunJavaScript(item.content, item.name); }
      else { this.onRun(item.content, item.name); }
      this.parameterTarget = null;
    } catch (error) { this.feedback('运行参数无效：' + errText(error), true); }
  }
  private async copyScript(item: SavedScript): Promise<void> {
    if (this.repository === null) { return; }
    try {
      let index: number = 1; let name: string = item.name.substring(0, 32) + ' 副本';
      while (this.scripts.some((s: SavedScript): boolean => s.name === name && s.deletedAt === 0)) { name = item.name.substring(0, 30) + ' 副本 ' + (++index); }
      this.open(await this.repository.copy(item.id, name)); this.feedback('已创建副本，未复制状态与计划');
    } catch (error) { this.feedback(errText(error), true); }
  }
  private async changeFlags(item: SavedScript, archive: boolean): Promise<void> {
    if (this.repository === null) { return; }
    const input: ScriptWriteInput = new ScriptWriteInput();
    if (archive) { input.archived = !item.archived; } else { input.favorite = !item.favorite; }
    try { await this.repository.updateScript(item.id, input, item.revision); } catch (error) { this.feedback(errText(error), true); }
  }
  private async restoreScript(item: SavedScript): Promise<void> {
    if (this.repository === null) { return; }
    try {
      const name: string | undefined = this.scripts.some((s: SavedScript): boolean => s.deletedAt === 0 && s.name === item.name) ?
        item.name.substring(0, 27) + ' 恢复 ' + Date.now().toString().slice(-6) : undefined;
      await this.repository.restore(item.id, item.revision, name); this.feedback('已恢复脚本，旧计划保持停用');
    } catch (error) { this.feedback(errText(error), true); }
  }
  private confirmPurge(item: SavedScript): void {
    AlertDialog.show({ title: '永久删除？', message: '将清除「' + item.name + '」及其版本、草稿和保存变量。此操作无法撤销。',
      primaryButton: { value: '取消', action: () => {} },
      secondaryButton: { value: '永久删除', fontColor: $r('app.color.v2_error'), action: () => { this.purgeScript(item); } } });
  }
  private async purgeScript(item: SavedScript): Promise<void> {
    if (this.repository === null) { return; }
    try { await this.repository.purge(item.id, item.revision); this.feedback('已永久删除'); } catch (error) { this.feedback(errText(error), true); }
  }
  private async showVersions(item: SavedScript): Promise<void> {
    if (this.repository === null) { return; }
    try { this.versions = await this.repository.listVersions(item.id); this.versionScriptId = item.id; }
    catch (error) { this.feedback(errText(error), true); }
  }
  private async restoreVersion(item: SavedScript): Promise<void> {
    if (this.repository === null) { return; }
    try {
      const current: SavedScript = this.repository.get(item.id);
      await this.persistDraft();
      const restored: SavedScript = await this.repository.restoreRevision(item.id, item.revision, current.revision);
      this.versions = [];
      if (!this.dirty()) { this.open(restored); }
      this.feedback('历史内容已保存为 v' + restored.revision + '；已有编辑草稿继续保留');
    } catch (error) { this.feedback(errText(error), true); }
  }
  private async exportScript(item: SavedScript): Promise<void> {
    if (this.repository === null) { return; }
    try {
      const context: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
      const options: picker.DocumentSaveOptions = new picker.DocumentSaveOptions();
      options.newFileNames = [item.name.replace(/[\\/:*?"<>|]/g, '_') + '.hdcctl-script.json'];
      const selected: string[] = await new picker.DocumentViewPicker(context).save(options);
      if (selected.length === 0) { return; }
      const file: fs.File = await fs.open(selected[0], fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
      try { await fs.write(file.fd, this.repository.exportScript(item.id)); await fs.fsync(file.fd); } finally { await fs.close(file); }
      this.feedback('已导出脚本（不含变量、密钥或计划）');
    } catch (error) { this.feedback('导出失败：' + errText(error), true); }
  }
  private async importDocument(): Promise<void> {
    try {
      const context: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
      const options: picker.DocumentSelectOptions = new picker.DocumentSelectOptions(); options.maxSelectNumber = 1;
      const selected: string[] = await new picker.DocumentViewPicker(context).select(options);
      if (selected.length === 0) { return; }
      const file: fs.File = await fs.open(selected[0], fs.OpenMode.READ_ONLY);
      try {
        const size: number = fs.statSync(file.fd).size; if (size > 400000) { throw new Error('脚本文件超过 400 KB'); }
        const buffer: ArrayBuffer = new ArrayBuffer(size); const length: number = await fs.read(file.fd, buffer);
        this.importText = util.TextDecoder.create('utf-8').decodeWithStream(new Uint8Array(buffer, 0, length));
      } finally { await fs.close(file); }
      const filename: string = decodeURIComponent(selected[0].substring(selected[0].lastIndexOf('/') + 1));
      this.importName = filename.replace(/\.hdcctl-script\.json$|\.js$|\.txt$/i, '').substring(0, 40);
      this.importLanguage = filename.toLowerCase().endsWith('.js') ? 'javascript' : 'unknown';
      this.libraryVisible = true;
    } catch (error) { this.feedback('导入读取失败：' + errText(error), true); }
  }
  private async confirmImport(): Promise<void> {
    if (this.repository === null) { return; }
    try {
      const item: SavedScript = await this.repository.importScript(this.importText, this.importName, this.importLanguage);
      this.importText = ''; this.open(item); this.feedback('已导入为新脚本，请检查内容后运行');
    } catch (error) { this.feedback('导入失败：' + errText(error), true); }
  }
  private scheduleStateLabel(state: string): string {
    switch (state) {
      case 'awaiting_confirmation': return '待确认';
      case 'disabled': return '已暂停';
      case 'deleted': return '已删除';
      case 'registering': return '正在登记';
      case 'pending': return '等待执行';
      case 'claimed': return '正在执行';
      case 'completed': return '已完成';
      case 'failed': return '执行失败';
      case 'cancelled': return '已取消';
      case 'missed': return '已过期';
      case 'interrupted': return '执行中断，结果未知';
      default: return '未知状态';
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
        Button('编辑器').id('script-editor-tab').layoutWeight(1).height(44).fontSize(14)
          .fontColor(this.libraryVisible ? $r('app.color.v2_muted') : $r('app.color.v2_text'))
          .backgroundColor(this.libraryVisible ? $r('app.color.v2_surface') : $r('app.color.v2_card')).borderRadius(12)
          .onClick(() => { this.libraryVisible = false; this.message = ''; })
        Button('脚本库 · ' + this.scripts.length).id('script-library-tab').layoutWeight(1).height(44).fontSize(14)
          .fontColor(this.libraryVisible ? $r('app.color.v2_text') : $r('app.color.v2_muted'))
          .backgroundColor(this.libraryVisible ? $r('app.color.v2_card') : $r('app.color.v2_surface')).borderRadius(12)
          .onClick(() => { this.libraryVisible = true; this.message = ''; })
      }.width('100%')
      if (this.message.length > 0) {
        Text(this.message).id('script-feedback').fontSize(13).fontColor(this.messageError ? $r('app.color.v2_error') : $r('app.color.v2_accent'))
          .width('100%')
      }
      if (this.parameterTarget !== null) {
        Column({ space: 10 }) {
          Text((this.parameterDraft ? '运行草稿：' : '运行已保存版本：') + this.parameterTarget.name)
            .fontSize(16).fontColor($r('app.color.v2_text')).width('100%')
          ScriptParameterForm({ schema: this.parameterTarget.inputSchema, value: $inputsJson })
          Row({ space: 8 }) {
            Button('确认运行').height(48).backgroundColor($r('app.color.v2_accent')).fontColor($r('app.color.v2_accent_text')).onClick(() => { this.confirmRun(); })
            Button('取消').height(44).backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).onClick(() => { this.parameterTarget = null; })
          }
        }.padding(14).backgroundColor($r('app.color.v2_surface')).borderRadius(12).width('100%')
      }
      if (this.versions.length > 0) {
        Column({ space: 8 }) {
          Row() {
            Text('版本记录').fontSize(16).fontColor($r('app.color.v2_text')).layoutWeight(1)
            Button('关闭').backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).height(44).onClick(() => { this.versions = []; })
          }.width('100%')
          ForEach(this.versions, (item: SavedScript) => {
            Row({ space: 8 }) {
              Text('v' + item.revision + ' · ' + this.languageLabel(item.language) + ' · ' + new Date(item.updatedAt).toLocaleString())
                .fontSize(12).fontColor($r('app.color.v2_muted')).layoutWeight(1)
              Button('恢复内容').backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).fontSize(12).height(44).onClick(() => { this.restoreVersion(item); })
            }.width('100%')
          }, (item: SavedScript): string => item.id + ':' + item.revision)
        }.padding(12).backgroundColor($r('app.color.v2_surface')).borderRadius(12).width('100%')
      }
      if (this.runStatus.length > 0) {
        Column({ space: 8 }) {
          Row({ space: 8 }) {
            Text(this.running && this.runIndex >= 0 ?
              this.runStatus + ' · 第 ' + (this.runIndex + 1) + ' 行' : this.runStatus)
              .id('script-run-status').layoutWeight(1).fontSize(13)
              .fontColor(this.runFailed ? $r('app.color.v2_error') : $r('app.color.v2_text'))
              .maxLines(3).textOverflow({ overflow: TextOverflow.Ellipsis })
            if (this.running) {
              Button('停止').id('script-stop').fontSize(13).height(44).backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_error'))
                .onClick(() => { this.onStop(); })
            }
          }.width('100%')
          if (this.debugPaused) {
            Text('脚本已暂停 · 可继续或停止').fontSize(13).fontColor($r('app.color.v2_warning')).width('100%')
            Text(this.debugSnapshot).id('script-debug-snapshot').fontSize(12).fontFamily('monospace')
              .fontColor($r('app.color.v2_text')).width('100%').maxLines(8).textOverflow({ overflow: TextOverflow.Ellipsis })
            Button('继续执行').id('script-debug-continue').height(48).width('100%')
              .backgroundColor($r('app.color.v2_accent')).fontColor($r('app.color.v2_accent_text')).onClick(() => { this.onContinueDebug(); })
          }
        }.width('100%').padding(12).backgroundColor($r('app.color.v2_card')).borderRadius(12)
      }
      if (this.conflict) {
        Column({ space: 8 }) {
          Text('存在更新版本，保存不会覆盖其他操作。').fontSize(13).fontColor($r('app.color.v2_error')).width('100%')
          Row({ space: 8 }) {
            Button('重新读取').id('script-reload').fontSize(13).height(44).backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text'))
              .enabled(this.editable()).onClick(() => { this.reloadCurrent(); })
            Button('另存为新脚本').id('script-save-as-new').fontSize(13).height(48).backgroundColor($r('app.color.v2_accent')).fontColor($r('app.color.v2_accent_text'))
              .enabled(this.editable()).onClick(() => { this.keepAsNew(); })
          }.width('100%')
        }.width('100%')
      }
      if (!this.loaded) {
        Text('脚本库暂不可用，请重试读取后再保存。').fontSize(14).fontColor($r('app.color.v2_error')).width('100%')
        Button('重试读取').height(44).backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).onClick(() => { this.loadLibrary(); })
      }
      if (this.libraryVisible) {
        TextInput({ text: this.searchText, placeholder: '搜索名称或内容' }).id('script-search')
          .fontColor($r('app.color.v2_text')).backgroundColor($r('app.color.v2_card')).onChange((v: string) => { this.searchText = v; })
        Row({ space: 8 }) {
          Button('全部').backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).height(44).fontSize(12).onClick(() => { this.showTrash = false; this.showArchived = false; })
          Button('归档').backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).height(44).fontSize(12).onClick(() => { this.showTrash = false; this.showArchived = true; })
          Button('回收站').backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).height(44).fontSize(12).onClick(() => { this.showTrash = true; })
          Button('导入').backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).height(44).fontSize(12).onClick(() => { this.importDocument(); })
        }.width('100%')
        if (this.importText.length > 0) {
          Column({ space: 8 }) {
            Text('导入预览 · 将创建新副本').fontSize(15).fontColor($r('app.color.v2_text')).width('100%')
            TextInput({ text: this.importName, placeholder: '新脚本名称' }).maxLength(40)
              .onChange((v: string) => { this.importName = v; })
            Select([{ value: '待确认格式' }, { value: 'JavaScript' }, { value: '步骤 v1' }])
              .selected(this.importLanguage === 'javascript' ? 1 : this.importLanguage === 'steps-v1' ? 2 : 0)
              .onSelect((index: number) => { this.importLanguage = index === 1 ? 'javascript' : index === 2 ? 'steps-v1' : 'unknown'; })
            Text(this.importText).fontSize(11).fontColor($r('app.color.v2_muted')).maxLines(6).width('100%')
            Row({ space: 8 }) {
              Button('创建副本').height(48).backgroundColor($r('app.color.v2_accent')).fontColor($r('app.color.v2_accent_text')).onClick(() => { this.confirmImport(); })
              Button('取消').height(44).backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).onClick(() => { this.importText = ''; })
            }
          }.padding(12).backgroundColor($r('app.color.v2_surface')).borderRadius(12)
        }
        Row() {
          Text(this.showTrash ? '回收站 · 恢复不重启计划' : this.showArchived ? '已归档' : '保存在本机').fontSize(13).fontColor($r('app.color.v2_muted'))
          Blank()
          Button('新建脚本').id('library-new').fontSize(13).height(44).fontColor($r('app.color.v2_text'))
            .backgroundColor($r('app.color.v2_card')).enabled(this.editable()).onClick(() => { this.newScript(); })
        }.width('100%')
        if (this.renameId.length > 0) {
          Column({ space: 12 }) {
            Text('重命名「' + this.renameOriginalName + '」').fontSize(14).fontColor($r('app.color.v2_text')).width('100%')
            if (this.renameProblem.length > 0) {
              Text(this.renameProblem).id('script-rename-feedback').fontSize(13).fontColor($r('app.color.v2_error')).width('100%')
            }
            TextInput({ text: this.renameText, placeholder: '新脚本名称' }).id('script-rename-input')
              .maxLength(SCRIPT_NAME_MAX_LENGTH).fontSize(14).height(44).fontColor($r('app.color.v2_text'))
              .placeholderColor($r('app.color.v2_muted')).backgroundColor($r('app.color.v2_card')).enabled(this.editable())
              .onChange((v: string) => { this.renameText = v; })
            Row({ space: 8 }) {
              Button('确认名称').id('script-rename-confirm').fontSize(13).height(48).backgroundColor($r('app.color.v2_accent')).fontColor($r('app.color.v2_accent_text'))
                .enabled(this.editable()).onClick(() => { this.renameScript(); })
              Button('取消重命名').id('script-rename-cancel').fontSize(13).height(44).backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text'))
                .enabled(!this.saving).onClick(() => { this.cancelRename(); })
            }.width('100%')
          }.width('100%').padding(16).backgroundColor($r('app.color.v2_surface')).borderRadius(16)
        }
        if (this.visibleScripts().length === 0) {
          Column({ space: 8 }) {
            Text('没有匹配的脚本').fontSize(18).fontColor($r('app.color.v2_text'))
            Text('新建脚本，或切换分类查看。').fontSize(13).fontColor($r('app.color.v2_muted'))
          }.width('100%').padding({ top: 32, bottom: 32 }).backgroundColor($r('app.color.v2_surface')).borderRadius(16)
        }
        ForEach(this.visibleScripts(), (item: SavedScript) => {
          Column({ space: 12 }) {
            Row({ space: 8 }) {
              Text((item.favorite ? '★ ' : '') + item.name).fontSize(17).fontWeight(FontWeight.Medium).fontColor($r('app.color.v2_text'))
                .layoutWeight(1).maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
              if (item.deletedAt === 0) {
                Button('运行').id('script-run-saved-' + item.id).fontSize(14).height(48)
                  .backgroundColor($r('app.color.v2_accent')).fontColor($r('app.color.v2_accent_text')).enabled(this.editable() && !this.busy && !this.running && item.language !== 'unknown')
                  .onClick(() => { this.runSaved(item); })
              }
            }.width('100%')
            Text(this.languageLabel(item.language) + ' · v' + item.revision).fontSize(12)
              .fontColor(item.language === 'unknown' ? $r('app.color.v2_warning') : $r('app.color.v2_accent')).width('100%')
            Text(this.updatedLabel(item)).fontSize(12).fontColor($r('app.color.v2_muted')).width('100%')
            Text(item.content).fontSize(12).fontFamily('monospace').fontColor($r('app.color.v2_muted'))
              .width('100%').maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
            if (item.deletedAt > 0) {
              Row({ space: 8 }) {
                Button('恢复').backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).height(44).onClick(() => { this.restoreScript(item); })
                Button('永久删除').backgroundColor($r('app.color.v2_card')).height(44).fontColor($r('app.color.v2_error')).onClick(() => { this.confirmPurge(item); })
              }.width('100%')
            } else {
            Row({ space: 8 }) {
              Button('编辑').id('script-open-' + item.id).layoutWeight(1).fontSize(13).height(44)
                .backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).enabled(this.editable()).onClick(() => { this.selectScript(item); })
              Button('更多').id('script-rename-' + item.id).layoutWeight(1).fontSize(13).height(44)
                .backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).enabled(this.editable())
                .bindMenu([
                  { value: '重命名', action: () => { this.beginRename(item); } },
                  { value: '复制', action: () => { this.copyScript(item); } },
                  { value: '版本记录', action: () => { this.showVersions(item); } },
                  { value: '导出', action: () => { this.exportScript(item); } },
                  { value: item.favorite ? '取消收藏' : '收藏', action: () => { this.changeFlags(item, false); } },
                  { value: item.archived ? '取消归档' : '归档', action: () => { this.changeFlags(item, true); } }
                ])
              Button('删除').id('script-delete-' + item.id).layoutWeight(1).fontSize(13).height(44)
                .backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_error')).enabled(this.editable())
                .onClick(() => { this.confirmDelete(item); })
            }.width('100%')
            }
          }.width('100%').padding(16).backgroundColor($r('app.color.v2_surface')).borderRadius(16)
        }, (item: SavedScript) => item.id + '_' + item.updatedAt)
      } else {
        Row() {
          Text(this.currentId.length === 0 ? '新脚本 · 草稿' : (this.dirty() ? '正在编辑下一版 · v' + this.revision : '已保存 v' + this.revision))
            .id('script-save-status').fontSize(12).fontColor(this.dirty() ? $r('app.color.v2_warning') : $r('app.color.v2_muted'))
          Blank()
          Button('新建').id('script-new').height(44).fontSize(13).backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text'))
            .enabled(this.editable()).onClick(() => { this.newScript(); })
          Button(this.saving ? '保存中…' : '保存').id('script-save').height(48).fontSize(13)
            .backgroundColor($r('app.color.v2_accent')).fontColor($r('app.color.v2_accent_text')).margin({ left: 8 }).enabled(this.editable())
            .onClick(() => { this.saveScript(); })
        }.width('100%')
        TextInput({ text: this.nameText, placeholder: '脚本名称（最多 40 字）' }).id('script-name')
          .maxLength(SCRIPT_NAME_MAX_LENGTH).fontSize(14).height(44).fontColor($r('app.color.v2_text'))
          .placeholderColor($r('app.color.v2_muted')).backgroundColor($r('app.color.v2_card')).borderRadius(12).enabled(this.editable())
          .onChange((v: string) => { this.nameText = v; this.changed(); })
        Row({ space: 10 }) {
          Text('脚本格式').fontSize(13).fontColor($r('app.color.v2_muted'))
          Select([{ value: 'JavaScript' }, { value: '步骤 v1' }, { value: '待确认格式' }])
            .selected(this.language === 'javascript' ? 0 : this.language === 'steps-v1' ? 1 : 2)
            .value(this.languageLabel(this.language)).enabled(this.editable())
            .onSelect((index: number) => { this.language = index === 0 ? 'javascript' : index === 1 ? 'steps-v1' : 'unknown'; this.changed(); })
        }.width('100%')
        if (this.language === 'unknown') {
          Text('旧脚本尚未确认格式。请检查代码，选择 JavaScript 或步骤 v1 后保存。')
            .fontSize(12).fontColor($r('app.color.v2_warning')).width('100%')
        }
        TextArea({ text: this.scriptText, placeholder: this.language === 'steps-v1' ? '例如：tap 100 200' : '例如：const amount = "406.31";\nreturn amount;' }).id('script-content')
          .maxLength(SCRIPT_MAX_LENGTH).fontSize(13).fontFamily('monospace').fontColor($r('app.color.v2_text'))
          .placeholderColor($r('app.color.v2_muted')).backgroundColor($r('app.color.v2_surface')).borderRadius(12).height(220).width('100%')
          .enabled(this.editable()).onChange((v: string) => { this.scriptText = v; this.changed(); })
        Text(this.draftStatus).fontSize(12).fontColor($r('app.color.v2_muted')).width('100%')
        Row({ space: 8 }) {
          Button(this.currentId.length > 0 ? '运行已保存版本' : '运行草稿')
            .fontSize(14).height(48).backgroundColor($r('app.color.v2_accent')).fontColor($r('app.color.v2_accent_text')).layoutWeight(1)
            .enabled(!this.running && !this.busy && this.editable() && this.scriptText.trim().length > 0)
            .onClick(() => {
              if (this.currentId.length > 0 && this.repository !== null) { this.runSaved(this.repository.get(this.currentId)); }
              else { this.prepareRun(this.draftSnapshot(), true); }
            })
          if (this.currentId.length > 0 && this.dirty()) {
            Button('运行草稿').fontSize(14).height(44).backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text'))
              .enabled(!this.running && !this.busy && this.editable())
              .onClick(() => { this.prepareRun(this.draftSnapshot(), true); })
          }
        }.width('100%')
        Button(this.checking ? '检查中…' : '检查 JavaScript 语法').id('script-check-js').height(44).fontSize(14).width('100%')
          .backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).enabled(this.editable() && !this.running && !this.busy && this.language === 'javascript' && this.scriptText.trim().length > 0)
          .onClick(() => { this.checkSyntax(); })
        Button(this.showParameters ? '收起参数定义' : '参数定义').height(44).fontSize(13).width('100%')
          .backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).onClick(() => { this.showParameters = !this.showParameters; })
        if (this.showParameters) {
          Text('JSON Schema：支持字符串、整数、数字、布尔、枚举、对象和数组。金额用 string + format: decimal。运行时通过 hdc.inputs 读取。')
            .fontSize(12).fontColor($r('app.color.v2_muted')).width('100%')
          TextArea({ text: this.inputSchema }).fontSize(12).fontFamily('monospace').height(160)
            .fontColor($r('app.color.v2_text')).backgroundColor($r('app.color.v2_surface')).onChange((v: string) => { this.inputSchema = v; this.changed(); })
        }
        Text('JavaScript 示例：await deviceCall("tap", {x: 100, y: 200})；可用 setTimeout / setInterval。设备工具返回 text 和 imageB64。')
          .fontSize(12).fontColor($r('app.color.v2_muted')).width('100%')
        Text('JavaScript 默认不限时，可随时停止。用 debugPause("检查", {count}) 暂停并查看传入的变量。')
          .fontSize(12).fontColor($r('app.color.v2_muted')).width('100%')
        Column({ space: 8 }) {
          Text('一次性定时运行 JavaScript').fontSize(15).fontColor($r('app.color.v2_text')).width('100%')
          Text('按已保存版本执行一次，不自动重复。系统择机调度，可能延迟；超过设定时间 15 分钟不执行。需有网络连接、无线调试授权且屏幕解锁。')
            .fontSize(12).fontColor($r('app.color.v2_warning')).width('100%')
          Text(this.systemWorksKnown ? '系统中已注册：' + this.systemWorks.length + ' 项' : '系统注册状态暂不可用')
            .id('schedule-system-count').fontSize(12).fontColor($r('app.color.v2_muted')).width('100%')
          Row({ space: 8 }) {
            TextInput({ text: this.scheduleMinutes, placeholder: '多少分钟后' }).id('schedule-minutes')
              .layoutWeight(1).height(44).type(InputType.Number).backgroundColor($r('app.color.v2_card'))
              .fontColor($r('app.color.v2_text')).onChange((v: string) => { this.scheduleMinutes = v; })
            Button('提交定时').id('schedule-create').height(48).enabled(!this.scheduling && this.editable())
              .backgroundColor($r('app.color.v2_accent')).fontColor($r('app.color.v2_accent_text')).onClick(() => { this.scheduleCurrent(); })
            Button('刷新').id('schedule-refresh').height(44).backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text'))
              .onClick(() => { this.refreshSchedules(); })
          }.width('100%')
          ForEach(this.schedules, (task: ScriptSchedule) => {
            Column({ space: 4 }) {
              Text(new Date(task.dueAt).toLocaleString() + ' · ' + this.scheduleStateLabel(task.state) +
                (this.systemWorksKnown && this.systemWorks.includes(task.workId) ? ' · 系统已登记' : ''))
                .id('schedule-state-' + task.scriptId + '-' + task.id).fontSize(12).fontColor($r('app.color.v2_text')).width('100%')
              Text(task.message.length > 0 ? task.message : '脚本快照 ' + task.scriptId)
                .id('schedule-message-' + task.scriptId + '-' + task.id).fontSize(12).fontColor($r('app.color.v2_muted')).width('100%')
              if (task.state === 'registering' || task.state === 'pending' || task.state === 'awaiting_confirmation') {
                Button('取消任务').backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).id('schedule-cancel-' + task.scriptId + '-' + task.id).height(44).enabled(!this.scheduling)
                  .onClick(() => { this.cancelSchedule(task); })
              } else if (task.state !== 'claimed') {
                Button('清理记录').backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).id('schedule-remove-' + task.scriptId + '-' + task.id).height(44).enabled(!this.scheduling)
                  .onClick(() => { this.removeSchedule(task); })
              }
            }.width('100%').padding(8).backgroundColor($r('app.color.v2_card')).borderRadius(8)
          }, (task: ScriptSchedule): string => task.id + task.state + task.message)
        }.width('100%').padding(12).backgroundColor($r('app.color.v2_surface')).borderRadius(12)
        Text('tap / long / double / swipe / back / home / delay / text / start / kill / screen / shell')
          .fontSize(12).fontColor($r('app.color.v2_muted')).width('100%')
      }
    }.width('100%')
  }
}
