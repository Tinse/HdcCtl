import { common } from '@kit.AbilityKit';
import { screenLock } from '@kit.BasicServicesKit';
import { HdcClient } from './HdcClient';
import { Device } from './Device';
import { McpServer, isScriptLibraryTool } from './McpServer';
import { JavaScriptResult, JavaScriptRunner } from './JavaScriptRunner';

/** Headless executor. Registration and screen/lock checks are separate duties. */
export class ScheduledDeviceRunner {
  private context: common.Context;
  private client: HdcClient = new HdcClient();
  private runner: JavaScriptRunner = new JavaScriptRunner();
  private stopped: boolean = false;
  constructor(context: common.Context) { this.context = context; }

  private async checkScreen(): Promise<void> {
    if (this.stopped) { throw new Error('定时任务已停止'); }
    let locked: boolean = true;
    try { locked = await screenLock.isScreenLocked(); }
    catch (_) { throw new Error('无法检查锁屏状态，定时任务未执行'); }
    if (locked) { throw new Error('屏幕已锁定，定时任务未执行'); }
  }

  async stop(): Promise<void> {
    this.stopped = true;
    this.runner.stop();
    await this.client.disconnect();
  }

  async run(source: string, port: number): Promise<string> {
    if (this.stopped) { throw new Error('定时任务已停止'); }
    const device: Device = new Device(this.client);
    const mcp: McpServer = new McpServer(device, this.context);
    try {
      await this.checkScreen();
      // Never create or reset authorization keys from a background extension.
      await this.client.connect(this.context, port, 15000, false);
      if (this.stopped) { throw new Error('定时任务已停止'); }
      const result: JavaScriptResult = await this.runner.run(source, mcp, 90000,
        (): boolean => this.stopped,
        (name: string): boolean => !isScriptLibraryTool(name), (): Promise<void> => this.checkScreen());
      if (!result.ok) { throw new Error(result.error || '脚本执行失败'); }
      return JSON.stringify(result);
    } finally { await this.client.disconnect(); }
  }
}
