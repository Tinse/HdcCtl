import { defineTool, ToolArgsError } from '@deepseek-ai/dsh-tools';
import { getDshRuntimeVersion } from '@deepseek-ai/dsh-app-boot';

export const inject = ['tools', 'pluginManager'];
const READ_ACTIONS = ['list_plugins', 'list_bundles', 'list_version_exemptions'];
function project(row) {
  // Never include plugin configuration, icons or install targets in tool output.
  const result = {};
  for (const key of ['entryId', 'moduleName', 'enabled', 'fiberPhase', 'diagnostic',
    'name', 'version', 'description', 'official', 'availability', 'installed', 'optional']) {
    const value = row[key];
    if (typeof value === 'string') result[key] = value.slice(0, 2000);
    else if (typeof value === 'boolean' || value === null) result[key] = value;
  }
  return result;
}
export function apply(ctx) {
  ctx.tools.register(defineTool({
    name: 'plugin_manager',
    description: 'Read-only phone plugin inventory: list local plugins, bundles, or version exemptions. ' +
      'Installing, removing, updating, enabling/disabling plugins and pnpm registry operations are unavailable ' +
      'in this phone runtime. Use app updates for compatible runtime packages. This does not modify model/settings configuration.',
    parameters: {
      action: { type: 'string', required: true, enum: READ_ACTIONS },
      offset: { type: 'integer', description: 'Non-negative page offset; default 0.' },
      limit: { type: 'integer', description: 'Page size 1..25; default 25.' },
    },
    output: { schema: { type: 'string' }, render: (_args, value) => [{ type: 'text', text: value }] },
    async execute(args, exec) {
      if (!READ_ACTIONS.includes(args.action)) throw new ToolArgsError(['Phone plugin management is read-only; this action is unavailable.']);
      const offset = args.offset ?? 0, limit = args.limit ?? 25;
      if (!Number.isSafeInteger(offset) || offset < 0 || !Number.isInteger(limit) || limit < 1 || limit > 25) {
        throw new ToolArgsError(['offset must be a non-negative safe integer and limit must be 1..25']);
      }
      exec.signal.throwIfAborted();
      let rows;
      if (args.action === 'list_version_exemptions') {
        const listing = ctx.pluginManager.listVersionExemptions();
        rows = Object.entries(listing.exemptions).map(([name, versions]) => ({ name, versions }));
      } else {
        rows = await (args.action === 'list_plugins' ? ctx.pluginManager.listPlugins() : ctx.pluginManager.listBundles());
        rows = rows.map(project);
      }
      exec.signal.throwIfAborted();
      const entries = rows.slice(offset, offset + limit);
      const result = JSON.stringify({ readOnly: true, runtimeVersion: getDshRuntimeVersion(), entries,
        total: rows.length, nextOffset: offset + entries.length < rows.length ? offset + entries.length : null });
      if (Buffer.byteLength(result, 'utf8') > 65536) throw new Error('Plugin inventory page is too large; use a smaller limit.');
      return result;
    },
    presentCall: args => ({ card: 'generic', title: 'Read phone plugin inventory', kind: 'read', rawInput: args }),
  }));
}
