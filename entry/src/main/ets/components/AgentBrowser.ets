import { common } from '@kit.AbilityKit';
import { picker } from '@kit.CoreFileKit';
import { webview } from '@kit.ArkWeb';
import { AgentBrowserService, externalBrowserUrl as browserUrl } from '../agent/AgentBrowserService';

/** Independent ArkWeb browser. No Agent/terminal/native execution proxy. */
@Component
export struct AgentBrowser {
  @Prop @Watch('launchChanged') launchUrl: string = '';
  onReturnToAgent: () => void = () => {};
  @State private address: string = '';
  @State private title: string = '浏览器';
  @State private loading: boolean = false;
  @State private progress: number = 0;
  @State private hasPage: boolean = false;
  @State private backAvailable: boolean = false;
  @State private forwardAvailable: boolean = false;
  @State private pageError: string = '';
  @State private notice: string = '';
  private addressController: TextInputController = new TextInputController();
  private addressEditing: boolean = false;
  private controller: webview.WebviewController = new webview.WebviewController();
  private browserService: AgentBrowserService = AgentBrowserService.getInstance();
  private attached: boolean = false;
  private currentUrl: string = '';
  private pendingUrl: string = '';
  private epoch: number = 0;
  private fileResult: FileSelectorResult | null = null;

  aboutToAppear(): void {
    this.launchChanged();
  }

  aboutToDisappear(): void {
    this.browserService.detach(this.controller);
    this.attached = false;
    this.epoch++;
    this.cancelFileSelection();
  }

  private launchChanged(): void {
    if (this.launchUrl.trim().length > 0) { this.navigate(this.launchUrl); }
  }

  private navigate(raw: string): void {
    let candidate: string = raw.trim();
    if (candidate.length === 0) { return; }
    if (!/^[a-z][a-z0-9+.-]*:/i.test(candidate)) { candidate = 'https://' + candidate; }
    const target: string = browserUrl(candidate);
    if (target.length === 0) {
      this.notice = '请输入普通 HTTP/HTTPS 网址；本机运行服务请从 Agent 入口打开。';
      return;
    }
    this.notice = '';
    try { this.addressController.stopEditing(); } catch (_) {}
    this.pageError = '';
    this.address = target;
    this.currentUrl = target;
    this.pendingUrl = target;
    this.hasPage = true;
    this.loading = true;
    this.progress = 0;
    if (!this.attached) { return; }
    this.cancelFileSelection();
    this.epoch++;
    try {
      this.browserService.navigationStarted(target);
      this.controller.loadUrl(target);
      this.pendingUrl = '';
    } catch (_) {
      this.loading = false;
      this.pageError = '网页暂时无法打开，请重试。';
      this.browserService.navigationFailed(this.pageError);
    }
  }

  private refresh(): void {
    if (!this.attached || !this.hasPage) { return; }
    this.pageError = '';
    this.loading = true;
    try { this.browserService.navigationStarted(this.currentUrl); this.controller.refresh(); }
    catch (_) { this.navigate(this.currentUrl); }
  }

  private history(forward: boolean): void {
    if (!this.attached) { return; }
    try {
      this.browserService.navigationStarted(this.currentUrl);
      if (forward) { this.controller.forward(); }
      else { this.controller.backward(); }
    } catch (_) { this.notice = '暂时无法切换浏览记录。'; }
  }

  private syncHistory(): void {
    try {
      this.backAvailable = this.controller.accessBackward();
      this.forwardAvailable = this.controller.accessForward();
    } catch (_) {
      this.backAvailable = false;
      this.forwardAvailable = false;
    }
  }

  private selectFiles(event: OnShowFileSelectorEvent): boolean {
    if (this.fileResult !== null || !this.attached) {
      event.result.handleFileList([]);
      return true;
    }
    try {
      if (browserUrl(this.controller.getUrl()).length === 0) {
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
      const selectionEpoch: number = this.epoch;
      const context: common.UIAbilityContext = getContext(this) as common.UIAbilityContext;
      const documentPicker: picker.DocumentViewPicker = new picker.DocumentViewPicker(context);
      const options: picker.DocumentSelectOptions = {
        maxSelectNumber: mode === FileSelectorMode.FileOpenMultipleMode ? 20 : 1
      };
      documentPicker.select(options).then((files: string[]) => {
        this.finishFileSelection(event.result, selectionEpoch === this.epoch && this.attached ? files : []);
      }).catch(() => {
        this.finishFileSelection(event.result, []);
        this.notice = '未选择文件，或文件选择器暂不可用。';
      });
    } catch (_) {
      if (this.fileResult === event.result) { this.finishFileSelection(event.result, []); }
      else { try { event.result.handleFileList([]); } catch (_) {} }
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

  build() {
    Column({ space: 0 }) {
      Row({ space: 8 }) {
        Text(this.title).fontSize(18).fontWeight(FontWeight.Bold).fontColor('#EDF3F8')
          .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis }).layoutWeight(1)
        Button('返回 Agent').id('browser-return-agent').height(34).fontSize(12)
          .backgroundColor('#202E3D').fontColor('#72DCC6').onClick(() => this.onReturnToAgent())
      }.width('100%').padding({ left: 16, right: 16, top: 12, bottom: 8 })
      Row({ space: 8 }) {
        TextInput({ text: this.address, placeholder: '输入网址，例如 https://example.com', controller: this.addressController })
          .id('browser-address').height(42).layoutWeight(1).fontSize(13)
          .fontColor('#EDF3F8').placeholderColor('#98AABD').backgroundColor('#202E3D')
          .type(InputType.Normal).enterKeyType(EnterKeyType.Go)
          .onFocus(() => { this.addressEditing = true; }).onBlur(() => { this.addressEditing = false; })
          .onChange((value: string) => { this.address = value; })
          .onSubmit(() => this.navigate(this.address))
        Button('前往').id('browser-go').height(42).fontSize(13).backgroundColor('#247D74')
          .onClick(() => this.navigate(this.address))
      }.width('100%').padding({ left: 16, right: 16, bottom: 8 })
      Row({ space: 8 }) {
        Button('后退').id('browser-back').height(32).fontSize(12).backgroundColor('#202E3D')
          .enabled(this.backAvailable).onClick(() => this.history(false))
        Button('前进').id('browser-forward').height(32).fontSize(12).backgroundColor('#202E3D')
          .enabled(this.forwardAvailable).onClick(() => this.history(true))
        Button(this.loading ? '停止加载' : '刷新').id('browser-refresh').height(32).fontSize(12)
          .backgroundColor('#202E3D').enabled(this.hasPage).onClick(() => {
            if (this.loading) {
              try { this.controller.stop(); } catch (_) {}
              this.loading = false;
              this.browserService.navigationFailed('网页加载已由用户停止，请刷新后重新观察。');
            } else { this.refresh(); }
          })
        Blank()
      }.width('100%').padding({ left: 16, right: 16, bottom: 8 })
      if (this.notice.length > 0) {
        Text(this.notice).id('browser-notice').fontSize(12).fontColor('#EAC58A').width('100%')
          .padding({ left: 16, right: 16, bottom: 8 })
      }
      if (this.loading) {
        Progress({ value: this.progress, total: 100, type: ProgressType.Linear })
          .color('#72DCC6').height(2).width('100%')
      }
      Stack({ alignContent: Alignment.Center }) {
        Web({ src: 'about:blank', controller: this.controller })
          .id('browser-webview').width('100%').height('100%')
          .javaScriptAccess(true).domStorageAccess(true).databaseAccess(true)
          .fileAccess(false).mixedMode(MixedMode.None)
          .metaViewport(true).overviewModeAccess(true).zoomAccess(true)
          .keyboardAvoidMode(WebKeyboardAvoidMode.RESIZE_CONTENT)
          .multiWindowAccess(true).allowWindowOpenMethod(true)
          .onControllerAttached(() => {
            this.attached = true;
            this.browserService.attach(this.controller, (target: string) => this.navigate(target));
            if (this.pendingUrl.length > 0) { this.navigate(this.pendingUrl); }
          })
          .onLoadIntercept((event: OnLoadInterceptEvent): boolean => {
            if (!event.data.isMainFrame()) { return false; }
            const target: string = event.data.getRequestUrl();
            if (target === 'about:blank' && !this.hasPage) { return false; }
            if (browserUrl(target).length > 0) { return false; }
            this.notice = '该地址无法在普通浏览器中打开。';
            this.browserService.navigationFailed(this.notice);
            return true;
          })
          .onInterceptRequest((event: OnInterceptRequestEvent) => {
            // Block direct loopback subrequests too; the runtime must still
            // authenticate every request and validate Origin on its own side.
            const target: string = event.request.getRequestUrl();
            if (/^https?:/i.test(target) && browserUrl(target).length === 0) {
              const response: WebResourceResponse = new WebResourceResponse();
              response.setResponseCode(403);
              response.setReasonMessage('Forbidden');
              response.setResponseMimeType('text/plain');
              response.setResponseEncoding('utf-8');
              response.setResponseData('Local service access is not available in this browser.');
              return response;
            }
            return null;
          })
          .onWindowNew((event: OnWindowNewEvent) => {
            try { event.handler.setWebController(null); } catch (_) {}
            if (browserUrl(event.targetUrl).length > 0) { this.navigate(event.targetUrl); }
            else { this.notice = '请在当前页面打开此链接。'; }
          })
          .onPageBegin((event: OnPageBeginEvent) => {
            if (browserUrl(event.url).length === 0) { return; }
            this.epoch++;
            this.browserService.navigationStarted(event.url);
            this.cancelFileSelection();
            if (!this.addressEditing) { this.address = event.url; }
            this.currentUrl = event.url;
            this.loading = true;
            this.pageError = '';
          })
          .onPageEnd((event: OnPageEndEvent) => {
            if (browserUrl(event.url).length === 0) { return; }
            if (!this.addressEditing) { this.address = event.url; }
            this.currentUrl = event.url;
            this.loading = false;
            this.syncHistory();
            if (this.pageError.length === 0) { this.browserService.navigationFinished(event.url); }
          })
          .onTitleReceive((event: OnTitleReceiveEvent) => {
            this.title = event.title.trim().slice(0, 120) || '浏览器';
          })
          .onProgressChange((event: OnProgressChangeEvent) => { this.progress = event.newProgress; })
          .onShowFileSelector((event: OnShowFileSelectorEvent): boolean => this.selectFiles(event))
          .onErrorReceive((event: OnErrorReceiveEvent) => {
            if (event.request.isMainFrame() && event.error.getErrorCode() !== -3) {
              this.loading = false;
              this.pageError = '网页加载失败（' + event.error.getErrorCode() + '）。';
              this.browserService.navigationFailed(this.pageError);
            }
          })
          .onRenderExited(() => {
            this.loading = false;
            this.pageError = '浏览器界面已被系统回收，请刷新恢复。';
            this.browserService.navigationFailed(this.pageError);
          })
          .onSslErrorEventReceive((event: OnSslErrorEventReceiveEvent) => {
            event.handler.handleCancel();
            this.notice = '证书校验失败，相关连接已取消。';
          })
          .onConsole((): boolean => true)
        if (!this.hasPage) {
          Column({ space: 10 }) {
            Text('浏览工作所需的网页').fontSize(22).fontColor('#EDF3F8').fontWeight(FontWeight.Bold)
            Text('输入网址开始浏览。这里与 Agent 界面相互独立。')
              .fontSize(13).fontColor('#98AABD').textAlign(TextAlign.Center)
          }.padding(24).width('100%').height('100%').justifyContent(FlexAlign.Center).backgroundColor('#111C27')
        } else if (this.pageError.length > 0) {
          Column({ space: 14 }) {
            Text(this.pageError).id('browser-error').fontSize(14).fontColor('#EDF3F8').textAlign(TextAlign.Center)
            Button('重新加载').id('browser-retry').height(40).backgroundColor('#247D74')
              .onClick(() => this.navigate(this.currentUrl))
          }.padding(24).margin(20).borderRadius(16).backgroundColor('#F2111C27')
        }
      }.layoutWeight(1).width('100%')
    }.width('100%').height('100%').backgroundColor('#111C27')
  }
}
