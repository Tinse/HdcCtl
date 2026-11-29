/**
 * 步骤脚本执行器（屏幕页/脚本页与 MCP 服务共用）。
 * 每行一条指令：tap/click x y | long x y | double x y | swipe x1 y1 x2 y2 [速度] | back | home | delay ms |
 *               text x y "文本" | start bundle ability | kill bundle | screen | shell 命令
 */
import { Device } from './Device';

export class ScriptResult {
  line: string = '';
  ok: boolean = true;
  error: string = '';
}

export function sleepMs(ms: number): Promise<void> {
  return new Promise<void>((resolve: () => void) => {
    setTimeout(resolve, ms);
  });
}

export function parseNums(s: string, count: number): number[] {
  const parts: string[] = s.trim().split(/\s+/);
  const out: number[] = [];
  for (let i: number = 0; i < count; i++) {
    const v: number = i < parts.length ? parseInt(parts[i]) : NaN;
    out.push(isNaN(v) ? 0 : v);
  }
  return out;
}

/** 执行一行；screenCb 用于 `screen` 指令（页面刷新预览），传 null 则忽略 */
export async function execScriptLine(dev: Device, line: string, screenCb: (() => Promise<void>) | null): Promise<void> {
  const sp: number = line.indexOf(' ');
  const cmd: string = (sp < 0 ? line : line.substring(0, sp)).toLowerCase();
  const rest: string = sp < 0 ? '' : line.substring(sp + 1).trim();
  const nums: number[] = parseNums(rest, 6);
  if (cmd === 'tap' || cmd === 'click') {
    await dev.click(nums[0], nums[1]);
    return;
  }
  if (cmd === 'long') {
    await dev.longClick(nums[0], nums[1]);
    return;
  }
  if (cmd === 'double') {
    await dev.doubleClick(nums[0], nums[1]);
    return;
  }
  if (cmd === 'swipe') {
    await dev.swipe(nums[0], nums[1], nums[2], nums[3], nums[4] > 0 ? nums[4] : 600);
    return;
  }
  if (cmd === 'back') {
    await dev.keyEvent('Back');
    return;
  }
  if (cmd === 'home') {
    await dev.keyEvent('Home');
    return;
  }
  if (cmd === 'delay') {
    await sleepMs(nums[0] > 0 ? nums[0] : 500);
    return;
  }
  if (cmd === 'screen') {
    if (screenCb !== null) {
      await screenCb();
    }
    return;
  }
  if (cmd === 'text') {
    const parts: string[] = rest.split(/\s+/);
    const text: string = rest.substring(parts[0].length + parts[1].length + 2).replace(/^"|"$/g, '');
    await dev.inputText(parseInt(parts[0]), parseInt(parts[1]), text);
    return;
  }
  if (cmd === 'start') {
    const parts2: string[] = rest.split(/\s+/);
    await dev.startApp(parts2[0], parts2.length > 1 ? parts2[1] : '');
    return;
  }
  if (cmd === 'kill') {
    await dev.stopApp(rest);
    return;
  }
  if (cmd === 'shell') {
    await dev.raw().shell(rest, 60000);
    return;
  }
  throw new Error('未知指令 ' + cmd);
}

/** 顺序执行多行脚本（忽略空行与 # 注释），任何一行失败即停止 */
export async function execScript(dev: Device, script: string, stopFlag: () => boolean): Promise<ScriptResult[]> {
  const lines: string[] = script.split('\n');
  const out: ScriptResult[] = [];
  for (let i: number = 0; i < lines.length; i++) {
    const line: string = lines[i].trim();
    if (line.length === 0 || line.startsWith('#')) {
      continue;
    }
    if (stopFlag()) {
      const r0: ScriptResult = new ScriptResult();
      r0.line = line;
      r0.ok = false;
      r0.error = '已停止';
      out.push(r0);
      break;
    }
    const r: ScriptResult = new ScriptResult();
    r.line = line;
    try {
      await execScriptLine(dev, line, null);
    } catch (e) {
      r.ok = false;
      r.error = (e as Error).message;
    }
    out.push(r);
    if (!r.ok) {
      break;
    }
  }
  return out;
}
