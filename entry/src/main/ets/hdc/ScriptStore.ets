import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { fileIo as fs } from '@kit.CoreFileKit';
import { JT_ARR, JT_NUM, JT_OBJ, JT_STR, JsonParser, JsonVal } from './Json';

export const SCRIPT_MAX_LENGTH: number = 60000;
export const SCRIPT_NAME_MAX_LENGTH: number = 40;
export const SCRIPT_MAX_COUNT: number = 100;
export const SCRIPT_MAX_BYTES: number = 240000;
export const EMPTY_INPUT_SCHEMA: string = '{"type":"object","properties":{},"additionalProperties":false}';
export type ScriptLanguage = 'javascript' | 'steps-v1' | 'unknown';
const LIBRARY_MAX_BYTES: number = 8 * 1024 * 1024;

export class SavedScript {
  id: string = '';
  name: string = '';
  content: string = '';
  updatedAt: number = 0;
  createdAt: number = 0;
  revision: number = 1;
  language: ScriptLanguage = 'unknown';
  inputSchema: string = EMPTY_INPUT_SCHEMA;
  apiVersion: number = 1;
  deletedAt: number = 0;
  archived: boolean = false;
  favorite: boolean = false;
}

export class ScriptWriteInput {
  name?: string;
  content?: string;
  language?: ScriptLanguage;
  inputSchema?: string;
  archived?: boolean;
  favorite?: boolean;
}

export class ScriptDraft {
  scriptId: string = 'new';
  baseRevision: number = 0;
  name: string = '';
  content: string = '';
  language: ScriptLanguage = 'javascript';
  inputSchema: string = EMPTY_INPUT_SCHEMA;
  updatedAt: number = 0;
}

export class ScriptState {
  scriptId: string = '';
  key: string = '';
  valueJson: string = 'null';
  version: number = 0;
  updatedAt: number = 0;
}

export function cloneScript(item: SavedScript): SavedScript {
  const copy: SavedScript = new SavedScript();
  copy.id = item.id; copy.name = item.name; copy.content = item.content;
  copy.updatedAt = item.updatedAt; copy.createdAt = item.createdAt;
  copy.revision = item.revision; copy.language = item.language; copy.inputSchema = item.inputSchema;
  copy.apiVersion = item.apiVersion; copy.deletedAt = item.deletedAt;
  copy.archived = item.archived; copy.favorite = item.favorite;
  return copy;
}

class ScriptLibrary {
  version: number = 1;
  scripts: SavedScript[] = [];
}

/** Private, versioned library. A completed save replaces the previous file atomically. */
export class ScriptStore {
  private path: string;
  private loaded: boolean = false;
  private saving: boolean = false;

  constructor(ctx: common.Context) {
    this.path = ctx.filesDir + '/scripts-v1.json';
  }

  load(): SavedScript[] {
    if (this.saving) {
      throw new Error('脚本正在保存，请稍后重试');
    }
    this.loaded = false;
    if (!fs.accessSync(this.path)) {
      this.loaded = true;
      return [];
    }
    if (fs.statSync(this.path).size > LIBRARY_MAX_BYTES) {
      throw new Error('脚本库超过 8 MB，无法读取');
    }
    const text: string = fs.readTextSync(this.path);
    // The lightweight parser intentionally accepts some non-JSON syntax. First let
    // the runtime reject malformed JSON; never consume its untyped return value.
    JSON.parse(text);
    const parser: JsonParser = new JsonParser();
    const root: JsonVal = parser.parse(text);
    const version: JsonVal | null = root.get('version');
    const entries: JsonVal | null = root.get('scripts');
    if (!parser.valid() || root.type !== JT_OBJ || version === null ||
      version.type !== JT_NUM || version.num !== 1 || entries === null || entries.type !== JT_ARR) {
      throw new Error('脚本库格式损坏或版本不支持，原文件已保留');
    }
    const items: SavedScript[] = [];
    for (let i: number = 0; i < entries.arr.length; i++) {
      const entry: JsonVal = entries.arr[i];
      const id: JsonVal | null = entry.get('id');
      const name: JsonVal | null = entry.get('name');
      const content: JsonVal | null = entry.get('content');
      const updatedAt: JsonVal | null = entry.get('updatedAt');
      if (entry.type !== JT_OBJ || id === null || id.type !== JT_STR ||
        name === null || name.type !== JT_STR || content === null || content.type !== JT_STR ||
        updatedAt === null || updatedAt.type !== JT_NUM) {
        throw new Error('脚本库条目损坏，原文件已保留');
      }
      const item: SavedScript = new SavedScript();
      item.id = id.str;
      item.name = name.str;
      item.content = content.str;
      item.updatedAt = updatedAt.num;
      items.push(item);
    }
    this.validate(items);
    this.loaded = true;
    return items;
  }

  async save(items: SavedScript[]): Promise<void> {
    if (!this.loaded) {
      throw new Error('脚本库尚未成功读取，不能覆盖原文件');
    }
    if (this.saving) {
      throw new Error('脚本正在保存，请稍后重试');
    }
    this.validate(items);
    const library: ScriptLibrary = new ScriptLibrary();
    library.scripts = items;
    // Serialize before the first await: edits during disk I/O cannot alter this save.
    const text: string = JSON.stringify(library);
    const length: number = new util.TextEncoder().encodeInto(text).byteLength;
    if (length > LIBRARY_MAX_BYTES) {
      throw new Error('脚本库已超过 8 MB，请缩短脚本或删除不再使用的脚本');
    }
    this.saving = true;
    const staging: string = this.path + '.tmp';
    try {
      const file: fs.File = await fs.open(staging, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      try {
        const written: number = await fs.write(file.fd, text);
        if (written !== length) {
          throw new Error('脚本写入不完整，原文件未修改，请重试');
        }
        await fs.fsync(file.fd);
      } finally {
        await fs.close(file);
      }
      await fs.rename(staging, this.path);
    } finally {
      // A failed save leaves the committed library intact and permits a retry.
      this.saving = false;
    }
  }

  private validate(items: SavedScript[]): void {
    if (items.length > SCRIPT_MAX_COUNT) {
      throw new Error('最多保存 ' + SCRIPT_MAX_COUNT + ' 个脚本');
    }
    const ids: Set<string> = new Set<string>();
    for (let i: number = 0; i < items.length; i++) {
      const item: SavedScript = items[i];
      if (!/^[A-Za-z0-9_-]{1,128}$/.test(item.id) || ids.has(item.id)) {
        throw new Error('脚本标识无效或重复，原文件未修改');
      }
      ids.add(item.id);
      if (item.name.trim().length === 0 || item.name.length > SCRIPT_NAME_MAX_LENGTH ||
        /[\r\n\t]/.test(item.name)) {
        throw new Error('脚本名称须为 1–' + SCRIPT_NAME_MAX_LENGTH + ' 个字符，且不能包含换行');
      }
      if (item.content.length > SCRIPT_MAX_LENGTH) {
        throw new Error('单个脚本不能超过 ' + SCRIPT_MAX_LENGTH + ' 个字符');
      }
      if (!Number.isFinite(item.updatedAt) || item.updatedAt < 0 || Math.floor(item.updatedAt) !== item.updatedAt) {
        throw new Error('脚本保存时间无效，原文件未修改');
      }
    }
  }
}
