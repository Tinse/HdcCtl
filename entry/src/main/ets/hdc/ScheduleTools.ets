import { common, bundleManager } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { deviceInfo } from '@kit.BasicServicesKit';
import { JsonVal, JsonParser, JT_OBJ, JT_STR, JT_NUM, JT_BOOL } from './Json';
import { ScriptRepository } from './ScriptRepository';
import { SavedScript } from './ScriptStore';
import { ScriptInputs, scriptJson } from '../script/ScriptInputs';
import { ScriptSchedule, ScheduleOccurrence } from './ScriptSchedulePolicy';
import { ScriptScheduleRepository } from './ScriptScheduleRepository';
import { RdbScheduleStorage } from './RdbScheduleStorage';
import { SystemSchedule } from './SystemSchedule';

const NAMES: string[] = ['create_schedule', 'get_schedule', 'list_schedules', 'update_schedule',
  'delete_schedule', 'set_schedule_enabled', 'list_occurrences'];
const CONFIG: string[] = ['name', 'script_id', 'script_revision', 'parameters', 'due_at', 'expires_at',
  'hdc_port', 'enabled', 'recurrence'];
function str(args: JsonVal, key: string, fallback: string = ''): string {
  const value: JsonVal | null = args.get(key);
  if (value === null) { return fallback; }
  if (value.type !== JT_STR || !value.str.trim() || value.str.length > (key === 'name' ? 80 : 128)) {
    throw new Error('INVALID_ARGUMENT: ' + key + ' 必须为非空字符串');
  }
  return value.str;
}
function num(args: JsonVal, key: string, fallback: number = 0): number {
  const value: JsonVal | null = args.get(key);
  if (value === null) { return fallback; }
  if (value.type !== JT_NUM || !Number.isSafeInteger(value.num) || value.num < 0) {
    throw new Error('INVALID_ARGUMENT: ' + key + ' 必须为非负安全整数');
  }
  return value.num;
}
function bool(args: JsonVal, key: string, fallback: boolean): boolean {
  const value: JsonVal | null = args.get(key);
  if (value === null) { return fallback; }
  if (value.type !== JT_BOOL) { throw new Error('INVALID_ARGUMENT: ' + key + ' 必须为布尔值'); }
  return value.bool;
}
function scheduleJson(task: ScriptSchedule): string {
  const head: string = JSON.stringify({ id: task.id, name: task.name, revision: task.revision,
    principal_id: task.principalId, script_id: task.scriptId, script_revision: task.scriptVersion,
    language: task.language, enabled: task.enabled, state: task.state, recurrence: task.recurrence,
    timezone: task.timezone, due_at: task.dueAt, expires_at: task.expiresAt, hdc_port: task.hdcPort,
    occurrence_id: task.occurrenceId, work_id: task.workId, created_at: task.createdAt,
    updated_at: task.updatedAt, deleted_at: task.deletedAt, message: task.message,
    exact_time: false });
  return head.slice(0, -1) + ',"parameters":' + task.parametersJson + '}';
}
function occurrenceJson(item: ScheduleOccurrence): string {
  return JSON.stringify({ id: item.id, schedule_id: item.scheduleId, schedule_revision: item.scheduleRevision,
    principal_id: item.principalId, script_id: item.scriptId, script_revision: item.scriptRevision,
    state: item.state, run_id: item.runId, due_at: item.dueAt, expires_at: item.expiresAt,
    updated_at: item.updatedAt, message: item.message });
}

/** Shared MCP/AI schedule facade. Arguments never select the caller's identity. */
export class ScheduleTools {
  private repo: ScriptScheduleRepository;
  private scripts: ScriptRepository;
  private system: SystemSchedule;
  constructor(context: common.Context, repository?: ScriptScheduleRepository,
    scripts?: ScriptRepository, system?: SystemSchedule) {
    this.repo = repository || new ScriptScheduleRepository(new RdbScheduleStorage(context));
    this.scripts = scripts || ScriptRepository.forContext(context);
    this.system = system || new SystemSchedule(this.repo,
      bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT).name);
  }
  static supports(name: string): boolean { return NAMES.includes(name); }
  capabilities(): string {
    return JSON.stringify({ one_time: true, recurrence: false, supported_recurrences: ['once'],
      timezone: 'UTC', timestamps: 'unix_milliseconds', exact_time: false,
      system_supported: Number(deviceInfo.sdkApiVersion) >= 22, minimum_api: 22,
      max_schedules: 10, max_days_ahead: 30, maximum_execution_window_ms: 86400000,
      note: '系统尽力调度，可能延迟；过期不补跑。重复计划尚不支持。修改、启停均替换执行编号。' });
  }
  private async owned(id: string, principal: string): Promise<ScriptSchedule> {
    const task: ScriptSchedule | null = await this.repo.get(id);
    if (task === null || (principal !== 'local' && task.principalId !== principal)) {
      throw new Error('SCHEDULE_NOT_FOUND: 计划不存在或不属于当前客户端');
    }
    return task;
  }
  private page(args: JsonVal): number[] {
    const limit: number = num(args, 'limit', 50); const offset: number = num(args, 'offset');
    if (limit < 1 || limit > 100) { throw new Error('INVALID_ARGUMENT: limit 范围为 1-100'); }
    return [offset, limit];
  }
  private async snapshot(args: JsonVal, principal: string, old: ScriptSchedule | null): Promise<ScriptSchedule> {
    if (str(args, 'recurrence', 'once') !== 'once') { throw new Error('SCHEDULE_UNSUPPORTED: 重复计划尚不支持'); }
    await this.scripts.initialize(); await this.scripts.refresh();
    const scriptId: string = str(args, 'script_id', old === null ? '' : old.scriptId);
    if (old !== null && old.scriptId !== scriptId) { throw new Error('INVALID_ARGUMENT: 更换脚本请新建计划'); }
    const current: SavedScript | null = this.scripts.get(scriptId);
    if (current === null || current.deletedAt) { throw new Error('SCRIPT_NOT_FOUND: 脚本不存在或已删除'); }
    const revision: number = num(args, 'script_revision', old === null ? current.revision : old.scriptVersion);
    const saved: SavedScript = await this.scripts.getRevision(scriptId, revision);
    if (saved.language === 'unknown') { throw new Error('SCRIPT_LANGUAGE: 请先确认脚本语言'); }
    const inputs: JsonVal | null = args.get('parameters');
    if (inputs !== null && inputs.type !== JT_OBJ) { throw new Error('INVALID_ARGUMENT: parameters 必须为对象'); }
    const task: ScriptSchedule = new ScriptSchedule();
    task.id = old === null ? util.generateRandomUUID() : old.id;
    task.name = str(args, 'name', old === null ? saved.name : old.name);
    task.principalId = old === null ? principal : old.principalId;
    task.scriptId = saved.id; task.scriptVersion = saved.revision; task.scriptContent = saved.content;
    task.language = saved.language;
    task.parametersJson = ScriptInputs.validate(saved.inputSchema,
      inputs === null ? (old === null ? '{}' : old.parametersJson) : scriptJson(inputs));
    task.dueAt = num(args, 'due_at', old === null ? 0 : old.dueAt);
    task.expiresAt = num(args, 'expires_at', old !== null && args.get('due_at') === null ? old.expiresAt : task.dueAt + 900000);
    task.hdcPort = num(args, 'hdc_port', old === null ? 0 : old.hdcPort);
    task.enabled = bool(args, 'enabled', old === null ? true : old.enabled);
    const now: number = Date.now();
    if (task.dueAt < 1 || (task.enabled && task.dueAt <= now) || task.dueAt - now > 2592000000 ||
      task.expiresAt <= task.dueAt || task.expiresAt - task.dueAt > 86400000 || task.hdcPort < 1 || task.hdcPort > 65535) {
      throw new Error('INVALID_ARGUMENT: 启用计划须在未来30天内，执行窗口为1毫秒至24小时，端口为1-65535');
    }
    task.state = task.enabled ? 'registering' : 'disabled';
    task.occurrenceId = util.generateRandomUUID(); task.createdAt = old === null ? now : old.createdAt;
    task.updatedAt = now;
    const history: ScheduleOccurrence[] = await this.repo.listOccurrences();
    const occupied: number[] = await this.system.registeredWorkIds();
    do { task.workId = Math.floor(Math.random() * 2147483646) + 1; }
    while (occupied.includes(task.workId) || history.some((item: ScheduleOccurrence): boolean => item.workId === task.workId));
    return task;
  }
  async call(name: string, args: JsonVal | null, principalId: string = 'local'): Promise<string | null> {
    if (!ScheduleTools.supports(name)) { return null; }
    if (!principalId || principalId.length > 128) { throw new Error('UNAUTHORIZED: 客户端身份无效'); }
    const value: JsonVal = args === null ? new JsonParser().parse('{}') : args;
    if (value.type !== JT_OBJ) { throw new Error('INVALID_ARGUMENT: 参数须为对象'); }
    let allowed: string[] = [];
    if (name === 'create_schedule') { allowed = CONFIG; }
    else if (name === 'update_schedule') { allowed = ['id', 'expected_revision'].concat(CONFIG); }
    else if (name === 'list_schedules') { allowed = ['include_deleted', 'offset', 'limit']; }
    else if (name === 'list_occurrences') { allowed = ['schedule_id', 'offset', 'limit']; }
    else if (name === 'get_schedule') { allowed = ['id']; }
    else { allowed = ['id', 'expected_revision', 'enabled']; }
    value.obj.forEach((_item: JsonVal, key: string) => {
      if (!allowed.includes(key)) { throw new Error('INVALID_ARGUMENT: 未知参数 ' + key); }
    });
    await this.repo.migrateLegacy();
    if (name === 'list_schedules') {
      const page: number[] = this.page(value); const deleted: boolean = bool(value, 'include_deleted', false);
      const tasks: ScriptSchedule[] = (await this.repo.list()).filter((task: ScriptSchedule): boolean =>
        (principalId === 'local' || task.principalId === principalId) && (deleted || !task.deletedAt));
      return '{"total":' + tasks.length + ',"items":[' + tasks.slice(page[0], page[0] + page[1]).map(scheduleJson).join(',') + ']}';
    }
    if (name === 'list_occurrences') {
      const page: number[] = this.page(value); const id: string = str(value, 'schedule_id');
      const history: ScheduleOccurrence[] = await this.repo.listOccurrences();
      if (id) {
        const current: ScriptSchedule | null = await this.repo.get(id);
        const permitted: boolean = current !== null ? principalId === 'local' || current.principalId === principalId :
          history.some((item: ScheduleOccurrence): boolean => item.scheduleId === id && (principalId === 'local' || item.principalId === principalId));
        if (!permitted) { throw new Error('SCHEDULE_NOT_FOUND: 计划不存在或不属于当前客户端'); }
      }
      const items: ScheduleOccurrence[] = history.filter((item: ScheduleOccurrence): boolean =>
        (principalId === 'local' || item.principalId === principalId) && (!id || id === item.scheduleId));
      items.sort((a: ScheduleOccurrence, b: ScheduleOccurrence): number => b.updatedAt - a.updatedAt);
      return '{"total":' + items.length + ',"items":[' + items.slice(page[0], page[0] + page[1]).map(occurrenceJson).join(',') + ']}';
    }
    if (name === 'create_schedule') { return scheduleJson(await this.system.register(await this.snapshot(value, principalId, null))); }
    const task: ScriptSchedule = await this.owned(str(value, 'id'), principalId);
    if (name === 'get_schedule') { return scheduleJson(task); }
    const expected: number = num(value, 'expected_revision');
    if (expected < 1 || expected !== task.revision) { throw new Error('SCHEDULE_CONFLICT: expected_revision 缺失或已过期，请重新读取'); }
    if (name === 'delete_schedule') { return scheduleJson(await this.system.deleteSchedule(task.id, expected)); }
    if (name === 'set_schedule_enabled' && value.get('enabled') === null) { throw new Error('INVALID_ARGUMENT: 缺少 enabled'); }
    return scheduleJson(await this.system.update(await this.snapshot(value, principalId, task), expected));
  }
}
