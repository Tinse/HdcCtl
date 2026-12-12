/*
 * SPDX-License-Identifier: Apache-2.0
 * Adapted from shuwei-ai/swai, ThinkingCapsuleManager.ets
 * https://github.com/shuwei-ai/swai/blob/cf77620bb6912bea1041b2d3b1082121ff2431d3/entry/src/main/ets/window/ThinkingCapsuleManager.ets
 * Copyright 2026 枢维智能科技 (Shuwei Intelligence Technology)
 * Licensed under the Apache License, Version 2.0:
 * https://www.apache.org/licenses/LICENSE-2.0
 *
 * HdcCtl modifications: owner-based lifetime, bounded preparation, explicit
 * execution controls, persistent opt-out and respecting user dismissal.
 * Provided on an AS IS basis, WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND.
 */

import { common } from '@kit.AbilityKit';
import { BuilderNode, FrameNode, NodeController, PiPWindow, typeNode, UIContext } from '@kit.ArkUI';
import { preferences } from '@kit.ArkData';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x0001;
const TAG: string = 'ExecutionCapsule';
const PREPARE_TIMEOUT_MS: number = 800;

class CapsuleParams {
  text: string = '任务执行中';
  paused: boolean = false;
  onReturn: () => void = () => {};
  onContinue: () => void = () => {};
  onStop: () => void = () => {};
}

@Builder
function ExecutionCapsuleBuilder(params: CapsuleParams) {
  Column({ space: 8 }) {
    Text('HdcCtl · 执行胶囊')
      .fontSize(15)
      .fontWeight(FontWeight.Bold)
      .fontColor('#EDF3F8')
      .width('100%')
    Text(params.text)
      .fontSize(14)
      .fontColor('#C6D7E6')
      .maxLines(2)
      .textOverflow({ overflow: TextOverflow.Ellipsis })
      .width('100%')
      .layoutWeight(1)
      .id('hdcctlCapsuleTask')
    Row({ space: 8 }) {
      if (params.paused) {
        Button('继续')
          .fontSize(13)
          .fontColor('#EDF3F8')
          .backgroundColor('#247D74')
          .height(32)
          .layoutWeight(1)
          .id('hdcctlCapsuleContinue')
          .onClick(() => params.onContinue())
      }
      Button('返回应用')
        .fontSize(13)
        .fontColor('#EDF3F8')
        .backgroundColor('#26445D')
        .height(32)
        .layoutWeight(1)
        .id('hdcctlCapsuleReturn')
        .onClick(() => params.onReturn())
      Button('停止任务')
        .fontSize(13)
        .fontColor('#FFE2E2')
        .backgroundColor('#673B42')
        .height(32)
        .layoutWeight(1)
        .id('hdcctlCapsuleStop')
        .onClick(() => params.onStop())
    }
    .width('100%')
    Text('实验性兼容 · 后台运行仍受系统限制')
      .fontSize(10)
      .fontColor('#96ADBF')
      .width('100%')
  }
  .padding(12)
  .width('100%')
  .height('100%')
  .backgroundColor('#111C27')
}

class CapsuleNodeController extends NodeController {
  private node: BuilderNode<[CapsuleParams]> | null = null;
  private builder: WrappedBuilder<[CapsuleParams]> = wrapBuilder(ExecutionCapsuleBuilder);
  private params: CapsuleParams = new CapsuleParams();

  makeNode(uiContext: UIContext): FrameNode | null {
    if (this.node === null) {
      this.node = new BuilderNode<[CapsuleParams]>(uiContext);
      this.node.build(this.builder, this.params);
    }
    return this.node.getFrameNode();
  }

  update(params: CapsuleParams): void {
    this.params = params;
    if (this.node !== null) {
      this.node.update(params);
    }
  }

  dispose(): void {
    if (this.node !== null) {
      this.node.dispose();
      this.node = null;
    }
  }
}

/**
 * Experimental visible execution surface, not a background execution grant.
 * The platform currently exposes custom PiP through its video template API;
 * no video, playback state, timer, or synthetic transfer progress is reported.
 */
export class ExecutionCapsule {
  private static instance: ExecutionCapsule = new ExecutionCapsule();
  public onStop: (() => void) | null = null;

  private context: common.UIAbilityContext | null = null;
  private uiContext: UIContext | null = null;
  private settings: preferences.Preferences | null = null;
  private owners: Set<string> = new Set<string>();
  private fullScreenOwners: Set<string> = new Set<string>();
  private enabled: boolean = false;
  private background: boolean = false;
  private dismissed: boolean = false;
  private stopRequested: boolean = false;
  private stopping: boolean = false;
  private active: boolean = false;
  private starting: boolean = false;
  private taskText: string = '任务执行中';
  private pausedOwner: string = '';
  private pauseGeneration: number = 0;
  private resumeAction: (() => void) | null = null;
  private lastError: string = '';
  private tail: Promise<void> = Promise.resolve();
  private controller: PiPWindow.PiPController | null = null;
  private surface: typeNode.XComponent | null = null;
  private node: CapsuleNodeController | null = null;

  static getInstance(): ExecutionCapsule {
    return ExecutionCapsule.instance;
  }

  init(context: common.UIAbilityContext, uiContext: UIContext): void {
    this.context = context;
    this.uiContext = uiContext;
    try {
      this.settings = preferences.getPreferencesSync(context, { name: 'hdcctl' });
      const saved: preferences.ValueType = this.settings.getSync('capsuleEnabled', false);
      this.enabled = typeof saved === 'boolean' ? saved : false;
    } catch (error) {
      this.logError('读取设置', error as BusinessError);
    }
    this.syncState();
  }

  isEnabled(): boolean {
    return this.enabled;
  }

  async setEnabled(enabled: boolean): Promise<void> {
    this.enabled = enabled;
    this.dismissed = false;
    this.lastError = '';
    try {
      if (this.settings !== null) {
        this.settings.putSync('capsuleEnabled', enabled);
        this.settings.flush().catch((error: BusinessError) => this.logError('保存设置', error));
      }
    } catch (error) {
      this.logError('保存设置', error as BusinessError);
    }
    this.setAutoStart(this.wanted());
    this.syncState();
    await this.enqueue(async () => {
      if (this.wanted()) {
        await this.ensureController();
      } else {
        await this.disposeController();
      }
    });
  }

  async acquire(owner: string, showCapsule: boolean = true): Promise<void> {
    if (owner.length === 0) {
      return;
    }
    // MCP can hold a lease for hours between AI/script executions. A user
    // dismissal belongs to the current execution, not that service lifetime.
    // Reacquiring the SAME owner must still respect the user's dismissal.
    const newExecution: boolean = !this.owners.has(owner) && !owner.startsWith('mcp');
    if (this.owners.size === 0 || newExecution) {
      this.dismissed = false;
      this.stopRequested = false;
      this.lastError = '';
      this.taskText = owner === 'script' ? '脚本执行中' :
        (owner.startsWith('mcp') ? 'MCP 服务运行中' : 'AI 任务执行中');
    }
    this.owners.add(owner);
    if (!showCapsule) {
      this.fullScreenOwners.add(owner);
      this.setAutoStart(false);
      this.syncState();
      await this.enqueue(async () => { await this.stopPiP(); });
      if (this.active || this.starting) {
        throw new Error('执行胶囊未能关闭，请关闭后重试脚本');
      }
      return;
    }
    this.syncState();
    // Create while the main window is still visible. Auto-start also covers
    // switching apps with Home/recents rather than an MCP launch-app command.
    await this.enqueue(async () => {
      await this.ensureController();
      this.setAutoStart(this.wanted());
    });
  }

  async release(owner: string): Promise<void> {
    const removed: boolean = this.owners.delete(owner);
    this.fullScreenOwners.delete(owner);
    if (this.pausedOwner === owner) {
      this.pausedOwner = ''; this.resumeAction = null; this.pauseGeneration++;
      this.taskText = this.owners.size > 0 ? '其他任务执行中' : '任务执行中';
    }
    if (removed && owner === 'script' && this.pausedOwner.length === 0) {
      const remaining: string[] = Array.from(this.owners);
      this.taskText = remaining.length === 0 ? '任务执行中' :
        (remaining.every((item: string): boolean => item.startsWith('mcp')) ? 'MCP 服务运行中' : '其他任务执行中');
    }
    this.setAutoStart(this.wanted());
    this.syncState();
    await this.enqueue(async () => {
      if (this.owners.size === 0) {
        await this.disposeController();
      }
    });
  }

  /** Call BEFORE launching/switching the target app; onBackground is too late. */
  async prepareForBackground(): Promise<void> {
    if (!this.wanted() || this.background) {
      return;
    }
    await this.enqueue(async () => {
      await this.ensureController();
      this.setAutoStart(this.wanted());
      if (!this.wanted() || this.background || this.active || this.controller === null) {
        return;
      }
      this.starting = true;
      this.syncState();
      try {
        await this.controller.startPiP();
      } catch (error) {
        this.lastError = this.errorText('启动失败', error as BusinessError);
        this.logError('启动画中画', error as BusinessError);
      } finally {
        this.starting = false;
        this.syncState();
      }
    });
  }

  updateStatus(text: string): void {
    if (this.pausedOwner.length > 0) { return; }
    this.taskText = text.trim().slice(0, 120) || '任务执行中';
    this.syncState();
  }

  /** Only the current owning script may offer a resume action. */
  setDebugPause(owner: string, resume: (() => void) | null): void {
    if (resume !== null) {
      if (!this.owners.has(owner) || this.stopRequested) { return; }
      this.pauseGeneration++;
      this.pausedOwner = owner;
      this.resumeAction = resume;
      this.taskText = '脚本已暂停 · 返回应用查看变量';
    } else if (this.pausedOwner === owner) {
      this.pausedOwner = ''; this.resumeAction = null; this.pauseGeneration++;
      if (!this.stopRequested) { this.taskText = '脚本执行中'; }
    }
    this.syncState();
  }

  continueDebug(owner: string, expectedGeneration: number = -1): void {
    if (this.pausedOwner !== owner || this.resumeAction === null || !this.owners.has(owner) || this.stopRequested ||
      (expectedGeneration >= 0 && this.pauseGeneration !== expectedGeneration)) { return; }
    const resume: () => void = this.resumeAction;
    this.pausedOwner = ''; this.resumeAction = null; this.pauseGeneration++;
    this.taskText = '脚本执行中';
    try { resume(); } catch (error) {
      if (this.owners.has(owner) && !this.stopRequested && this.pausedOwner.length === 0) {
        this.pausedOwner = owner; this.resumeAction = resume; this.pauseGeneration++;
      }
      this.taskText = '继续失败，请返回应用';
      this.logError('继续脚本', error as BusinessError);
    }
    this.syncState();
  }

  onForeground(): void {
    this.background = false;
    this.setAutoStart(false);
    this.enqueue(async () => {
      // Keep the controller reusable while a task is still running.
      if (this.background) {
        return;
      }
      await this.stopPiP();
      this.setAutoStart(this.wanted());
    });
  }

  onBackground(): void {
    this.background = true;
    this.setAutoStart(this.wanted());
    this.syncState();
  }

  async shutdown(): Promise<void> {
    this.owners.clear();
    this.fullScreenOwners.clear();
    this.dismissed = true;
    this.setAutoStart(false);
    this.context = null;
    this.uiContext = null;
    this.onStop = null;
    this.pausedOwner = ''; this.resumeAction = null; this.pauseGeneration++;
    this.syncState();
    await this.enqueue(async () => this.disposeController());
  }

  private wanted(): boolean {
    return this.enabled && this.owners.size > 0 && this.fullScreenOwners.size === 0 &&
      !this.dismissed && this.context !== null;
  }

  // Native lifecycle operations are serialized. Public calls wait at most
  // 800 ms; a slow/unsupported PiP implementation must never stall automation.
  // An operation that completes late still observes current ownership/settings.
  private async enqueue(action: () => Promise<void>): Promise<void> {
    this.tail = this.tail.then(action).catch((error: BusinessError) => {
      this.lastError = this.errorText('暂不可用', error);
      this.logError('画中画操作', error);
      this.syncState();
    });
    const pending: Promise<void> = this.tail;
    await new Promise<void>((resolve) => {
      const timer: number = setTimeout(() => resolve(), PREPARE_TIMEOUT_MS);
      pending.then(() => {
        clearTimeout(timer);
        resolve();
      });
    });
  }

  private async ensureController(): Promise<void> {
    if (!this.wanted() || this.background || this.controller !== null || this.uiContext === null ||
      this.context === null) {
      return;
    }
    if (deviceInfo.sdkApiVersion < 12 || !PiPWindow.isPiPEnabled()) {
      this.lastError = '当前设备不支持画中画';
      this.syncState();
      return;
    }
    try {
      this.node = new CapsuleNodeController();
      this.updateNode();
      const xController: XComponentController = new XComponentController();
      this.surface = typeNode.createNode(this.uiContext, 'XComponent', {
        type: XComponentType.SURFACE,
        controller: xController
      });
      const config: PiPWindow.PiPConfiguration = {
        context: this.context,
        componentController: xController,
        templateType: PiPWindow.PiPTemplateType.VIDEO_LIVE,
        contentWidth: 480,
        contentHeight: 300,
        controlGroups: [],
        customUIController: this.node
      };
      this.controller = await PiPWindow.create(config, this.surface);
      this.controller.on('stateChange', (state: PiPWindow.PiPState, reason: string) => {
        this.onStateChange(state, reason);
      });
      if (!this.wanted()) {
        await this.disposeController();
        return;
      }
      this.lastError = '';
      this.setAutoStart(true);
      this.syncState();
    } catch (error) {
      this.lastError = this.errorText('创建失败', error as BusinessError);
      this.logError('创建画中画', error as BusinessError);
      await this.disposeController();
    }
  }

  private onStateChange(state: PiPWindow.PiPState, reason: string): void {
    if (state === PiPWindow.PiPState.ABOUT_TO_START) {
      this.starting = true;
    } else if (state === PiPWindow.PiPState.STARTED) {
      this.starting = false;
      this.active = true;
      this.lastError = '';
    } else if (state === PiPWindow.PiPState.STOPPED) {
      // Old OS versions only supply "0". Conservatively respect a background
      // dismissal there too; an intentional app stop has stopping=true.
      if (reason === 'panelActionDelete' || reason === 'dragDelete' ||
        (reason === '0' && this.background && !this.stopping)) {
        this.dismissed = true;
        this.setAutoStart(false);
      }
      this.starting = false;
      this.active = false;
    } else if (state === PiPWindow.PiPState.ERROR) {
      this.starting = false;
      this.active = false;
      this.lastError = '画中画已中断（' + reason + '）';
    }
    this.syncState();
  }

  private setAutoStart(enabled: boolean): void {
    if (this.controller !== null) {
      try {
        this.controller.setAutoStartEnabled(enabled);
      } catch (error) {
        this.lastError = this.errorText('自动显示设置失败', error as BusinessError);
        this.logError('自动显示', error as BusinessError);
      }
    }
  }

  private async stopPiP(): Promise<void> {
    if (this.controller === null || (!this.active && !this.starting)) {
      return;
    }
    this.stopping = true;
    try {
      await this.controller.stopPiP();
      this.active = false;
      this.starting = false;
    } catch (error) {
      this.lastError = this.errorText('关闭失败', error as BusinessError);
      this.logError('关闭画中画', error as BusinessError);
    } finally {
      this.stopping = false;
      this.syncState();
    }
  }

  private async disposeController(): Promise<void> {
    this.setAutoStart(false);
    await this.stopPiP();
    // Keep observing a window whose close request failed. Reporting it as
    // closed and freeing its UI here would hide the real native state.
    if (this.active || this.starting) {
      return;
    }
    if (this.controller !== null) {
      try { this.controller.off('stateChange'); } catch (_) {}
      this.controller = null;
    }
    if (this.node !== null) {
      this.node.dispose();
      this.node = null;
    }
    if (this.surface !== null) {
      this.surface.dispose();
      this.surface = null;
    }
    this.active = false;
    this.starting = false;
    this.syncState();
  }

  private requestStop(): void {
    if (this.stopRequested || this.onStop === null) {
      return;
    }
    this.stopRequested = true;
    this.pausedOwner = ''; this.resumeAction = null; this.pauseGeneration++;
    this.dismissed = true;
    this.taskText = '正在停止任务';
    this.setAutoStart(false);
    try {
      this.onStop();
    } catch (error) {
      this.logError('停止任务', error as BusinessError);
    }
    this.syncState();
    this.enqueue(async () => this.stopPiP());
  }

  private returnToApp(): void {
    if (this.context === null) {
      return;
    }
    try {
      this.context.startAbility({
        bundleName: this.context.abilityInfo.bundleName,
        abilityName: this.context.abilityInfo.name
      }).catch((error: BusinessError) => this.returnFailed(error));
    } catch (error) {
      this.returnFailed(error as BusinessError);
    }
  }

  private returnFailed(error: BusinessError): void {
    // The system restore/full-screen control is still available if a device
    // rejects a background startAbility request from the custom button.
    this.taskText = '请点画中画全屏按钮返回应用';
    this.logError('返回应用', error);
    this.syncState();
  }

  private updateNode(): void {
    if (this.node === null) {
      return;
    }
    const params: CapsuleParams = new CapsuleParams();
    const pausedOwner: string = this.pausedOwner;
    const generation: number = this.pauseGeneration;
    params.text = this.taskText;
    params.paused = this.pausedOwner.length > 0 && this.resumeAction !== null && this.owners.has(this.pausedOwner) && !this.stopRequested;
    params.onReturn = () => this.returnToApp();
    params.onContinue = () => this.continueDebug(pausedOwner, generation);
    params.onStop = () => this.requestStop();
    try {
      this.node.update(params);
    } catch (error) {
      // Rendering failures must not abort the script or AI tool that is
      // publishing its current status.
      this.logError('更新胶囊内容', error as BusinessError);
    }
  }

  private syncState(): void {
    let status: string = '未执行任务';
    if (this.active && (!this.enabled || this.owners.size === 0)) {
      status = this.lastError.length > 0 ? this.lastError : '正在关闭胶囊';
    } else if (!this.enabled) {
      status = '已关闭';
    } else if (this.owners.size > 0) {
      if (this.stopRequested) {
        status = '正在停止任务';
      } else if (this.dismissed) {
        status = '本次任务已关闭胶囊';
      } else if (this.lastError.length > 0) {
        status = this.lastError;
      } else if (this.active) {
        status = '胶囊已显示';
      } else if (this.starting) {
        status = '正在显示胶囊';
      } else if (this.controller !== null) {
        status = this.background ? '后台待显示（受系统限制）' : '已就绪，切换应用时显示';
      } else {
        status = this.background ? '请返回应用准备胶囊' : '正在准备胶囊';
      }
    }
    AppStorage.setOrCreate('capsuleEnabled', this.enabled);
    AppStorage.setOrCreate('capsuleActive', this.active);
    AppStorage.setOrCreate('capsuleStatus', status);
    this.updateNode();
  }

  private errorText(prefix: string, error: BusinessError): string {
    return prefix + '（' + (error.code || '未知错误') + '）';
  }

  private logError(operation: string, error: BusinessError): void {
    hilog.warn(DOMAIN, TAG, '%{public}s: %{public}s', operation,
      String(error.code || '') + ' ' + String(error.message || error));
  }
}
