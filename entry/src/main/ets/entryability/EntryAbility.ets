import { UIAbility } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BusinessError } from '@kit.BasicServicesKit';

const DOMAIN: number = 0x0001;

export default class EntryAbility extends UIAbility {
  onWindowStageCreate(windowStage: window.WindowStage): void {
    hilog.info(DOMAIN, 'HdcCtl', 'onWindowStageCreate');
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
