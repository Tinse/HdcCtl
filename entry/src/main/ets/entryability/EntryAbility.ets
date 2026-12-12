import { UIAbility, ConfigurationConstant } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { BackgroundGuard } from '../runtime/BackgroundGuard';
import { ExecutionCapsule } from '../runtime/ExecutionCapsule';

const DOMAIN: number = 0x0001;

export default class EntryAbility extends UIAbility {
  onWindowStageCreate(windowStage: window.WindowStage): void {
    hilog.info(DOMAIN, 'HdcCtl', 'onWindowStageCreate');
    PersistentStorage.persistProp('appearance', 'system');
    const appearance: string = AppStorage.get<string>('appearance') || 'system';
    this.context.getApplicationContext().setColorMode(appearance === 'light' ? ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT :
      appearance === 'dark' ? ConfigurationConstant.ColorMode.COLOR_MODE_DARK : ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET);
    windowStage.getMainWindow().then((mainWindow: window.Window) => {
      mainWindow.setWindowSystemBarProperties({
        statusBarColor: '#00000000',
        navigationBarColor: '#00000000'
      }).catch((error: BusinessError) => {
        hilog.warn(DOMAIN, 'HdcCtl', 'system bar appearance: ' + error.message);
      });
    }).catch((error: BusinessError) => {
      hilog.warn(DOMAIN, 'HdcCtl', 'main window: ' + error.message);
    });
    BackgroundGuard.getInstance().init(this.context).catch((error: Error) => {
      hilog.error(DOMAIN, 'HdcCtl', 'background init: ' + error.message);
    }).then(() => windowStage.loadContent('pages/Index', (err: BusinessError) => {
      if (err.code) {
        hilog.error(DOMAIN, 'HdcCtl', 'loadContent failed: ' + err.message);
        return;
      }
      hilog.info(DOMAIN, 'HdcCtl', 'loadContent ok');
    }));
  }

  onBackground(): void {
    hilog.info(DOMAIN, 'HdcCtl', 'onBackground');
    BackgroundGuard.getInstance().onBackground();
    ExecutionCapsule.getInstance().onBackground();
  }

  onForeground(): void {
    hilog.info(DOMAIN, 'HdcCtl', 'onForeground');
    BackgroundGuard.getInstance().onForeground();
    ExecutionCapsule.getInstance().onForeground();
  }

  onDestroy(): void {
    // Tasks and MCP own their lifetime. Closing a view must not stop their work;
    // task completion and an explicit service stop release their own owners.
    hilog.info(DOMAIN, 'HdcCtl', 'view destroyed; application services retained');
  }
}
