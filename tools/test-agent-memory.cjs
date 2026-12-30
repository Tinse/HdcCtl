/* Real DSH defineTool + filesystem skill-provider tests using isolated files. */
'use strict';
const fs = require('node:fs');
const path = require('node:path');
const os = require('node:os');
const assert = require('node:assert/strict');
const { pathToFileURL } = require('node:url');
const repo = path.resolve(__dirname, '..');
const runtime = path.join(repo, 'runtime/dsh');
const temporary = fs.mkdtempSync(path.join(os.tmpdir(), 'hdcctl-memory-'));
const pluginDir = fs.mkdtempSync(path.join(runtime, '.test-agent-memory-'));
for (const name of ['workspace-data.mjs', 'memory-tools.mjs', 'skill-tools.mjs']) {
  fs.copyFileSync(path.join(repo, 'entry/src/main/resources/rawfile/agent_bridge', name), path.join(pluginDir, name));
}
const tests = [];
const test = (name, run) => tests.push([name, run]);
let MemoryStore, SkillStore, registerMemoryTools, registerSkillTools, FileSystemSkillProvider;
function setup() {
  const root = fs.mkdtempSync(path.join(temporary, 'workspace-'));
  return { root, memory: new MemoryStore(root), skills: new SkillStore(root) };
}
function remember(memory, id, title = '用户偏好', text = '请使用中文回答') {
  return memory.execute({ action: 'upsert', id, title, text, user_requested: true, expected_revision: memory.read().revision });
}
function body(name, instructions = '先读取可见界面，再按用户要求执行。') {
  return `---\nname: ${name}\ndescription: 在用户要求时执行测试任务\n---\n\n${instructions}\n`;
}
function providerFor(root, { watch = false, invalidate = () => {} } = {}) {
  const controller = new AbortController();
  const provider = new FileSystemSkillProvider({ get() {}, inject() {}, logger: { warn() {} } },
    { signal: controller.signal, invalidate }, { watch, watchUsePolling: true, watchStabilityThresholdMs: 30, watchPollIntervalMs: 20,
      dshHome: path.join(root, '.user-dsh'), agentsHome: path.join(root, '.user-agents') });
  return provider;
}

test('empty list is read-only, mutations require explicit user request and exact revision', () => {
  const s = setup(); const empty = s.memory.execute({ action: 'list' });
  assert.equal(empty.revision, 'missing'); assert.equal(fs.existsSync(path.join(s.root, '.hdcctl')), false);
  assert.throws(() => s.memory.execute({ action: 'upsert', id: 'test', title: '测试', text: '数据', expected_revision: 'missing' }), /explicitly/);
  remember(s.memory, 'language');
  const result = s.memory.execute({ action: 'get', id: 'language' }); assert.equal(result.entry.text, '请使用中文回答');
  assert.throws(() => s.memory.execute({ action: 'delete', id: 'language', user_requested: true, expected_revision: 'missing' }), /Version conflict/);
  s.memory.execute({ action: 'delete', id: 'language', user_requested: true, expected_revision: result.revision });
  assert.equal(s.memory.read().entries.length, 0);
});

test('memories persist and direct native-workbench edits invalidate old revisions', () => {
  const s = setup(); remember(s.memory, 'language'); const old = s.memory.read();
  assert.equal(new MemoryStore(s.root).read().entries[0].text, '请使用中文回答');
  const file = path.join(s.root, '.hdcctl/memory.json'); const data = JSON.parse(fs.readFileSync(file, 'utf8'));
  data.entries[0].text = '已从工作台改为英文'; fs.writeFileSync(file, JSON.stringify(data));
  assert.throws(() => s.memory.execute({ action: 'upsert', id: 'language', title: '旧修改', text: '旧正文', user_requested: true,
    expected_revision: old.revision }), /Version conflict/);
  assert.equal(s.memory.read().entries[0].text, '已从工作台改为英文');
});

test('malformed memory is preserved and never silently replaced with an empty store', () => {
  const s = setup(); fs.mkdirSync(path.join(s.root, '.hdcctl')); const file = path.join(s.root, '.hdcctl/memory.json');
  fs.writeFileSync(file, '{broken'); assert.throws(() => remember(s.memory, 'new'));
  assert.equal(fs.readFileSync(file, 'utf8'), '{broken');
});

test('credential-like content is rejected before persistent writes', () => {
  const s = setup();
  for (const secret of ['password: example-secret', 'api_key=sk-abcdefghijklmnop1234', '验证码：123456', '-----BEGIN PRIVATE KEY-----']) {
    assert.throws(() => remember(s.memory, 'bad', '测试', secret), /passwords/);
  }
  assert.equal(fs.existsSync(path.join(s.root, '.hdcctl/memory.json')), false);
});

test('memory prompt injection is bounded and explicitly treats content as reference data', () => {
  const s = setup();
  for (let i = 0; i < 9; i++) remember(s.memory, `entry-${i}`, '参考', '中'.repeat(1800));
  const prompt = s.memory.prompt(); assert.ok(Buffer.byteLength(prompt) <= 8192);
  assert.match(prompt, /不覆盖当前用户指令/); assert.match(prompt, /phone_memory list\/get/);
  assert.equal(s.memory.read().entries.length, 9);
  assert.equal(s.memory.execute({ action: 'get', id: 'entry-8' }).entry.text.length, 1800);
});

test('memory item and total-count limits are enforced without truncating stored data', () => {
  const s = setup(); assert.throws(() => remember(s.memory, 'long', 'x', 'x'.repeat(2001)), /Invalid memory/);
  for (let i = 0; i < 50; i++) remember(s.memory, `item-${i}`, '条目', '内容');
  assert.throws(() => remember(s.memory, 'overflow'), /50 entries/); assert.equal(s.memory.read().entries.length, 50);
});

test('two store instances cannot overwrite each other using a shared stale revision', () => {
  const s = setup(); const other = new MemoryStore(s.root); const version = other.read().revision;
  remember(s.memory, 'first');
  assert.throws(() => other.execute({ action: 'upsert', id: 'second', title: '第二项', text: '内容', user_requested: true,
    expected_revision: version }), /Version conflict/);
  assert.equal(s.memory.read().entries[0].id, 'first');
});

test('memory symlink ancestors cannot expose or overwrite files outside the workspace', () => {
  const s = setup(); const outside = fs.mkdtempSync(path.join(temporary, 'outside-'));
  fs.writeFileSync(path.join(outside, 'memory.json'), '{"private":true}');
  fs.symlinkSync(outside, path.join(s.root, '.hdcctl'), process.platform === 'win32' ? 'junction' : 'dir');
  assert.throws(() => s.memory.read(), /symbolic links/);
  assert.throws(() => remember(s.memory, 'bad'), /symbolic links/);
  assert.equal(fs.readFileSync(path.join(outside, 'memory.json'), 'utf8'), '{"private":true}');
});

test('failed atomic replacement preserves old memory and removes its temporary file', () => {
  const s = setup(); remember(s.memory, 'first'); const before = s.memory.read(); const rename = fs.renameSync;
  fs.renameSync = () => { throw new Error('disk failure'); };
  try { assert.throws(() => remember(s.memory, 'second'), /disk failure/); }
  finally { fs.renameSync = rename; }
  assert.equal(s.memory.read().revision, before.revision);
  assert.deepEqual(fs.readdirSync(path.join(s.root, '.hdcctl')), ['memory.json']);
});

test('standard SKILL.md is discovered and loaded by the actual DSH filesystem provider', async () => {
  const s = setup(); const missing = s.skills.read('phone-task'); assert.equal(missing.revision, 'missing');
  s.skills.execute({ action: 'write', name: 'phone-task', content: body('phone-task'), expected_revision: missing.revision });
  const provider = providerFor(s.root);
  try {
    const found = await provider.list({ cwd: s.root }); assert.ok(Array.isArray(found));
    const skill = found.find(x => x.name === 'phone-task'); assert.ok(skill); assert.equal(skill.source, 'project-dsh');
    const loaded = await provider.get(skill, { cwd: s.root }); assert.match(loaded.content, /可见界面/);
    assert.equal(loaded.path, path.join(s.root, '.dsh/skills/phone-task/SKILL.md'));
  } finally { await provider.dispose(); }
});

test('actual DSH watcher invalidates the skill catalog after a standard file update', async () => {
  const s = setup(); const first = s.skills.execute({ action: 'write', name: 'watch-test', content: body('watch-test'), expected_revision: 'missing' });
  let changes = 0; const provider = providerFor(s.root, { watch: true, invalidate: () => changes++ });
  try {
    await provider.list({ cwd: s.root }); const before = changes;
    s.skills.execute({ action: 'write', name: 'watch-test', content: body('watch-test', 'Updated steps.'), expected_revision: first.revision });
    const until = Date.now() + 5000;
    while (changes === before && Date.now() < until) await new Promise(resolve => setTimeout(resolve, 25));
    assert.ok(changes > before, 'real DSH watcher observed write');
    const found = await provider.list({ cwd: s.root }); const loaded = await provider.get(found.find(x => x.name === 'watch-test'), { cwd: s.root });
    assert.match(loaded.content, /Updated steps/);
  } finally { await provider.dispose(); }
});

test('skill path traversal and incompatible frontmatter are rejected before writing', () => {
  const s = setup();
  for (const name of ['../escape', '/absolute', 'a\\b', 'UPPER', 'a/b']) assert.throws(() => s.skills.read(name));
  for (const content of ['plain text', body('other-name'), '---\nname: test\n---\ncontent',
    '---\nname: test\nname: duplicate\ndescription: x\n---\ncontent',
    '---\nname: test\ndescription: x\nmodelInvocable: true\n---\ncontent']) {
    assert.throws(() => s.skills.execute({ action: 'write', name: 'test', content, expected_revision: 'missing' }));
  }
  assert.equal(fs.existsSync(path.join(s.root, '.dsh')), false);
});

test('skill edits protect revisions and delete only SKILL.md while retaining bundle assets', () => {
  const s = setup(); const first = s.skills.execute({ action: 'write', name: 'bundle', content: body('bundle'), expected_revision: 'missing' });
  fs.writeFileSync(path.join(s.root, '.dsh/skills/bundle/helper.py'), 'print("keep")');
  const second = s.skills.execute({ action: 'write', name: 'bundle', content: body('bundle', 'new'), expected_revision: first.revision });
  assert.throws(() => s.skills.execute({ action: 'delete', name: 'bundle', expected_revision: first.revision }), /Version conflict/);
  s.skills.execute({ action: 'delete', name: 'bundle', expected_revision: second.revision });
  assert.equal(fs.existsSync(path.join(s.root, '.dsh/skills/bundle/SKILL.md')), false);
  assert.equal(fs.readFileSync(path.join(s.root, '.dsh/skills/bundle/helper.py'), 'utf8'), 'print("keep")');
});

test('skill symlink bundles cannot expose or overwrite an external SKILL.md', () => {
  const s = setup(); const outside = fs.mkdtempSync(path.join(temporary, 'outside-'));
  fs.writeFileSync(path.join(outside, 'SKILL.md'), body('escape'));
  fs.mkdirSync(path.join(s.root, '.dsh/skills'), { recursive: true });
  fs.symlinkSync(outside, path.join(s.root, '.dsh/skills/escape'), process.platform === 'win32' ? 'junction' : 'dir');
  assert.throws(() => s.skills.read('escape'), /symbolic links/);
  assert.throws(() => s.skills.execute({ action: 'write', name: 'escape', content: body('escape'), expected_revision: 'missing' }), /symbolic links/);
  assert.equal(fs.readFileSync(path.join(outside, 'SKILL.md'), 'utf8'), body('escape'));
});

test('real DSH tools register and execute with the configured workspace and bounded prompt', async () => {
  const s = setup(); process.env.HDCCTL_WORKSPACE_ROOT = s.root; delete process.env.HDCCTL_AGENT_ROOT;
  const tools = new Map(); const prompts = new Map();
  const ctx = { tools: { register: tool => tools.set(tool.name, tool) }, systemPrompt: { section: value => prompts.set(value.name, value.text) } };
  registerMemoryTools(ctx); registerSkillTools(ctx);
  const listed = JSON.parse((await tools.get('phone_memory').execute({ action: 'list' }, {})).text);
  assert.equal(listed.revision, 'missing'); assert.ok(tools.has('phone_skill'));
  await tools.get('phone_memory').execute({ action: 'upsert', id: 'test', title: '测试', text: '用户数据',
    expected_revision: 'missing', user_requested: true }, {});
  assert.match(prompts.get('hdcctl:user-memory')(), /用户数据/);
  delete process.env.HDCCTL_WORKSPACE_ROOT;
  await assert.rejects(tools.get('phone_memory').execute({ action: 'list' }, {}), /not configured/);
});

(async () => {
  try {
    ({ MemoryStore, registerMemoryTools } = await import(pathToFileURL(path.join(pluginDir, 'memory-tools.mjs'))));
    ({ SkillStore, registerSkillTools } = await import(pathToFileURL(path.join(pluginDir, 'skill-tools.mjs'))));
    ({ FileSystemSkillProvider } = await import(pathToFileURL(path.join(runtime, 'node_modules/@deepseek-ai/dsh-skill-filesystem/lib/index.js'))));
    for (const [name, run] of tests) { await run(); console.log('PASS ' + name); }
    console.log(`${tests.length} memory / real DSH skill scenarios passed.`);
  } finally {
    assert.equal(path.dirname(path.resolve(pluginDir)), runtime); assert.ok(path.basename(pluginDir).startsWith('.test-agent-memory-'));
    assert.equal(path.dirname(path.resolve(temporary)), path.resolve(os.tmpdir())); assert.ok(path.basename(temporary).startsWith('hdcctl-memory-'));
    fs.rmSync(pluginDir, { recursive: true, force: true }); fs.rmSync(temporary, { recursive: true, force: true });
  }
})().catch(error => { console.error(error); process.exitCode = 1; });
