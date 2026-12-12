import { workScheduler } from '@kit.BackgroundTasksKit';
import { deviceInfo } from '@kit.BasicServicesKit';
import { ScriptSchedule } from './ScriptSchedulePolicy';
import { ScriptScheduleRepository } from './ScriptScheduleRepository';

export const SCHEDULE_ABILITY: string = 'ScriptWorkAbility';

/** Registers a one-shot, system-delayed task. It is not an exact alarm. */
export class SystemSchedule {
  private repo: ScriptScheduleRepository;
  private bundle: string;
  constructor(repo: ScriptScheduleRepository, bundle: string) { this.repo = repo; this.bundle = bundle; }

  async registeredWorkIds(): Promise<number[]> {
    const works: workScheduler.WorkInfo[] = await workScheduler.obtainAllWorks();
    return works.filter((item: workScheduler.WorkInfo): boolean =>
      item.bundleName === this.bundle && item.abilityName === SCHEDULE_ABILITY)
      .map((item: workScheduler.WorkInfo): number => item.workId);
  }

  private work(task: ScriptSchedule, delay: number): workScheduler.WorkInfo {
    return { workId: task.workId, bundleName: this.bundle, abilityName: SCHEDULE_ABILITY,
      isPersisted: true, isRepeat: false, earliestStartTime: delay,
      networkType: workScheduler.NetworkType.NETWORK_TYPE_ANY };
  }

  private async validateRegistration(task: ScriptSchedule): Promise<void> {
    if (!task.enabled) { return; }
    if (Number(deviceInfo.sdkApiVersion) < 22) { throw new Error('SCHEDULE_UNSUPPORTED: 系统版本不支持指定最早执行时间'); }
    if (task.state !== 'registering') { throw new Error('定时任务必须处于注册状态'); }
    const now: number = Date.now();
    if (task.dueAt <= now || task.dueAt - now > 30 * 24 * 60 * 60 * 1000) {
      throw new Error('执行时间必须在未来 30 天内');
    }
    const works: workScheduler.WorkInfo[] = await workScheduler.obtainAllWorks();
    if (works.some((item: workScheduler.WorkInfo): boolean => item.workId === task.workId)) {
      throw new Error('SCHEDULE_EXISTS: 系统任务编号已被占用，请重试');
    }
  }

  async register(task: ScriptSchedule): Promise<ScriptSchedule> {
    await this.validateRegistration(task);
    const saved: ScriptSchedule = await this.repo.create(task);
    if (saved.enabled) { await this.registerPersisted(saved); }
    return (await this.repo.get(saved.id)) as ScriptSchedule;
  }

  /** Invalidate the old occurrence durably before interacting with the OS. */
  async update(task: ScriptSchedule, expectedRevision: number): Promise<ScriptSchedule> {
    await this.validateRegistration(task);
    const old: ScriptSchedule | null = await this.repo.get(task.id);
    const saved: ScriptSchedule = await this.repo.replace(task, expectedRevision);
    if (old !== null) { try { workScheduler.stopWork(this.work(old, 0), true); } catch (_) {} }
    if (saved.enabled) { await this.registerPersisted(saved); }
    return (await this.repo.get(saved.id)) as ScriptSchedule;
  }

  async deleteSchedule(id: string, expectedRevision: number): Promise<ScriptSchedule> {
    const saved: ScriptSchedule = await this.repo.deleteSchedule(id, expectedRevision);
    // A stale OS callback is safe even if removal fails: the tombstone cannot claim.
    try { workScheduler.stopWork(this.work(saved, 0), true); } catch (_) {}
    return saved;
  }

  private async registerPersisted(task: ScriptSchedule): Promise<void> {
    try {
      // A racing edit can already have replaced this generation.
      const before: ScriptSchedule | null = await this.repo.get(task.id);
      if (before === null || before.occurrenceId !== task.occurrenceId || before.state !== 'registering') {
        throw new Error('SCHEDULE_CONFLICT: 计划注册已被更新或取消');
      }
      const delay: number = Math.max(0, task.dueAt - Date.now());
      workScheduler.startWork(this.work(task, delay));
      if (!await this.repo.confirmRegistration(task.id, task.occurrenceId)) {
        throw new Error('SCHEDULE_CONFLICT: 计划注册已被更新或取消');
      }
    } catch (error) {
      // Never cancel the replacement generation after this one loses its race.
      try { await this.repo.cancel(task.id, task.occurrenceId); } catch (_) {}
      try { await this.repo.failRegistration(task.id, task.occurrenceId); } catch (_) {}
      try { workScheduler.stopWork(this.work(task, 0), true); } catch (_) {}
      throw error as Error;
    }
    const current: ScriptSchedule | null = await this.repo.get(task.id);
    if (current === null || current.occurrenceId !== task.occurrenceId ||
      !['pending', 'claimed', 'completed'].includes(current.state)) {
      try { workScheduler.stopWork(this.work(task, 0), true); } catch (_) {}
      throw new Error('SCHEDULE_CONFLICT: 计划注册已被更新或取消');
    }
  }

  async cancel(task: ScriptSchedule): Promise<boolean> {
    const cancelled: boolean = await this.repo.cancel(task.id, task.occurrenceId, task.revision);
    if (cancelled) { workScheduler.stopWork(this.work(task, 0), true); }
    return cancelled;
  }

  async removeFinished(task: ScriptSchedule): Promise<boolean> {
    if (task.state === 'registering' || task.state === 'pending' || task.state === 'claimed') { return false; }
    // Keep the local record if the system cannot confirm removal.
    const ids: number[] = await this.registeredWorkIds();
    if (ids.includes(task.workId)) { workScheduler.stopWork(this.work(task, 0), true); }
    return await this.repo.removeFinished(task.id, task.revision);
  }
}
