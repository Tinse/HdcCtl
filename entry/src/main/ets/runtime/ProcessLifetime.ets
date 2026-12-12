import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import native from 'libhdcagent.so';

/** A per-process OS lock proves liveness even when HarmonyOS suspends JS timers.
 * The native handle is intentionally retained until process exit. */
export class ProcessLifetime {
  readonly id: string = util.generateRandomUUID(true);
  private root: string;
  private handle: string;
  constructor(context: common.Context) {
    this.root = context.filesDir + '/run-owners';
    if (!fs.accessSync(this.root)) {
      try { fs.mkdirSync(this.root); } catch (error) { if (!fs.accessSync(this.root)) { throw error as Error; } }
    }
    const directory: string = this.root + '/' + this.id;
    fs.mkdirSync(directory);
    const handle: string | null = native.scheduleTryAcquire(directory);
    if (handle === null) { throw new Error('无法建立运行进程标识'); }
    this.handle = handle;
  }
  isAlive(id: string): boolean {
    if (id === this.id) { return true; }
    if (!/^[a-zA-Z0-9-]{1,64}$/.test(id)) { return false; }
    const directory: string = this.root + '/' + id;
    if (!fs.accessSync(directory)) { return false; }
    // A suspended but live process still holds its descriptor. Never steal it.
    const probe: string | null = native.scheduleTryAcquire(directory);
    if (probe === null) { return true; }
    if (!native.scheduleRelease(probe)) { throw new Error('无法释放进程检查锁'); }
    return false;
  }
}
