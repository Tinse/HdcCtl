import { common } from '@kit.AbilityKit';
import { url } from '@kit.ArkTS';
import { picker } from '@kit.CoreFileKit';
import { webview } from '@kit.ArkWeb';

/** Only the host-provided loopback runtime may occupy the privileged Agent view. */
function runtimeOrigin(value: string): string {
  try {
    const parsed: url.URL = new url.URL(value);
    if ((parsed.protocol !== 'http:' && parsed.protocol !== 'https:') ||
      (parsed.hostname !== '127.0.0.1' && parsed.hostname !== 'localhost' && parsed.hostname !== '[::1]') ||
      parsed.username.length > 0 || parsed.password.length > 0 || parsed.port.length === 0) {
      return '';
    }
    const port: number = Number(parsed.port);
    return port > 0 && port <= 65535 ? parsed.origin : '';
  } catch (_) {
    return '';
  }
}

function webUrl(value: string): boolean {
  try {
    const parsed: url.URL = new url.URL(value);
    return (parsed.protocol === 'https:' || parsed.protocol === 'http:') &&
      parsed.username.length === 0 && parsed.password.length === 0;
  } catch (_) {
    return false;
  }
}

/**
 * Hosts the actual DSH frontend. It owns only rendering and user-selected file
 * uploads; session history, tools and execution belong to the real runtime.
 * launchUrl is a credential: never render it, copy it, or log page URLs/errors.
 */
@Component
export struct AgentWorkspace {
  @Prop @Watch('runtimeChanged') launchUrl: string = '';
  @Prop @Watch('runtimeChanged') runtimeState: string = 'idle';
  @Prop runtimeError: string = '';
  @Prop restartRequired: boolean = false;
  @Prop workspacePath: string = '';
  onStart: () => void = () => {};
  onStop: () => void = () => {};
  onCancelTasks: () => void = () => {};
  onRestart: () => void = () => {};
  onOpenSettings: () => void = () => {};
  onOpenBrowser: (target: string) => void = (_target: string) => {};

  @State private trustedOrigin: string = '';
  @State private loading: boolean = false;
  @State private pageError: string = '';
  @State private notice: string = '';
  private controller: webview.WebviewController = new webview.WebviewController();
  private attached: boolean = false;
  private lastLaunch: string = '';
  private loadFailed: boolean = false;
  private loadTimer: number = -1;
  private generation: number = 0;
  private fileResult: FileSelectorResult | null = null;

  aboutToAppear(): void {
    this.runtimeChanged();
  }

  aboutToDisappear(): void {
    this.attached = false;
    this.generation++;
    this.clearLoadTimer();
    this.cancelFileSelection();
    // A tab/view disappearing does not stop the runtime or cancel its tasks.
  }

  private runtimeChanged(): void {
    this.trustedOrigin = runtimeOrigin(this.launchUrl);
    if (this.runtimeState !== 'running') {
      this.generation++;
      this.clearLoadTimer();
      this.cancelFileSelection();
      this.loading = false;
      this.lastLaunch = '';
      return;
    }
    if (this.trustedOrigin.length === 0) {
      this.clearLoadTimer();
      this.pageError = '运行地址无效，请重新启动 Agent。';
      this.loading = false;
      return;
    }
    if (this.attached && this.lastLaunch !== this.launchUrl) {
      this.loadRuntime();
    }
  }

  private isTrusted(target: string): boolean {
    return this.trustedOrigin.length > 0 && runtimeOrigin(target) === this.trustedOrigin;
  }

  private loadRuntime(): void {
    if (!this.attached || this.runtimeState !== 'running' || this.trustedOrigin.length === 0) {
      return;
    }
    this.generation++;
    this.cancelFileSelection();
    this.pageError = '';
    this.loadFailed = false;
    this.notice = '';
    this.loading = true;
    this.lastLaunch = this.launchUrl;
    this.clearLoadTimer();
    this.loadTimer = setTimeout(() => {
      this.loadTimer = -1;
      if (this.loading) {
        this.loading = false;
        this.pageError = '界面加载超时。可以刷新重连，已提交的任务不会重新发送。';
      }
    }, 20000);
    try {
      this.controller.loadUrl(this.launchUrl);
    } catch (_) {
      this.failPage('暂时无法加载 Agent 界面，请刷新重试。');
    }
  }

  private clearLoadTimer(): void {
    if (this.loadTimer !== -1) {
      clearTimeout(this.loadTimer);
      this.loadTimer = -1;
    }
  }

  private failPage(message: string): void {
    this.clearLoadTimer();
    this.loading = false;
    this.loadFailed = true;
    this.pageError = message;
  }

  private openExternal(target: string): void {
    if (webUrl(target) && !this.isTrusted(target)) {
      this.onOpenBrowser(target);
    } else {
      this.notice = '此链接无法在外部浏览器中打开。';
    }
  }

  private selectFiles(event: OnShowFileSelectorEvent): boolean {
    if (this.fileResult !== null || !this.attached || this.runtimeState !== 'running') {
      event.result.handleFileList([]);
      return true;
    }
    try {
      if (!this.isTrusted(this.controller.getUrl())) {
        event.result.handleFileList([]);
        return true;
      }
      const mode: FileSelectorMode = event.fileSelector.getMode();
      if (mode !== FileSelectorMode.FileOpenMode && mode !== FileSelectorMode.FileOpenMultipleMode) {
        event.result.handleFileList([]);
        this.notice = '当前支持选择文件；文件夹上传请先打包为文件。';
        return true;
      }
      this.fileResult = event.result;
      const epoch: number = this.generation;
      const context: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
      const documentPicker: picker.DocumentViewPicker = new picker.DocumentViewPicker(context);
      const options: picker.DocumentSelectOptions = {
        maxSelectNumber: mode === FileSelectorMode.FileOpenMultipleMode ? 20 : 1
      };
      documentPicker.select(options).then((files: string[]) => {
        let valid: boolean = epoch === this.generation && this.attached && this.runtimeState === 'running';
        try { valid = valid && this.isTrusted(this.controller.getUrl()); } catch (_) { valid = false; }
        this.finishFileSelection(event.result, valid ? files : []);
      }).catch(() => {
        this.finishFileSelection(event.result, []);
        this.notice = '未选择文件，或文件选择器暂不可用。';
      });
    } catch (_) {
      if (this.fileResult === event.result) {
        this.finishFileSelection(event.result, []);
      } else {
        try { event.result.handleFileList([]); } catch (_) {}
      }
      this.notice = '暂时无法打开文件选择器。';
    }
    return true;
  }

  private finishFileSelection(result: FileSelectorResult, files: string[]): void {
    if (this.fileResult !== result) { return; }
    this.fileResult = null;
    try { result.handleFileList(files); } catch (_) {}
  }

  private cancelFileSelection(): void {
    if (this.fileResult !== null) { this.finishFileSelection(this.fileResult, []); }
  }

  private stateLabel(): string {
    if (this.runtimeState === 'running') { return '已连接'; }
    if (this.runtimeState === 'preparing') { return '正在准备'; }
    if (this.runtimeState === 'starting') { return '正在启动'; }
    if (this.runtimeState === 'error') { return '启动失败'; }
    if (this.runtimeState === 'unsupported') { return '设备暂不支持'; }
    return '尚未启动';
  }

  private safeRuntimeError(): string {
    let message: string = this.runtimeError;
    if (this.launchUrl.length > 0) { message = message.split(this.launchUrl).join('[本地运行地址]'); }
    return message.replace(/https?:\/\/(?:127\.0\.0\.1|localhost|\[::1\])(?::\d+)?[^\s"'<>]*/gi,
      '[本地运行地址]').replace(/([?&](?:token|access_token|auth|key)=)[^&#\s]*/gi, '$1[隐藏]').slice(0, 500);
  }

  build() {
    Column({ space: 0 }) {
      Row({ space: 8 }) {
        Column({ space: 2 }) {
          Text('Agent').fontSize(22).fontWeight(FontWeight.Bold).fontColor('#EDF3F8')
          Text(this.stateLabel()).id('agent-runtime-status').fontSize(11).fontColor('#72DCC6')
        }.alignItems(HorizontalAlign.Start)
        Blank()
        if (this.runtimeState === 'running') {
          Button('停止任务').id('agent-cancel-tasks').height(34).fontSize(12).backgroundColor('#402A33')
            .fontColor('#F3A998').onClick(() => this.onCancelTasks())
          Button('更多').id('agent-more').height(34).fontSize(12).backgroundColor('#202E3D')
            .fontColor('#EDF3F8').bindMenu([
              { value: '刷新界面', action: () => this.loadRuntime() },
              { value: '关闭引擎', action: () => this.onStop() }
            ])
        }
        Button('设置').id('agent-settings').height(34).fontSize(12).backgroundColor('#202E3D')
          .fontColor('#72DCC6').onClick(() => this.onOpenSettings())
      }.width('100%').padding({ left: 16, right: 16, top: 12, bottom: 10 })

      if (this.notice.length > 0) {
        Text(this.notice).id('agent-notice').fontSize(12).fontColor('#EAC58A').width('100%')
          .padding({ left: 16, right: 16, bottom: 8 })
      }

      if (this.runtimeState === 'running' && this.trustedOrigin.length > 0) {
        Stack({ alignContent: Alignment.Center }) {
          Web({ src: 'about:blank', controller: this.controller })
            .id('agent-webview').width('100%').height('100%')
            .javaScriptAccess(true).domStorageAccess(true).databaseAccess(true)
            .fileAccess(false).mixedMode(MixedMode.None)
            .metaViewport(true).overviewModeAccess(true).zoomAccess(true)
            .keyboardAvoidMode(WebKeyboardAvoidMode.RESIZE_CONTENT)
            .multiWindowAccess(true).allowWindowOpenMethod(true)
            .onControllerAttached(() => { this.attached = true; this.loadRuntime(); })
            .onDisAppear(() => { this.attached = false; this.clearLoadTimer(); this.cancelFileSelection(); })
            .onLoadIntercept((event: OnLoadInterceptEvent): boolean => {
              if (!event.data.isMainFrame()) { return false; }
              const target: string = event.data.getRequestUrl();
              if (target === 'about:blank' && this.lastLaunch.length === 0) { return false; }
              if (this.isTrusted(target)) { return false; }
              if (target !== 'about:blank') { this.openExternal(target); }
              return true;
            })
            .onWindowNew((event: OnWindowNewEvent) => {
              try { event.handler.setWebController(null); } catch (_) {}
              if (this.isTrusted(event.targetUrl)) {
                try { this.controller.loadUrl(event.targetUrl); } catch (_) {}
              } else if (event.targetUrl !== 'about:blank') {
                this.openExternal(event.targetUrl);
              }
            })
            .onPageBegin((event: OnPageBeginEvent) => {
              if (this.isTrusted(event.url)) {
                this.generation++;
                this.cancelFileSelection();
                this.loadFailed = false;
                this.pageError = '';
                this.loading = true;
              }
            })
            .onPageEnd((event: OnPageEndEvent) => {
              if (!this.isTrusted(event.url)) { return; }
              this.clearLoadTimer();
              this.loading = false;
              if (this.loadFailed) { return; }
              this.pageError = '';
              // Static viewport adaptation only. No native execution proxy or
              // fabricated session state is injected into the real frontend.
              this.controller.runJavaScript("(() => { let v = document.querySelector('meta[name=viewport]'); " +
                "if (!v) { v = document.createElement('meta'); v.name = 'viewport'; document.head.appendChild(v); } " +
                "v.content = 'width=device-width, initial-scale=1, viewport-fit=cover'; })();").catch(() => {});
            })
            .onShowFileSelector((event: OnShowFileSelectorEvent): boolean => this.selectFiles(event))
            .onErrorReceive((event: OnErrorReceiveEvent) => {
              if (event.request.isMainFrame() && event.error.getErrorCode() !== -3) {
                this.failPage('界面连接失败（' + event.error.getErrorCode() + '），请刷新重试。');
              }
            })
            .onHttpErrorReceive((event: OnHttpErrorReceiveEvent) => {
              if (event.request.isMainFrame()) {
                this.failPage('Agent 服务返回错误（HTTP ' + event.response.getResponseCode() + '）。');
              }
            })
            .onRenderExited(() => this.failPage('界面已被系统回收。刷新可重新连接，任务状态以引擎为准。'))
            .onSslErrorEventReceive((event: OnSslErrorEventReceiveEvent) => {
              event.handler.handleCancel();
              this.notice = '证书校验失败，相关连接已取消。';
            })
            .onConsole((): boolean => true)

          if (this.pageError.length > 0) {
            Column({ space: 14 }) {
              Text(this.pageError).id('agent-page-error').fontSize(14).fontColor('#EDF3F8').textAlign(TextAlign.Center)
              Button('重新连接').id('agent-reconnect').height(40).fontSize(14).backgroundColor('#247D74')
                .onClick(() => this.loadRuntime())
            }.padding(24).margin(20).borderRadius(16).backgroundColor('#F2111C27')
          } else if (this.loading) {
            Row({ space: 10 }) {
              LoadingProgress().width(22).height(22).color('#72DCC6')
              Text('正在连接工作区…').fontSize(13).fontColor('#EDF3F8')
            }.padding(16).borderRadius(12).backgroundColor('#F2111C27')
          }
        }.layoutWeight(1).width('100%')
      } else {
        Column({ space: 16 }) {
          Blank()
          Text(this.runtimeState === 'error' || this.runtimeState === 'unsupported' ? this.stateLabel() : '手机 Agent')
            .fontSize(26).fontWeight(FontWeight.Bold).fontColor('#EDF3F8')
          Text(this.runtimeState === 'preparing' ? '正在准备本机运行环境…' :
            (this.runtimeState === 'starting' ? '正在启动工作区服务…' :
              '在本机工作区中对话、使用工具并管理任务。'))
            .fontSize(14).fontColor('#98AABD').textAlign(TextAlign.Center)
          if (this.runtimeError.length > 0) {
            Text(this.safeRuntimeError()).id('agent-runtime-error').fontSize(13).fontColor('#F3A998')
              .textAlign(TextAlign.Center).maxLines(8)
          }
          if (this.runtimeState === 'running' && this.trustedOrigin.length === 0) {
            Text('运行地址无效，请停止后重新启动。').fontSize(13).fontColor('#F3A998')
            Button('停止引擎').height(42).backgroundColor('#402A33').onClick(() => this.onStop())
          } else if (this.runtimeState === 'preparing' || this.runtimeState === 'starting') {
            LoadingProgress().width(36).height(36).color('#72DCC6')
          } else if (this.restartRequired) {
            Button('重启应用').id('agent-restart-app').height(44).fontSize(15).backgroundColor('#247D74')
              .onClick(() => this.onRestart())
          } else {
            Button(this.runtimeState === 'error' ? '重试启动' : '启动 Agent').id('agent-start')
              .height(44).fontSize(15).backgroundColor('#247D74')
              .enabled(this.runtimeState !== 'unsupported').onClick(() => this.onStart())
          }
          if (this.workspacePath.length > 0) {
            Text('本机工作区已配置').fontSize(12).fontColor('#98AABD')
          }
          Blank()
        }.padding(24).layoutWeight(1).width('100%')
      }
    }.width('100%').height('100%').backgroundColor('#111C27')
  }
}
