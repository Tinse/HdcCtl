import { UIAbility, ConfigurationConstant } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BusinessError } from '@kit.BasicServicesKit';

const DOMAIN: number = 0x0001;

export default class EntryAbility extends UIAbility {
  onWindowStageCreate(windowStage: window.WindowStage): void {
    hilog.info(DOMAIN, 'HdcCtl', 'onWindowStageCreate');
    this.context.getApplicationContext().setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_DARK);
    windowStage.getMainWindow().then((mainWindow: window.Window) => {
      mainWindow.setWindowSystemBarProperties({
        statusBarColor: '#111C27',
        statusBarContentColor: '#EDF3F8',
        navigationBarColor: '#111C27',
        navigationBarContentColor: '#EDF3F8'
      }).catch((error: BusinessError) => {
        hilog.warn(DOMAIN, 'HdcCtl', 'system bar appearance: ' + error.message);
      });
    }).catch((error: BusinessError) => {
      hilog.warn(DOMAIN, 'HdcCtl', 'main window: ' + error.message);
    });
    windowStage.loadContent('pages/Index', (err: BusinessError) => {
      if (err.code) {
        hilog.error(DOMAIN, 'HdcCtl', 'loadContent failed: ' + err.message);
        return;
      }
      hilog.info(DOMAIN, 'HdcCtl', 'loadContent ok');
    });
  }

  onBackground(): void {
    hilog.info(DOMAIN, 'HdcCtl', 'onBackground');
  }

  onForeground(): void {
    hilog.info(DOMAIN, 'HdcCtl', 'onForeground');
  }
}
