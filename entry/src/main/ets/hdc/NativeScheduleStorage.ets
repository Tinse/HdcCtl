import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import native from 'libhdcagent.so';
import { ScheduleStorage, ScheduleStorageResult } from './ScriptScheduleRepository';
import { ScheduleLease } from './ScheduledExecutor';

/** The directory is derived only from the application's private files root. */
export class NativeScheduleStorage implements ScheduleStorage, ScheduleLease {
  private directory: string;
  constructor(context: common.Context) {
    const base: string = native.agentRealPath(context.filesDir);
    this.directory = context.filesDir + '/script-schedules';
    if (!fs.accessSync(this.directory)) {
      try { fs.mkdirSync(this.directory); }
      catch (error) { if (!fs.accessSync(this.directory)) { throw error as Error; } }
    }
    if (fs.lstatSync(this.directory).isSymbolicLink() ||
      native.agentRealPath(this.directory) !== base + '/script-schedules') {
      throw new Error('定时任务目录必须是应用私有目录');
    }
  }
  async read(): Promise<ScheduleStorageResult> { return await native.scheduleRead(this.directory); }
  async compareSwap(revision: string, json: string): Promise<ScheduleStorageResult> {
    return await native.scheduleCompareSwap(this.directory, revision, json);
  }
  tryAcquireExecution(): string | null { return native.scheduleTryAcquire(this.directory); }
  releaseExecution(handle: string): boolean { return native.scheduleRelease(handle); }
}
