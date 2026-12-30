/* SPDX-License-Identifier: Apache-2.0
 * DSH plugin for HdcCtl's existing MCP tool registry. Plugin/attachment/lifecycle
 * integration adapted from shuwei-ai/swai swai-tools.mjs, commit
 * cf77620bb6912bea1041b2d3b1082121ff2431d3. All device and script operations
 * continue to use HdcCtl's authoritative implementations and version checks.
 */
import fs from 'node:fs';
import path from 'node:path';
import { randomUUID } from 'node:crypto';
import { Context } from '@deepseek-ai/cordis';
import { defineTool } from '@deepseek-ai/dsh-tools';
import { bridgeConfig, dispatchAgentTool, getHostControl, acknowledgeTaskCancellation } from './bridge-client.mjs';
import { registerBrowserTools } from './browser-tools.mjs';
import { registerCalendarTools } from './calendar-tools.mjs';
import { registerJavaScriptTools } from './javascript-tools.mjs';
import { registerPythonTools } from './python-tools.mjs';
import { registerMemoryTools } from './memory-tools.mjs';
import { registerSkillTools } from './skill-tools.mjs';
import { registerSshTools } from './ssh-tools.mjs';

export const name = 'hdcctl-mobile-tools';
export const inject = ['tools', 'systemPrompt'];
const MAX_FILE_BYTES = 16 * 1024 * 1024;
const RESULT_SCHEMA = {
  type: 'object', additionalProperties: false,
  properties: {
    text: { type: 'string', required: true },
    path: { type: 'string' },
    image: {
      type: 'object', additionalProperties: false,
      properties: {
        attachmentId: { type: 'string', required: true },
        mediaType: { type: 'string', required: true },
        bytes: { type: 'integer', required: true },
        width: { type: 'integer', required: true },
        height: { type: 'integer', required: true },
        name: { type: 'string' },
      }
    },
  }
};

/** Convert object-level JSON Schema required arrays to DSH per-field flags. */
export function convertParameters(schema) {
  if (!schema || schema.type !== 'object' || !schema.properties || Array.isArray(schema.properties)) {
    throw new Error('Invalid HdcCtl MCP parameter schema.');
  }
  const required = new Set(Array.isArray(schema.required) ? schema.required : []);
  return Object.fromEntries(Object.entries(schema.properties).map(([key, value]) => {
    if (!value || typeof value !== 'object' || Array.isArray(value)) throw new Error(`Invalid parameter ${key}.`);
    const field = convertValue(value);
    if (required.has(key)) field.required = true;
    return [key, field];
  }));
}

function convertValue(value) {
  const field = { ...value };
  delete field.required;
  // DSH's value-schema DSL does not accept numeric bounds. Keep them in the
  // authoritative MCP schema, describe them to the model, and enforce them
  // again immediately before dispatch rather than relying on the Web frontend.
  const bounds = [];
  for (const [key, label] of [['minimum', '>='], ['maximum', '<='],
    ['exclusiveMinimum', '>'], ['exclusiveMaximum', '<'], ['multipleOf', 'multiple of']]) {
    if (!Object.hasOwn(field, key)) continue;
    if (!['integer', 'number'].includes(field.type) || !Number.isFinite(field[key]) ||
      (key === 'multipleOf' && field[key] <= 0)) throw new Error(`Invalid numeric constraint ${key}.`);
    bounds.push(`${label} ${field[key]}`);
    delete field[key];
  }
  if (bounds.length) field.description = [field.description,
    `Value constraints (enforced by the phone tools): ${bounds.join(', ')}.`].filter(Boolean).join(' ');
  if (field.type === 'object' && field.properties) field.properties = convertParameters(value);
  if (field.type === 'array' && field.items) field.items = convertValue(field.items);
  return field;
}

function validateNumericConstraints(schema, value, location = 'arguments') {
  if (schema.type === 'object' && value && typeof value === 'object' && !Array.isArray(value)) {
    for (const [key, child] of Object.entries(schema.properties || {})) {
      if (Object.hasOwn(value, key)) validateNumericConstraints(child, value[key], `${location}.${key}`);
    }
  } else if (schema.type === 'array' && Array.isArray(value) && schema.items) {
    value.forEach((item, index) => validateNumericConstraints(schema.items, item, `${location}[${index}]`));
  } else if (['integer', 'number'].includes(schema.type) && typeof value === 'number') {
    if (!Number.isFinite(value) ||
      (schema.minimum !== undefined && value < schema.minimum) ||
      (schema.maximum !== undefined && value > schema.maximum) ||
      (schema.exclusiveMinimum !== undefined && value <= schema.exclusiveMinimum) ||
      (schema.exclusiveMaximum !== undefined && value >= schema.exclusiveMaximum) ||
      (schema.multipleOf !== undefined && Math.abs(value / schema.multipleOf - Math.round(value / schema.multipleOf)) > 1e-10)) {
      throw new Error(`${location} is outside the numeric constraints of the phone tool.`);
    }
  }
}

export function loadManifest() {
  const agentRoot = process.env.HDCCTL_AGENT_ROOT;
  const configured = process.env.HDCCTL_TOOL_MANIFEST || (agentRoot && path.join(agentRoot, 'bridge', 'mcp-tools.json'));
  if (!configured) throw new Error('HDCCTL_TOOL_MANIFEST / HDCCTL_AGENT_ROOT is missing.');
  const manifestPath = fs.realpathSync(configured);
  if (fs.statSync(manifestPath).size > 1024 * 1024) throw new Error('HdcCtl tool manifest is too large.');
  const manifest = JSON.parse(fs.readFileSync(manifestPath, 'utf8'));
  if (manifest.version !== 1 || !Array.isArray(manifest.tools) || manifest.tools.length === 0 || manifest.tools.length > 256) {
    throw new Error('Unsupported or empty HdcCtl tool manifest.');
  }
  const expectedRoot = fs.realpathSync(path.join(path.dirname(manifestPath), 'results'));
  if (fs.realpathSync(manifest.resultsRoot) !== expectedRoot) throw new Error('Unexpected HdcCtl result directory.');
  const names = new Set();
  for (const entry of manifest.tools) {
    const fn = entry?.function;
    if (entry?.type !== 'function' || !fn || !/^[a-z][a-z0-9_]{0,63}$/.test(fn.name) || names.has(fn.name)) {
      throw new Error('Invalid or duplicate HdcCtl tool name.');
    }
    names.add(fn.name);
    convertParameters(fn.parameters);
  }
  return { ...manifest, resultsRoot: expectedRoot };
}

function checkedResultPath(candidate, root) {
  if (typeof candidate !== 'string' || !path.isAbsolute(candidate)) throw new Error('Invalid HdcCtl result path.');
  const resolved = fs.realpathSync(candidate);
  if (path.dirname(resolved) !== root || !/^hdc-\d+-[a-f0-9-]+\.(json|jpg)$/i.test(path.basename(resolved))) {
    throw new Error('HdcCtl result path is outside the shared result directory.');
  }
  const stat = fs.statSync(resolved);
  if (!stat.isFile() || stat.size > MAX_FILE_BYTES) throw new Error('Invalid or oversized HdcCtl result file.');
  return resolved;
}

function removeResult(file) {
  try { fs.unlinkSync(file); } catch {}
}

export function readPayload(raw, resultsRoot) {
  let payload = JSON.parse(raw);
  if (payload?.version !== 1) throw new Error('Unsupported HdcCtl result version.');
  if (payload.payloadPath) {
    const file = checkedResultPath(payload.payloadPath, resultsRoot);
    try { payload = JSON.parse(fs.readFileSync(file, 'utf8')); }
    finally { removeResult(file); }
  }
  if (payload?.version !== 1 || typeof payload.text !== 'string' || typeof payload.isError !== 'boolean') {
    throw new Error('Invalid HdcCtl result payload.');
  }
  if (payload.imagePath) payload.imagePath = checkedResultPath(payload.imagePath, resultsRoot);
  return payload;
}

async function imageOutput(ctx, payload, exec) {
  const output = { text: payload.text };
  if (!payload.imagePath) return output;
  output.path = payload.imagePath;
  const attachments = ctx.get('attachments');
  const llm = ctx.get('llm');
  const config = exec?.agent?.session?.requestHeader?.()?.config;
  const provider = config?.provider ?? exec?.agent?.options?.provider;
  const model = config?.model ?? exec?.agent?.options?.model;
  try {
    let visual = false;
    if (attachments?.saveImage && llm?.resolveModelInfo && provider && model) {
      const info = await llm.resolveModelInfo(provider, model, exec?.signal);
      visual = info?.inputModalities?.includes('image') === true;
    }
    if (!visual) {
      output.text += `\n截图文件：${payload.imagePath}。当前模型未启用图像输入，可使用 hdc_get_ui_tree。`;
      return output;
    }
    const ref = await attachments.saveImage({
      data: fs.readFileSync(payload.imagePath), mediaType: payload.imageMimeType || 'image/jpeg',
      name: path.basename(payload.imagePath),
    });
    if (!ref || typeof ref.attachmentId !== 'string' || !ref.attachmentId ||
      typeof ref.mediaType !== 'string' || ![ref.bytes, ref.width, ref.height].every(Number.isFinite)) {
      throw new Error('Invalid image attachment reference.');
    }
    output.image = {
      attachmentId: ref.attachmentId, mediaType: ref.mediaType,
      bytes: Math.trunc(ref.bytes), width: Math.trunc(ref.width), height: Math.trunc(ref.height),
      ...(ref.name === undefined ? {} : { name: ref.name }),
    };
    // The attachment service owns the copied bytes now. Text-only fallbacks keep
    // the shared file available until host expiry rather than returning a dead path.
    removeResult(payload.imagePath);
    delete output.path;
    return output;
  } catch (error) {
    if (exec?.signal?.aborted) throw error;
    output.text += `\n截图附件暂不可用，原始文件已保留：${payload.imagePath}。可使用 hdc_get_ui_tree 继续观察。`;
    return output;
  }
}

/** Cordis 4.2: dispose the application root fiber, never process.exit(). */
export async function pollHostControl(ctx, cancelActiveTasks) {
  const control = await getHostControl();
  if (control?.stopRequested === true) {
    const root = ctx[Context.root];
    if (!root?.fiber?.dispose) throw new Error('DSH root lifecycle is unavailable; engine restart is required.');
    await root.fiber.dispose();
    return true;
  }
  const generation = control?.cancelGeneration;
  if (Number.isSafeInteger(generation) && generation > 0 &&
      Number.isSafeInteger(control.cancelAcknowledgedGeneration) && generation > control.cancelAcknowledgedGeneration) {
    if (typeof cancelActiveTasks !== 'function') throw new Error('DSH task cancellation handler is unavailable.');
    // Abort model/tool work and clear queued prompts before reopening the native
    // business-tool gate. An older acknowledgement cannot unlock a newer stop.
    await cancelActiveTasks();
    await acknowledgeTaskCancellation(generation);
  }
  return false;
}

export function apply(ctx) {
  bridgeConfig();
  registerBrowserTools(ctx);
  registerCalendarTools(ctx);
  registerJavaScriptTools(ctx);
  registerPythonTools(ctx);
  registerMemoryTools(ctx);
  registerSkillTools(ctx);
  registerSshTools(ctx);
  const manifest = loadManifest();
  for (const entry of manifest.tools) {
    const fn = entry.function;
    ctx.tools.register(defineTool({
      name: `hdc_${fn.name}`,
      description: fn.description,
      parameters: convertParameters(fn.parameters),
      timeoutMs: 300000,
      output: {
        schema: RESULT_SCHEMA,
        render(_args, value) {
          return value.image
            ? [{ type: 'text', text: value.text }, { type: 'image', attachment: value.image }]
            : [{ type: 'text', text: value.text }];
        }
      },
      async execute(args, exec) {
        validateNumericConstraints(fn.parameters, args);
        const raw = await dispatchAgentTool('hdcctl_mcp', { name: fn.name, arguments: args },
          295000, { signal: exec?.signal });
        const payload = readPayload(raw, manifest.resultsRoot);
        if (payload.isError) throw new Error(payload.text || 'HdcCtl tool failed.');
        return imageOutput(ctx, payload, exec);
      },
    }));
  }
  ctx.systemPrompt.section({
    name: 'tool:hdcctl-mobile', order: 400,
    text: () => '# HdcCtl 手机工具\n' +
      'hdc_ 工具复用当前手机的 HDC/MCP 和脚本库。脚本新建、查看、修改、删除不执行脚本且不需要无线调试。' +
      '修改或删除前读取最新 updated_at，必须传 expected_updated_at；get_script 返回完整正文，禁止用截断片段覆盖。' +
      '设备界面操作需要已授权无线调试，目标应用在手机可见界面中操作。后台保护受系统限制。' +
      '屏幕坐标以 hdc_device_info / hdc_screenshot 为准。先观察树或截图再操作，不猜测控件坐标。' +
      '保存脚本与执行 hdc_run_script 是两个独立操作。' +
      '应用私有工作区的文件使用 DSH read/write/edit、手机 glob/grep 搜索、phone_python 或 phone_javascript。' +
      '系统命令使用 hdc_shell，需已授权无线调试；应用私有工作区路径不会自动映射为 uid 2000 可访问路径。' +
      '不要假定手机存在桌面 Bash、git、npm 或 PTY，也不要通过 bash 工具操作应用私有工作区。'
  });

  const runs = new Map();
  const activeAgents = new Map();
  let activityTail = Promise.resolve();
  let disposed = false;
  const emitActivity = event => {
    // Preserve start/end ordering even when an agent finishes within one tick.
    activityTail = activityTail.catch(() => {}).then(() =>
      dispatchAgentTool('hdcctl_activity', event, 10000)).catch(error => {
      if (!disposed) console.warn('[HdcCtl] activity bridge:', error.message);
    });
  };
  ctx.on('agent/status', ({ agent, status }) => {
    if (disposed || !agent?.id) return;
    if (status === 'running' && !runs.has(agent.id)) {
      activeAgents.set(agent.id, agent);
      const runId = randomUUID();
      runs.set(agent.id, runId);
      emitActivity({ event: 'start', runId, text: 'DSH 正在思考与执行' });
    } else if (status === 'idle' && runs.has(agent.id)) {
      activeAgents.delete(agent.id);
      const runId = runs.get(agent.id);
      runs.delete(agent.id);
      emitActivity({ event: 'end', runId, text: 'DSH 本轮已结束' });
    }
  }, { global: true });
  ctx.on('agent/error', ({ agent }) => {
    if (disposed || !runs.has(agent?.id)) return;
    const runId = runs.get(agent.id);
    runs.delete(agent.id);
    activeAgents.delete(agent.id);
    emitActivity({ event: 'error', runId, text: 'DSH 本轮出错' });
  }, { global: true });

  let checkingControl = false;
  const controlTimer = setInterval(async () => {
    if (disposed || checkingControl) return;
    checkingControl = true;
    try { await pollHostControl(ctx, () => {
      for (const agent of activeAgents.values()) agent.cancel({ kind: 'user' });
    }); }
    catch (error) { if (!disposed) console.warn('[HdcCtl] control:', error.message); }
    finally { checkingControl = false; }
  }, 250);
  controlTimer.unref?.();
  return () => {
    disposed = true;
    clearInterval(controlTimer);
    for (const runId of runs.values()) emitActivity({ event: 'end', runId, text: 'DSH 已关闭' });
    runs.clear();
    activeAgents.clear();
  };
}
