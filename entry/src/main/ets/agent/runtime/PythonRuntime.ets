import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { JsonVal } from '../../hdc/Json';
import { agentPythonExecuteNative, agentPythonCancelNative, agentPythonAvailableNative,
  agentRealPathNative } from '../native/AgentNative';

class PythonRequest {
  requestId: string = '';
  code: string = '';
  path: string = '';
  inputJson: string = 'null';
  timeoutMs: number = 10000;
  workspaceRoot: string = '';
  pythonRoot: string = '';
}

/** Installs bundled CPython data and forwards only trusted host paths. */
export class PythonRuntime {
  private static instance: PythonRuntime = new PythonRuntime();
  private context: common.UIAbilityContext | null = null;
  private installed: boolean = false;

  static getInstance(): PythonRuntime { return PythonRuntime.instance; }
  init(context: common.UIAbilityContext): void { this.context = context; }

  async execute(requestId: string, args: JsonVal, cancelled: () => boolean): Promise<string> {
    if (!agentPythonAvailableNative()) { throw new Error('当前设备架构没有可用的嵌入式 Python；需要 arm64 版本'); }
    if (cancelled()) { throw new Error('Python 请求已取消'); }
    if (this.context === null) { throw new Error('Python 工作目录尚未初始化'); }
    this.install(this.context);
    const request: PythonRequest = new PythonRequest();
    request.requestId = requestId;
    request.code = args.getStr('code');
    request.path = args.getStr('path');
    request.inputJson = args.getStr('input_json') || 'null';
    const timeout: JsonVal | null = args.get('timeout_ms');
    request.timeoutMs = timeout === null ? 10000 : Math.max(100, Math.min(120000, timeout.num));
    request.workspaceRoot = this.context.filesDir + '/agent/workspaces/default';
    request.pythonRoot = this.context.filesDir + '/agent/python';
    const timer: number = setInterval((): void => {
      if (cancelled()) { agentPythonCancelNative(requestId); }
    }, 75);
    try {
      const result: string = await agentPythonExecuteNative(JSON.stringify(request));
      if (cancelled()) { throw new Error('Python 已请求停止；已发出的单步设备命令可能已完成'); }
      return result;
    } finally { clearInterval(timer); }
  }

  private install(context: common.UIAbilityContext): void {
    if (this.installed) { return; }
    const base: string = agentRealPathNative(context.filesDir);
    let path: string = context.filesDir;
    for (const part of ['agent', 'python']) {
      path += '/' + part;
      if (!fs.accessSync(path)) { fs.mkdirSync(path); }
      if (fs.lstatSync(path).isSymbolicLink() || agentRealPathNative(path) !== base + path.slice(context.filesDir.length)) {
        throw new Error('Python 运行目录不能是链接');
      }
    }
    for (const name of ['python313.zip', 'bootstrap.py']) {
      const bytes: Uint8Array = context.resourceManager.getRawFileContentSync('agent_python/' + name);
      const temporary: string = path + '/' + name + '-' + util.generateRandomUUID() + '.tmp';
      const file: fs.File = fs.openSync(temporary, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.NOFOLLOW);
      try {
        if (fs.writeSync(file.fd, bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength)) !== bytes.byteLength) {
          throw new Error('Python 标准库写入不完整');
        }
        fs.fsyncSync(file.fd);
      } finally { fs.closeSync(file); }
      try { fs.renameSync(temporary, path + '/' + name); }
      finally { try { fs.unlinkSync(temporary); } catch (_error) {} }
    }
    this.installed = true;
  }
}
