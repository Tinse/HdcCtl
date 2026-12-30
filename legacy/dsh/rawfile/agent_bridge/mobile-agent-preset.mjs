import AgentPreset from '@deepseek-ai/dsh-agent-preset';
import { MOBILE_RUNTIME_GUIDANCE } from './mobile-runtime-guidance.mjs';

const SEARCH = '@deepseek-ai/dsh-tool-fs-search';
const DESKTOP_PROCESS_TOOLS = new Set([
  '@deepseek-ai/dsh-workflow-ptc', '@deepseek-ai/dsh-tool-workflow', '@deepseek-ai/dsh-tool-registry-ptc',
  '@deepseek-ai/dsh-tool-bash', '@deepseek-ai/dsh-tool-pwsh',
  '@deepseek-ai/dsh-terminal', '@deepseek-ai/dsh-terminal-bash',
  '@deepseek-ai/dsh-tool-bash-persistent', '@deepseek-ai/dsh-tool-pwsh-persistent',
  '@deepseek-ai/dsh-tool-document',
]);

export function mobilePresetPlugins(rows) {
  if (!Array.isArray(rows)) throw new Error('Mobile Agent preset requires an entry list.');
  return rows.map(original => {
    const row = { ...original };
    if (row.name === SEARCH) {
      row.name = new URL('./fs-search-tools.mjs', import.meta.url).href;
      delete row.config;
    }
    if (DESKTOP_PROCESS_TOOLS.has(row.name)) row.disabled = true;
    if (row.name === '@deepseek-ai/dsh-plugin-manager/tools') {
      row.name = new URL('./mobile-plugin-tools.mjs', import.meta.url).href;
      delete row.config;
    }
    if (row.group === true && Array.isArray(row.config)) row.config = mobilePresetPlugins(row.config);
    return row;
  });
}

export default class MobileAgentPreset extends AgentPreset {
  constructor(ctx, config) {
    const plugins = mobilePresetPlugins(config.plugins);
    // Upstream minimal delegates ordinary file work to its persistent shell.
    // Once that unavailable phone backend is removed, restore only this
    // preset's canonical filesystem row; keep other/custom presets untouched.
    if (config.id === 'minimal') {
      for (const row of plugins) {
        if (row.id === 'tool-fs' && row.name === '@deepseek-ai/dsh-tool-fs') {
          row.config = { ...row.config, read: true, write: true, edit: true };
        }
        // The shipped complete persona replaces all systemPrompt sections.
        // Keep its complete prompt while including the same phone constraints.
        if (row.id === 'persona' && row.name === '@deepseek-ai/dsh-persona' &&
            row.config?.complete === true && typeof row.config.prefix === 'string') {
          row.config = { ...row.config, prefix: row.config.prefix + '\n\n' + MOBILE_RUNTIME_GUIDANCE };
        }
      }
    }
    plugins.push({ id: 'hdcctl-mobile-runtime-guidance',
      name: new URL('./mobile-runtime-guidance.mjs', import.meta.url).href });
    super(ctx, { ...config, plugins,
      description: [config.description,
        '手机模式：工作区搜索和 Node worker 可用；桌面 Shell/PTY、PTC/workflow、Office 转换和插件安装不可用。'].filter(Boolean).join('\n') });
  }
}
