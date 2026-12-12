import { common } from '@kit.AbilityKit';
import { relationalStore } from '@kit.ArkData';
import { AppDatabase } from '../storage/AppDatabase';
import { AiMessage } from '../hdc/AiAgent';
import { ChatModel, ChatSession, ChatTurn } from './ChatTypes';

/** All mutations share the app's serial database queue; no UI owns the store. */
export class ChatRepository {
  private db: AppDatabase;
  constructor(context: common.Context) { this.db = AppDatabase.get(context); }

  async initialize(): Promise<void> {
    await this.db.transaction(async (store: relationalStore.RdbStore): Promise<void> => {
      await store.executeSql('CREATE TABLE IF NOT EXISTS chat_sessions (id TEXT PRIMARY KEY,title TEXT NOT NULL,updated INTEGER NOT NULL,pinned INTEGER NOT NULL,archived INTEGER NOT NULL,deleted INTEGER NOT NULL,state TEXT NOT NULL,body TEXT NOT NULL)');
      await store.executeSql('CREATE TABLE IF NOT EXISTS chat_messages (id TEXT PRIMARY KEY,session_id TEXT NOT NULL,seq INTEGER NOT NULL,content TEXT NOT NULL,state TEXT NOT NULL,body TEXT NOT NULL)');
      await store.executeSql('CREATE INDEX IF NOT EXISTS chat_messages_session ON chat_messages(session_id,seq)');
      await store.executeSql('CREATE INDEX IF NOT EXISTS chat_sessions_recent ON chat_sessions(deleted,pinned,updated)');
      await store.executeSql('CREATE TABLE IF NOT EXISTS chat_turns (id TEXT PRIMARY KEY,session_id TEXT NOT NULL,state TEXT NOT NULL,body TEXT NOT NULL)');
      await store.executeSql('CREATE TABLE IF NOT EXISTS chat_models (id TEXT PRIMARY KEY,body TEXT NOT NULL)');
      await store.executeSql('CREATE TABLE IF NOT EXISTS chat_meta (id TEXT PRIMARY KEY,value TEXT NOT NULL)');
      // Never replay device operations after process death. State columns override old JSON snapshots.
      await store.executeSql("UPDATE chat_sessions SET state='interrupted' WHERE state IN ('running','queued','cancelling')");
      await store.executeSql("UPDATE chat_messages SET state='interrupted' WHERE state IN ('streaming','running','queued')");
      await store.executeSql("UPDATE chat_turns SET state='interrupted' WHERE state IN ('running','queued','cancelling')");
    });
  }

  async list(query: string = '', scope: string = 'recent', offset: number = 0): Promise<ChatSession[]> {
    return this.db.withStore(async (store: relationalStore.RdbStore): Promise<ChatSession[]> => {
      const clause: string = scope === 'trash' ? 's.deleted>0' : scope === 'archive' ? 's.deleted=0 AND s.archived>0' : query.length > 0 ? 's.deleted=0' : 's.deleted=0 AND s.archived=0';
      const pattern: string = '%' + query.replace(/\\/g, '\\\\').replace(/%/g, '\\%').replace(/_/g, '\\_') + '%';
      const rows: relationalStore.ResultSet = await store.querySql('SELECT s.body,s.state FROM chat_sessions s WHERE ' + clause + " AND (s.title LIKE ? ESCAPE '\\' OR EXISTS (SELECT 1 FROM chat_messages m WHERE m.session_id=s.id AND m.content LIKE ? ESCAPE '\\')) ORDER BY s.pinned DESC,s.updated DESC LIMIT 50 OFFSET ?", [pattern, pattern, offset]);
      const result: ChatSession[] = [];
      try {
        while (rows.goToNextRow()) {
          const session: ChatSession = JSON.parse(rows.getString(0)) as ChatSession;
          session.state = rows.getString(1);
          result.push(session);
        }
      } finally { rows.close(); }
      return result;
    });
  }

  async get(id: string): Promise<ChatSession | null> {
    return this.db.withStore(async (store: relationalStore.RdbStore): Promise<ChatSession | null> => {
      const rows: relationalStore.ResultSet = await store.querySql('SELECT body,state FROM chat_sessions WHERE id=?', [id]);
      try {
        if (!rows.goToNextRow()) { return null; }
        const session: ChatSession = JSON.parse(rows.getString(0)) as ChatSession;
        session.state = rows.getString(1);
        return session;
      } finally { rows.close(); }
    });
  }

  async messages(id: string): Promise<AiMessage[]> {
    return this.db.withStore(async (store: relationalStore.RdbStore): Promise<AiMessage[]> => {
      const rows: relationalStore.ResultSet = await store.querySql('SELECT body,state FROM chat_messages WHERE session_id=? ORDER BY seq', [id]);
      const messages: AiMessage[] = [];
      try {
        while (rows.goToNextRow()) {
          const message: AiMessage = JSON.parse(rows.getString(0)) as AiMessage;
          message.state = rows.getString(1);
          messages.push(message);
        }
      } finally { rows.close(); }
      return messages;
    });
  }

  private async writeSession(store: relationalStore.RdbStore, session: ChatSession): Promise<void> {
    await store.executeSql('INSERT OR REPLACE INTO chat_sessions(id,title,updated,pinned,archived,deleted,state,body) VALUES(?,?,?,?,?,?,?,?)', [session.id, session.title, session.updatedAt, session.pinnedAt, session.archivedAt, session.deletedAt, session.state, JSON.stringify(session)]);
  }

  async saveSession(session: ChatSession): Promise<void> {
    const snapshot: ChatSession = JSON.parse(JSON.stringify(session)) as ChatSession;
    await this.db.withStore(async (store: relationalStore.RdbStore): Promise<void> => { await this.writeSession(store, snapshot); });
  }

  /** Atomic user/turn and tool-intent/result checkpoints. Only changed messages are written. */
  async checkpoint(session: ChatSession, messages: AiMessage[], turn: ChatTurn, baseSeq: number = 0): Promise<void> {
    const sessionCopy: ChatSession = JSON.parse(JSON.stringify(session)) as ChatSession;
    const messageCopies: AiMessage[] = JSON.parse(JSON.stringify(messages)) as AiMessage[];
    const turnCopy: ChatTurn = JSON.parse(JSON.stringify(turn)) as ChatTurn;
    await this.db.transaction(async (store: relationalStore.RdbStore): Promise<void> => {
      await this.writeSession(store, sessionCopy);
      for (let i: number = 0; i < messageCopies.length; i++) {
        const m: AiMessage = messageCopies[i];
        await store.executeSql('INSERT OR REPLACE INTO chat_messages(id,session_id,seq,content,state,body) VALUES(?,?,?,?,?,?)', [m.id, sessionCopy.id, baseSeq + i, m.content, m.state, JSON.stringify(m)]);
      }
      await store.executeSql('INSERT OR REPLACE INTO chat_turns(id,session_id,state,body) VALUES(?,?,?,?)', [turnCopy.id, sessionCopy.id, turnCopy.state, JSON.stringify(turnCopy)]);
    });
  }

  async deletePermanently(id: string): Promise<void> {
    await this.db.transaction(async (store: relationalStore.RdbStore): Promise<void> => {
      const rows: relationalStore.ResultSet = await store.querySql('SELECT deleted FROM chat_sessions WHERE id=?', [id]);
      let deleted: boolean = false;
      try { deleted = rows.goToNextRow() && rows.getLong(0) > 0; } finally { rows.close(); }
      if (!deleted) { throw new Error('只有回收站中的会话可以永久删除'); }
      await store.executeSql('DELETE FROM chat_messages WHERE session_id=?', [id]);
      await store.executeSql('DELETE FROM chat_turns WHERE session_id=?', [id]);
      await store.executeSql('DELETE FROM chat_sessions WHERE id=?', [id]);
    });
  }

  async models(): Promise<ChatModel[]> {
    return this.db.withStore(async (store: relationalStore.RdbStore): Promise<ChatModel[]> => {
      const rows: relationalStore.ResultSet = await store.querySql('SELECT body FROM chat_models ORDER BY id');
      const models: ChatModel[] = [];
      try { while (rows.goToNextRow()) { models.push(JSON.parse(rows.getString(0)) as ChatModel); } }
      finally { rows.close(); }
      return models;
    });
  }

  async saveModel(model: ChatModel): Promise<void> {
    const body: string = JSON.stringify(model);
    await this.db.withStore(async (store: relationalStore.RdbStore): Promise<void> => { await store.executeSql('INSERT OR REPLACE INTO chat_models(id,body) VALUES(?,?)', [model.id, body]); });
  }

  async deleteModel(id: string): Promise<void> {
    await this.db.withStore(async (store: relationalStore.RdbStore): Promise<void> => { await store.executeSql('DELETE FROM chat_models WHERE id=?', [id]); });
  }

  async meta(id: string): Promise<string> {
    return this.db.withStore(async (store: relationalStore.RdbStore): Promise<string> => {
      const rows: relationalStore.ResultSet = await store.querySql('SELECT value FROM chat_meta WHERE id=?', [id]);
      try { return rows.goToNextRow() ? rows.getString(0) : ''; } finally { rows.close(); }
    });
  }

  async setMeta(id: string, value: string): Promise<void> {
    await this.db.withStore(async (store: relationalStore.RdbStore): Promise<void> => { await store.executeSql('INSERT OR REPLACE INTO chat_meta(id,value) VALUES(?,?)', [id, value]); });
  }
}
