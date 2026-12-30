'use strict';
// HarmonyOS has no published node-addon-require-builtin native binary.
// The embedded host explicitly starts Node with --expose-internals, so the same
// builtins can be loaded without a platform N-API addon. Keep upstream licenses
// in the packaged dependency; do not pretend a native binary was loaded.
if (!process.execArgv.includes('--expose-internals')) {
  throw new Error('HdcCtl DSH requires the host --expose-internals option.');
}
exports.requireBuiltin = id => require(id);
exports.isAllowedInternalId = id => typeof id === 'string' && id.startsWith('internal/');
exports.getBindingInfo = () => ({ implementation: 'hdcctl-exposed-internals', native: false });
exports.default = exports;
