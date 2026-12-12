import { pasteboard } from '@kit.BasicServicesKit';
import { RunService, RunRecord, RunEvent, runIsTerminal } from '../runtime/RunService';

export function runLabel(state: string): string {
  switch (state) {
    case 'queued': return '排队中';
    case 'preparing': return '准备中';
    case 'running': return '运行中';
    case 'waiting': return '等待中';
    case 'needs_attention': return '需要处理';
    case 'cancel_requested': case 'stopping': return '停止中';
    case 'succeeded': return '已完成';
    case 'failed': return '失败';
    case 'cancelled': return '已停止';
    case 'timed_out': return '超时';
    case 'interrupted': return '执行中断';
    default: return state;
  }
}

@Component
export struct RunCenter {
  service: RunService | null = null;
  onInspectDevice: () => void = (): void => {};
  @State private rows: RunRecord[] = [];
  @State private selected: string = '';
  @State private events: RunEvent[] = [];
  @State private problem: string = '';
  @State private filter: string = '';
  @State private reviewId: string = '';
  @State private reviewMessage: string = '';
  private timer: number = -1;
  private loading: boolean = false;

  aboutToAppear(): void { this.refresh(); this.timer = setInterval((): void => { this.refresh(); }, 1500); }
  aboutToDisappear(): void { if (this.timer !== -1) { clearInterval(this.timer); this.timer = -1; } }
  private async refresh(): Promise<void> {
    if (this.service === null || this.loading) { return; }
    this.loading = true;
    try {
      this.rows = await this.service.list('local', 100);
      const guard = await this.service.getReviewGuard();
      this.reviewId = guard === null ? '' : guard.runId;
      this.reviewMessage = guard === null ? '' : guard.message;
      if (this.selected) { this.events = await this.service.events(this.selected, 0, 200); }
      this.problem = '';
    } catch (error) { this.problem = (error as Error).message; }
    finally { this.loading = false; }
  }
  private visibleRows(): RunRecord[] {
    return this.rows.filter((row: RunRecord): boolean => this.filter !== 'active' || !runIsTerminal(row.state));
  }
  private async stop(id: string): Promise<void> {
    if (this.service === null) { return; }
    try { await this.service.cancel(id); await this.refresh(); }
    catch (error) { this.problem = (error as Error).message; }
  }
  private async copy(row: RunRecord): Promise<void> {
    try {
      await pasteboard.getSystemPasteboard().setData(pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, JSON.stringify(row, null, 2)));
      this.getUIContext().getPromptAction().showToast({ message: '运行记录已复制' });
    } catch (error) { this.problem = (error as Error).message; }
  }
  private async acknowledge(): Promise<void> {
    if (this.service === null || !this.reviewId) { return; }
    try { await this.service.acknowledgeReview(this.reviewId); await this.refresh(); }
    catch (error) { this.problem = (error as Error).message; }
  }
  build() {
    Column({ space: 12 }) {
      Row({ space: 8 }) {
        Text('运行中心').fontSize(24).fontWeight(FontWeight.Bold).fontColor($r('app.color.v2_text'))
        Blank()
        Button(this.filter ? '查看全部' : '只看进行中').height(48)
          .backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text'))
          .onClick((): void => { this.filter = this.filter ? '' : 'active'; })
      }.width('100%')
      Text('记录来源、状态和结果。停止仅针对所选运行。').fontSize(13).fontColor($r('app.color.v2_muted')).width('100%')
      if (this.reviewId) {
        Column({ space: 8 }) {
          Text('设备操作等待核对').fontWeight(FontWeight.Medium).fontColor($r('app.color.v2_warning')).width('100%')
          Text(this.reviewMessage).fontSize(12).fontColor($r('app.color.v2_text')).width('100%')
          Row({ space: 8 }) {
            Button('查看设备').height(48).onClick((): void => this.onInspectDevice())
            Button('已核对，允许继续').height(48).onClick((): void => { this.acknowledge(); })
          }
        }.padding(12).borderRadius(12).backgroundColor($r('app.color.v2_card')).width('100%')
      }
      if (this.problem) { Text(this.problem).fontColor($r('app.color.v2_error')).width('100%') }
      List({ space: 10 }) {
        if (this.visibleRows().length === 0) {
          ListItem() { Text('还没有运行记录').fontColor($r('app.color.v2_muted')).padding(24) }
        }
        ForEach(this.visibleRows(), (row: RunRecord) => {
          ListItem() {
            Column({ space: 8 }) {
              Row({ space: 8 }) {
                Text(row.request.title || row.request.kind).fontWeight(FontWeight.Medium).fontColor($r('app.color.v2_text')).layoutWeight(1)
                Text(runLabel(row.state)).fontSize(12).fontColor(row.result.isError ? $r('app.color.v2_error') : $r('app.color.v2_accent'))
              }.width('100%')
              Text(row.request.origin + ' · ' + new Date(row.createdAt).toLocaleString() +
                (row.request.revision ? ' · v' + row.request.revision : '')).fontSize(12).fontColor($r('app.color.v2_muted')).width('100%')
              if (row.result.effectStatus === 'unknown' || row.state === 'interrupted') {
                Text('操作结果未知，请检查设备后再决定是否重新运行').fontSize(13).fontColor($r('app.color.v2_warning')).width('100%')
              }
              Row({ space: 8 }) {
                Button(this.selected === row.id ? '收起' : '详情').height(48).backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text'))
                  .onClick((): void => { this.selected = this.selected === row.id ? '' : row.id; this.events = []; this.refresh(); })
                Button('复制记录').height(48).backgroundColor($r('app.color.v2_card')).fontColor($r('app.color.v2_text')).onClick((): void => { this.copy(row); })
                if (!runIsTerminal(row.state)) {
                  Button('停止').height(48).backgroundColor($r('app.color.v2_error')).fontColor($r('app.color.v2_surface'))
                    .enabled(row.state !== 'cancel_requested').onClick((): void => { this.stop(row.id); })
                }
              }.width('100%')
              if (this.selected === row.id) {
                Text(row.id).fontSize(11).fontColor($r('app.color.v2_muted')).copyOption(CopyOptions.InApp).width('100%')
                if (row.result.text) {
                  Text(row.result.text).fontSize(12).fontFamily('monospace').fontColor($r('app.color.v2_text')).copyOption(CopyOptions.InApp).width('100%')
                }
                ForEach(this.events, (event: RunEvent) => {
                  Text('#' + event.sequence + '  ' + event.type + '  ' + event.message).fontSize(12).fontColor($r('app.color.v2_muted')).width('100%')
                }, (event: RunEvent): string => event.runId + ':' + event.sequence)
              }
            }.padding(14).width('100%').borderRadius(16).backgroundColor($r('app.color.v2_surface'))
          }
        }, (row: RunRecord): string => row.id + ':' + row.updatedAt)
      }.layoutWeight(1).width('100%')
    }.padding(16).height('100%').width('100%').backgroundColor($r('app.color.v2_bg'))
  }
}
