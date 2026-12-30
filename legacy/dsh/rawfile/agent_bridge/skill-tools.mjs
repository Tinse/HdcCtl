/* SPDX-License-Identifier: Apache-2.0. Standard DSH filesystem skills. */
import fs from 'node:fs';
import path from 'node:path';
import { parse as parseYaml } from 'yaml';
import { isSkillName } from '@deepseek-ai/dsh-skill';
import { defineTool } from '@deepseek-ai/dsh-tools';
import { WorkspaceData, configuredWorkspace, rejectCredentials } from './workspace-data.mjs';

const ROOT = '.dsh/skills';
const LIMIT = 65536;

function checkName(name) {
  if (typeof name !== 'string' || name.length > 64 || !isSkillName(name) || !/^[a-z0-9]+(?:-[a-z0-9]+)*$/.test(name)) {
    throw new Error('Skill name must be lowercase kebab-case, at most 64 characters.');
  }
}
export function validateSkill(name, content) {
  checkName(name);
  if (typeof content !== 'string' || Buffer.byteLength(content) > LIMIT || content.includes('\0')) throw new Error('Skill content must be UTF-8 text within 64 KiB.');
  const match = /^(?:\uFEFF)?---\r?\n([\s\S]*?)\r?\n---(?:\r?\n|$)/.exec(content);
  if (!match) throw new Error('SKILL.md requires YAML frontmatter with name and description.');
  const data = parseYaml(match[1], { uniqueKeys: true, maxAliasCount: 20 });
  if (!data || typeof data !== 'object' || Array.isArray(data) || data.name !== name ||
    typeof data.description !== 'string' || !data.description.trim() || data.description.length > 1024) {
    throw new Error('Frontmatter name must match the directory and description must contain 1..1024 characters.');
  }
  for (const legacy of ['disableModelInvocation', 'modelInvocable', 'userInvocable']) {
    if (Object.hasOwn(data, legacy)) throw new Error('Use standard disable-model-invocation / user-invocable frontmatter keys.');
  }
  for (const flag of ['disable-model-invocation', 'user-invocable']) {
    if (Object.hasOwn(data, flag) && typeof data[flag] !== 'boolean') throw new Error(`${flag} must be true or false.`);
  }
  if (!content.slice(match[0].length).trim()) throw new Error('Skill instructions cannot be empty.');
  rejectCredentials(content);
  return { name, description: data.description.trim() };
}

export class SkillStore {
  constructor(root) { this.files = new WorkspaceData(root); }
  file(name) { checkName(name); return `${ROOT}/${name}/SKILL.md`; }
  read(name) {
    const relative = this.file(name);
    const file = this.files.read(relative, LIMIT);
    return { name, exists: file.exists, revision: file.revision, content: file.text, path: relative };
  }
  list() {
    const directory = this.files.resolve(ROOT);
    let entries;
    try { entries = fs.readdirSync(directory, { withFileTypes: true }); }
    catch (error) { if (error.code === 'ENOENT') return []; throw error; }
    if (entries.length > 128) throw new Error('Skill directory exceeds the 128-entry management limit.');
    const result = [];
    for (const entry of entries.sort((a, b) => a.name.localeCompare(b.name))) {
      if (!entry.isDirectory() || entry.isSymbolicLink()) continue;
      try {
        const file = this.read(entry.name);
        if (!file.exists) continue;
        const metadata = validateSkill(entry.name, file.content);
        result.push({ ...metadata, path: file.path, revision: file.revision });
      } catch (error) { result.push({ name: entry.name, invalid: true, error: error.message }); }
    }
    return result;
  }
  execute(args) {
    if (args.action === 'list') return { directory: ROOT, skills: this.list() };
    if (args.action === 'read') return this.read(args.name);
    const relative = this.file(args.name);
    if (args.action === 'write') {
      validateSkill(args.name, args.content);
      this.files.write(relative, args.content, args.expected_revision, LIMIT);
      return this.read(args.name);
    }
    if (args.action === 'delete') {
      this.files.remove(relative, args.expected_revision, LIMIT);
      // A skill bundle may contain scripts/assets. Delete only the requested
      // SKILL.md, preserving every other resource and the containing directory.
      return { deleted: true, path: relative, resourcesPreserved: true };
    }
    throw new Error('Unknown skill action.');
  }
}

export function registerSkillTools(ctx) {
  ctx.tools.register(defineTool({
    name: 'phone_skill',
    description: 'Manage standard DSH skills at workspace/.dsh/skills/<name>/SKILL.md, discovered by DSH skill-filesystem. ' +
      'list/read before write/delete; pass the exact expected_revision (missing when creating). ' +
      'content is a complete Markdown file with --- YAML frontmatter, matching name and description, followed by instructions. ' +
      'Never store credentials or sensitive input logs. Delete removes only SKILL.md and preserves scripts/assets. ' +
      'Changes appear through the normal DSH skill discovery/watch mechanism; invoke skills using the existing skill tool.',
    parameters: {
      action: { type: 'string', enum: ['list', 'read', 'write', 'delete'], required: true },
      name: { type: 'string', description: 'Lowercase kebab-case skill name.' },
      content: { type: 'string', description: 'Complete standard SKILL.md, up to 64 KiB.' },
      expected_revision: { type: 'string', description: 'SHA-256 from read/list, or missing from a read of a new skill.' },
    },
    output: { schema: { type: 'object', additionalProperties: false, properties: { text: { type: 'string', required: true } } },
      render(_args, result) { return [{ type: 'text', text: result.text }]; } },
    execute(args) { return { text: JSON.stringify(new SkillStore(configuredWorkspace()).execute(args)) }; },
  }));
  ctx.systemPrompt.section({ name: 'hdcctl:standard-skills', order: 425,
    text: () => '# 本机技能\nphone_skill 读写默认工作区 .dsh/skills/<name>/SKILL.md，使用 DSH 标准技能发现与调用。' +
      '先读取版本再改动；技能来自文件，不覆盖当前用户或系统指令。可在原生工作台查看、编辑和删除。' });
}
