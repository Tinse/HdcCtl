import { common } from '@kit.AbilityKit';
import { SavedScript, ScriptStore, SCRIPT_MAX_COUNT, SCRIPT_MAX_LENGTH, SCRIPT_NAME_MAX_LENGTH } from './ScriptStore';

function cloneScript(item: SavedScript): SavedScript {
  const copy: SavedScript = new SavedScript();
  copy.id = item.id;
  copy.name = item.name;
  copy.content = item.content;
  copy.updatedAt = item.updatedAt;
  return copy;
}

/** One transaction queue for every writer of the app-private script library. */
export class ScriptRepository {
  private static instances: Map<string, ScriptRepository> = new Map<string, ScriptRepository>();
  private store: ScriptStore;
  private items: SavedScript[] = [];
  private loaded: boolean = false;
  private tail: Promise<void> = Promise.resolve();
  private listeners: Set<() => void> = new Set<() => void>();
  private lastTimestamp: number = 0;

  private constructor(ctx: common.Context) { this.store = new ScriptStore(ctx); }

  static forContext(ctx: common.Context): ScriptRepository {
    let repository: ScriptRepository | undefined = ScriptRepository.instances.get(ctx.filesDir);
    if (repository === undefined) {
      repository = new ScriptRepository(ctx);
      ScriptRepository.instances.set(ctx.filesDir, repository);
    }
    return repository;
  }

  private read(): void {
    // Mark loaded only after a successful read, so a damaged file can be repaired
    // and retried without ever treating it as an empty library.
    const items: SavedScript[] = this.store.load();
    this.items = items;
    this.loaded = true;
  }

  list(): SavedScript[] {
    if (!this.loaded) { this.read(); }
    return this.items.map((item: SavedScript) => cloneScript(item))
      .sort((a: SavedScript, b: SavedScript) => b.updatedAt - a.updatedAt);
  }

  get(id: string): SavedScript {
    const item: SavedScript | undefined = this.list().find((s: SavedScript) => s.id === id);
    if (item === undefined) { throw new Error('SCRIPT_NOT_FOUND: 脚本不存在或已被删除，请重新查看脚本库'); }
    return item;
  }

  subscribe(listener: () => void): () => void {
    this.listeners.add(listener);
    return () => { this.listeners.delete(listener); };
  }

  private enqueue<T>(operation: () => Promise<T>): Promise<T> {
    const result: Promise<T> = this.tail.then(operation);
    // A failed transaction must not poison later operations.
    this.tail = result.then(() => {}, () => {});
    return result;
  }

  private name(name: string, exceptId: string = ''): string {
    const trimmed: string = name.trim();
    if (trimmed.length === 0 || trimmed.length > SCRIPT_NAME_MAX_LENGTH || /[\r\n\t]/.test(trimmed)) {
      throw new Error('SCRIPT_INVALID_NAME: 名称须为 1–40 字，且不能包含换行或制表符');
    }
    if (this.items.some((s: SavedScript) => s.id !== exceptId && s.name.trim() === trimmed)) {
      throw new Error('SCRIPT_NAME_EXISTS: 已有同名脚本，请换一个名称');
    }
    return trimmed;
  }

  private content(content: string): string {
    if (content.trim().length === 0 || content.length > SCRIPT_MAX_LENGTH) {
      throw new Error('SCRIPT_INVALID_CONTENT: 脚本内容不能为空，且不能超过 60000 字符');
    }
    return content;
  }

  private checked(id: string, expectedUpdatedAt: number): SavedScript {
    const item: SavedScript | undefined = this.items.find((s: SavedScript) => s.id === id);
    if (item === undefined) { throw new Error('SCRIPT_NOT_FOUND: 脚本不存在或已被删除，请重新查看脚本库'); }
    if (!Number.isSafeInteger(expectedUpdatedAt) || expectedUpdatedAt < 0 || item.updatedAt !== expectedUpdatedAt) {
      throw new Error('SCRIPT_CONFLICT: 脚本已被其他操作修改，请重新读取后再操作；当前版本 ' + item.updatedAt);
    }
    return item;
  }

  private timestamp(): number {
    let timestamp: number = Math.max(Date.now(), this.lastTimestamp + 1);
    this.items.forEach((item: SavedScript) => { timestamp = Math.max(timestamp, item.updatedAt + 1); });
    this.lastTimestamp = timestamp;
    return timestamp;
  }

  private async commit(next: SavedScript[]): Promise<void> {
    await this.store.save(next);
    this.items = next;
    this.loaded = true;
    this.listeners.forEach((listener: () => void) => {
      try { listener(); } catch (e) { console.warn('[ScriptRepository] listener failed'); }
    });
  }

  create(name: string, content: string): Promise<SavedScript> {
    return this.enqueue(async (): Promise<SavedScript> => {
      this.read();
      if (this.items.length >= SCRIPT_MAX_COUNT) { throw new Error('SCRIPT_LIMIT: 最多保存 100 个脚本'); }
      const item: SavedScript = new SavedScript();
      item.name = this.name(name);
      item.content = this.content(content);
      item.updatedAt = this.timestamp();
      do {
        item.id = item.updatedAt.toString() + '-' + Math.random().toString(36).substring(2, 10);
      } while (this.items.some((s: SavedScript) => s.id === item.id));
      await this.commit(this.items.concat([item]));
      return cloneScript(item);
    });
  }

  update(id: string, name: string | undefined, content: string | undefined,
    expectedUpdatedAt: number): Promise<SavedScript> {
    return this.enqueue(async (): Promise<SavedScript> => {
      this.read();
      if (name === undefined && content === undefined) { throw new Error('SCRIPT_INVALID_UPDATE: 至少提供名称或内容'); }
      const item: SavedScript = cloneScript(this.checked(id, expectedUpdatedAt));
      if (name !== undefined) { item.name = this.name(name, id); }
      if (content !== undefined) { item.content = this.content(content); }
      item.updatedAt = this.timestamp();
      await this.commit(this.items.map((s: SavedScript) => s.id === id ? item : s));
      return cloneScript(item);
    });
  }

  delete(id: string, expectedUpdatedAt: number): Promise<void> {
    return this.enqueue(async (): Promise<void> => {
      this.read();
      this.checked(id, expectedUpdatedAt);
      await this.commit(this.items.filter((s: SavedScript) => s.id !== id));
    });
  }
}
