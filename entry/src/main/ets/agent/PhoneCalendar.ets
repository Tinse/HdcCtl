/* SPDX-License-Identifier: Apache-2.0
 * CalendarKit integration inspired by shuwei-ai/swai CalendarTool.ets,
 * commit cf77620bb6912bea1041b2d3b1082121ff2431d3; adapted for HdcCtl.
 * Changes: least-privilege lazy permission requests, bounded queries, single
 * non-recurring event writes, optimistic versions and explicit cancellation.
 */
import { abilityAccessCtrl, common, Permissions, PermissionRequestResult } from '@kit.AbilityKit';
import { calendarManager } from '@kit.CalendarKit';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { util } from '@kit.ArkTS';
import { JT_ARR, JT_BOOL, JT_NUM, JT_OBJ, JT_STR, JsonParser, JsonVal } from '../hdc/Json';

const MIN_TIME: number = 946684800000;
const MAX_TIME: number = 4102444800000;
const DAY_MS: number = 86400000;
const SCOPE: string = '仅系统授予本应用访问的默认及本应用日历；不代表所有账户或其他应用的全部日程。';
// Explicit fields are important: the SDK's default selection omits recurrence
// and would otherwise allow deleting an entire series as if it were one event.
const EVENT_KEYS: (keyof calendarManager.Event)[] = ['id', 'type', 'title', 'startTime', 'endTime',
  'isAllDay', 'description', 'timeZone', 'location', 'service', 'attendee', 'reminderTime',
  'recurrenceRule', 'identifier', 'isLunar'];

class CalendarOperation {
  abandoned: boolean = false;
  writeStarted: boolean = false;
  eventId: number = 0;
}

interface CalendarInfo {
  calendar_id: number;
  name: string;
  display_name: string;
  type: string;
  reminder_enabled: boolean;
}

interface CalendarEventView {
  calendar_id: number;
  event_id: number;
  version: string;
  event: calendarManager.Event;
}

interface CalendarListResult { calendars: CalendarInfo[]; truncated: boolean; scope: string; }
interface CalendarQueryResult {
  calendar_id: number; events: calendarManager.Event[]; truncated: boolean;
  recurrence_expanded: boolean; scope: string; note: string;
}
interface CalendarWriteResult {
  status: string; calendar_id: number; event_id: number; cancelled_after_commit: boolean; scope: string;
}

function fail(code: string, message: string): Error { return new Error('[' + code + '] ' + message); }
function checkCancelled(op: CalendarOperation, cancelled: () => boolean): void {
  if (op.abandoned || cancelled()) { throw fail('CALENDAR_CANCELLED', '日历操作已取消，未继续提交写入。'); }
}

function keys(value: JsonVal, allowed: string[]): void {
  if (value.type !== JT_OBJ) { throw fail('CALENDAR_ARGUMENT', '参数必须是对象'); }
  for (const name of value.obj.keys()) {
    if (!allowed.includes(name)) { throw fail('CALENDAR_ARGUMENT', '不支持参数: ' + name); }
  }
}

function integer(value: JsonVal | null, name: string, min: number, max: number): number {
  if (value === null || value.type !== JT_NUM || !Number.isSafeInteger(value.num) || value.num < min || value.num > max) {
    throw fail('CALENDAR_ARGUMENT', name + ' 必须是 ' + min + '..' + max + ' 范围内的整数');
  }
  return value.num;
}

function text(value: JsonVal | null, name: string, max: number, empty: boolean = true): string {
  if (value === null || value.type !== JT_STR || value.str.length > max || (!empty && value.str.trim().length === 0)) {
    throw fail('CALENDAR_ARGUMENT', name + ' 必须是长度不超过 ' + max + ' 的' + (empty ? '' : '非空') + '字符串');
  }
  return value.str;
}

function validateEvent(event: JsonVal, create: boolean): void {
  keys(event, ['title', 'start_time', 'end_time', 'description', 'location', 'is_all_day', 'time_zone', 'reminder_minutes']);
  if (event.obj.size === 0) { throw fail('CALENDAR_ARGUMENT', 'event 不能为空'); }
  if (create || event.get('title') !== null) { text(event.get('title'), 'title', 1000, false); }
  for (const key of ['start_time', 'end_time']) {
    if (create || event.get(key) !== null) { integer(event.get(key), key + '（Unix 毫秒）', MIN_TIME, MAX_TIME); }
  }
  if (event.get('description') !== null) { text(event.get('description'), 'description', 5000); }
  if (event.get('location') !== null) { text(event.get('location'), 'location', 1000); }
  if (event.get('time_zone') !== null) {
    const zone: string = text(event.get('time_zone'), 'time_zone', 100, false);
    if (!/^[A-Za-z0-9_+\-/]+$/.test(zone)) { throw fail('CALENDAR_ARGUMENT', 'time_zone 应为有效时区名称，例如 Asia/Shanghai'); }
  }
  const allDay: JsonVal | null = event.get('is_all_day');
  if (allDay !== null && allDay.type !== JT_BOOL) { throw fail('CALENDAR_ARGUMENT', 'is_all_day 必须是布尔值'); }
  const reminders: JsonVal | null = event.get('reminder_minutes');
  if (reminders !== null) {
    if (reminders.type !== JT_ARR || reminders.arr.length > 5) { throw fail('CALENDAR_ARGUMENT', 'reminder_minutes 最多含 5 个整数'); }
    for (const reminder of reminders.arr) { integer(reminder, 'reminder_minutes', -10080, 10080); }
  }
  const start: JsonVal | null = event.get('start_time');
  const end: JsonVal | null = event.get('end_time');
  if (start !== null && end !== null) { validateRange(start.num, end.num, 366); }
}

function validateRange(start: number, end: number, maxDays: number): void {
  if (end <= start || end - start > maxDays * DAY_MS) {
    throw fail('CALENDAR_ARGUMENT', 'end_time 必须晚于 start_time，时间跨度不能超过 ' + maxDays + ' 天');
  }
}

export function validateCalendarArgs(args: JsonVal): void {
  const action: string = text(args.get('action'), 'action', 32, false);
  if (!['list_calendars', 'query', 'get', 'create', 'update', 'delete'].includes(action)) {
    throw fail('CALENDAR_ARGUMENT', '未知日历动作');
  }
  const allowed: string[] = ['action'];
  if (action !== 'list_calendars') { allowed.push('calendar_id'); }
  if (action === 'query') { allowed.push('start_time', 'end_time', 'limit'); }
  if (['get', 'update', 'delete'].includes(action)) { allowed.push('event_id'); }
  if (action === 'create' || action === 'update') { allowed.push('event'); }
  if (action === 'update' || action === 'delete') { allowed.push('expected_version'); }
  keys(args, allowed);
  if (args.get('calendar_id') !== null) { integer(args.get('calendar_id'), 'calendar_id', 1, Number.MAX_SAFE_INTEGER); }
  if (['get', 'update', 'delete'].includes(action)) { integer(args.get('event_id'), 'event_id', 1, Number.MAX_SAFE_INTEGER); }
  if (action === 'query') {
    const start: number = integer(args.get('start_time'), 'start_time（Unix 毫秒）', MIN_TIME, MAX_TIME);
    const end: number = integer(args.get('end_time'), 'end_time（Unix 毫秒）', MIN_TIME, MAX_TIME);
    validateRange(start, end, 31);
    if (args.get('limit') !== null) { integer(args.get('limit'), 'limit', 1, 100); }
  }
  if (action === 'create' || action === 'update') {
    const event: JsonVal | null = args.get('event');
    if (event === null) { throw fail('CALENDAR_ARGUMENT', '缺少 event'); }
    validateEvent(event, action === 'create');
  }
  if (action === 'update' || action === 'delete') {
    const version: string = text(args.get('expected_version'), 'expected_version', 64, false);
    if (!/^[a-f0-9]{64}$/.test(version)) { throw fail('CALENDAR_ARGUMENT', '请先 get 取得真实 expected_version'); }
  }
}

function canonical(value: JsonVal): string {
  if (value.type === JT_OBJ) {
    const parts: string[] = [];
    const names: string[] = Array.from(value.obj.keys()).sort();
    for (const name of names) { const child: JsonVal | null = value.get(name);
      if (child !== null) { parts.push(JSON.stringify(name) + ':' + canonical(child)); } }
    return '{' + parts.join(',') + '}';
  }
  if (value.type === JT_ARR) { return '[' + value.arr.map((item: JsonVal): string => canonical(item)).join(',') + ']'; }
  if (value.type === JT_STR) { return JSON.stringify(value.str); }
  if (value.type === JT_NUM) { return String(value.num); }
  if (value.type === JT_BOOL) { return value.bool ? 'true' : 'false'; }
  return 'null';
}

async function eventVersion(event: calendarManager.Event): Promise<string> {
  const parsed: JsonVal = new JsonParser().parse(JSON.stringify(event));
  const md: cryptoFramework.Md = cryptoFramework.createMd('SHA256');
  await md.update({ data: new util.TextEncoder().encodeInto(canonical(parsed)) });
  const digest: cryptoFramework.DataBlob = await md.digest();
  let result: string = '';
  for (const byte of digest.data) { result += byte.toString(16).padStart(2, '0'); }
  return result;
}

/** No HDC or visible calendar activity is needed once permission is granted. */
export class PhoneCalendar {
  private static instance: PhoneCalendar = new PhoneCalendar();
  private context: common.UIAbilityContext | null = null;
  private busy: boolean = false;

  static getInstance(): PhoneCalendar { return PhoneCalendar.instance; }
  init(ctx: common.UIAbilityContext): void { this.context = ctx; }

  async execute(args: JsonVal, isCancelled: () => boolean): Promise<string> {
    validateCalendarArgs(args);
    if (this.busy) { throw fail('CALENDAR_BUSY', '另一个系统日历操作尚未结束，请稍后查询其结果'); }
    if (!canIUse('SystemCapability.Applications.CalendarData')) { throw fail('CALENDAR_UNSUPPORTED', '此设备不支持 CalendarKit'); }
    const operation: CalendarOperation = new CalendarOperation();
    checkCancelled(operation, isCancelled);
    this.busy = true;
    const work: Promise<string> = this.perform(args, operation, isCancelled).catch((error: BusinessError): string => {
      if (error.message?.startsWith('[CALENDAR_')) { throw new Error(error.message); }
      if (error.code === 201) { throw fail('CALENDAR_PERMISSION', '系统拒绝日历访问，请在应用权限中允许；代码 201'); }
      if (error.code === 801) { throw fail('CALENDAR_UNSUPPORTED', '设备或当前系统不支持此日历接口；代码 801'); }
      throw fail('CALENDAR_SYSTEM', '系统日历调用失败（' + (error.code ?? 'unknown') + '）: ' + (error.message ?? '未知错误').slice(0, 500));
    }).finally((): void => { this.busy = false; });
    // CalendarKit does not expose cancellation for an in-flight write. Keep the
    // service locked until its real promise settles, even if our caller leaves.
    return new Promise<string>((resolve, reject): void => {
      let done: boolean = false;
      const deadline: number = Date.now() + 85000;
      const timer: number = setInterval((): void => {
        if (done || (!isCancelled() && Date.now() < deadline)) { return; }
        done = true; operation.abandoned = true; clearInterval(timer);
        reject(operation.writeStarted ? fail('CALENDAR_COMMIT_UNKNOWN', '写入已交给系统，取消或超时不能撤销。最终状态未知；请查询 event_id=' +
          operation.eventId + ' 或原时间区间，禁止盲目重试创建。') : fail('CALENDAR_CANCELLED', '日历操作已取消或超时，未提交写入'));
      }, 100);
      work.then((result: string): void => { if (!done) { done = true; clearInterval(timer); resolve(result); } },
        (error: Error): void => { if (!done) { done = true; clearInterval(timer); reject(error); } });
    });
  }

  private async permissions(write: boolean, op: CalendarOperation, cancelled: () => boolean): Promise<common.UIAbilityContext> {
    const ctx: common.UIAbilityContext | null = this.context;
    if (ctx === null) { throw fail('CALENDAR_UNAVAILABLE', '日历服务未初始化'); }
    const required: Permissions[] = ['ohos.permission.READ_CALENDAR'];
    if (write) { required.push('ohos.permission.WRITE_CALENDAR'); }
    const manager: abilityAccessCtrl.AtManager = abilityAccessCtrl.createAtManager();
    const missing: Permissions[] = [];
    for (const permission of required) {
      if (manager.checkAccessTokenSync(ctx.applicationInfo.accessTokenId, permission) !== abilityAccessCtrl.GrantStatus.PERMISSION_GRANTED) {
        missing.push(permission);
      }
    }
    checkCancelled(op, cancelled);
    if (missing.length > 0) {
      try {
        const result: PermissionRequestResult = await manager.requestPermissionsFromUser(ctx, missing);
        checkCancelled(op, cancelled);
        if (result.authResults.length !== missing.length || result.authResults.some((status: number): boolean => status !== 0)) {
          throw fail('CALENDAR_PERMISSION', '日历权限未授权；请在 HdcCtl 前台允许系统权限请求或到应用权限设置修改');
        }
      } catch (error) {
        checkCancelled(op, cancelled);
        throw fail('CALENDAR_PERMISSION', '首次日历授权需要 HdcCtl 前台及用户同意；请返回应用处理权限。' + (error as Error).message.slice(0, 300));
      }
    }
    return ctx;
  }

  private async select(manager: calendarManager.CalendarManager, args: JsonVal): Promise<calendarManager.Calendar> {
    const selected: JsonVal | null = args.get('calendar_id');
    if (selected === null) { return manager.getCalendar(); }
    const calendars: calendarManager.Calendar[] = await manager.getAllCalendars();
    for (const calendar of calendars) { if (calendar.id === selected.num) { return calendar; } }
    throw fail('CALENDAR_NOT_FOUND', '此 calendar_id 不存在或当前权限不可访问');
  }

  private async read(calendar: calendarManager.Calendar, id: number): Promise<calendarManager.Event> {
    const events: calendarManager.Event[] = await calendar.getEvents(calendarManager.EventFilter.filterById([id]), EVENT_KEYS);
    for (const event of events) { if (event.id === id) { return event; } }
    throw fail('CALENDAR_NOT_FOUND', '日程不存在、已删除或当前权限不可访问');
  }

  private merge(current: calendarManager.Event, patch: JsonVal): calendarManager.Event {
    const next: calendarManager.Event = JSON.parse(JSON.stringify(current)) as calendarManager.Event;
    if (patch.get('title') !== null) { next.title = patch.getStr('title'); }
    if (patch.get('description') !== null) { next.description = patch.getStr('description'); }
    if (patch.get('time_zone') !== null) { next.timeZone = patch.getStr('time_zone'); }
    const start: JsonVal | null = patch.get('start_time');
    const end: JsonVal | null = patch.get('end_time');
    if (start !== null) { next.startTime = start.num; }
    if (end !== null) { next.endTime = end.num; }
    const allDay: JsonVal | null = patch.get('is_all_day');
    if (allDay !== null) { next.isAllDay = allDay.bool; }
    if (patch.get('location') !== null) {
      // Replacing the label must not retain stale coordinates for another place.
      next.location = { location: patch.getStr('location') };
    }
    const reminders: JsonVal | null = patch.get('reminder_minutes');
    if (reminders !== null) { next.reminderTime = reminders.arr.map((value: JsonVal): number => value.num); }
    validateRange(next.startTime, next.endTime, 366);
    return next;
  }

  private async perform(args: JsonVal, op: CalendarOperation, cancelled: () => boolean): Promise<string> {
    const action: string = args.getStr('action');
    const write: boolean = ['create', 'update', 'delete'].includes(action);
    const ctx: common.UIAbilityContext = await this.permissions(write, op, cancelled);
    checkCancelled(op, cancelled);
    const manager: calendarManager.CalendarManager = calendarManager.getCalendarManager(ctx);
    if (action === 'list_calendars') {
      const calendars: calendarManager.Calendar[] = await manager.getAllCalendars();
      checkCancelled(op, cancelled);
      const result: CalendarInfo[] = [];
      for (const calendar of calendars.slice(0, 100)) {
        const account: calendarManager.CalendarAccount = calendar.getAccount();
        result.push({ calendar_id: calendar.id, name: account.name.slice(0, 1000), display_name: account.displayName ?? '',
          type: account.type, reminder_enabled: calendar.getConfig().enableReminder ?? false });
      }
      const response: CalendarListResult = { calendars: result, truncated: calendars.length > 100, scope: SCOPE };
      return JSON.stringify(response);
    }
    const calendar: calendarManager.Calendar = await this.select(manager, args);
    checkCancelled(op, cancelled);
    if (action === 'query') {
      const start: number = (args.get('start_time') as JsonVal).num;
      const end: number = (args.get('end_time') as JsonVal).num;
      const limitArg: JsonVal | null = args.get('limit');
      const limit: number = limitArg === null ? 50 : limitArg.num;
      const expanded: boolean = deviceInfo.sdkApiVersion >= 18;
      const events: calendarManager.Event[] = expanded ? await calendar.queryEventInstances(start, end, undefined,
        EVENT_KEYS.concat(['instanceStartTime', 'instanceEndTime'])) :
        await calendar.getEvents(calendarManager.EventFilter.filterByTime(start, end), EVENT_KEYS);
      checkCancelled(op, cancelled);
      events.sort((left: calendarManager.Event, right: calendarManager.Event): number =>
        (left.instanceStartTime ?? left.startTime) - (right.instanceStartTime ?? right.startTime));
      const result: calendarManager.Event[] = [];
      let size: number = 0;
      for (const event of events) {
        const bytes: number = JSON.stringify(event).length;
        if (result.length >= limit || size + bytes > 60000) { break; }
        result.push(event); size += bytes;
      }
      const response: CalendarQueryResult = { calendar_id: calendar.id, events: result, truncated: result.length < events.length,
        recurrence_expanded: expanded, scope: SCOPE, note: '修改或删除前请 get 指定 event_id 取得版本。' };
      return JSON.stringify(response);
    }
    if (action === 'create') {
      const event: calendarManager.Event = this.merge({ type: calendarManager.EventType.NORMAL,
        startTime: 0, endTime: 0 }, args.get('event') as JsonVal);
      checkCancelled(op, cancelled); op.writeStarted = true;
      const id: number = await calendar.addEvent(event);
      op.eventId = id;
      if (!Number.isSafeInteger(id) || id <= 0) { throw fail('CALENDAR_WRITE_FAILED', '系统未返回有效新日程 ID，请查询后再决定是否重试'); }
      const response: CalendarWriteResult = { status: 'created', calendar_id: calendar.id, event_id: id,
        cancelled_after_commit: op.abandoned || cancelled(), scope: SCOPE };
      return JSON.stringify(response);
    }
    const id: number = (args.get('event_id') as JsonVal).num;
    op.eventId = id;
    const current: calendarManager.Event = await this.read(calendar, id);
    checkCancelled(op, cancelled);
    const version: string = await eventVersion(current);
    checkCancelled(op, cancelled);
    if (action === 'get') {
      const view: CalendarEventView = { calendar_id: calendar.id, event_id: id, version, event: current };
      return JSON.stringify(view);
    }
    if (current.recurrenceRule !== undefined && current.recurrenceRule !== null) {
      throw fail('CALENDAR_RECURRING', '此工具不修改或删除周期系列，请在系统日历中处理单次例外');
    }
    if (version !== args.getStr('expected_version')) { throw fail('CALENDAR_CONFLICT', '日程已变化，请重新 get 后合并修改，不能覆盖旧版本'); }
    // Other apps can still edit between this read and SDK write: CalendarKit
    // provides no atomic compare-and-swap. HdcCtl serializes its own requests.
    checkCancelled(op, cancelled);
    if (action === 'update') {
      const next: calendarManager.Event = this.merge(current, args.get('event') as JsonVal);
      op.writeStarted = true;
      await calendar.updateEvent(next);
    } else {
      op.writeStarted = true;
      await calendar.deleteEvent(id);
    }
    const response: CalendarWriteResult = { status: action === 'update' ? 'updated' : 'deleted', calendar_id: calendar.id, event_id: id,
      cancelled_after_commit: op.abandoned || cancelled(), scope: SCOPE };
    return JSON.stringify(response);
  }
}
