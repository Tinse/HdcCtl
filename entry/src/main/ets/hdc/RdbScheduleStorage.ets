import { common } from '@kit.AbilityKit';
import { relationalStore } from '@kit.ArkData';
import { AppDatabase } from '../storage/AppDatabase';
import { NativeScheduleStorage } from './NativeScheduleStorage';
import { ScheduleStorage, ScheduleStorageResult, validateScheduleData, readScheduleTasks, invalidateScheduleScript } from './ScriptScheduleRepository';
import { ScriptSchedule } from './ScriptSchedulePolicy';
import { JsonParser, JsonVal } from './Json';
import { ScriptInputs } from '../script/ScriptInputs';

/** Shared database, cross-process SQL CAS. Legacy JSON is read once and never modified. */
export class RdbScheduleStorage implements ScheduleStorage {
  private db: AppDatabase;
  private legacy: ScheduleStorage;
  private ready: Promise<void> | null = null;
  constructor(context: common.Context, legacy?: ScheduleStorage) {
    this.db = AppDatabase.get(context); this.legacy = legacy || new NativeScheduleStorage(context);
  }
  private initialize(): Promise<void> {
    if (this.ready !== null) { return this.ready; }
    this.ready = this.db.transaction(async (store: relationalStore.RdbStore): Promise<void> => {
      await store.executeSql('CREATE TABLE IF NOT EXISTS schedule_store (id INTEGER PRIMARY KEY, revision INTEGER NOT NULL, payload TEXT NOT NULL)');
      const rows: relationalStore.ResultSet = await store.querySql('SELECT revision FROM schedule_store WHERE id=1');
      let exists: boolean = false;
      try { exists = rows.goToFirstRow(); } finally { rows.close(); }
      if (exists) { return; }
      const old: ScheduleStorageResult = await this.legacy.read();
      if (old.status !== 'ok') { throw new Error('SCHEDULE_MIGRATION: 旧计划读取失败，未覆盖原数据'); }
      validateScheduleData(old.json);
      await store.executeSql('INSERT INTO schedule_store(id,revision,payload) VALUES(1,0,?)', [old.json]);
    }).catch((error: Error): void => { this.ready = null; throw error; });
    return this.ready;
  }
  private async snapshot(store: relationalStore.RdbStore): Promise<ScheduleStorageResult> {
    const rows: relationalStore.ResultSet = await store.querySql('SELECT revision,payload FROM schedule_store WHERE id=1');
    try {
      if (!rows.goToFirstRow()) { throw new Error('SCHEDULE_STORAGE: 计划存储缺失'); }
      return { status: 'ok', revision: rows.getLong(0).toString(), json: rows.getString(1) };
    } finally { rows.close(); }
  }
  async read(): Promise<ScheduleStorageResult> {
    await this.initialize();
    return this.db.withStore(async (store: relationalStore.RdbStore): Promise<ScheduleStorageResult> => this.snapshot(store));
  }
  async compareSwap(revision: string, json: string): Promise<ScheduleStorageResult> {
    await this.initialize(); validateScheduleData(json);
    if (json.length > 8 * 1024 * 1024) { throw new Error('SCHEDULE_LIMIT: 计划存储超过8MB'); }
    return this.db.transaction(async (store: relationalStore.RdbStore): Promise<ScheduleStorageResult> => {
      const old: ScheduleStorageResult = await this.snapshot(store);
      if (old.revision !== revision) { old.status = 'conflict'; return old; }
      const previous: ScriptSchedule[] = readScheduleTasks(old.json);
      for (const task of readScheduleTasks(json)) {
        const prior: ScriptSchedule | undefined = previous.find((value: ScriptSchedule): boolean => value.id === task.id);
        if (!task.deletedAt && (prior === undefined || prior.occurrenceId !== task.occurrenceId)) {
          await this.checkScriptReference(store, task);
        }
      }
      const next: number = Number(revision) + 1;
      if (!Number.isSafeInteger(next)) { throw new Error('SCHEDULE_STORAGE: 存储版本超限'); }
      const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('schedule_store');
      predicates.equalTo('id', 1).equalTo('revision', Number(revision));
      const changed: number = await store.update({ revision: next, payload: json }, predicates);
      if (changed !== 1) { return { status: 'conflict', revision: old.revision, json: old.json }; }
      return { status: 'ok', revision: next.toString(), json: json };
    });
  }

  private async checkScriptReference(store: relationalStore.RdbStore, task: ScriptSchedule): Promise<void> {
    const current: relationalStore.ResultSet = await store.querySql('SELECT payload FROM scripts_entries WHERE id=?', [task.scriptId]);
    try {
      if (!current.goToFirstRow()) { throw new Error('SCRIPT_NOT_FOUND: 计划引用的脚本已删除'); }
      const value: JsonVal = new JsonParser().parse(current.getString(0));
      if ((value.get('deletedAt')?.num || 0) > 0) { throw new Error('SCRIPT_NOT_FOUND: 计划引用的脚本已删除'); }
    } finally { current.close(); }
    const saved: relationalStore.ResultSet = await store.querySql('SELECT payload FROM scripts_revisions WHERE script_id=? AND revision=?', [task.scriptId, task.scriptVersion]);
    try {
      if (!saved.goToFirstRow()) { throw new Error('SCRIPT_NOT_FOUND: 计划引用的脚本版本不存在'); }
      const value: JsonVal = new JsonParser().parse(saved.getString(0));
      if (value.getStr('content') !== task.scriptContent || value.getStr('language') !== task.language) {
        throw new Error('SCRIPT_CONFLICT: 计划快照与保存版本不一致');
      }
      if (ScriptInputs.validate(value.getStr('inputSchema'), task.parametersJson) !== task.parametersJson) {
        throw new Error('SCRIPT_CONFLICT: 计划参数未按保存版本的定义规范化');
      }
    } finally { saved.close(); }
  }

  /** Does not open/nest a transaction. Call before trash/purge in the script transaction. */
  static async cancelForScriptInStore(store: relationalStore.RdbStore, scriptId: string): Promise<void> {
    const tables: relationalStore.ResultSet = await store.querySql("SELECT name FROM sqlite_master WHERE type='table' AND name='schedule_store'");
    let exists: boolean = false;
    try { exists = tables.goToFirstRow(); } finally { tables.close(); }
    if (!exists) { return; }
    const rows: relationalStore.ResultSet = await store.querySql('SELECT revision,payload FROM schedule_store WHERE id=1');
    let revision: number = 0; let raw: string = '';
    try {
      if (!rows.goToFirstRow()) { return; }
      revision = rows.getLong(0); raw = rows.getString(1);
    } finally { rows.close(); }
    const updated: string = invalidateScheduleScript(raw, scriptId);
    if (updated !== raw) {
      const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates('schedule_store');
      predicates.equalTo('id', 1).equalTo('revision', revision);
      const changed: number = await store.update({ revision: revision + 1, payload: updated }, predicates);
      if (changed !== 1) { throw new Error('SCHEDULE_CONFLICT: 计划并发变化，脚本删除已回滚'); }
    }
  }
}
