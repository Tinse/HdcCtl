/*
 * SPDX-License-Identifier: Apache-2.0
 * Background mode and low-power location subscription adapted from shuwei-ai/swai:
 * entry/src/main/ets/service/BackgroundKeepAliveManager.ets
 * upstream commit cf77620bb6912bea1041b2d3b1082121ff2431d3 (Apache-2.0).
 * HdcCtl changes: shared owners, serialized lifecycle, default dataTransfer,
 * explicit location opt-in, real system state/diagnostics and bounded fallback.
 * The upstream simulated download notifications/progress loop are not used.
 */
import { abilityAccessCtrl, common, Permissions, wantAgent } from '@kit.AbilityKit';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import { geoLocationManager } from '@kit.LocationKit';
import { notificationManager } from '@kit.NotificationKit';
import { preferences } from '@kit.ArkData';

export type BackgroundModeChoice = 'dataTransfer' | 'location' | 'taskKeeping' | 'off';

class BackgroundDiagnostics {
  requestedMode: string = '';
  activeMode: string = '';
  active: boolean = false;
  foreground: boolean = true;
  suspended: boolean = false;
  owners: string[] = [];
  continuousTaskId: number = -1;
  notificationId: number = -1;
  transientRequestId: number = -1;
  remainingMs: number = 0;
  lastTransferUpdate: number = 0;
  transferUpdates: number = 0;
  cleanupPending: boolean = false;
  sdkApiVersion: number = 0;
  deviceType: string = '';
  status: string = '';
  error: string = '';
  events: string[] = [];
}

/**
 * One background task for every interested caller. Owner names are idempotent:
 * callers with overlapping independent jobs must use different owner names.
 * A successful request is not a guarantee that HarmonyOS will keep the app alive.
 */
export class BackgroundGuard {
  private static instance: BackgroundGuard = new BackgroundGuard();
  private context: common.UIAbilityContext | undefined = undefined;
  private store: preferences.Preferences | undefined = undefined;
  private initialized: boolean = false;
  private closing: boolean = false;
  private foreground: boolean = true;
  private owners: Set<string> = new Set<string>();
  private mode: BackgroundModeChoice = 'dataTransfer';
  private activeMode: BackgroundModeChoice | undefined = undefined;
  private taskId: number = -1;
  private notificationId: number = -1;
  private suspended: boolean = false;
  private cleanupPending: boolean = false;
  private queue: Promise<void> = Promise.resolve();
  private lastError: string = '';
  private events: string[] = [];
  private cancelSubscribed: boolean = false;
  private suspendSubscribed: boolean = false;
  private activeSubscribed: boolean = false;
  private locationCallback: ((location: geoLocationManager.Location) => void) | undefined = undefined;
  private transientId: number = -1;
  private transientDeadline: number = 0;
  private transientAttempted: boolean = false;
  private transientTimer: number = -1;
  private transientGeneration: number = 0;
  private lastTransferUpdate: number = 0;
  private lastTransferAttempt: number = 0;
  private transferUpdates: number = 0;
  private reportedFile: string = '';
  private reporting: Promise<void> = Promise.resolve();

  static getInstance(): BackgroundGuard {
    return BackgroundGuard.instance;
  }

  init(ctx: common.UIAbilityContext): Promise<void> {
    return this.enqueue(async (): Promise<void> => {
      if (this.initialized) {
        return;
      }
      this.context = ctx;
      this.closing = false;
      try {
        this.store = preferences.getPreferencesSync(ctx, { name: 'hdcctl_background' });
        const saved = this.store.getSync('mode', 'dataTransfer');
        if (saved === 'dataTransfer' || saved === 'location' || saved === 'taskKeeping' || saved === 'off') {
          this.mode = saved as BackgroundModeChoice;
        }
      } catch (error) {
        this.recordError('读取后台模式失败', error as BusinessError);
      }
      this.initialized = true;
      this.subscribe();
      this.log('initialized mode=' + this.mode);
      await this.reconcile();
    });
  }

  acquire(owner: string): Promise<void> {
    if (owner.trim().length === 0 || this.closing) {
      return Promise.resolve();
    }
    // Publish ownership synchronously, so onBackground cannot miss an AI job.
    this.owners.add(owner);
    this.publish();
    return this.enqueue(async (): Promise<void> => {
      await this.reconcile();
    });
  }

  release(owner: string): Promise<void> {
    this.owners.delete(owner);
    this.publish();
    return this.enqueue(async (): Promise<void> => {
      await this.reconcile();
    });
  }

  setMode(mode: BackgroundModeChoice): Promise<void> {
    this.mode = mode;
    this.publish();
    return this.enqueue(async (): Promise<void> => {
      try {
        if (this.store) {
          this.store.putSync('mode', this.mode);
          await this.store.flush();
        }
      } catch (error) {
        this.recordError('保存后台模式失败', error as BusinessError);
      }
      // Selecting a mode explicitly also retries a previous degraded attempt.
      await this.stopContinuous();
      this.cancelTransient();
      this.transientAttempted = false;
      await this.reconcile();
    });
  }

  onForeground(): void {
    this.foreground = true;
    this.cancelTransient();
    this.transientAttempted = false;
    this.publish();
    this.enqueue(async (): Promise<void> => {
      await this.verifyContinuous();
      // A fallback may succeed on the next foreground permission/device attempt.
      if (this.activeMode !== undefined && (this.activeMode !== this.mode || this.suspended)) {
        await this.stopContinuous();
      }
      await this.reconcile();
    });
  }

  onBackground(): void {
    this.foreground = false;
    // This API must run while entering the background, before an async queue wait.
    if (!this.continuousActive()) {
      this.requestTransient();
    }
    this.publish();
  }

  shutdown(): Promise<void> {
    this.closing = true;
    this.owners.clear();
    this.cancelTransient();
    this.publish();
    return this.enqueue(async (): Promise<void> => {
      await this.stopContinuous();
      this.unsubscribe();
      this.initialized = false;
      this.context = undefined;
      this.store = undefined;
      this.publish();
    });
  }

  isRunning(): boolean {
    return this.continuousActive() || this.remainingMs() > 0;
  }

  getMode(): BackgroundModeChoice {
    return this.mode;
  }

  statusText(): string {
    if (this.mode === 'off') {
      return '后台保护已关闭';
    }
    if (this.owners.size === 0 || this.closing) {
      return this.cleanupPending ? '后台任务待清理' : '待机 · 无执行任务';
    }
    if (this.continuousActive()) {
      const label = this.activeMode === 'location' ? '定位兼容任务已申请' :
        (this.activeMode === 'taskKeeping' ? '任务保持已申请' : '数据传输任务已申请');
      return label + (this.activeMode !== this.mode ? ' · 已降级' : '');
    }
    if (this.remainingMs() > 0) {
      return '短时保护 · 约剩 ' + Math.ceil(this.remainingMs() / 1000) + ' 秒';
    }
    if (this.suspended) {
      return '连续任务被系统暂停 · 后台可能冻结';
    }
    return this.foreground ? '后台保护未激活' : '无后台保护 · 可能冻结，回前台重试';
  }

  // Report only measured bytes of a real HDC file. No idle heartbeat, simulated
  // progress or task restart. Sample one file per 30s and finish that file.
  reportTransfer(file: string, received: number, total: number): void {
    if (this.activeMode !== 'dataTransfer' || !this.continuousActive() || this.notificationId < 0 ||
      !this.needed() || total <= 0 || received <= 0 || received > total) { return; }
    const now: number = Date.now();
    if (file !== this.reportedFile) {
      if (this.lastTransferAttempt && now - this.lastTransferAttempt < 30000) { return; }
      this.reportedFile = file;
      this.lastTransferAttempt = now;
    } else if (received !== total) { return; }
    const id: number = this.notificationId;
    const task: number = this.taskId;
    const progress: number = Math.floor(100 * received / total);
    const label: string = file.endsWith('.json') ? '控件树' : '屏幕图像';
    const detail: string = label + ' · ' + Math.ceil(received / 1024) + ' / ' + Math.ceil(total / 1024) + ' KiB';
    this.reporting = this.reporting.then(async (): Promise<void> => {
      if (id !== this.notificationId || task !== this.taskId || !this.continuousActive() || !this.needed()) { return; }
      const notification: notificationManager.NotificationRequest = {
        id: id, notificationSlotType: notificationManager.SlotType.LIVE_VIEW,
        content: {
          notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_SYSTEM_LIVE_VIEW,
          systemLiveView: { typeCode: 8, title: 'HdcCtl 设备传输', text: detail }
        },
        template: { name: 'downloadTemplate', data: { title: 'HdcCtl 设备传输', fileName: detail, progressValue: progress } }
      };
      await notificationManager.publish(notification);
      if (id === this.notificationId && task === this.taskId) {
        this.lastTransferUpdate = Date.now();
        this.transferUpdates++;
      }
    }).catch((error: BusinessError): void => {
      if (id === this.notificationId && task === this.taskId) { this.recordError('更新设备传输进度失败', error); }
    });
  }

  diagnosticsJson(): string {
    const info: BackgroundDiagnostics = new BackgroundDiagnostics();
    info.requestedMode = this.mode;
    info.activeMode = this.activeMode ?? '';
    info.active = this.isRunning();
    info.foreground = this.foreground;
    info.suspended = this.suspended;
    info.owners = Array.from(this.owners);
    info.continuousTaskId = this.taskId;
    info.notificationId = this.notificationId;
    info.transientRequestId = this.transientId;
    info.remainingMs = this.remainingMs();
    info.lastTransferUpdate = this.lastTransferUpdate;
    info.transferUpdates = this.transferUpdates;
    info.cleanupPending = this.cleanupPending;
    info.sdkApiVersion = deviceInfo.sdkApiVersion;
    info.deviceType = deviceInfo.deviceType;
    info.status = this.statusText();
    info.error = this.lastError;
    info.events = this.events.slice();
    return JSON.stringify(info);
  }

  private enqueue(operation: () => Promise<void>): Promise<void> {
    // Keep the chain usable after a failed SDK call; background failure must not
    // reject an AI operation which can still execute while the app is foreground.
    const next = this.queue.then(operation).catch((error: BusinessError): void => {
      this.recordError('后台任务操作失败', error);
      this.publish();
    });
    this.queue = next;
    return next;
  }

  private needed(): boolean {
    return !this.closing && this.mode !== 'off' && this.owners.size > 0;
  }

  private continuousActive(): boolean {
    return this.activeMode !== undefined && !this.suspended && !this.cleanupPending;
  }

  private async reconcile(): Promise<void> {
    if (!this.needed()) {
      this.cancelTransient();
      this.transientAttempted = false;
      await this.stopContinuous();
      this.publish();
      return;
    }
    if (!this.context) {
      this.lastError = '后台管理器尚未初始化';
      this.publish();
      return;
    }
    if (this.cleanupPending) {
      await this.stopContinuous();
      if (this.cleanupPending) {
        this.requestTransient();
        this.publish();
        return;
      }
    }
    if (this.activeMode !== undefined) {
      this.publish();
      return;
    }
    const requested: BackgroundModeChoice = this.mode;
    this.lastError = '';
    await this.ensureNotifications(this.context);
    if (!this.needed() || this.mode !== requested) {
      this.publish();
      return;
    }
    let started: boolean = false;
    if (requested === 'location') {
      started = await this.startLocation(this.context);
    } else if (requested === 'taskKeeping') {
      if (deviceInfo.deviceType === '2in1' || deviceInfo.deviceType === 'tablet' || deviceInfo.deviceType === 'pc') {
        started = await this.startContinuous(this.context, 'taskKeeping');
      } else {
        this.noteError('当前设备未开放普通应用 taskKeeping，回退数据传输；手机通常需要特殊授权');
      }
    }
    if (!started && !this.cleanupPending && this.needed() && this.mode === requested) {
      started = await this.startContinuous(this.context, 'dataTransfer');
    }
    // The caller can stop/change mode while a permission or system request waits.
    if (!this.needed() || this.mode !== requested) {
      await this.stopContinuous();
      this.cancelTransient();
    } else if (started) {
      this.cancelTransient();
    } else {
      this.requestTransient();
    }
    this.publish();
  }

  private async ensureNotifications(ctx: common.UIAbilityContext): Promise<void> {
    try {
      if (!await notificationManager.isNotificationEnabled()) {
        if (!this.foreground) {
          this.noteError('通知未允许，请回到前台授权');
          return;
        }
        await notificationManager.requestEnableNotification(ctx);
        if (!await notificationManager.isNotificationEnabled()) {
          this.noteError('通知未允许，连续任务可能被系统拒绝');
        }
      }
    } catch (error) {
      this.recordError('通知授权不可用', error as BusinessError);
    }
  }

  private async startContinuous(ctx: common.UIAbilityContext, mode: BackgroundModeChoice): Promise<boolean> {
    try {
      const info: wantAgent.WantAgentInfo = {
        wants: [{ bundleName: ctx.abilityInfo.bundleName, abilityName: ctx.abilityInfo.name }],
        actionType: wantAgent.OperationType.START_ABILITY,
        requestCode: 7101,
        actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
      };
      const agent = await wantAgent.getWantAgent(info);
      if (!this.needed()) {
        return false;
      }
      const task = await backgroundTaskManager.startBackgroundRunning(ctx, [mode], agent);
      this.activeMode = mode;
      this.taskId = task.continuousTaskId ?? -1;
      this.notificationId = task.notificationId;
      this.lastTransferAttempt = 0;
      this.lastTransferUpdate = 0;
      this.transferUpdates = 0;
      this.reportedFile = '';
      this.suspended = false;
      this.log('started mode=' + mode + ' taskId=' + this.taskId);
      return true;
    } catch (error) {
      this.recordError('申请 ' + mode + ' 失败', error as BusinessError);
      return false;
    }
  }

  private async startLocation(ctx: common.UIAbilityContext): Promise<boolean> {
    // This method is reached only after the user explicitly selects location.
    if (!this.foreground) {
      this.noteError('定位兼容模式需在前台授权，暂回退数据传输');
      return false;
    }
    try {
      const manager = abilityAccessCtrl.createAtManager();
      const permissions: Permissions[] = ['ohos.permission.APPROXIMATELY_LOCATION', 'ohos.permission.LOCATION'];
      const result = await manager.requestPermissionsFromUser(ctx, permissions);
      if (!result.authResults.some((value: number): boolean => value === 0)) {
        this.noteError('定位权限未授予，回退数据传输');
        return false;
      }
      try {
        const backgroundResult = await manager.requestPermissionsFromUser(ctx, ['ohos.permission.LOCATION_IN_BACKGROUND']);
        if (!backgroundResult.authResults.some((value: number): boolean => value === 0)) {
          this.noteError('未授予后台定位；仅尝试定位连续任务，兼容性受限');
        }
      } catch (error) {
        this.recordError('后台定位授权受限；仅尝试定位连续任务', error as BusinessError);
      }
      if (!this.needed() || this.mode !== 'location') {
        return false;
      }
      if (!await this.startContinuous(ctx, 'location')) {
        return false;
      }
      const request: geoLocationManager.LocationRequest = {
        priority: geoLocationManager.LocationRequestPriority.LOW_POWER,
        timeInterval: 7200,
        distanceInterval: 10000,
        maxAccuracy: 1000
      };
      // The optional compatibility subscription requests real location updates;
      // coordinates are neither stored nor transmitted to the AI/MCP service.
      this.locationCallback = (_location: geoLocationManager.Location): void => {};
      geoLocationManager.on('locationChange', request, this.locationCallback);
      return true;
    } catch (error) {
      this.recordError('定位兼容模式不可用，回退数据传输', error as BusinessError);
      await this.stopContinuous();
      return false;
    }
  }

  private stopLocation(): void {
    if (this.locationCallback) {
      try {
        geoLocationManager.off('locationChange', this.locationCallback);
      } catch (error) {
        this.recordError('停止定位监听失败', error as BusinessError);
      }
      this.locationCallback = undefined;
    }
  }

  private async stopContinuous(): Promise<void> {
    this.stopLocation();
    const mustStop: boolean = this.activeMode !== undefined || this.cleanupPending;
    // Invalidate IDs first: our own stop callback must not cancel a later task.
    this.activeMode = undefined;
    this.taskId = -1;
    this.notificationId = -1;
    this.suspended = false;
    if (mustStop && this.context) {
      try {
        await backgroundTaskManager.stopBackgroundRunning(this.context);
        this.cleanupPending = false;
        this.log('stopped continuous task');
      } catch (error) {
        this.cleanupPending = true;
        this.recordError('停止连续任务失败，等待清理', error as BusinessError);
      }
    }
  }

  private async verifyContinuous(): Promise<void> {
    if (!this.context || this.activeMode === undefined || deviceInfo.sdkApiVersion < 20) {
      return;
    }
    try {
      const tasks = await backgroundTaskManager.getAllContinuousTasks(this.context, true);
      const found = tasks.find((task: backgroundTaskManager.ContinuousTaskInfo): boolean => {
        return this.taskId >= 0 ? task.continuousTaskId === this.taskId : task.notificationId === this.notificationId;
      });
      if (found) {
        this.taskId = found.continuousTaskId;
        this.suspended = found.suspendState;
      } else {
        this.activeMode = undefined;
        this.taskId = -1;
        this.notificationId = -1;
        this.suspended = false;
        this.stopLocation();
        this.noteError('前台核验：连续任务已被系统移除，正在重试');
      }
    } catch (error) {
      this.recordError('核验连续任务失败', error as BusinessError);
    }
  }

  private remainingMs(): number {
    return this.transientId < 0 ? 0 : Math.max(0, this.transientDeadline - Date.now());
  }

  private requestTransient(): void {
    if (!this.context || !this.needed() || this.transientAttempted || this.transientId >= 0) {
      return;
    }
    this.transientAttempted = true;
    try {
      const generation: number = ++this.transientGeneration;
      const result = backgroundTaskManager.requestSuspendDelay('HdcCtl 正在执行 AI / MCP 任务', (): void => {
        if (generation !== this.transientGeneration) {
          return;
        }
        this.noteError('短时后台保护即将到期；已释放，不循环续期');
        this.cancelTransient();
        this.publish();
      });
      this.transientId = result.requestId;
      this.transientDeadline = Date.now() + Math.max(0, result.actualDelayTime);
      this.log('transient requested id=' + result.requestId + ' grantedMs=' + result.actualDelayTime);
      const requestId: number = result.requestId;
      backgroundTaskManager.getRemainingDelayTime(requestId).then((remaining: number): void => {
        if (this.transientId === requestId) {
          this.transientDeadline = Date.now() + Math.max(0, remaining);
          this.publish();
        }
      }).catch((error: BusinessError): void => {
        if (this.transientId === requestId) {
          this.recordError('读取短时任务剩余时间失败', error);
          this.publish();
        }
      });
      // This timer only renders the granted deadline. It never renews protection.
      this.transientTimer = setInterval((): void => {
        if (this.remainingMs() <= 0) {
          this.cancelTransient();
        }
        this.publish();
      }, 1000);
    } catch (error) {
      this.recordError('短时后台任务不可用', error as BusinessError);
    }
  }

  private cancelTransient(): void {
    this.transientGeneration++;
    const id: number = this.transientId;
    this.transientId = -1;
    this.transientDeadline = 0;
    if (this.transientTimer >= 0) {
      clearInterval(this.transientTimer);
      this.transientTimer = -1;
    }
    if (id >= 0) {
      try {
        backgroundTaskManager.cancelSuspendDelay(id);
      } catch (error) {
        this.recordError('释放短时后台任务失败', error as BusinessError);
      }
    }
  }

  private cancelCallback = (info: backgroundTaskManager.ContinuousTaskCancelInfo): void => {
    if (this.taskId < 0 || info.id !== this.taskId) {
      return;
    }
    this.activeMode = undefined;
    this.taskId = -1;
    this.notificationId = -1;
    this.suspended = false;
    this.stopLocation();
    this.noteError('系统取消连续任务 reason=' + info.reason +
      (info.detailedReason === undefined ? '' : ' detailedReason=' + info.detailedReason) +
      (info.detailedReason === 12 ? ' 数据传输进度未更新，请回前台恢复' : ''));
    // No continuous-task retry loop after a system/user cancellation.
    this.requestTransient();
    this.publish();
  };

  private suspendCallback = (info: backgroundTaskManager.ContinuousTaskSuspendInfo): void => {
    if (this.taskId < 0 || info.continuousTaskId !== this.taskId) {
      return;
    }
    this.suspended = info.suspendState;
    this.noteError('系统暂停连续任务 reason=' + info.suspendReason);
    if (this.suspended) {
      this.requestTransient();
    }
    this.publish();
  };

  private activeCallback = (info: backgroundTaskManager.ContinuousTaskActiveInfo): void => {
    if (this.taskId < 0 || info.id !== this.taskId) {
      return;
    }
    this.suspended = false;
    this.cancelTransient();
    this.log('system activated taskId=' + info.id);
    this.publish();
  };

  private subscribe(): void {
    if (deviceInfo.sdkApiVersion >= 15) {
      try {
        backgroundTaskManager.on('continuousTaskCancel', this.cancelCallback);
        this.cancelSubscribed = true;
      } catch (error) {
        this.recordError('取消事件监听不可用', error as BusinessError);
      }
    }
    if (deviceInfo.sdkApiVersion >= 20) {
      try {
        backgroundTaskManager.on('continuousTaskSuspend', this.suspendCallback);
        this.suspendSubscribed = true;
      } catch (error) {
        this.recordError('暂停事件监听不可用', error as BusinessError);
      }
      try {
        backgroundTaskManager.on('continuousTaskActive', this.activeCallback);
        this.activeSubscribed = true;
      } catch (error) {
        this.recordError('激活事件监听不可用', error as BusinessError);
      }
    }
  }

  private unsubscribe(): void {
    if (this.cancelSubscribed) {
      try {
        backgroundTaskManager.off('continuousTaskCancel', this.cancelCallback);
      } catch (error) {
        this.recordError('释放取消监听失败', error as BusinessError);
      }
      this.cancelSubscribed = false;
    }
    if (this.suspendSubscribed) {
      try {
        backgroundTaskManager.off('continuousTaskSuspend', this.suspendCallback);
      } catch (error) {
        this.recordError('释放暂停监听失败', error as BusinessError);
      }
      this.suspendSubscribed = false;
    }
    if (this.activeSubscribed) {
      try {
        backgroundTaskManager.off('continuousTaskActive', this.activeCallback);
      } catch (error) {
        this.recordError('释放激活监听失败', error as BusinessError);
      }
      this.activeSubscribed = false;
    }
  }

  private recordError(label: string, error: BusinessError): void {
    this.noteError(label + ' [' + (error.code ?? -1) + '] ' + (error.message ?? String(error)));
  }

  private noteError(message: string): void {
    this.lastError = this.lastError.length === 0 ? message : (this.lastError + '；' + message).slice(-1600);
    this.log(message);
  }

  private log(message: string): void {
    this.events.push(new Date().toISOString() + ' ' + message);
    if (this.events.length > 24) {
      this.events.shift();
    }
    console.info('[BackgroundGuard] ' + message);
  }

  private publish(): void {
    AppStorage.setOrCreate('bgMode', this.mode);
    AppStorage.setOrCreate('bgActive', this.isRunning());
    AppStorage.setOrCreate('bgStatus', this.statusText());
    AppStorage.setOrCreate('bgError', this.lastError);
    AppStorage.setOrCreate('bgOwners', Array.from(this.owners).join(', '));
    AppStorage.setOrCreate('bgRemainingMs', this.remainingMs());
  }
}
