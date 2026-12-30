import { fileIo as fs } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { BusinessError } from '@kit.BasicServicesKit';
import { agentRealPathNative, agentFdRealPathNative, agentRemoveEmptyDirectoryNative,
  agentRenameNoReplaceNative } from '../native/AgentNative';

export const AGENT_TEXT_LIMIT: number = 256 * 1024;
export const AGENT_TRANSFER_LIMIT: number = 64 * 1024 * 1024;

export class AgentFileEntry {
  name: string = '';
  path: string = '';
  directory: boolean = false;
  blocked: boolean = false;
  size: number = 0;
  modifiedAt: number = 0;
  version: string = '';
}

export class AgentTextDocument {
  path: string = '';
  text: string = '';
  version: string = '';
}

/** Native workbench for the one user workspace, never DSH_HOME/runtime.
 * Every existing path is canonicalized and every opened local FD is checked.
 * Symlink entries are visible but cannot be traversed, edited, renamed or deleted.
 */
export class AgentFileStore {
  private root: string = '';
  private lexicalRoot: string = '';
  private encoder: util.TextEncoder = new util.TextEncoder();
  private transferring: boolean = false;

  constructor(filesDir: string, workspacePath: string) {
    const base: string = filesDir.replace(/\/+$/, '');
    this.lexicalRoot = base + '/agent/workspaces/default';
    if (workspacePath.replace(/\/+$/, '') !== this.lexicalRoot) {
      throw new Error('工作台只能访问应用的默认 Agent 工作目录');
    }
    const canonicalBase: string = agentRealPathNative(base);
    let current: string = base;
    for (const part of ['agent', 'workspaces', 'default']) {
      current += '/' + part;
      if (!fs.accessSync(current)) { fs.mkdirSync(current); }
      const stat: fs.Stat = fs.lstatSync(current);
      if (!stat.isDirectory() || stat.isSymbolicLink() ||
        agentRealPathNative(current) !== canonicalBase + current.slice(base.length)) {
        throw new Error('工作目录不能是链接或映射到其他目录');
      }
    }
    this.root = agentRealPathNative(this.lexicalRoot);
  }

  list(directory: string = ''): AgentFileEntry[] {
    const parent: string = this.resolve(directory);
    if (!fs.statSync(parent).isDirectory()) { throw new Error('当前路径不是目录'); }
    const names: string[] = fs.listFileSync(parent);
    if (names.length > 2000) { throw new Error('当前目录超过 2000 项，请在 DSH 中整理后再打开'); }
    const entries: AgentFileEntry[] = [];
    for (const name of names) {
      if (name.startsWith('.hdcctl-write-')) { continue; }
      const relative: string = this.join(directory, name);
      try {
        const stat: fs.Stat = fs.lstatSync(parent + '/' + name);
        const item: AgentFileEntry = new AgentFileEntry();
        item.name = name;
        item.path = relative;
        item.directory = stat.isDirectory();
        item.blocked = stat.isSymbolicLink() || (!stat.isDirectory() && !stat.isFile());
        try { this.checkName(name); } catch (_error) { item.blocked = true; }
        if (!item.blocked) { this.resolve(relative); }
        item.size = stat.size;
        item.modifiedAt = stat.mtime * 1000;
        item.version = this.version(stat);
        entries.push(item);
      } catch (_error) {
        // DSH may remove a file while a directory is being listed. Refresh is
        // explicit, and no stale entry can authorize a later mutation.
      }
    }
    return entries.sort((a: AgentFileEntry, b: AgentFileEntry): number => {
      if (a.directory !== b.directory) { return a.directory ? -1 : 1; }
      return a.name.localeCompare(b.name);
    });
  }

  readText(relative: string): AgentTextDocument {
    const file: fs.File = this.openLocal(relative, fs.OpenMode.READ_ONLY);
    try {
      const before: fs.Stat = fs.statSync(file.fd);
      if (!before.isFile()) { throw new Error('只能编辑普通文件'); }
      if (before.size > AGENT_TEXT_LIMIT) { throw new Error('文本超过 256 KiB，未截断或载入；请用 DSH 编辑，或导出查看'); }
      const buffer: ArrayBuffer = new ArrayBuffer(before.size);
      let read: number = 0;
      const chunks: Uint8Array = new Uint8Array(buffer);
      while (read < before.size) {
        const part: ArrayBuffer = new ArrayBuffer(before.size - read);
        const count: number = fs.readSync(file.fd, part, { offset: read });
        if (count <= 0) { throw new Error('文件读取不完整，请刷新重试'); }
        chunks.set(new Uint8Array(part, 0, count), read);
        read += count;
      }
      let text: string;
      try { text = util.TextDecoder.create('utf-8', { fatal: true, ignoreBOM: true }).decodeToString(chunks); }
      catch (_error) { throw new Error('文件不是 UTF-8 文本，请导出后使用对应应用查看'); }
      if (text.indexOf('\u0000') >= 0) { throw new Error('检测到二进制内容，未载入编辑器；可导出文件'); }
      const after: fs.Stat = fs.statSync(file.fd);
      if (this.version(before) !== this.version(after)) { throw new Error('读取时文件发生变化，请重试'); }
      this.verifyFd(file.fd);
      const document: AgentTextDocument = new AgentTextDocument();
      document.path = relative;
      document.text = text;
      document.version = this.version(after);
      return document;
    } finally { fs.closeSync(file); }
  }

  saveText(expected: AgentTextDocument, text: string): AgentTextDocument {
    this.ensureAvailable();
    const bytes: Uint8Array = this.textBytes(text);
    this.assertUnchanged(expected);
    const target: string = this.resolve(expected.path);
    const temporary: string = this.writeTemporary(this.parent(expected.path), bytes);
    try {
      // Compare both metadata and complete original text: second-resolution
      // mtime on older devices cannot detect every same-size edit by itself.
      this.assertUnchanged(expected);
      this.resolve(this.parent(expected.path));
      fs.renameSync(temporary, target);
      return this.readText(expected.path);
    } finally { this.removeTemporary(temporary); }
  }

  createFile(directory: string, name: string, text: string = ''): AgentTextDocument {
    this.ensureAvailable();
    this.checkName(name);
    const relative: string = this.join(directory, name);
    const target: string = this.newPath(relative);
    const temporary: string = this.writeTemporary(directory, this.textBytes(text));
    try {
      this.newPath(relative);
      agentRenameNoReplaceNative(temporary, target);
      return this.readText(relative);
    } finally { this.removeTemporary(temporary); }
  }

  createDirectory(directory: string, name: string): void {
    this.ensureAvailable();
    this.checkName(name);
    const target: string = this.newPath(this.join(directory, name));
    fs.mkdirSync(target);
    this.resolve(this.join(directory, name));
  }

  rename(entry: AgentFileEntry, name: string): string {
    this.ensureAvailable();
    this.checkName(name);
    const source: string = this.checkEntry(entry);
    if (name === entry.name) { return entry.path; }
    const relative: string = this.join(this.parent(entry.path), name);
    const destination: string = this.newPath(relative);
    agentRenameNoReplaceNative(source, destination);
    this.resolve(relative);
    return relative;
  }

  delete(entry: AgentFileEntry): void {
    this.ensureAvailable();
    const target: string = this.checkEntry(entry);
    if (entry.directory) {
      // Harmony rmdir may remove recursively; explicitly allow empty folders
      // only. Never call it for a populated user workspace or root directory.
      if (fs.listFileSync(target).length !== 0) { throw new Error('目录不为空，请先移出或删除其中内容'); }
      this.checkEntry(entry);
      agentRemoveEmptyDirectoryNative(target);
    } else { fs.unlinkSync(target); }
  }

  documentName(uri: string): string {
    this.checkDocumentUri(uri);
    const file: fs.File = fs.openSync(uri, fs.OpenMode.READ_ONLY);
    try { return file.name; } finally { fs.closeSync(file); }
  }

  async importDocument(uri: string, directory: string, name: string): Promise<string> {
    this.ensureAvailable();
    this.checkDocumentUri(uri);
    this.checkName(name);
    const relative: string = this.join(directory, name);
    this.newPath(relative);
    let temporary: string = '';
    const source: fs.File = fs.openSync(uri, fs.OpenMode.READ_ONLY);
    this.transferring = true;
    try {
      const stat: fs.Stat = fs.statSync(source.fd);
      if (!stat.isFile() || stat.size > AGENT_TRANSFER_LIMIT) { throw new Error('仅支持导入不超过 64 MiB 的普通文件'); }
      temporary = this.writeTemporary(directory, new Uint8Array(0));
      const dest: fs.File = fs.openSync(temporary, fs.OpenMode.READ_WRITE | fs.OpenMode.NOFOLLOW);
      try { this.verifyFd(dest.fd); await this.copyBytes(source.fd, dest.fd); }
      finally { fs.closeSync(dest); }
      agentRenameNoReplaceNative(temporary, this.newPath(relative));
      temporary = '';
      return relative;
    } finally {
      try { fs.closeSync(source); }
      finally {
        if (temporary.length > 0) { this.removeTemporary(temporary); }
        this.transferring = false;
      }
    }
  }

  async exportDocument(entry: AgentFileEntry, uri: string): Promise<void> {
    this.ensureAvailable();
    this.checkDocumentUri(uri);
    this.checkEntry(entry);
    const source: fs.File = this.openLocal(entry.path, fs.OpenMode.READ_ONLY);
    this.transferring = true;
    try {
      const stat: fs.Stat = fs.statSync(source.fd);
      if (!stat.isFile() || stat.size > AGENT_TRANSFER_LIMIT) { throw new Error('仅支持导出不超过 64 MiB 的普通文件'); }
      // URI came from the system save picker. Do not truncate before opening
      // the source and validating it; source paths never become export targets.
      const dest: fs.File = fs.openSync(uri, fs.OpenMode.READ_WRITE);
      try {
        const destinationStat: fs.Stat = fs.statSync(dest.fd);
        // SDK Stat exposes ino but no dev. Comparing canonical FD paths also
        // identifies the same object; equal inodes are conservatively rejected.
        if (stat.ino === destinationStat.ino ||
          agentFdRealPathNative(source.fd) === agentFdRealPathNative(dest.fd)) {
          throw new Error('导出目标不能是源文件');
        }
        fs.truncateSync(dest.fd, 0);
        await this.copyBytes(source.fd, dest.fd);
      } finally { fs.closeSync(dest); }
    } finally { try { fs.closeSync(source); } finally { this.transferring = false; } }
  }

  private async copyBytes(source: number, dest: number): Promise<void> {
    const before: string = this.version(fs.statSync(source));
    let offset: number = 0;
    while (true) {
      const buffer: ArrayBuffer = new ArrayBuffer(64 * 1024);
      const count: number = fs.readSync(source, buffer, { offset: offset });
      if (count === 0) { break; }
      if (offset + count > AGENT_TRANSFER_LIMIT) { throw new Error('文件超过 64 MiB，传输已停止'); }
      const written: number = fs.writeSync(dest, buffer.slice(0, count), { offset: offset });
      if (written !== count) { throw new Error('文件写入不完整'); }
      offset += count;
      if (offset % (1024 * 1024) === 0) {
        await new Promise<void>((resolve: () => void): void => { setTimeout(resolve, 0); });
      }
    }
    fs.fsyncSync(dest);
    if (before !== this.version(fs.statSync(source))) { throw new Error('传输期间源文件发生变化，请重新导入或导出'); }
  }

  private checkDocumentUri(uri: string): void {
    if (!uri.startsWith('file://') || uri.indexOf('\u0000') >= 0) { throw new Error('请选择系统文档提供的文件'); }
  }

  private textBytes(text: string): Uint8Array {
    const bytes: Uint8Array = this.encoder.encodeInto(text);
    if (bytes.byteLength > AGENT_TEXT_LIMIT) { throw new Error('内容超过 256 KiB，草稿仍保留，请缩短或在 DSH 中编辑'); }
    if (text.indexOf('\u0000') >= 0) { throw new Error('文本不能包含二进制空字符'); }
    return bytes;
  }

  private assertUnchanged(expected: AgentTextDocument): void {
    const current: AgentTextDocument = this.readText(expected.path);
    if (expected.version !== current.version || expected.text !== current.text) {
      throw new Error('文件已被 DSH 或其他操作修改，未覆盖。请重新读取，或将当前草稿另存为新文件');
    }
  }

  private version(stat: fs.Stat): string {
    return String(stat.ino) + ':' + stat.size + ':' + stat.mtime + ':' + stat.ctime +
      ':' + String(stat.mtimeNs) + ':' + String(stat.ctimeNs);
  }

  private checkEntry(entry: AgentFileEntry): string {
    if (entry.path.length === 0 || entry.blocked) { throw new Error('不能修改工作目录根或链接'); }
    const target: string = this.resolve(entry.path);
    const stat: fs.Stat = fs.lstatSync(target);
    if (entry.version !== this.version(stat)) { throw new Error('文件已变化，请刷新列表后重试'); }
    return target;
  }

  private ensureAvailable(): void {
    if (this.transferring) { throw new Error('正在导入或导出，请稍后重试'); }
  }

  private checkName(name: string): void {
    if (name.length === 0 || name === '.' || name === '..' || name.length > 120 ||
      /[\x00-\x1f\x7f\\/:]/.test(name) || name.startsWith('.hdcctl-write-')) {
      throw new Error('名称须为 1–120 字，不能含路径分隔符、控制字符或保留前缀');
    }
  }

  private parent(relative: string): string {
    const index: number = relative.lastIndexOf('/');
    return index < 0 ? '' : relative.slice(0, index);
  }

  private join(directory: string, name: string): string { return directory.length === 0 ? name : directory + '/' + name; }

  private resolve(relative: string): string {
    if (agentRealPathNative(this.lexicalRoot) !== this.root) { throw new Error('工作目录已被移动或替换，请重新打开工作台'); }
    let current: string = this.root;
    if (relative.length > 0) {
      for (const part of relative.split('/')) {
        this.checkName(part);
        current += '/' + part;
        if (fs.lstatSync(current).isSymbolicLink()) { throw new Error('工作台不跟随符号链接'); }
        const canonical: string = agentRealPathNative(current);
        if (canonical !== current || !canonical.startsWith(this.root + '/')) { throw new Error('路径超出工作目录'); }
      }
    }
    return current;
  }

  private newPath(relative: string): string {
    const name: string = relative.slice(relative.lastIndexOf('/') + 1);
    this.checkName(name);
    const parent: string = this.resolve(this.parent(relative));
    if (!fs.statSync(parent).isDirectory()) { throw new Error('目标父路径不是目录'); }
    const target: string = parent + '/' + name;
    // lstat catches dangling symlinks, which access() follows and may miss.
    try { fs.lstatSync(target); }
    catch (error) {
      const code: number = (error as BusinessError).code || 0;
      if (code === 13900002) { return target; }
      throw error as Error;
    }
    throw new Error('已有同名文件或目录，请换一个名称');
  }

  private openLocal(relative: string, mode: number): fs.File {
    if (relative.length === 0) { throw new Error('请选择工作目录中的文件'); }
    const file: fs.File = fs.openSync(this.resolve(relative), mode | fs.OpenMode.NOFOLLOW | fs.OpenMode.NONBLOCK);
    try { this.verifyFd(file.fd); return file; }
    catch (error) { fs.closeSync(file); throw error as Error; }
  }

  private verifyFd(fd: number): void {
    const canonical: string = agentFdRealPathNative(fd);
    if (!canonical.startsWith(this.root + '/') || canonical.endsWith(' (deleted)')) { throw new Error('已打开文件不在工作目录内'); }
    if (agentRealPathNative(this.lexicalRoot) !== this.root) { throw new Error('工作目录已变化'); }
  }

  private writeTemporary(directory: string, bytes: Uint8Array): string {
    const parent: string = this.resolve(directory);
    const temporary: string = parent + '/.hdcctl-write-' + util.generateRandomUUID();
    const file: fs.File = fs.openSync(temporary, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.NOFOLLOW);
    try {
      this.verifyFd(file.fd);
      if (fs.statSync(file.fd).size !== 0) { throw new Error('临时文件已存在，保存已取消'); }
      if (bytes.byteLength > 0 && fs.writeSync(file.fd,
        bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength)) !== bytes.byteLength) {
        throw new Error('写入不完整，原文件未改变');
      }
      fs.fsyncSync(file.fd);
      return temporary;
    } catch (error) { this.removeTemporary(temporary); throw error as Error; }
    finally { fs.closeSync(file); }
  }

  private removeTemporary(path: string): void {
    try {
      if (path.startsWith(this.root + '/') && /\/.hdcctl-write-[a-fA-F0-9-]+$/.test(path) &&
        agentRealPathNative(path) === path) { fs.unlinkSync(path); }
    } catch (_error) {}
  }
}
