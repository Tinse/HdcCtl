/* Real DSH plugin/registry plus isolated Node Worker filesystem regressions. */
'use strict';
const fs = require('node:fs');
const path = require('node:path');
const os = require('node:os');
const assert = require('node:assert/strict');
const { pathToFileURL } = require('node:url');
const repo = path.resolve(__dirname, '..');
const runtime = path.join(repo, 'runtime/dsh');
const temporary = fs.mkdtempSync(path.join(os.tmpdir(), 'hdcctl-search-'));
const pluginDir = fs.mkdtempSync(path.join(runtime, '.test-agent-search-'));
for (const name of ['fs-search-worker.mjs', 'fs-search-tools.mjs', 'workspace-data.mjs']) {
  fs.copyFileSync(path.join(repo, 'entry/src/main/resources/rawfile/agent_bridge', name), path.join(pluginDir, name));
}
const tests = [];
const test = (name, run) => tests.push([name, run]);
let plugin, executeSearch, Context, ToolsService, nativeRegistry;
function setup() { return fs.mkdtempSync(path.join(temporary, 'workspace-')); }
function put(root, name, content) { const target = path.join(root, name); fs.mkdirSync(path.dirname(target), { recursive: true }); fs.writeFileSync(target, content); return target; }
function search(root, kind, input, options = {}) { return executeSearch(kind, input, { root, ...options }); }

test('glob matches basename/braces/dotfiles and excludes VCS with modified-time ordering', async () => {
  const root = setup(); const older = put(root, 'src/a.ts', 'a'); fs.utimesSync(older, 1, 1);
  put(root, 'src/b.mjs', 'b'); put(root, '.hidden.ts', 'h'); put(root, '.git/config.ts', 'secret');
  const result = await search(root, 'glob', { pattern: '*.{ts,mjs}' });
  assert.deepEqual(new Set(result.paths), new Set(['src/a.ts', 'src/b.mjs', '.hidden.ts']));
  assert.equal(result.paths.at(-1), 'src/a.ts'); assert.equal(result.complete, true);
});
test('grep regex/include handles Unicode, inline ignore-case, CRLF and line numbers', async () => {
  const root = setup(); put(root, 'src/a.ts', 'ignore\r\nHello 中文\r\n'); put(root, 'skip.txt', 'hello');
  const result = await search(root, 'grep', { pattern: '(?i)hello.*中文', include: '*.ts' });
  assert.deepEqual(result.matches, [{ path: 'src/a.ts', lineNumber: 2, line: 'Hello 中文' }]);
});
test('paths resolve against session cwd but cannot traverse or escape the private workspace', async () => {
  const root = setup(); put(root, 'src/a.txt', 'needle'); const cwd = path.join(root, 'src');
  assert.deepEqual((await search(root, 'glob', { pattern: '*' }, { cwd })).paths, ['a.txt']);
  await assert.rejects(search(root, 'grep', { pattern: '.', path: '../' }), /traversal/);
  await assert.rejects(search(root, 'grep', { pattern: '.', path: temporary }), /outside/);
  await assert.rejects(search(root, 'glob', { pattern: '*' }, { cwd: temporary }), /outside/);
});
test('symlink/junction trees are excluded and explicit link paths fail closed', async () => {
  const root = setup(); const outside = setup(); put(outside, 'secret.txt', 'secret');
  fs.symlinkSync(outside, path.join(root, 'escape'), process.platform === 'win32' ? 'junction' : 'dir');
  assert.deepEqual((await search(root, 'glob', { pattern: '*' })).paths, []);
  await assert.rejects(search(root, 'grep', { pattern: 'secret', path: 'escape' }), /symbolic/);
});
test('binary and malformed UTF-8 files do not appear as searchable text', async () => {
  const root = setup(); put(root, 'bin.dat', Buffer.from([0, 65, 66])); put(root, 'bad.txt', Buffer.from([0xff, 65]));
  const result = await search(root, 'grep', { pattern: '.' }); assert.equal(result.matches.length, 0);
  assert.match(result.notes.join(), /Binary/);
});
test('oversized input and scan/result budgets explicitly mark results incomplete', async () => {
  const root = setup(); put(root, 'big.txt', 'abcdefghij'); put(root, 'a.txt', 'a\na\na\n');
  let result = await search(root, 'grep', { pattern: '.' }, { limits: { fileBytes: 8 } });
  assert.equal(result.complete, false); assert.match(result.notes.join(), /larger/);
  result = await search(root, 'glob', { pattern: '*' }, { limits: { entries: 1 } }); assert.equal(result.complete, false);
  result = await search(root, 'grep', { pattern: 'a', path: 'a.txt' }, { limits: { results: 1 } });
  assert.equal(result.matches.length, 1); assert.equal(result.complete, false);
  result = await search(root, 'grep', { pattern: '.' }, { limits: { totalBytes: 1 } }); assert.equal(result.complete, false);
});
test('UTF-8 line previews preserve complete characters and point to read', async () => {
  const root = setup(); put(root, 'a.txt', '中'.repeat(1000));
  const result = await search(root, 'grep', { pattern: '.', path: 'a.txt' });
  assert.equal(result.matches[0].line.includes('\ufffd'), false); assert.match(result.matches[0].line, /line truncated; use read/);
});
test('bad regex fails clearly and pathological regex is terminated by worker deadline', async () => {
  const root = setup(); put(root, 'bad.txt', 'a'.repeat(100000) + '!');
  await assert.rejects(search(root, 'grep', { pattern: '[' }), /JavaScript Unicode/);
  const start = Date.now(); await assert.rejects(search(root, 'grep', { pattern: '(a+)+$' }, { timeoutMs: 500 }), /timed out/);
  assert.ok(Date.now() - start < 5000);
  assert.equal((await search(root, 'grep', { pattern: '!' })).matches.length, 1);
});
test('abort stops active CPU-bound matching and immediately allows subsequent searches', async () => {
  const root = setup(); put(root, 'bad.txt', 'a'.repeat(100000) + '!'); const controller = new AbortController();
  const pending = search(root, 'grep', { pattern: '(a+)+$' }, { signal: controller.signal });
  setTimeout(() => controller.abort(), 100); await assert.rejects(pending, /cancelled/);
  assert.equal((await search(root, 'glob', { pattern: '*' })).paths.length, 1);
  await assert.rejects(search(root, 'glob', { pattern: '*' }, { signal: controller.signal }), /cancelled/);
});
test('concurrent workers are bounded, then resources recover after cancellation', async () => {
  const root = setup(); put(root, 'bad.txt', 'a'.repeat(100000) + '!'); const controller = new AbortController();
  const calls = [1, 2].map(() => search(root, 'grep', { pattern: '(a+)+$' }, { signal: controller.signal }));
  const completed = Promise.allSettled(calls);
  await assert.rejects(search(root, 'glob', { pattern: '*' }), /busy/);
  controller.abort(); assert.ok((await completed).every(item => item.status === 'rejected'));
  assert.equal((await search(root, 'glob', { pattern: '*' })).paths.length, 1);
});
test('actual Cordis ToolsService and native root registry register only phone glob/grep and execute them', async () => {
  const root = setup(); put(root, 'a.txt', 'hello'); process.env.HDCCTL_WORKSPACE_ROOT = root; delete process.env.HDCCTL_AGENT_ROOT;
  const ctx = new Context();
  ctx.provide('systemPrompt', { tools() {}, section() {} });
  ctx.provide('workingDirectory', { ensure: async () => root });
  try {
    ctx.plugin(ToolsService); ctx.plugin(nativeRegistry); ctx.plugin(plugin);
    for (let i = 0; i < 100 && (!ctx.get('tools') || ctx.get('tools').getAll().length !== 2); i++) await new Promise(resolve => setTimeout(resolve, 10));
    const registered = ctx.tools.getAll(); assert.deepEqual(registered.map(tool => tool.name).sort(), ['glob', 'grep']);
    const grep = registered.find(tool => tool.name === 'grep');
    const result = await grep.execute({ pattern: 'hello' }, { signal: new AbortController().signal });
    assert.match(result.text, /a.txt:1: hello/); assert.equal(result.complete, true);
    await assert.rejects(grep.execute({ pattern: 'x' }, { signal: new AbortController().signal, environment: { id: 'remote' } }), /only supports/);
  } finally { await ctx[Context.root].fiber.dispose(); }
});

(async () => {
  try {
    plugin = await import(pathToFileURL(path.join(pluginDir, 'fs-search-tools.mjs'))); ({ executeSearch } = plugin);
    ({ Context } = await import(pathToFileURL(path.join(runtime, 'node_modules/@deepseek-ai/cordis/lib/index.js'))));
    ({ ToolsService } = await import(pathToFileURL(path.join(runtime, 'node_modules/@deepseek-ai/dsh-tools/lib/index.js'))));
    nativeRegistry = await import(pathToFileURL(path.join(runtime, 'node_modules/@deepseek-ai/dsh-tool-registry-native/lib/index.js')));
    for (const [name, run] of tests) { await run(); console.log('PASS ' + name); }
    console.log(`${tests.length} phone search / real DSH registry scenarios passed.`);
  } finally {
    assert.equal(path.dirname(path.resolve(pluginDir)), runtime); assert.ok(path.basename(pluginDir).startsWith('.test-agent-search-'));
    assert.equal(path.dirname(path.resolve(temporary)), path.resolve(os.tmpdir())); assert.ok(path.basename(temporary).startsWith('hdcctl-search-'));
    fs.rmSync(pluginDir, { recursive: true, force: true }); fs.rmSync(temporary, { recursive: true, force: true });
  }
})().catch(error => { console.error(error); process.exitCode = 1; });
