import { JsonParser, JsonVal, JT_ARR, JT_NUM, JT_OBJ, JT_STR, JT_BOOL } from './Json';
import { ScriptSchedule, ScheduleOccurrence, ScheduleState, decideSchedule } from './ScriptSchedulePolicy';

export interface ScheduleStorageResult { status: string; revision: string; json: string; }
export interface ScheduleStorage {
  read(): Promise<ScheduleStorageResult>;
  compareSwap(revision: string, json: string): Promise<ScheduleStorageResult>;
}
class ScheduleFile { version: number = 3; tasks: ScriptSchedule[] = []; occurrences: ScheduleOccurrence[] = []; }
export class ScheduleClaim { state: ScheduleState = 'failed'; acquired: boolean = false; }
const STATES: string[] = ['awaiting_confirmation', 'disabled', 'deleted', 'registering', 'pending', 'claimed', 'completed', 'failed', 'cancelled', 'missed', 'interrupted'];
function text(v: JsonVal, key: string, max: number): string {
  const item: JsonVal | null = v.get(key);
  if (item === null || item.type !== JT_STR || item.str.length > max) { throw new Error('定时任务数据损坏: ' + key); }
  return item.str;
}
function number(v: JsonVal, key: string): number {
  const item: JsonVal | null = v.get(key);
  if (item === null || item.type !== JT_NUM || !Number.isSafeInteger(item.num) || item.num < 0) {
    throw new Error('定时任务数据损坏: ' + key);
  }
  return item.num;
}
function validId(value: string): boolean { return /^[a-zA-Z0-9_-]{1,128}$/.test(value); }
function decode(raw: string): ScheduleFile {
  const file: ScheduleFile = new ScheduleFile();
  if (raw.length === 0) { return file; }
  JSON.parse(raw); // Reject trailing garbage and malformed JSON before the compact parser.
  const parser: JsonParser = new JsonParser();
  const root: JsonVal = parser.parse(raw);
  const version: number = number(root, 'version');
  if (!parser.valid() || root.type !== JT_OBJ || (version !== 1 && version !== 2 && version !== 3)) { throw new Error('定时任务数据损坏'); }
  const list: JsonVal | null = root.get('tasks');
  if (list === null || list.type !== JT_ARR || list.arr.length > 100) { throw new Error('定时任务列表损坏'); }
  const ids: Set<string> = new Set<string>();
  const workIds: Set<number> = new Set<number>();
  for (const v of list.arr) {
    if (v.type !== JT_OBJ) { throw new Error('定时任务数据损坏'); }
    const task: ScriptSchedule = new ScriptSchedule();
    task.id = text(v, 'id', 128); task.scriptId = text(v, 'scriptId', 128);
    task.scriptVersion = number(v, 'scriptVersion'); task.scriptContent = text(v, 'scriptContent', 60000);
    if (version >= 2) {
      task.language = text(v, 'language', 20); task.parametersJson = text(v, 'parametersJson', 60000);
      JSON.parse(task.parametersJson);
      if (!['unknown', 'javascript', 'steps-v1'].includes(task.language)) { throw new Error('定时任务语言无效'); }
    }
    task.hdcPort = number(v, 'hdcPort');
    task.workId = number(v, 'workId');
    task.dueAt = number(v, 'dueAt'); task.expiresAt = number(v, 'expiresAt');
    const state: string = text(v, 'state', 32);
    task.message = text(v, 'message', 2048); task.claimToken = text(v, 'claimToken', 128);
    if (!validId(task.id) || !validId(task.scriptId) || task.scriptVersion <= 0 || task.scriptContent.trim().length === 0 ||
      task.hdcPort < 1 || task.hdcPort > 65535 || task.workId < 1 || task.workId > 2147483647 || task.dueAt <= 0 ||
      task.expiresAt < task.dueAt || !STATES.includes(state) || ids.has(task.id) || workIds.has(task.workId) ||
      (state === 'claimed' ? !validId(task.claimToken) : task.claimToken.length > 0)) {
      throw new Error('定时任务数据损坏');
    }
    task.state = state as ScheduleState;
    if (version === 3) {
      task.name = text(v, 'name', 80); task.principalId = text(v, 'principalId', 128);
      task.revision = number(v, 'revision'); task.createdAt = number(v, 'createdAt'); task.updatedAt = number(v, 'updatedAt');
      task.deletedAt = number(v, 'deletedAt'); task.occurrenceId = text(v, 'occurrenceId', 180);
      task.recurrence = text(v, 'recurrence', 16); task.timezone = text(v, 'timezone', 80);
      const enabled: JsonVal | null = v.get('enabled');
      if (task.revision < 1 || !task.principalId || task.recurrence !== 'once' || task.timezone !== 'UTC' || enabled?.type !== JT_BOOL) {
        throw new Error('定时任务元数据损坏');
      }
      task.enabled = enabled.bool;
    } else {
      task.name = task.id; task.occurrenceId = 'legacy-' + task.id;
      task.enabled = state === 'claimed'; task.createdAt = task.dueAt; task.updatedAt = task.dueAt;
    }
    if (version < 3 && (state === 'pending' || state === 'registering')) {
      task.state = 'awaiting_confirmation'; task.message = '旧计划需重新确认脚本语言和版本，请取消后重新创建';
    }
    ids.add(task.id); workIds.add(task.workId); file.tasks.push(task);
  }
  if (version === 3) {
    const occurrences: JsonVal | null = root.get('occurrences');
    if (occurrences?.type !== JT_ARR || occurrences.arr.length > 2000) { throw new Error('计划执行历史损坏'); }
    const known: Set<string> = new Set<string>();
    for (const value of occurrences.arr) {
      const item: ScheduleOccurrence = new ScheduleOccurrence();
      item.id = text(value, 'id', 180); item.scheduleId = text(value, 'scheduleId', 128);
      item.scheduleRevision = number(value, 'scheduleRevision'); item.principalId = text(value, 'principalId', 128);
      item.scriptId = text(value, 'scriptId', 128); item.scriptRevision = number(value, 'scriptRevision');
      item.parametersJson = text(value, 'parametersJson', 60000); JSON.parse(item.parametersJson);
      item.workId = number(value, 'workId'); item.dueAt = number(value, 'dueAt'); item.expiresAt = number(value, 'expiresAt');
      item.state = text(value, 'state', 32) as ScheduleState; item.runId = text(value, 'runId', 128);
      item.message = text(value, 'message', 2048); item.updatedAt = number(value, 'updatedAt');
      if (!item.id || known.has(item.id) || !STATES.includes(item.state) || !validId(item.scheduleId)) { throw new Error('计划执行历史条目损坏'); }
      known.add(item.id); file.occurrences.push(item);
    }
  } else { for (const task of file.tasks) { syncOccurrence(file, task); } }
  return file;
}

function syncOccurrence(file: ScheduleFile, task: ScriptSchedule): void {
  if (!task.occurrenceId) { return; }
  let item: ScheduleOccurrence | undefined = file.occurrences.find((value: ScheduleOccurrence): boolean => value.id === task.occurrenceId);
  if (item === undefined) {
    if (file.occurrences.length >= 2000) { throw new Error('SCHEDULE_HISTORY_LIMIT: 计划执行历史已达2000项'); }
    item = new ScheduleOccurrence(); item.id = task.occurrenceId; item.scheduleId = task.id;
    item.scheduleRevision = task.revision; item.principalId = task.principalId;
    item.scriptId = task.scriptId; item.scriptRevision = task.scriptVersion; item.parametersJson = task.parametersJson;
    item.workId = task.workId; item.dueAt = task.dueAt; item.expiresAt = task.expiresAt;
    file.occurrences.push(item);
  }
  item.state = task.state; item.message = task.message; item.updatedAt = Date.now();
  if (task.claimToken) { item.runId = task.claimToken; }
}

export function validateScheduleData(raw: string): void { decode(raw); }
export function readScheduleTasks(raw: string): ScriptSchedule[] { return decode(raw).tasks; }
/** For script removal inside the caller's existing database transaction. */
export function invalidateScheduleScript(raw: string, scriptId: string): string {
  const file: ScheduleFile = decode(raw); let changed: boolean = false;
  for (const task of file.tasks) {
    if (task.scriptId !== scriptId) { continue; }
    if (task.state === 'claimed') { throw new Error('SCRIPT_BUSY: 定时任务正在运行'); }
    if (['pending', 'registering', 'awaiting_confirmation', 'disabled'].includes(task.state)) {
      task.state = 'cancelled'; task.enabled = false; task.revision++; task.updatedAt = Date.now();
      task.message = '脚本已移入回收站或删除'; syncOccurrence(file, task); changed = true;
    }
  }
  return changed ? JSON.stringify(file) : raw;
}

/** Serializes state changes via cross-process compare-and-swap; never executes scripts. */
export class ScriptScheduleRepository {
  private storage: ScheduleStorage;
  constructor(storage: ScheduleStorage) { this.storage = storage; }

  async migrateLegacy(): Promise<void> {
    const raw: ScheduleStorageResult = await this.storage.read();
    if (raw.status !== 'ok') { throw new Error('计划迁移读取失败'); }
    if (!raw.json) { return; }
    const root: JsonVal = new JsonParser().parse(raw.json);
    if (number(root, 'version') < 3) { await this.change((_file: ScheduleFile): boolean => true); }
  }

  /** Disable future occurrences before a script is removed. An interrupted
   * deletion is conservative: cancelled plans remain visible for review. */
  async cancelForScript(scriptId: string): Promise<void> {
    await this.change((file: ScheduleFile): boolean => {
      let changed: boolean = false;
      for (const task of file.tasks) {
        if (task.scriptId !== scriptId) { continue; }
        if (task.state === 'claimed') { throw new Error('SCRIPT_BUSY: 定时任务正在运行'); }
        if (['pending', 'registering', 'awaiting_confirmation', 'disabled'].includes(task.state)) {
          task.state = 'cancelled'; task.enabled = false; task.revision++; task.updatedAt = Date.now();
          task.message = '脚本已移入回收站或删除'; syncOccurrence(file, task); changed = true;
        }
      }
      return changed;
    });
  }

  async list(): Promise<ScriptSchedule[]> {
    const snapshot: ScheduleStorageResult = await this.storage.read();
    if (snapshot.status !== 'ok') { throw new Error('定时任务存储读取失败: ' + snapshot.status); }
    return decode(snapshot.json).tasks;
  }

  private async change(mutator: (file: ScheduleFile) => boolean): Promise<boolean> {
    for (let attempt: number = 0; attempt < 8; attempt++) {
      const old: ScheduleStorageResult = await this.storage.read();
      if (old.status !== 'ok') { throw new Error('定时任务存储读取失败: ' + old.status); }
      const file: ScheduleFile = decode(old.json);
      if (!mutator(file)) { return false; }
      const committed: ScheduleStorageResult = await this.storage.compareSwap(old.revision, JSON.stringify(file));
      if (committed.status === 'ok') { return true; }
      if (committed.status !== 'conflict') {
        // Never run after an ambiguous commit; a later audit must reconcile it.
        throw new Error('定时任务写入未确认: ' + committed.status);
      }
    }
    throw new Error('定时任务并发修改过多，请重试');
  }

  async get(id: string): Promise<ScriptSchedule | null> {
    return (await this.list()).find((task: ScriptSchedule): boolean => task.id === id) || null;
  }

  async listOccurrences(): Promise<ScheduleOccurrence[]> {
    const snapshot: ScheduleStorageResult = await this.storage.read();
    if (snapshot.status !== 'ok') { throw new Error('计划执行历史读取失败'); }
    return decode(snapshot.json).occurrences;
  }

  private prepare(task: ScriptSchedule): ScriptSchedule {
    const copy: ScriptSchedule = JSON.parse(JSON.stringify(task)) as ScriptSchedule;
    copy.name = copy.name || copy.id; copy.principalId = copy.principalId || 'local';
    copy.createdAt = copy.createdAt || Date.now(); copy.updatedAt = Date.now();
    copy.occurrenceId = copy.occurrenceId || (copy.id + '-r' + copy.revision.toString());
    if (!['pending', 'registering', 'disabled'].includes(copy.state) || copy.claimToken || copy.deletedAt ||
      copy.enabled !== (copy.state !== 'disabled') || !['javascript', 'steps-v1'].includes(copy.language)) {
      throw new Error('SCHEDULE_INVALID: 计划状态或脚本语言无效');
    }
    JSON.parse(copy.parametersJson);
    if (new JsonParser().parse(copy.parametersJson).type !== JT_OBJ) { throw new Error('计划参数必须为 JSON 对象'); }
    const file: ScheduleFile = new ScheduleFile(); file.tasks.push(copy);
    return decode(JSON.stringify(file)).tasks[0];
  }

  async create(task: ScriptSchedule): Promise<ScriptSchedule> {
    const copy: ScriptSchedule = this.prepare(task); copy.revision = 1;
    await this.change((file: ScheduleFile): boolean => {
      if (file.tasks.filter((item: ScriptSchedule): boolean => !item.deletedAt).length >= 10 || file.tasks.length >= 100) {
        throw new Error('SCHEDULE_LIMIT: 计划达到10项上限（含已暂停计划）');
      }
      if (file.tasks.some((item: ScriptSchedule): boolean => item.id === copy.id) ||
        file.occurrences.some((item: ScheduleOccurrence): boolean => item.workId === copy.workId || item.id === copy.occurrenceId)) {
        throw new Error('SCHEDULE_EXISTS: 计划、系统任务或执行编号已存在');
      }
      file.tasks.push(copy); syncOccurrence(file, copy); return true;
    });
    return copy;
  }

  /** A user change always replaces the occurrence, even if its source is unchanged. */
  async replace(task: ScriptSchedule, expectedRevision: number): Promise<ScriptSchedule> {
    this.checkRevision(expectedRevision);
    const copy: ScriptSchedule = this.prepare(task);
    await this.change((file: ScheduleFile): boolean => {
      const index: number = file.tasks.findIndex((item: ScriptSchedule): boolean => item.id === copy.id);
      if (index < 0 || file.tasks[index].deletedAt) { throw new Error('SCHEDULE_NOT_FOUND: 计划不存在'); }
      const old: ScriptSchedule = file.tasks[index];
      if (old.revision !== expectedRevision) { throw new Error('SCHEDULE_CONFLICT: 计划版本已变化，请重新读取'); }
      if (old.state === 'claimed') { throw new Error('SCHEDULE_BUSY: 计划正在执行，请先停止运行'); }
      if (old.principalId !== copy.principalId || old.scriptId !== copy.scriptId) {
        throw new Error('SCHEDULE_INVALID: 不能更改计划所属客户端或脚本');
      }
      if (file.occurrences.some((item: ScheduleOccurrence): boolean => item.id === copy.occurrenceId || item.workId === copy.workId)) {
        throw new Error('SCHEDULE_EXISTS: 修改计划必须使用新的系统任务和执行编号');
      }
      if (['pending', 'registering', 'disabled', 'awaiting_confirmation'].includes(old.state)) {
        old.state = 'cancelled'; old.message = '已被新的计划版本替换'; syncOccurrence(file, old);
      }
      copy.revision = expectedRevision + 1; copy.createdAt = old.createdAt; copy.updatedAt = Date.now();
      file.tasks[index] = copy; syncOccurrence(file, copy); return true;
    });
    return copy;
  }

  async deleteSchedule(id: string, expectedRevision: number): Promise<ScriptSchedule> {
    this.checkRevision(expectedRevision);
    let result: ScriptSchedule = new ScriptSchedule();
    await this.change((file: ScheduleFile): boolean => {
      const task: ScriptSchedule | undefined = file.tasks.find((item: ScriptSchedule): boolean => item.id === id);
      if (task === undefined || task.deletedAt) { throw new Error('SCHEDULE_NOT_FOUND: 计划不存在'); }
      if (task.revision !== expectedRevision) { throw new Error('SCHEDULE_CONFLICT: 计划版本已变化，请重新读取'); }
      if (task.state === 'claimed') { throw new Error('SCHEDULE_BUSY: 计划正在执行，请先停止运行'); }
      if (['pending', 'registering', 'disabled', 'awaiting_confirmation'].includes(task.state)) {
        task.state = 'cancelled'; task.message = '计划已删除'; syncOccurrence(file, task);
      }
      task.state = 'deleted'; task.enabled = false; task.deletedAt = Date.now();
      task.updatedAt = task.deletedAt; task.revision++; result = task; return true;
    });
    return result;
  }

  private checkRevision(value: number): void {
    if (!Number.isSafeInteger(value) || value < 1 || value >= Number.MAX_SAFE_INTEGER) {
      throw new Error('SCHEDULE_INVALID: expected_revision 必须为有效版本号');
    }
  }

  async claim(id: string, token: string, now: number, scriptVersion: number | null, busy: boolean, occurrenceId: string = ''): Promise<ScheduleClaim> {
    if (!validId(id) || !validId(token)) { throw new Error('定时任务编号无效'); }
    const result: ScheduleClaim = new ScheduleClaim();
    const changed: boolean = await this.change((file: ScheduleFile): boolean => {
      const task: ScriptSchedule | undefined = file.tasks.find((item: ScriptSchedule): boolean => item.id === id);
      if (task === undefined) { throw new Error('定时任务不存在'); }
      if (occurrenceId && task.occurrenceId !== occurrenceId) { result.state = 'cancelled'; return false; }
      result.state = decideSchedule(task, now, scriptVersion, busy);
      if (task.state !== 'pending' || result.state === 'pending') { return false; }
      task.state = result.state;
      task.claimToken = result.state === 'claimed' ? token : '';
      task.message = result.state === 'missed' ? '已错过执行窗口' : result.state === 'failed' ? '脚本不存在或版本已变化' : '';
      syncOccurrence(file, task); return true;
    });
    // Existing claims belong to another caller and are never returned as ours.
    result.acquired = changed && result.state === 'claimed';
    return result;
  }

  async cancel(id: string, occurrenceId: string = '', expectedRevision: number = 0): Promise<boolean> {
    return this.change((file: ScheduleFile): boolean => {
      const task: ScriptSchedule | undefined = file.tasks.find((item: ScriptSchedule): boolean => item.id === id);
      if (task === undefined || (expectedRevision > 0 && task.revision !== expectedRevision) ||
        (occurrenceId && task.occurrenceId !== occurrenceId) || !['pending', 'registering', 'awaiting_confirmation', 'disabled'].includes(task.state)) { return false; }
      task.state = 'cancelled'; task.enabled = false; task.message = '已取消'; syncOccurrence(file, task); return true;
    });
  }

  async confirmRegistration(id: string, occurrenceId: string = ''): Promise<boolean> {
    return this.change((file: ScheduleFile): boolean => {
      const task: ScriptSchedule | undefined = file.tasks.find((item: ScriptSchedule): boolean => item.id === id);
      if (task === undefined || (occurrenceId && task.occurrenceId !== occurrenceId) || task.state !== 'registering') { return false; }
      task.state = 'pending'; task.message = ''; syncOccurrence(file, task); return true;
    });
  }

  async failRegistration(id: string, occurrenceId: string = ''): Promise<boolean> {
    return this.change((file: ScheduleFile): boolean => {
      const task: ScriptSchedule | undefined = file.tasks.find((item: ScriptSchedule): boolean => item.id === id);
      if (task === undefined || (occurrenceId && task.occurrenceId !== occurrenceId) || task.state !== 'registering') { return false; }
      task.state = 'failed'; task.message = '系统任务注册失败或状态不确定'; syncOccurrence(file, task); return true;
    });
  }

  async failPending(id: string, message: string, occurrenceId: string = ''): Promise<boolean> {
    if (!validId(id) || message.length > 2048) { throw new Error('定时任务错误信息无效'); }
    return this.change((file: ScheduleFile): boolean => {
      const task: ScriptSchedule | undefined = file.tasks.find((item: ScriptSchedule): boolean => item.id === id);
      if (task === undefined || (occurrenceId && task.occurrenceId !== occurrenceId) || task.state !== 'pending') { return false; }
      task.state = 'failed'; task.message = message; syncOccurrence(file, task); return true;
    });
  }

  async removeFinished(id: string, expectedRevision: number = 0): Promise<boolean> {
    return this.change((file: ScheduleFile): boolean => {
      const index: number = file.tasks.findIndex((item: ScriptSchedule): boolean => item.id === id);
      if (index < 0 || (expectedRevision > 0 && file.tasks[index].revision !== expectedRevision) ||
        file.tasks[index].state === 'registering' || file.tasks[index].state === 'pending' || file.tasks[index].state === 'claimed') { return false; }
      file.tasks.splice(index, 1); return true;
    });
  }

  async finish(id: string, token: string, success: boolean, message: string): Promise<boolean> {
    if (!validId(id) || !validId(token) || message.length > 2048) { throw new Error('定时任务结果无效'); }
    return this.change((file: ScheduleFile): boolean => {
      const task: ScriptSchedule | undefined = file.tasks.find((item: ScriptSchedule): boolean => item.id === id);
      if (task === undefined || task.state !== 'claimed' || task.claimToken !== token) { return false; }
      task.state = success ? 'completed' : 'failed'; task.message = message; syncOccurrence(file, task); task.claimToken = ''; return true;
    });
  }

  /** Caller must hold the cross-process execution lease before calling. */
  async markInterrupted(id: string, oldToken: string): Promise<boolean> {
    if (!validId(id) || !validId(oldToken)) { throw new Error('定时任务编号无效'); }
    return this.change((file: ScheduleFile): boolean => {
      const task: ScriptSchedule | undefined = file.tasks.find((item: ScriptSchedule): boolean => item.id === id);
      if (task === undefined || task.state !== 'claimed' || task.claimToken !== oldToken) { return false; }
      task.state = 'interrupted'; task.claimToken = '';
      task.message = '上次执行结果未知，请检查设备；不会自动重试'; syncOccurrence(file, task); return true;
    });
  }
}
