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

export async function sleepMs(ms: number, stopFlag: () => boolean = (): boolean => false): Promise<void> {
  if (!Number.isSafeInteger(ms) || ms < 0) { throw new Error('等待时间必须为非负整数'); }
  const end: number = Date.now() + ms;
  do {
    if (stopFlag()) { throw new Error('脚本已取消'); }
    await new Promise<void>((resolve: () => void): void => { setTimeout(resolve, Math.min(100, Math.max(0, end - Date.now()))); });
  } while (Date.now() < end);
  if (stopFlag()) { throw new Error('脚本已取消'); }
}

export function parseNums(s: string, count: number): number[] {
  const parts: string[] = s.trim() ? s.trim().split(/\s+/) : [];
  if (parts.length !== count) { throw new Error('需要 ' + count + ' 个整数参数'); }
  const out: number[] = [];
  for (let i: number = 0; i < count; i++) {
    if (!/^\d+$/.test(parts[i])) { throw new Error('非法整数：' + parts[i]); }
    const v: number = Number(parts[i]);
    if (!Number.isSafeInteger(v)) { throw new Error('整数超出范围'); }
    out.push(v);
  }
  return out;
}

/** Parse all steps before dispatching any operation. */
export function parseScript(script: string): string[] {
  if (!script.trim() || script.length > 60000) { throw new Error('脚本不能为空且不得超过 60000 字符'); }
  const result: string[] = [];
  const source: string[] = script.split(/\r?\n/);
  for (let i: number = 0; i < source.length; i++) {
    const line: string = source[i].trim();
    if (!line || line.startsWith('#')) { continue; }
    try { validateLine(line); }
    catch (error) { throw new Error('第 ' + (i + 1) + ' 行：' + (error instanceof Error ? error.message : String(error))); }
    result.push(line);
  }
  if (!result.length) { throw new Error('脚本没有可执行步骤'); }
  return result;
}

function validateLine(line: string): void {
  const sp: number = line.search(/\s/);
  const cmd: string = (sp < 0 ? line : line.substring(0, sp)).toLowerCase();
  const rest: string = sp < 0 ? '' : line.substring(sp + 1).trim();
  const parts: string[] = rest ? rest.split(/\s+/) : [];
  if (cmd === 'tap' || cmd === 'click' || cmd === 'long' || cmd === 'double') { parseNums(rest, 2); }
  else if (cmd === 'swipe') {
    if (parts.length !== 4 && parts.length !== 5) { throw new Error('swipe 需要 x1 y1 x2 y2 [速度]'); }
    const numbers: number[] = parseNums(rest, parts.length);
    if (parts.length === 5 && (numbers[4] < 1 || numbers[4] > 40000)) { throw new Error('速度必须为 1–40000'); }
  } else if (cmd === 'back' || cmd === 'home' || cmd === 'screen') {
    if (rest) { throw new Error(cmd + ' 不接受参数'); }
  } else if (cmd === 'delay' || cmd === 'wait') {
    if (parseNums(rest, 1)[0] > 3600000) { throw new Error('单次等待不得超过 3600000ms'); }
  } else if (cmd === 'text') {
    const match: RegExpMatchArray | null = rest.match(/^(\S+)\s+(\S+)\s+([\s\S]+)$/);
    if (match === null) { throw new Error('text 需要 x y 文本'); }
    parseNums(match[1] + ' ' + match[2], 2);
    if (match[3].startsWith('"')) {
      const text: string = JSON.parse(match[3]) as string;
      if (typeof text !== 'string') { throw new Error('文本必须为字符串'); }
    }
  } else if (cmd === 'start') {
    if (parts.length < 1 || parts.length > 2) { throw new Error('start 需要包名和可选 Ability'); }
  } else if (cmd === 'kill') {
    if (parts.length !== 1) { throw new Error('kill 需要一个包名'); }
  } else if (cmd === 'shell') {
    if (!rest) { throw new Error('shell 命令不能为空'); }
  } else { throw new Error('未知指令 ' + cmd); }
}

/** Execute a validated line. Missing screenshot output is an error, never a silent no-op. */
export async function execScriptLine(dev: Device, line: string, screenCb: (() => Promise<void>) | null,
  stopFlag: () => boolean = (): boolean => false, waitCb: ((ms: number) => Promise<void>) | null = null): Promise<void> {
  validateLine(line);
  if (stopFlag()) { throw new Error('脚本已取消'); }
  const sp: number = line.search(/\s/);
  const cmd: string = (sp < 0 ? line : line.substring(0, sp)).toLowerCase();
  const rest: string = sp < 0 ? '' : line.substring(sp + 1).trim();
  const parts0: string[] = rest ? rest.split(/\s+/) : [];
  const numeric: boolean = ['tap', 'click', 'long', 'double', 'swipe', 'delay', 'wait'].indexOf(cmd) >= 0;
  const nums: number[] = numeric ? parseNums(rest, parts0.length) : [];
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
  if (cmd === 'delay' || cmd === 'wait') {
    if (waitCb !== null) { await waitCb(nums[0]); } else { await sleepMs(nums[0], stopFlag); }
    return;
  }
  if (cmd === 'screen') {
    if (screenCb === null) { throw new Error('未提供截图输出'); }
    await screenCb();
    return;
  }
  if (cmd === 'text') {
    const match: RegExpMatchArray | null = rest.match(/^(\S+)\s+(\S+)\s+([\s\S]+)$/);
    if (match === null) { throw new Error('text 参数错误'); }
    const text: string = match[3].startsWith('"') ? JSON.parse(match[3]) as string : match[3];
    await dev.inputText(Number(match[1]), Number(match[2]), text);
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
export async function execScript(dev: Device, script: string, stopFlag: () => boolean,
  screenCb: (() => Promise<void>) | null = null,
  beforeStep: ((line: string) => Promise<void>) | null = null,
  waitCb: ((ms: number) => Promise<void>) | null = null): Promise<ScriptResult[]> {
  const lines: string[] = parseScript(script);
  if (screenCb === null && lines.some((line: string): boolean => line.toLowerCase() === 'screen')) {
    throw new Error('脚本含 screen，但调用方未提供截图输出；尚未执行任何步骤');
  }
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
      if (beforeStep !== null) { await beforeStep(line); }
      await execScriptLine(dev, line, screenCb, stopFlag, waitCb);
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
