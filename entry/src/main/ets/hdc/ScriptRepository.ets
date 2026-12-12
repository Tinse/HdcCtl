import { common } from '@kit.AbilityKit';
import { relationalStore } from '@kit.ArkData';
import { util } from '@kit.ArkTS';
import { SavedScript, ScriptStore, ScriptWriteInput, ScriptDraft, ScriptState, ScriptLanguage,
  cloneScript, SCRIPT_MAX_COUNT, SCRIPT_MAX_LENGTH, SCRIPT_MAX_BYTES, SCRIPT_NAME_MAX_LENGTH } from './ScriptStore';
import { AppDatabase } from '../storage/AppDatabase';
import { ScriptInputs, parseScriptJson, scriptJson } from '../script/ScriptInputs';
import { JsonVal, JT_OBJ, JT_STR, JT_ARR } from './Json';
import { RdbScheduleStorage } from './RdbScheduleStorage';

class ScriptExport {
  format: string = 'hdcctl-script'; version: number = 2; name: string = '';
  language: ScriptLanguage = 'unknown'; apiVersion: number = 1;
  content: string = ''; inputSchema: string = ''; resources: string[] = [];
}

/** One write queue for UI, AI and MCP. The original v1 file remains a migration backup. */
export class ScriptRepository {
  private static instances: Map<string, ScriptRepository> = new Map<string, ScriptRepository>();
  private legacy: ScriptStore;
  private db: AppDatabase;
  private items: SavedScript[] = [];
  private loaded: boolean = false;
  private loading: Promise<void> | null = null;
  private tail: Promise<void> = Promise.resolve();
  private listeners: Set<() => void> = new Set<() => void>();
  private beforeDelete: ((id: string, permanent: boolean) => Promise<void>) | null = null;
  private acquireDeleteLease: ((id: string) => Promise<string>) | null = null;
  private releaseDeleteLease: ((token: string) => Promise<void>) | null = null;

  private constructor(ctx: common.Context) { this.legacy = new ScriptStore(ctx); this.db = AppDatabase.get(ctx); }
  static forContext(ctx: common.Context): ScriptRepository {
    let repository: ScriptRepository | undefined = ScriptRepository.instances.get(ctx.filesDir);
    if (repository === undefined) { repository = new ScriptRepository(ctx); ScriptRepository.instances.set(ctx.filesDir, repository); }
    return repository;
  }
  initialize(): Promise<void> {
    if (this.loaded) { return Promise.resolve(); }
    if (this.loading !== null) { return this.loading; }
    this.loading = this.initializeDatabase().catch((error: Error): void => { this.loading = null; throw error; });
    return this.loading;
  }
  private async initializeDatabase(): Promise<void> {
    const items: SavedScript[] = await this.db.transaction(async (store: relationalStore.RdbStore): Promise<SavedScript[]> => {
      await store.executeSql('CREATE TABLE IF NOT EXISTS scripts_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)');
      await store.executeSql('CREATE TABLE IF NOT EXISTS scripts_entries (id TEXT PRIMARY KEY, revision INTEGER NOT NULL, payload TEXT NOT NULL)');
      await store.executeSql('CREATE TABLE IF NOT EXISTS scripts_revisions (script_id TEXT NOT NULL, revision INTEGER NOT NULL, payload TEXT NOT NULL, PRIMARY KEY(script_id, revision))');
      await store.executeSql('CREATE TABLE IF NOT EXISTS scripts_drafts (script_id TEXT PRIMARY KEY, payload TEXT NOT NULL)');
      await store.executeSql('CREATE TABLE IF NOT EXISTS scripts_state (script_id TEXT NOT NULL, key TEXT NOT NULL, version INTEGER NOT NULL, payload TEXT NOT NULL, PRIMARY KEY(script_id, key))');
      const marker: relationalStore.ResultSet = await store.querySql("SELECT value FROM scripts_meta WHERE key = 'migration-v1'");
      const migrated: boolean = marker.goToFirstRow(); marker.close();
      if (!migrated) {
        const old: SavedScript[] = this.legacy.load();
        for (let i: number = 0; i < old.length; i++) {
          const item: SavedScript = old[i]; item.createdAt = item.updatedAt; item.revision = 1; item.language = 'unknown';
          await this.insertSnapshot(store, item, true);
        }
        await store.executeSql("INSERT INTO scripts_meta(key,value) VALUES('migration-v1','complete')");
      }
      const rows: relationalStore.ResultSet = await store.querySql('SELECT payload FROM scripts_entries');
      const result: SavedScript[] = [];
      try { while (rows.goToNextRow()) { result.push(JSON.parse(rows.getString(0)) as SavedScript); } } finally { rows.close(); }
      return result;
    });
    this.items = items; this.loaded = true;
  }
  list(includeDeleted: boolean = false): SavedScript[] {
    if (!this.loaded) { throw new Error('SCRIPT_NOT_READY: 请先等待脚本库初始化'); }
    return this.items.filter((s: SavedScript): boolean => includeDeleted || s.deletedAt === 0)
      .map((s: SavedScript): SavedScript => cloneScript(s)).sort((a: SavedScript, b: SavedScript): number => b.updatedAt - a.updatedAt);
  }
  async refresh(): Promise<void> {
    await this.initialize();
    this.items = await this.db.withStore(async (store: relationalStore.RdbStore): Promise<SavedScript[]> => {
      const rows: relationalStore.ResultSet = await store.querySql('SELECT payload FROM scripts_entries');
      const items: SavedScript[] = [];
      try { while (rows.goToNextRow()) { items.push(JSON.parse(rows.getString(0)) as SavedScript); } } finally { rows.close(); }
      return items;
    });
  }
  get(id: string): SavedScript {
    const item: SavedScript | undefined = this.list().find((s: SavedScript): boolean => s.id === id);
    if (item === undefined) { throw new Error('SCRIPT_NOT_FOUND: 脚本不存在或已移入回收站'); } return item;
  }
  subscribe(listener: () => void): () => void { this.listeners.add(listener); return () => { this.listeners.delete(listener); }; }
  setBeforeDelete(callback: (id: string, permanent: boolean) => Promise<void>): void { this.beforeDelete = callback; }
  setDeleteLease(acquire: (id: string) => Promise<string>, release: (token: string) => Promise<void>): void {
    this.acquireDeleteLease = acquire; this.releaseDeleteLease = release;
  }
  private async deleting<T>(id: string, operation: () => Promise<T>): Promise<T> {
    let token: string | null = null;
    if (this.acquireDeleteLease !== null) { token = await this.acquireDeleteLease(id); }
    try { return await operation(); }
    finally { if (token !== null && this.releaseDeleteLease !== null) { await this.releaseDeleteLease(token); } }
  }
  private notify(): void { this.listeners.forEach((listener: () => void) => { try { listener(); } catch (_) {} }); }
  private enqueue<T>(operation: () => Promise<T>): Promise<T> {
    const result: Promise<T> = this.tail.then(async (): Promise<T> => { await this.refresh(); return operation(); });
    this.tail = result.then(() => {}, () => {}); return result;
  }
  private checked(id: string, expected: number, legacy: boolean = false, deleted: boolean = false): SavedScript {
    const item: SavedScript | undefined = this.items.find((s: SavedScript): boolean => s.id === id && (deleted || s.deletedAt === 0));
    if (item === undefined) { throw new Error('SCRIPT_NOT_FOUND: 脚本不存在或已移入回收站'); }
    if (!Number.isSafeInteger(expected) || (legacy ? item.updatedAt : item.revision) !== expected) {
      throw new Error('SCRIPT_CONFLICT: 脚本已修改，请重新读取；当前 revision=' + item.revision + ', updated_at=' + item.updatedAt);
    } return cloneScript(item);
  }
  private name(name: string, exceptId: string = ''): string {
    const value: string = name.trim();
    if (value.length === 0 || value.length > SCRIPT_NAME_MAX_LENGTH || /[\r\n\t]/.test(value)) { throw new Error('SCRIPT_INVALID_NAME: 名称须为 1–40 字，且不能包含换行或制表符'); }
    if (this.items.some((s: SavedScript): boolean => s.deletedAt === 0 && s.id !== exceptId && s.name === value)) { throw new Error('SCRIPT_NAME_EXISTS: 已有同名脚本，请先重命名'); }
    return value;
  }
  private content(content: string): string {
    if (content.trim().length === 0 || content.length > SCRIPT_MAX_LENGTH || new util.TextEncoder().encodeInto(content).byteLength > SCRIPT_MAX_BYTES) {
      throw new Error('SCRIPT_INVALID_CONTENT: 内容不能为空，最多 60000 字符 / 240000 UTF-8 字节');
    } return content;
  }
  private language(language: ScriptLanguage): ScriptLanguage {
    if (!['javascript', 'steps-v1', 'unknown'].includes(language)) { throw new Error('SCRIPT_LANGUAGE: 无效脚本语言'); } return language;
  }
  private timestamp(): number { return this.items.reduce((last: number, s: SavedScript): number => Math.max(last, s.updatedAt + 1), Date.now()); }
  private apply(item: SavedScript, input: ScriptWriteInput): SavedScript {
    if (input.name !== undefined) { item.name = this.name(input.name, item.id); }
    if (input.content !== undefined) { item.content = this.content(input.content); }
    if (input.language !== undefined) { item.language = this.language(input.language); }
    if (input.inputSchema !== undefined) { item.inputSchema = ScriptInputs.validateSchema(input.inputSchema); }
    if (input.archived !== undefined) { item.archived = input.archived; }
    if (input.favorite !== undefined) { item.favorite = input.favorite; } return item;
  }
  private async insertSnapshot(store: relationalStore.RdbStore, item: SavedScript, create: boolean): Promise<void> {
    // Recheck uniqueness and quota inside the transaction, not only the process cache.
    const current: relationalStore.ResultSet = await store.querySql('SELECT payload FROM scripts_entries');
    let count: number = 0;
    try {
      while (current.goToNextRow()) {
        const other: SavedScript = JSON.parse(current.getString(0)) as SavedScript; count++;
        if (item.deletedAt === 0 && other.deletedAt === 0 && other.id !== item.id && other.name === item.name) {
          throw new Error('SCRIPT_NAME_EXISTS: 已有同名脚本，请换一个名称');
        }
      }
    } finally { current.close(); }
    if (create && count >= SCRIPT_MAX_COUNT) { throw new Error('SCRIPT_LIMIT: 最多保存 100 个脚本（含回收站）'); }
    const text: string = JSON.stringify(item);
    if (create) { await store.executeSql('INSERT INTO scripts_entries(id,revision,payload) VALUES(?,?,?)', [item.id, item.revision, text]); }
    else {
      const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('scripts_entries');
      predicates.equalTo('id', item.id).equalTo('revision', item.revision - 1);
      const changed: number = await store.update({ revision: item.revision, payload: text }, predicates);
      this.requireChanged(changed);
    }
    await store.executeSql('INSERT INTO scripts_revisions(script_id,revision,payload) VALUES(?,?,?)', [item.id, item.revision, text]);
  }
  private requireChanged(changed: number): void {
    if (changed !== 1) { throw new Error('SCRIPT_CONFLICT: 脚本已被另一个进程修改，请重新读取'); }
  }
  private async commit(item: SavedScript, create: boolean = false): Promise<SavedScript> {
    await this.db.transaction(async (store: relationalStore.RdbStore): Promise<void> => {
      if (!create && item.deletedAt > 0) { await RdbScheduleStorage.cancelForScriptInStore(store, item.id); }
      await this.insertSnapshot(store, item, create);
    });
    this.items = create ? this.items.concat([item]) : this.items.map((s: SavedScript): SavedScript => s.id === item.id ? item : s);
    this.notify(); return cloneScript(item);
  }
  create(name: string, content: string): Promise<SavedScript> { const input: ScriptWriteInput = new ScriptWriteInput(); input.name = name; input.content = content; return this.createScript(input); }
  createScript(input: ScriptWriteInput): Promise<SavedScript> {
    const frozen: ScriptWriteInput = JSON.parse(JSON.stringify(input)) as ScriptWriteInput;
    return this.enqueue(async (): Promise<SavedScript> => {
      if (this.items.length >= SCRIPT_MAX_COUNT) { throw new Error('SCRIPT_LIMIT: 最多保存 100 个脚本（含回收站）'); }
      const item: SavedScript = new SavedScript(); item.id = util.generateRandomUUID(); item.language = 'javascript';
      item.name = this.name(frozen.name === undefined ? '' : frozen.name); item.content = this.content(frozen.content === undefined ? '' : frozen.content);
      this.apply(item, frozen); item.updatedAt = this.timestamp(); item.createdAt = item.updatedAt; return this.commit(item, true);
    });
  }
  update(id: string, name: string | undefined, content: string | undefined, expectedUpdatedAt: number): Promise<SavedScript> {
    return this.enqueue(async (): Promise<SavedScript> => {
      if (name === undefined && content === undefined) { throw new Error('SCRIPT_INVALID_UPDATE: 至少提供名称或内容'); }
      const item: SavedScript = this.checked(id, expectedUpdatedAt, true); const input: ScriptWriteInput = new ScriptWriteInput(); input.name = name; input.content = content;
      this.apply(item, input); item.revision++; item.updatedAt = this.timestamp(); return this.commit(item);
    });
  }
  updateScript(id: string, input: ScriptWriteInput, expectedRevision: number): Promise<SavedScript> {
    const frozen: ScriptWriteInput = JSON.parse(JSON.stringify(input)) as ScriptWriteInput;
    return this.enqueue(async (): Promise<SavedScript> => {
      if (frozen.name === undefined && frozen.content === undefined && frozen.language === undefined &&
        frozen.inputSchema === undefined && frozen.archived === undefined && frozen.favorite === undefined) {
        throw new Error('SCRIPT_INVALID_UPDATE: 至少提供一个修改字段');
      }
      const item: SavedScript = this.apply(this.checked(id, expectedRevision), frozen); item.revision++; item.updatedAt = this.timestamp(); return this.commit(item);
    });
  }
  async getRevision(id: string, revision: number): Promise<SavedScript> {
    await this.refresh(); this.get(id);
    return this.db.withStore(async (store: relationalStore.RdbStore): Promise<SavedScript> => {
      const rows: relationalStore.ResultSet = await store.querySql('SELECT payload FROM scripts_revisions WHERE script_id=? AND revision=?', [id, revision]);
      try { if (!rows.goToFirstRow()) { throw new Error('SCRIPT_REVISION_NOT_FOUND: 版本不存在'); } return JSON.parse(rows.getString(0)) as SavedScript; } finally { rows.close(); }
    });
  }
  async listVersions(id: string): Promise<SavedScript[]> {
    await this.initialize(); this.get(id);
    return this.db.withStore(async (store: relationalStore.RdbStore): Promise<SavedScript[]> => {
      const rows: relationalStore.ResultSet = await store.querySql('SELECT payload FROM scripts_revisions WHERE script_id=? ORDER BY revision DESC', [id]);
      const result: SavedScript[] = [];
      try { while (rows.goToNextRow()) { result.push(JSON.parse(rows.getString(0)) as SavedScript); } } finally { rows.close(); } return result;
    });
  }
  async restoreRevision(id: string, revision: number, expectedRevision: number): Promise<SavedScript> {
    const old: SavedScript = await this.getRevision(id, revision); const input: ScriptWriteInput = new ScriptWriteInput();
    input.content = old.content; input.language = old.language; input.inputSchema = old.inputSchema; return this.updateScript(id, input, expectedRevision);
  }
  async copy(id: string, name: string): Promise<SavedScript> {
    await this.initialize(); const old: SavedScript = this.get(id); const input: ScriptWriteInput = new ScriptWriteInput();
    input.name = name; input.content = old.content; input.language = old.language; input.inputSchema = old.inputSchema; return this.createScript(input);
  }
  trash(id: string, expectedRevision: number): Promise<SavedScript> {
    return this.enqueue((): Promise<SavedScript> => this.deleting(id, async (): Promise<SavedScript> => {
      const item: SavedScript = this.checked(id, expectedRevision); if (this.beforeDelete !== null) { await this.beforeDelete(id, false); }
      item.deletedAt = this.timestamp(); item.updatedAt = item.deletedAt; item.revision++; return this.commit(item);
    }));
  }
  restore(id: string, expectedRevision: number, name?: string): Promise<SavedScript> {
    return this.enqueue(async (): Promise<SavedScript> => {
      const item: SavedScript = this.checked(id, expectedRevision, false, true); if (item.deletedAt === 0) { throw new Error('SCRIPT_NOT_TRASHED: 脚本不在回收站'); }
      item.name = this.name(name === undefined ? item.name : name, id); item.deletedAt = 0; item.revision++; item.updatedAt = this.timestamp(); return this.commit(item);
    });
  }
  private async remove(item: SavedScript): Promise<void> {
    if (this.beforeDelete !== null) { await this.beforeDelete(item.id, true); }
    await this.db.transaction(async (store: relationalStore.RdbStore): Promise<void> => {
      await RdbScheduleStorage.cancelForScriptInStore(store, item.id);
      const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('scripts_entries');
      predicates.equalTo('id', item.id).equalTo('revision', item.revision);
      this.requireChanged(await store.delete(predicates));
      await store.executeSql('DELETE FROM scripts_revisions WHERE script_id=?', [item.id]);
      await store.executeSql('DELETE FROM scripts_drafts WHERE script_id=?', [item.id]);
      await store.executeSql('DELETE FROM scripts_state WHERE script_id=?', [item.id]);
    }); this.items = this.items.filter((s: SavedScript): boolean => s.id !== item.id); this.notify();
  }
  purge(id: string, expectedRevision: number): Promise<void> {
    return this.enqueue((): Promise<void> => this.deleting(id, async (): Promise<void> => { await this.remove(this.checked(id, expectedRevision, false, true)); }));
  }
  delete(id: string, expectedUpdatedAt: number): Promise<void> {
    return this.enqueue((): Promise<void> => this.deleting(id, async (): Promise<void> => { await this.remove(this.checked(id, expectedUpdatedAt, true, true)); }));
  }
  saveDraft(draft: ScriptDraft): Promise<void> {
    const frozen: ScriptDraft = JSON.parse(JSON.stringify(draft)) as ScriptDraft;
    return this.enqueue(async (): Promise<void> => {
      if (frozen.scriptId !== 'new') { this.get(frozen.scriptId); }
      if (frozen.content.length > SCRIPT_MAX_LENGTH || frozen.name.length > SCRIPT_NAME_MAX_LENGTH || frozen.inputSchema.length > 16000) { throw new Error('SCRIPT_DRAFT_LIMIT: 草稿内容过长'); }
      frozen.language = this.language(frozen.language); frozen.updatedAt = Date.now();
      await this.db.transaction(async (store: relationalStore.RdbStore): Promise<void> => { await store.executeSql('INSERT OR REPLACE INTO scripts_drafts(script_id,payload) VALUES(?,?)', [frozen.scriptId, JSON.stringify(frozen)]); });
    });
  }
  async getDraft(id: string = 'new'): Promise<ScriptDraft | null> {
    await this.initialize(); return this.db.withStore(async (store: relationalStore.RdbStore): Promise<ScriptDraft | null> => {
      const rows: relationalStore.ResultSet = await store.querySql('SELECT payload FROM scripts_drafts WHERE script_id=?', [id]);
      try { return rows.goToFirstRow() ? JSON.parse(rows.getString(0)) as ScriptDraft : null; } finally { rows.close(); }
    });
  }
  deleteDraft(id: string = 'new'): Promise<void> { return this.enqueue(async (): Promise<void> => { await this.db.transaction(async (store: relationalStore.RdbStore): Promise<void> => { await store.executeSql('DELETE FROM scripts_drafts WHERE script_id=?', [id]); }); }); }
  private stateKey(key: string): void { if (!/^[A-Za-z0-9_.-]{1,128}$/.test(key)) { throw new Error('SCRIPT_STATE_KEY: 键须为 1–128 位字母数字或 _ . -'); } }
  async listState(id: string): Promise<ScriptState[]> {
    await this.initialize(); this.get(id); return this.db.withStore(async (store: relationalStore.RdbStore): Promise<ScriptState[]> => {
      const rows: relationalStore.ResultSet = await store.querySql('SELECT payload FROM scripts_state WHERE script_id=? ORDER BY key', [id]); const result: ScriptState[] = [];
      try { while (rows.goToNextRow()) { const item: ScriptState = JSON.parse(rows.getString(0)) as ScriptState; if (item.valueJson !== '') { result.push(item); } } } finally { rows.close(); } return result;
    });
  }
  async getState(id: string, key: string): Promise<ScriptState | null> {
    this.stateKey(key); const values: ScriptState[] = await this.listState(id); return values.find((value: ScriptState): boolean => value.key === key) || null;
  }
  setState(id: string, key: string, valueJson: string, expectedVersion?: number): Promise<ScriptState> {
    return this.enqueue(async (): Promise<ScriptState> => {
      this.get(id); this.stateKey(key);
      if (new util.TextEncoder().encodeInto(valueJson).byteLength > 16384) { throw new Error('SCRIPT_STATE_LIMIT: 单键最多 16 KiB'); }
      const normalized: string = scriptJson(parseScriptJson(valueJson));
      return this.db.transaction(async (store: relationalStore.RdbStore): Promise<ScriptState> => {
        const rows: relationalStore.ResultSet = await store.querySql('SELECT payload FROM scripts_state WHERE script_id=?', [id]);
        let old: ScriptState | null = null; let count: number = 0; let total: number = 0;
        try { while (rows.goToNextRow()) {
          const value: ScriptState = JSON.parse(rows.getString(0)) as ScriptState;
          if (value.key === key) { old = value; } else if (value.valueJson !== '') { count++; total += new util.TextEncoder().encodeInto(value.valueJson).byteLength; }
        } } finally { rows.close(); }
        const exists: boolean = old !== null && old.valueJson !== '';
        if (exists ? expectedVersion !== old!.version : expectedVersion !== undefined && expectedVersion !== 0) { throw new Error('SCRIPT_STATE_CONFLICT: 请重新读取键版本'); }
        if (count >= 128 || total + new util.TextEncoder().encodeInto(normalized).byteLength > 262144) { throw new Error('SCRIPT_STATE_LIMIT: 每个脚本最多 128 个键 / 256 KiB'); }
        const value: ScriptState = new ScriptState(); value.scriptId = id; value.key = key; value.valueJson = normalized;
        value.version = old === null ? 1 : old.version + 1; value.updatedAt = Date.now();
        await store.executeSql('INSERT OR REPLACE INTO scripts_state(script_id,key,version,payload) VALUES(?,?,?,?)', [id, key, value.version, JSON.stringify(value)]); return value;
      });
    });
  }
  deleteState(id: string, key: string, expectedVersion: number): Promise<void> {
    return this.enqueue(async (): Promise<void> => {
      this.get(id); this.stateKey(key); await this.db.transaction(async (store: relationalStore.RdbStore): Promise<void> => {
        const rows: relationalStore.ResultSet = await store.querySql('SELECT payload FROM scripts_state WHERE script_id=? AND key=?', [id, key]); let value: ScriptState | null = null;
        try { if (rows.goToFirstRow()) { value = JSON.parse(rows.getString(0)) as ScriptState; } } finally { rows.close(); }
        if (value === null || value.valueJson === '' || value.version !== expectedVersion) { throw new Error('SCRIPT_STATE_CONFLICT: 键已删除或已修改'); }
        value.version++; value.valueJson = ''; value.updatedAt = Date.now();
        await store.executeSql('UPDATE scripts_state SET version=?,payload=? WHERE script_id=? AND key=?', [value.version, JSON.stringify(value), id, key]);
      });
    });
  }
  exportScript(id: string): string {
    const item: SavedScript = this.get(id); const output: ScriptExport = new ScriptExport(); output.name = item.name;
    output.language = item.language; output.apiVersion = item.apiVersion; output.content = item.content; output.inputSchema = item.inputSchema; return JSON.stringify(output, null, 2);
  }
  importScript(text: string, name?: string, language?: ScriptLanguage): Promise<SavedScript> {
    const input: ScriptWriteInput = new ScriptWriteInput(); if (text.length > 100000) { return Promise.reject(new Error('SCRIPT_IMPORT_LIMIT: 导入内容过长')); }
    if (text.trim().startsWith('{')) {
      let parsed: JsonVal | null = null;
      try { parsed = parseScriptJson(text); }
      catch (error) {
        if (language !== 'javascript' && language !== 'steps-v1') { return Promise.reject(error as Error); }
      }
      // A .js file may start with a block or object expression. Explicitly selected
      // raw source is not required to be a JSON package.
      if ((parsed === null || parsed.get('format') === null) && (language === 'javascript' || language === 'steps-v1')) {
        input.name = name; input.content = text; input.language = language; return this.createScript(input);
      }
      if (parsed === null) { return Promise.reject(new Error('SCRIPT_IMPORT_FORMAT: 无效脚本包')); }
      const root: JsonVal = parsed;
      if (root.type !== JT_OBJ || root.getStr('format') !== 'hdcctl-script' || root.get('version')?.num !== 2 || root.get('apiVersion')?.num !== 1) { return Promise.reject(new Error('SCRIPT_IMPORT_FORMAT: 不支持的脚本包版本')); }
      const resources: JsonVal | null = root.get('resources');
      if (resources !== null && (resources.type !== JT_ARR || resources.arr.length !== 0)) { return Promise.reject(new Error('SCRIPT_IMPORT_RESOURCES: 当前版本不支持导入外部资源')); }
      if (root.get('content')?.type !== JT_STR || root.get('inputSchema')?.type !== JT_STR) { return Promise.reject(new Error('SCRIPT_IMPORT_FORMAT: 缺少源码或参数定义')); }
      input.name = name === undefined ? root.getStr('name') : name; input.content = root.getStr('content'); input.language = root.getStr('language') as ScriptLanguage; input.inputSchema = root.getStr('inputSchema');
    } else { input.name = name; input.content = text; input.language = language === undefined ? 'unknown' : language; } return this.createScript(input);
  }
}
