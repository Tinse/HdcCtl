import { common } from '@kit.AbilityKit';
import { relationalStore } from '@kit.ArkData';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { util } from '@kit.ArkTS';
import { AppDatabase } from '../storage/AppDatabase';

export class McpClient {
  id: string = '';
  name: string = '';
  scopes: string[] = [];
  allowedApps: string[] = [];
  createdAt: number = 0;
  expiresAt: number = 0;
  revokedAt: number = 0;
}
export class CreatedMcpClient {
  client: McpClient = new McpClient();
  token: string = '';
}

/** Only SHA-256 token digests are durable. Plaintext is returned once at creation. */
export class McpAccess {
  private db: AppDatabase;
  private ready: Promise<void> | null = null;
  constructor(context: common.Context) { this.db = AppDatabase.get(context); }
  private initialize(): Promise<void> {
    if (this.ready === null) {
      this.ready = this.db.withStore(async (store: relationalStore.RdbStore): Promise<void> => {
        await store.executeSql('CREATE TABLE IF NOT EXISTS mcp_clients (id TEXT PRIMARY KEY, digest TEXT UNIQUE NOT NULL, record TEXT NOT NULL)');
      });
    }
    return this.ready;
  }
  private async digest(token: string): Promise<string> {
    const digest: cryptoFramework.Md = cryptoFramework.createMd('SHA256');
    await digest.update({ data: new util.TextEncoder().encode(token) });
    return new util.Base64Helper().encodeToStringSync((await digest.digest()).data);
  }
  async create(name: string, scopes: string[], allowedApps: string[] = [], ttlMs: number = 2592000000): Promise<CreatedMcpClient> {
    await this.initialize();
    if (!name.trim() || name.length > 80 || ttlMs < 60000 || ttlMs > 31536000000) { throw new Error('客户端名称或有效期无效'); }
    const valid: string[] = ['observe', 'control', 'scripts', 'files', 'apps', 'shell'];
    if (!scopes.length || scopes.some((scope: string): boolean => valid.indexOf(scope) < 0)) { throw new Error('客户端权限无效'); }
    if (allowedApps.length && (scopes.indexOf('shell') >= 0 || scopes.indexOf('files') >= 0)) {
      throw new Error('限定应用的客户端不能授予 shell 或文件权限');
    }
    const created: CreatedMcpClient = new CreatedMcpClient();
    created.client.id = 'mcp:' + util.generateRandomUUID(); created.client.name = name.trim();
    created.client.scopes = scopes; created.client.allowedApps = allowedApps;
    created.client.createdAt = Date.now(); created.client.expiresAt = Date.now() + ttlMs;
    const random: cryptoFramework.DataBlob = await cryptoFramework.createRandom().generateRandom(32);
    created.token = 'hdc_' + new util.Base64Helper().encodeToStringSync(random.data);
    const hash: string = await this.digest(created.token);
    await this.db.withStore(async (store: relationalStore.RdbStore): Promise<void> => {
      await store.executeSql('INSERT INTO mcp_clients(id,digest,record) VALUES(?,?,?)', [created.client.id, hash, JSON.stringify(created.client)]);
    });
    return created;
  }
  async authenticate(token: string): Promise<McpClient | null> {
    await this.initialize();
    const digest: string = await this.digest(token);
    return this.db.withStore(async (store: relationalStore.RdbStore): Promise<McpClient | null> => {
      const rows: relationalStore.ResultSet = await store.querySql('SELECT record FROM mcp_clients WHERE digest=?', [digest]);
      try {
        if (!rows.goToFirstRow()) { return null; }
        const client: McpClient = JSON.parse(rows.getString(0)) as McpClient;
        return client.revokedAt || client.expiresAt <= Date.now() ? null : client;
      } finally { rows.close(); }
    });
  }
  async get(id: string): Promise<McpClient | null> {
    const clients: McpClient[] = await this.list();
    const client: McpClient | undefined = clients.find((item: McpClient): boolean => item.id === id);
    return client === undefined || client.revokedAt || client.expiresAt <= Date.now() ? null : client;
  }
  async list(): Promise<McpClient[]> {
    await this.initialize();
    return this.db.withStore(async (store: relationalStore.RdbStore): Promise<McpClient[]> => {
      const rows: relationalStore.ResultSet = await store.querySql('SELECT record FROM mcp_clients');
      const result: McpClient[] = [];
      try { while (rows.goToNextRow()) { result.push(JSON.parse(rows.getString(0)) as McpClient); } } finally { rows.close(); }
      return result;
    });
  }
  async revoke(id: string): Promise<void> {
    await this.initialize();
    await this.db.transaction(async (store: relationalStore.RdbStore): Promise<void> => {
      const rows: relationalStore.ResultSet = await store.querySql('SELECT record FROM mcp_clients WHERE id=?', [id]);
      let client: McpClient;
      try {
        if (!rows.goToFirstRow()) { throw new Error('客户端不存在'); }
        client = JSON.parse(rows.getString(0)) as McpClient;
      } finally { rows.close(); }
      client.revokedAt = Date.now();
      await store.executeSql('UPDATE mcp_clients SET record=? WHERE id=?', [JSON.stringify(client), id]);
    });
  }
}
