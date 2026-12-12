'use strict';
// Requires Node 22+ (node:sqlite). Validates production SQL and transaction rollback.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const { DatabaseSync } = require('node:sqlite');
const ts = require('D:/Program Files/Huawei/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
function load(file, modules) {
  const source = fs.readFileSync('entry/src/main/ets/' + file + '.ets', 'utf8');
  const compiled = ts.transpileModule(source, { compilerOptions: { target: ts.ScriptTarget.ES2020, module: ts.ModuleKind.CommonJS } });
  const context = { exports: {}, require: name => { if (!(name in modules)) throw Error('Missing ' + name); return modules[name]; }, JSON, Date, Math, Promise, Map, Number, Error };
  vm.runInNewContext(compiled.outputText, context, { filename: file }); return context.exports;
}
class Rows {
  constructor(rows) { this.rows = rows; this.index = -1; }
  goToNextRow() { return ++this.index < this.rows.length; }
  getString(index) { return String(Object.values(this.rows[this.index])[index]); }
  getLong(index) { return Number(Object.values(this.rows[this.index])[index]); }
  close() {}
}
const sqlite = new DatabaseSync(':memory:');
let failMessage = false;
const store = {
  beginTransaction: () => sqlite.exec('BEGIN IMMEDIATE'), commit: () => sqlite.exec('COMMIT'), rollBack: () => sqlite.exec('ROLLBACK'),
  executeSql: async (sql, values = []) => { if (failMessage && sql.startsWith('INSERT OR REPLACE INTO chat_messages')) { failMessage = false; throw Error('disk full'); } sqlite.prepare(sql).run(...values); },
  querySql: async (sql, values = []) => new Rows(sqlite.prepare(sql).all(...values))
};
const database = load('storage/AppDatabase', { '@kit.ArkData': { relationalStore: { SecurityLevel: { S1: 1 }, getRdbStore: async () => store } } });
const types = load('chat/ChatTypes', {});
const { ChatRepository } = load('chat/ChatRepository', { '../storage/AppDatabase': database });
function session(id, title) { return Object.assign(new types.ChatSession(), { id, title, updatedAt: 100 }); }
function message(id, text, state = 'completed') { return { id, role: 'user', content: text, state, toolCalls: [], imageB64: '' }; }
function turn(sessionId) { return Object.assign(new types.ChatTurn(), { id: 'turn-' + sessionId, sessionId, state: 'running' }); }
(async () => {
  const repo = new ChatRepository({}); await repo.initialize();
  const a = session('a', 'Alpha'); a.state = 'running';
  await repo.checkpoint(a, [message('a1', 'literal 100% balance', 'streaming'), message('a2', 'second')], turn('a'));
  const b = session('b', 'Beta'); b.archivedAt = 1; b.pinnedAt = 10;
  await repo.checkpoint(b, [message('b1', '100X different')], turn('b'));
  assert.equal((await repo.list('%')).length, 1, 'Search must escape SQL LIKE wildcard input');
  assert.equal((await repo.list('100')).length, 2, 'Search includes archived body text');
  assert.equal((await repo.list()).length, 1, 'Default recent view excludes archive');
  assert.equal((await repo.list('', 'archive'))[0].id, 'b');
  assert.deepEqual(Array.from(await repo.messages('a'), m => m.id), ['a1', 'a2']);
  const failed = session('transaction', 'must roll back'); failMessage = true;
  await assert.rejects(repo.checkpoint(failed, [message('failure', 'not committed')], turn('transaction')), /disk full/);
  assert.equal(await repo.get('transaction'), null, 'Message failure must roll back the session/turn transaction');
  const restarted = new ChatRepository({}); await restarted.initialize();
  assert.equal((await restarted.get('a')).state, 'interrupted');
  assert.equal((await restarted.messages('a'))[0].state, 'interrupted');
  assert.equal(sqlite.prepare("SELECT state FROM chat_turns WHERE id='turn-a'").get().state, 'interrupted');
  await assert.rejects(repo.deletePermanently('a'), /回收站/);
  a.deletedAt = 500; await repo.saveSession(a);
  assert.equal((await repo.list('literal')).length, 0);
  assert.equal((await repo.list('', 'trash')).length, 1);
  a.deletedAt = 0; a.state = 'interrupted'; await repo.saveSession(a);
  assert.equal((await repo.list('literal')).length, 1);
  a.deletedAt = 500; await repo.saveSession(a); await repo.deletePermanently('a');
  assert.equal((await repo.messages('a')).length, 0);
  assert.equal(sqlite.prepare("SELECT COUNT(*) AS n FROM chat_turns WHERE session_id='a'").get().n, 0);
  for (let i = 0; i < 55; i++) await repo.saveSession(session('page' + i, 'Page ' + i));
  assert.equal((await repo.list()).length, 50); assert.equal((await repo.list('', 'recent', 50)).length, 5);
  await Promise.all([repo.setMeta('draft1', 'one'), repo.setMeta('draft2', 'two')]);
  assert.equal(await repo.meta('draft1'), 'one'); assert.equal(await repo.meta('draft2'), 'two');
  sqlite.close();
  console.log('chat repository: PASS (real SQLite search, paging, atomic rollback, recovery, trash, permanent deletion)');
})().catch(error => { console.error(error); process.exitCode = 1; });
