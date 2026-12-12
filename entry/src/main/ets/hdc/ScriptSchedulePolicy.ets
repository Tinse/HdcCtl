/** Pure scheduling decisions; the caller must persist a claim before execution. */
export type ScheduleState = 'awaiting_confirmation' | 'disabled' | 'deleted' | 'registering' | 'pending' | 'claimed' | 'completed' | 'failed' | 'cancelled' | 'missed' | 'interrupted';
export class ScriptSchedule {
  id: string = '';
  name: string = '';
  principalId: string = 'local';
  revision: number = 1;
  enabled: boolean = true;
  deletedAt: number = 0;
  createdAt: number = 0;
  updatedAt: number = 0;
  recurrence: string = 'once';
  timezone: string = 'UTC';
  occurrenceId: string = '';
  scriptId: string = '';
  scriptVersion: number = 0;
  scriptContent: string = '';
  language: string = 'unknown';
  parametersJson: string = '{}';
  hdcPort: number = 0;
  workId: number = 0;
  dueAt: number = 0;
  expiresAt: number = 0;
  state: ScheduleState = 'pending';
  message: string = '';
  claimToken: string = '';
}

export class ScheduleOccurrence {
  id: string = '';
  scheduleId: string = '';
  scheduleRevision: number = 1;
  principalId: string = 'local';
  scriptId: string = '';
  scriptRevision: number = 0;
  parametersJson: string = '{}';
  workId: number = 0;
  dueAt: number = 0;
  expiresAt: number = 0;
  state: ScheduleState = 'registering';
  runId: string = '';
  message: string = '';
  updatedAt: number = 0;
}

/** Decision does not mutate input and never invokes a script. */
export function decideSchedule(task: ScriptSchedule, now: number, scriptVersion: number | null,
  executorBusy: boolean): ScheduleState {
  if (task.state !== 'pending') { return task.state; }
  if (!task.enabled || task.deletedAt > 0) { return task.deletedAt > 0 ? 'deleted' : 'disabled'; }
  if (!Number.isSafeInteger(now) || !Number.isSafeInteger(task.dueAt) || !Number.isSafeInteger(task.expiresAt) ||
      task.dueAt <= 0 || task.expiresAt < task.dueAt || task.scriptId.length === 0 ||
      task.scriptContent.trim().length === 0 || task.scriptContent.length > 60000 ||
      !['javascript', 'steps-v1'].includes(task.language) ||
      !Number.isSafeInteger(task.hdcPort) || task.hdcPort < 1 || task.hdcPort > 65535 ||
      !Number.isSafeInteger(task.workId) || task.workId < 1 || task.workId > 2147483647 ||
      !Number.isSafeInteger(task.scriptVersion) || task.scriptVersion <= 0) { return 'failed'; }
  if (now < task.dueAt) { return 'pending'; }
  if (now > task.expiresAt) { return 'missed'; }
  if (scriptVersion === null || scriptVersion !== task.scriptVersion) { return 'failed'; }
  if (executorBusy) { return 'pending'; }
  return 'claimed';
}

/** A process death after claiming makes the outcome unknown; never replay it. */
export function recoverSchedule(state: ScheduleState): ScheduleState {
  return state === 'claimed' ? 'interrupted' : state;
}
