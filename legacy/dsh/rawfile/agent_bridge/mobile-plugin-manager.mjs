/* Keep DSH's real local inventory, metadata and Web settings integration.
 * Phone runtime bundles are installed atomically by the app, not pnpm. This
 * same service boundary applies to Web RPCs and Agent/in-process callers. */
import UpstreamPluginManager from '@deepseek-ai/dsh-plugin-manager';
import { RemoteError } from '@deepseek-ai/dsh-typert-protocol';
export * from '@deepseek-ai/dsh-plugin-manager';

export const MOBILE_PLUGIN_UNAVAILABLE = '手机插件管理当前为只读：可查看已装插件、套件和版本例外；' +
  '此运行时不提供独立 Node/pnpm，安装、移除、升级、联网包查询及启停修改不可用。请通过应用更新获取兼容插件。';

function unavailable() {
  // Use an existing wire error code so the unmodified Web client displays the
  // diagnostic instead of turning a plain Error into an opaque internal error.
  throw new RemoteError('gateway/bad-request', MOBILE_PLUGIN_UNAVAILABLE, {});
}

export class PluginManager extends UpstreamPluginManager {
  async installBundle() { unavailable(); }
  async removeBundle() { unavailable(); }
  async updateBundle() { unavailable(); }
  async inspect() { unavailable(); }
  async listVersions() { unavailable(); }
  async registries() { unavailable(); }
  async setPluginEnabled() { unavailable(); }
  async setBundleEnabled() { unavailable(); }
  async setVersionExemption() { unavailable(); }
}
export default PluginManager;
