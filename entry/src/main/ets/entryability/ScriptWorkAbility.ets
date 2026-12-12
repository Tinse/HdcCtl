import { WorkSchedulerExtensionAbility, workScheduler } from '@kit.BackgroundTasksKit';
import { AppServices } from '../runtime/AppServices';
import { RunRecord } from '../runtime/RunService';
import { ScriptSchedule } from '../hdc/ScriptSchedulePolicy';

class ActiveWork { stopped: boolean = false; runId: string = ''; }

export default class ScriptWorkAbility extends WorkSchedulerExtensionAbility {
  private active: Map<number, ActiveWork> = new Map<number, ActiveWork>();
  onWorkStart(work: workScheduler.WorkInfo): void {
    if (this.active.has(work.workId)) { return; }
    const active: ActiveWork = new ActiveWork();
    this.active.set(work.workId, active);
    this.execute(work.workId, active).catch((error: Error): void => {
      console.error('[ScriptWork] ' + error.message);
    }).finally((): void => { this.active.delete(work.workId); });
  }
  onWorkStop(work: workScheduler.WorkInfo): void {
    const active: ActiveWork | undefined = this.active.get(work.workId);
    if (active === undefined) { return; }
    active.stopped = true;
    if (active.runId) { AppServices.get(this.context).runs.cancel(active.runId).catch((): void => {}); }
  }
  private async execute(workId: number, active: ActiveWork): Promise<void> {
    const services: AppServices = AppServices.get(this.context);
    await services.initialize();
    const task: ScriptSchedule | undefined = (await services.schedules.list())
      .find((item: ScriptSchedule): boolean => item.workId === workId);
    if (task === undefined || task.state !== 'pending' || active.stopped) { return; }
    try {
      const record: RunRecord = await services.startScheduled(task, (): boolean => active.stopped);
      active.runId = record.id;
      const result: RunRecord = await services.runs.wait(record.id);
      if (result.state !== 'succeeded') {
        await services.schedules.failPending(task.id, result.result.text.substring(0, 2048) || result.state, task.occurrenceId);
      }
      console.info('[ScriptWork] ' + result.state);
    } catch (error) {
      await services.schedules.failPending(task.id, error instanceof Error ? error.message.substring(0, 2048) : '计划执行失败', task.occurrenceId);
      throw error as Error;
    }
  }
}
