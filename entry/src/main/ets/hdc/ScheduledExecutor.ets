import { ScriptSchedule } from './ScriptSchedulePolicy';
import { ScheduleClaim, ScriptScheduleRepository } from './ScriptScheduleRepository';

export interface ScheduleLease {
  tryAcquireExecution(): string | null;
  releaseExecution(handle: string): boolean;
}
export type ScheduledOperation = (source: string, port: number) => Promise<string>;

/** Orchestration only; callers must establish a reliable script snapshot. */
export class ScheduledExecutor {
  private repository: ScriptScheduleRepository;
  private lease: ScheduleLease;
  constructor(repository: ScriptScheduleRepository, lease: ScheduleLease) {
    this.repository = repository; this.lease = lease;
  }
  async run(id: string, token: string, now: number, version: number | null,
    operation: ScheduledOperation): Promise<string> {
    const handle: string | null = this.lease.tryAcquireExecution();
    if (handle === null) { return 'busy'; }
    try {
      const tasks: ScriptSchedule[] = await this.repository.list();
      const task: ScriptSchedule | undefined = tasks.find((item: ScriptSchedule): boolean => item.id === id);
      if (task === undefined) { throw new Error('定时任务不存在'); }
      if (task.state === 'claimed') {
        const recovered: boolean = await this.repository.markInterrupted(id, task.claimToken);
        return recovered ? 'interrupted' : 'changed';
      }
      const claim: ScheduleClaim = await this.repository.claim(id, token, now, version, false);
      if (!claim.acquired) { return claim.state; }
      let output: string = '';
      let success: boolean = false;
      try { output = (await operation(task.scriptContent, task.hdcPort)).substring(0, 2048); success = true; }
      catch (error) { output = ((error as Error).message || '脚本执行失败').substring(0, 2048); }
      if (!await this.repository.finish(id, token, success, output)) {
        throw new Error('执行结果未能写入；操作可能已完成，请勿自动重试');
      }
      return success ? 'completed' : 'failed';
    } finally {
      if (!this.lease.releaseExecution(handle)) { throw new Error('定时任务运行锁释放失败'); }
    }
  }
}
