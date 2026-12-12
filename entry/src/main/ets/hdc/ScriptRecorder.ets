/** Records operations issued from HdcCtl's controls, not system-wide touches. */
export class ScriptRecorder {
  private lines: string[] = [];
  private lastFinished: number = 0;
  private length: number = 0;
  count: number = 0;
  full: boolean = false;

  start(width: number, height: number, now: number): void {
    const header: string = '// HdcCtl 操作录制，屏幕 ' + width + '×' + height + '；坐标为原始像素\n';
    this.lines = [header]; this.length = header.length; this.count = 0;
    this.lastFinished = now; this.full = false;
  }

  record(method: string, argsJson: string, started: number, finished: number): boolean {
    if (this.full) { return false; }
    // Tool wait supports at most 10 seconds. Preserve long pauses by splitting.
    let gap: number = Math.max(0, Math.round(started - this.lastFinished));
    if (gap > 120000) { this.full = true; return false; }
    let code: string = '';
    while (gap > 0) {
      const part: number = Math.min(10000, gap);
      code += 'await deviceCall("wait", {ms:' + part + '});\n';
      gap -= part;
    }
    code += 'await deviceCall(' + JSON.stringify(method) + ', ' + argsJson + ');\n';
    if (this.length + code.length > 60000) { this.full = true; return false; }
    this.lines.push(code); this.length += code.length; this.count++;
    this.lastFinished = finished;
    return true;
  }

  script(): string { return this.lines.join(''); }
}
