import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { http } from '@kit.NetworkKit';
import { AiAgent, AiConfig, AiEvent, AiMessage } from '../hdc/AiAgent';
import { McpServer, ToolOut } from '../hdc/McpServer';
import { JsonVal } from '../hdc/Json';
import { errText } from '../hdc/HdcClient';
import { RunControl, RunExecutionResult, RunRecord, RunRequest, RunService } from '../runtime/RunService';
import { ChatRepository } from './ChatRepository';
import { ChatSecrets } from './ChatSecrets';
import { ChatExport, ChatModel, ChatSession, ChatTurn, chatId, chatStateLabel } from './ChatTypes';

class ChatJob {
  session: ChatSession = new ChatSession();
  turn: ChatTurn = new ChatTurn();
  messages: AiMessage[] = [];
  text: string = '';
  key: string = '';
  runId: string = '';
  agent: AiAgent | null = null;
  baseSeq: number = 0;
  cancelRequested: boolean = false;
  effectStatus: string = 'none';
}

class ChatSubmission {
  cancelled: boolean = false;
  job: ChatJob | null = null;
  completion: Promise<void>;
  resolve: () => void = (): void => {};
  constructor() {
    this.completion = new Promise<void>((resolve: () => void): void => { this.resolve = resolve; });
  }
}

class ProbeMessage { role: string = 'user'; content: string = 'Reply OK.'; }
class ProbeRequest { model: string = ''; messages: ProbeMessage[] = [new ProbeMessage()]; max_tokens: number = 8; stream: boolean = false; }
class ChatRunReference { sessionId: string = ''; turnId: string = ''; modelId: string = ''; }

/** Application-scoped chat state. Views subscribe but never cancel it on disappearance. */
export class ChatService {
  private static instance: ChatService | null = null;
  private context: common.Context;
  private mcp: McpServer;
  private repo: ChatRepository;
  private secrets: ChatSecrets = new ChatSecrets();
  private runs: RunService;
  private ready: Promise<void> | null = null;
  private listeners: Array<() => void> = [];
  private cached: Map<string, ChatSession> = new Map<string, ChatSession>();
  private queue: ChatJob[] = [];
  private active: ChatJob | null = null;
  private activePromise: Promise<void> | null = null;
  private draftTimer: number = -1;
  private streamTimer: number = -1;
  private displayTimer: number = -1;
  private loadingGeneration: number = 0;
  private submitting: boolean = false;
  private pendingSubmissions: Map<string, ChatSubmission> = new Map<string, ChatSubmission>();
  private query: string = '';
  private scope: string = 'recent';
  sessions: ChatSession[] = [];
  models: ChatModel[] = [];
  current: ChatSession | null = null;
  messages: AiMessage[] = [];
  draft: string = '';
  selectedModelId: string = '';
  status: string = '';
  error: string = '';
  initialized: boolean = false;
  hasMoreSessions: boolean = false;

  private constructor(context: common.Context, mcp: McpServer) {
    this.context = context; this.mcp = mcp;
    this.repo = new ChatRepository(context); this.runs = RunService.get(context);
  }
  static get(context: common.Context, mcp: McpServer): ChatService {
    if (ChatService.instance === null) { ChatService.instance = new ChatService(context, mcp); }
    return ChatService.instance;
  }
  static existing(): ChatService {
    if (ChatService.instance === null) { throw new Error('ChatService must be configured by AppServices before showing the chat view'); }
    return ChatService.instance;
  }
  subscribe(listener: () => void): () => void {
    this.listeners.push(listener);
    return (): void => { this.listeners = this.listeners.filter((item: () => void): boolean => item !== listener); };
  }
  private notify(): void { for (const listener of this.listeners) { listener(); } }
  private problem(error: Error | string): void { this.error = typeof error === 'string' ? error : errText(error); this.notify(); }
  activeSessionId(): string { return this.active === null ? '' : this.active.session.id; }
  activeTitle(): string { return this.active === null ? '' : this.active.session.title; }
  activeRunId(): string { return this.active === null ? '' : this.active.runId; }
  isBusy(id: string): boolean {
    return this.pendingSubmissions.has(id) || this.activeSessionId() === id ||
      this.queue.some((job: ChatJob): boolean => job.session.id === id);
  }

  initialize(): Promise<void> {
    if (this.ready === null) { this.ready = this.load().catch((error: Error): void => { this.ready = null; throw error; }); }
    return this.ready;
  }
  private async load(): Promise<void> {
    await this.repo.initialize();
    this.models = await this.repo.models();
    if (this.models.length === 0) { await this.migrateModel(); }
    this.selectedModelId = await this.repo.meta('selectedModel');
    if (!this.models.some((model: ChatModel): boolean => model.id === this.selectedModelId)) {
      this.selectedModelId = this.models.length > 0 ? this.models[0].id : '';
    }
    this.draft = await this.repo.meta('newDraft');
    await this.refresh();
    this.initialized = true; this.notify();
  }
  private async migrateModel(): Promise<void> {
    const model: ChatModel = new ChatModel(); model.id = chatId('model');
    const pref: preferences.Preferences = preferences.getPreferencesSync(this.context, { name: 'hdcctl' });
    const base: preferences.ValueType = pref.getSync('dsBase', model.baseUrl);
    const name: preferences.ValueType = pref.getSync('dsModel', model.model);
    const key: preferences.ValueType = pref.getSync('dsKey', '');
    if (typeof base === 'string' && base.length > 0) { model.baseUrl = base; }
    if (typeof name === 'string' && name.length > 0) { model.model = name; }
    // Capabilities must be chosen explicitly; a model name is not a capability contract.
    model.vision = false;
    if (typeof key === 'string' && key.length > 0) {
      if (await this.secrets.save(model.id, key)) { pref.deleteSync('dsKey'); await pref.flush(); }
      else { this.error = '系统安全存储不可用，旧密钥尚未迁移；本次会话可继续使用。'; }
    }
    await this.repo.saveModel(model); this.models = [model];
  }

  async refresh(query: string = this.query, scope: string = this.scope, append: boolean = false): Promise<void> {
    this.query = query; this.scope = scope;
    const list: ChatSession[] = await this.repo.list(query, scope, append ? this.sessions.length : 0);
    if (query !== this.query || scope !== this.scope) { return; }
    this.hasMoreSessions = list.length === 50;
    this.sessions = append ? this.sessions.concat(list) : list;
    this.notify();
  }
  private async session(id: string): Promise<ChatSession> {
    const existing: ChatSession | undefined = this.cached.get(id);
    if (existing !== undefined) { return existing; }
    const loaded: ChatSession | null = await this.repo.get(id);
    if (loaded === null) { throw new Error('会话不存在'); }
    this.cached.set(id, loaded); return loaded;
  }
  async select(id: string): Promise<void> {
    await this.flushDraft();
    const generation: number = ++this.loadingGeneration;
    const session: ChatSession = await this.session(id);
    const job: ChatJob | undefined = this.active !== null && this.active.session.id === id ? this.active : this.queue.find((item: ChatJob): boolean => item.session.id === id);
    const messages: AiMessage[] = job !== undefined ? job.messages : await this.repo.messages(id);
    if (generation !== this.loadingGeneration) { return; }
    this.current = session; this.messages = messages.slice(); this.draft = session.draft;
    if (this.models.some((model: ChatModel): boolean => model.id === session.modelId)) { this.selectedModelId = session.modelId; }
    this.error = ''; this.notify();
  }
  async newChat(): Promise<void> {
    await this.flushDraft(); ++this.loadingGeneration;
    this.current = null; this.messages = []; this.draft = await this.repo.meta('newDraft');
    this.error = ''; this.notify();
  }
  updateDraft(text: string): void {
    this.draft = text;
    if (this.current !== null) { this.current.draft = text; }
    if (this.draftTimer !== -1) { clearTimeout(this.draftTimer); }
    this.draftTimer = setTimeout((): void => { this.flushDraft().catch((e: Error): void => this.problem(e)); }, 400);
  }
  async flushDraft(): Promise<void> {
    if (this.draftTimer !== -1) { clearTimeout(this.draftTimer); this.draftTimer = -1; }
    if (this.current === null) { await this.repo.setMeta('newDraft', this.draft); }
    else { this.current.draft = this.draft; await this.repo.saveSession(this.current); }
  }
  async chooseModel(id: string): Promise<void> {
    if (!this.models.some((model: ChatModel): boolean => model.id === id)) { throw new Error('模型配置不存在'); }
    this.selectedModelId = id;
    await this.repo.setMeta('selectedModel', id);
    if (this.current !== null) { this.current.modelId = id; await this.repo.saveSession(this.current); }
    this.notify();
  }
  async saveModel(model: ChatModel, key: string): Promise<void> {
    if (!model.name.trim() || !model.model.trim()) { throw new Error('请填写配置名称与模型 ID'); }
    if (!/^https?:\/\/[^\s/]+(?:\/[^\s]*)?$/.test(model.baseUrl)) { throw new Error('Base URL 必须为有效的 http(s) 地址'); }
    if (!Number.isSafeInteger(model.maxSteps) || model.maxSteps < 1 || model.maxSteps > 100) { throw new Error('步骤限制应为 1–100'); }
    if (!Number.isSafeInteger(model.contextChars) || model.contextChars < 4000 || model.contextChars > 1000000) { throw new Error('上下文字符预算应为 4000–1000000'); }
    if (!model.id) { model.id = chatId('model'); }
    if (key.trim().length > 0 && !await this.secrets.save(model.id, key.trim())) {
      this.error = '系统安全存储不可用：密钥仅在本次运行保留，重启后需重新输入。';
    }
    await this.repo.saveModel(model); this.models = await this.repo.models(); await this.chooseModel(model.id);
  }
  async deleteModel(id: string): Promise<void> {
    if (this.models.length <= 1) { throw new Error('请至少保留一个模型配置'); }
    if (this.active !== null && this.active.turn.model.id === id || this.queue.some((j: ChatJob): boolean => j.turn.model.id === id)) { throw new Error('该模型正在执行或排队，请结束任务后删除'); }
    await this.secrets.remove(id); await this.repo.deleteModel(id); this.models = await this.repo.models();
    if (this.selectedModelId === id) { await this.chooseModel(this.models[0].id); } this.notify();
  }
  async testModel(model: ChatModel, unsavedKey: string = ''): Promise<string> {
    const key: string = unsavedKey.trim() || await this.secrets.load(model.id);
    if (!key) { throw new Error('请先输入密钥'); }
    const request: http.HttpRequest = http.createHttp();
    let base: string = model.baseUrl.replace(/\/+$/, '');
    if (!base.endsWith('/chat/completions')) { base += '/chat/completions'; }
    const payload: ProbeRequest = new ProbeRequest(); payload.model = model.model;
    try {
      const response: http.HttpResponse = await request.request(base, {
        method: http.RequestMethod.POST, connectTimeout: 15000, readTimeout: 30000,
        header: { 'Content-Type': 'application/json', 'Authorization': 'Bearer ' + key },
        extraData: JSON.stringify(payload)
      });
      if (response.responseCode < 200 || response.responseCode >= 300) { throw new Error('连接测试 HTTP ' + response.responseCode); }
      return '连接与文本回复可用；视觉和工具能力仍以供应商说明及实际调用为准。';
    } finally { request.destroy(); }
  }

  async send(text: string = this.draft): Promise<void> {
    await this.initialize();
    if (this.submitting) { return; }
    this.submitting = true;
    let submission: ChatSubmission | null = null;
    let submissionId: string = '';
    try {
      // Freeze the send target before any key/database await. Navigation is independent.
      const targetSession: ChatSession | null = this.current;
      const targetGeneration: number = this.loadingGeneration;
      const submittedDraft: string = this.draft;
      const targetModelId: string = this.selectedModelId;
      if (!text.trim()) { return; }
      if (targetSession !== null && targetSession.deletedAt > 0) { throw new Error('请先从回收站恢复此会话'); }
      if (targetSession !== null && this.isBusy(targetSession.id)) { throw new Error('此会话仍在处理，输入已保留为草稿'); }
      const model: ChatModel | undefined = this.models.find((m: ChatModel): boolean => m.id === targetModelId);
      if (model === undefined) { throw new Error('请选择模型'); }
      const target: ChatSession = targetSession === null ? new ChatSession() : targetSession;
      if (!target.id) { target.id = chatId('chat'); target.title = text.trim().replace(/\s+/g, ' ').slice(0, 36); }
      submission = new ChatSubmission(); submissionId = target.id;
      this.pendingSubmissions.set(submissionId, submission); this.notify();
      const key: string = await this.secrets.load(model.id);
      if (submission.cancelled) { return; }
      if (!key) { throw new Error('请在模型设置中输入密钥'); }
      const job: ChatJob = new ChatJob(); job.text = text.trim(); job.key = key;
      submission.job = job;
      job.session = target;
      job.messages = await this.repo.messages(job.session.id);
      if (submission.cancelled) { job.key = ''; return; }
      this.cached.set(job.session.id, job.session);
      job.session.modelId = model.id; job.session.draft = ''; job.session.archivedAt = 0;
      job.session.state = 'queued'; job.session.updatedAt = Date.now(); job.session.preview = job.text.slice(0, 100);
      this.repairInterruptedGroups(job.messages);
      job.baseSeq = job.messages.length;
      job.turn.id = chatId('turn'); job.turn.sessionId = job.session.id;
      job.turn.model = JSON.parse(JSON.stringify(model)) as ChatModel; job.turn.state = 'queued';
      const message: AiMessage = new AiMessage(); message.id = chatId('msg'); message.role = 'user';
      message.content = job.text; message.time = Date.now(); message.state = 'queued'; message.turnId = job.turn.id;
      job.messages.push(message);
      // Persist user intent before either scheduling a model request or clearing the visible draft.
      await this.repo.checkpoint(job.session, job.messages, job.turn);
      if (submission.cancelled) {
        job.key = ''; job.turn.state = 'cancelled'; job.turn.endedAt = Date.now(); job.session.state = 'cancelled';
        message.state = 'cancelled';
        await this.saveJob(job, 'settled');
        return;
      }
      if (targetSession === null) { await this.repo.setMeta('newDraft', ''); }
      if (targetGeneration === this.loadingGeneration) {
        this.current = job.session;
        if (this.draft === submittedDraft) { this.draft = ''; }
        job.session.draft = this.draft;
        this.messages = job.messages.slice(); this.error = '';
      }
      this.queue.push(job); await this.refresh(); this.notify(); this.startNext();
    } finally {
      this.submitting = false;
      if (submission !== null) {
        this.pendingSubmissions.delete(submissionId); submission.resolve(); this.notify();
      }
    }
  }

  private repairInterruptedGroups(messages: AiMessage[]): void {
    for (let index: number = 0; index < messages.length; index++) {
      const message: AiMessage = messages[index];
      if (message.role !== 'assistant' || message.toolCalls.length === 0) { continue; }
      let insertion: number = index + 1;
      while (insertion < messages.length && messages[insertion].role === 'tool') { insertion++; }
      for (const call of message.toolCalls) {
        if (!messages.slice(index + 1, insertion).some((m: AiMessage): boolean => m.toolCallId === call.id)) {
          const result: AiMessage = new AiMessage(); result.id = chatId('msg'); result.role = 'tool';
          result.toolCallId = call.id; result.name = call.name; result.turnId = message.turnId;
          result.state = 'interrupted'; result.isError = true;
          result.content = '[上次运行中断，结果未知。继续前须检查当前状态，不自动重放。]';
          messages.splice(insertion++, 0, result);
        }
      }
    }
  }
  private startNext(): void {
    if (this.active !== null || this.queue.length === 0) { return; }
    const next: ChatJob | undefined = this.queue.shift();
    if (next === undefined) { return; }
    this.active = next;
    this.activePromise = this.runJob(next).catch((e: Error): void => { this.problem(e); }).finally((): void => {
      this.active = null; this.activePromise = null; this.notify(); this.startNext();
    });
  }
  private async saveJob(job: ChatJob, stage: string): Promise<void> {
    const agent: AiAgent | null = job.agent;
    if (agent !== null) { job.messages = agent.history; }
    for (const m of job.messages) { if (!m.id) { m.id = chatId('msg'); } }
    if (stage === 'terminal' && agent !== null) {
      job.turn.state = agent.finalStatus; job.turn.detail = agent.lastError;
      job.turn.endedAt = Date.now(); job.session.state = agent.finalStatus;
    }
    job.session.updatedAt = Date.now();
    const last: AiMessage | undefined = job.messages.slice().reverse().find((m: AiMessage): boolean => m.role === 'assistant' && m.content.length > 0);
    if (last !== undefined) { job.session.preview = last.content.slice(0, 100); }
    await this.repo.checkpoint(job.session, job.messages.slice(job.baseSeq), job.turn, job.baseSeq);
    if (this.current !== null && this.current.id === job.session.id) { this.messages = job.messages.slice(); }
    this.notify();
  }
  private async runJob(job: ChatJob): Promise<void> {
    const request: RunRequest = new RunRequest(); request.kind = 'ai'; request.origin = 'ai';
    request.title = job.session.title; request.idempotencyKey = job.turn.id;
    request.timeoutMs = 1800000; request.requiresDevice = job.turn.model.tools;
    // Run records reference conversation IDs, never the key or message body.
    const reference: ChatRunReference = new ChatRunReference(); reference.sessionId = job.session.id;
    reference.turnId = job.turn.id; reference.modelId = job.turn.model.id;
    request.parametersJson = JSON.stringify(reference);
    try {
      const run: RunRecord = await this.runs.start(request, async (_request: RunRequest, control: RunControl): Promise<RunExecutionResult> => {
        job.runId = control.runId;
        control.setStopObserver((): boolean => job.cancelRequested);
        control.checkpoint();
        const agent: AiAgent = new AiAgent(this.mcp); job.agent = agent;
        const config: AiConfig = new AiConfig(); config.apiKey = job.key;
        config.baseUrl = job.turn.model.baseUrl; config.model = job.turn.model.model;
        config.vision = job.turn.model.vision; config.tools = job.turn.model.tools;
        config.contextChars = job.turn.model.contextChars; config.maxSteps = job.turn.model.maxSteps;
        agent.cfg = config; agent.history = job.messages; agent.turnId = job.turn.id;
        agent.cancelled = (): boolean => control.isCancelled();
        agent.toolExecutor = async (name: string, args: JsonVal | null, stop: () => boolean): Promise<ToolOut> => {
          control.checkpoint();
          const out: ToolOut = await this.mcp.callToolPublic(name, args, (): boolean => stop() || control.isCancelled(), control);
          if (out.effectStatus === 'unknown' || job.effectStatus === 'unknown') { job.effectStatus = 'unknown'; }
          else if (out.effectStatus === 'partial' || job.effectStatus === 'partial') { job.effectStatus = 'partial'; }
          else if (out.effectStatus === 'confirmed') { job.effectStatus = 'confirmed'; }
          return out;
        };
        agent.checkpoint = async (stage: string): Promise<void> => { await this.saveJob(job, stage); };
        agent.listener = (event: AiEvent): void => { this.onEvent(job, event); };
        job.turn.state = 'running'; job.session.state = 'running'; this.notify();
        const cancelTimer: number = setInterval((): void => { if (control.isCancelled()) { agent.abort(); } }, 100);
        try { await agent.send(job.text, true); }
        finally { clearInterval(cancelTimer); job.key = ''; config.apiKey = ''; }
        const result: RunExecutionResult = new RunExecutionResult();
        result.text = agent.lastError || chatStateLabel(agent.finalStatus);
        result.isError = agent.finalStatus !== 'completed';
        result.code = agent.finalStatus === 'needs_attention' ? 'BUDGET_EXHAUSTED' : agent.finalStatus === 'cancelled' ? 'RUN_CANCELLED' : '';
        result.effectStatus = job.effectStatus;
        if (result.effectStatus === 'none' && control.didDispatch()) { result.effectStatus = 'unknown'; }
        return result;
      });
      job.runId = run.id; this.notify();
      if (job.cancelRequested) { await this.runs.cancel(run.id); }
      const settled: RunRecord = await this.runs.wait(run.id);
      if (job.agent === null || settled.state === 'timed_out') {
        job.turn.state = settled.state === 'cancelled' ? 'cancelled' : settled.state === 'timed_out' ? 'interrupted' : 'failed';
        job.session.state = job.turn.state; job.turn.detail = settled.result.text; job.turn.endedAt = Date.now();
        for (const m of job.messages) { if (m.state === 'queued') { m.state = job.turn.state; } }
        await this.saveJob(job, 'settled');
      }
    } catch (error) {
      job.session.state = 'failed'; job.turn.state = 'failed'; job.turn.detail = errText(error); job.turn.endedAt = Date.now();
      await this.saveJob(job, 'settled'); this.problem(job.turn.detail);
    } finally {
      if (this.streamTimer !== -1) { clearTimeout(this.streamTimer); this.streamTimer = -1; }
      if (this.displayTimer !== -1) { clearTimeout(this.displayTimer); this.displayTimer = -1; }
      job.key = ''; await this.refresh();
    }
  }
  private onEvent(job: ChatJob, event: AiEvent): void {
    if (event.kind === 'status' || event.kind === 'tool_start') {
      this.status = event.kind === 'tool_start' ? '执行 ' + event.name : event.text;
    }
    if (event.kind === 'text') {
      if (this.current !== null && this.current.id === job.session.id) { this.messages = job.messages.slice(); }
      if (this.displayTimer === -1) {
        this.displayTimer = setTimeout((): void => { this.displayTimer = -1; this.notify(); }, 100);
      }
      if (this.streamTimer === -1) {
        this.streamTimer = setTimeout((): void => {
          this.streamTimer = -1;
          this.saveJob(job, 'stream').catch((error: Error): void => {
            if (job.agent !== null) { job.agent.abort(); }
            this.problem('保存回复失败，已停止后续操作：' + errText(error));
          });
        }, 400);
      }
      return;
    }
    if (event.kind === 'error') { this.error = event.text; }
    this.notify();
  }

  async stop(id: string): Promise<void> {
    const submission: ChatSubmission | undefined = this.pendingSubmissions.get(id);
    if (submission !== undefined) {
      submission.cancelled = true;
      if (submission.job !== null) { submission.job.cancelRequested = true; }
      await submission.completion;
    }
    const queued: ChatJob | undefined = this.queue.find((job: ChatJob): boolean => job.session.id === id);
    if (queued !== undefined) {
      this.queue = this.queue.filter((job: ChatJob): boolean => job !== queued);
      queued.turn.state = 'cancelled'; queued.session.state = 'cancelled'; queued.turn.endedAt = Date.now(); queued.key = '';
      for (const m of queued.messages) { if (m.state === 'queued') { m.state = 'cancelled'; } }
      await this.saveJob(queued, 'settled'); await this.refresh(); return;
    }
    const active: ChatJob | null = this.active;
    if (active === null || active.session.id !== id) { return; }
    active.session.state = 'cancelling'; this.notify();
    active.cancelRequested = true;
    if (active.agent !== null) { active.agent.abort(); }
    if (active.runId) { await this.runs.cancel(active.runId); }
    if (this.activePromise !== null) { await this.activePromise; }
  }
  async rename(id: string, title: string): Promise<void> {
    if (!title.trim()) { throw new Error('标题不能为空'); }
    const session: ChatSession = await this.session(id); session.title = title.trim().slice(0, 100);
    await this.repo.saveSession(session); await this.refresh();
  }
  async pin(id: string): Promise<void> {
    const session: ChatSession = await this.session(id); session.pinnedAt = session.pinnedAt ? 0 : Date.now();
    await this.repo.saveSession(session); await this.refresh();
  }
  async archive(id: string): Promise<void> {
    if (this.isBusy(id)) { throw new Error('请先结束运行，再归档会话'); }
    const session: ChatSession = await this.session(id); session.archivedAt = session.archivedAt ? 0 : Date.now();
    await this.repo.saveSession(session); await this.refresh();
  }
  async trash(id: string, stopFirst: boolean = false): Promise<void> {
    if (this.isBusy(id)) {
      if (!stopFirst) { throw new Error('此会话仍在运行，请选择“停止后删除”'); }
      await this.stop(id);
    }
    const session: ChatSession = await this.session(id); session.deletedAt = Date.now();
    await this.repo.saveSession(session); await this.refresh(); this.notify();
  }
  async restore(id: string): Promise<void> {
    const session: ChatSession = await this.session(id); session.deletedAt = 0; session.archivedAt = 0;
    await this.repo.saveSession(session); await this.refresh();
  }
  async purge(id: string): Promise<void> {
    if (this.isBusy(id)) { throw new Error('正在运行的会话不能永久删除'); }
    await this.repo.deletePermanently(id); this.cached.delete(id);
    if (this.current !== null && this.current.id === id) { this.current = null; this.messages = []; this.draft = ''; }
    await this.refresh();
  }
  async branch(messageId: string, editedText: string): Promise<void> {
    if (this.current === null) { return; }
    const source: ChatSession = this.current;
    const index: number = this.messages.findIndex((m: AiMessage): boolean => m.id === messageId && m.role === 'user');
    if (index < 0) { throw new Error('只能从用户消息创建分支'); }
    await this.flushDraft();
    const target: ChatSession = new ChatSession(); target.id = chatId('chat'); target.title = source.title + ' · 分支';
    target.parentId = source.id; target.modelId = this.selectedModelId; target.draft = editedText;
    const prior: AiMessage[] = JSON.parse(JSON.stringify(this.messages.slice(0, index))) as AiMessage[];
    for (const message of prior) { message.id = chatId('msg'); }
    const turn: ChatTurn = new ChatTurn(); turn.id = chatId('branch'); turn.sessionId = target.id; turn.state = 'completed';
    await this.repo.checkpoint(target, prior, turn); this.cached.set(target.id, target);
    await this.select(target.id); await this.refresh();
  }
  async exportConversation(id: string, format: string, includeTools: boolean = false): Promise<string> {
    const session: ChatSession = await this.session(id);
    const messages: AiMessage[] = await this.repo.messages(id);
    const data: ChatExport = new ChatExport();
    data.session = JSON.parse(JSON.stringify(session)) as ChatSession; data.session.draft = '';
    data.messages = messages.map((m: AiMessage): AiMessage => {
      const copy: AiMessage = JSON.parse(JSON.stringify(m)) as AiMessage;
      copy.imageB64 = '';
      if (!includeTools) {
        copy.toolCalls = [];
        if (copy.role === 'tool') { copy.content = copy.name + ' · ' + chatStateLabel(copy.state) + (copy.durationMs > 0 ? ' · ' + copy.durationMs + ' ms' : ''); }
      }
      return copy;
    });
    if (format === 'json') { return JSON.stringify(data, null, 2); }
    return '# ' + session.title + '\n\n' + data.messages.map((m: AiMessage): string => {
      return '## ' + (m.role === 'user' ? '我' : m.role === 'tool' ? '工具：' + m.name : '助手') + '\n\n' + m.content + '\n\n';
    }).join('');
  }
}
