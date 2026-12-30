/* SPDX-License-Identifier: Apache-2.0
 * Authenticated HdcCtl <-> embedded DSH loopback transport.
 * Adapted from shuwei-ai/swai bridge-client.mjs at
 * cf77620bb6912bea1041b2d3b1082121ff2431d3. No anonymous/default-port path.
 */
import http from 'node:http';
import { randomUUID } from 'node:crypto';

// Match agent_host.cpp MAX_BODY and AgentState::MAX_ARGS_BYTES. Limits count
// serialized UTF-8 bytes, including JSON escaping, not JavaScript characters.
const MAX_REQUEST_BYTES = 512 * 1024;
const MAX_ARGS_BYTES = 256 * 1024;
const MAX_RESPONSE_BYTES = 1024 * 1024;

export function bridgeConfig() {
  const port = Number(process.env.HDCCTL_TOOL_BRIDGE_PORT);
  const token = process.env.HDCCTL_TOOL_BRIDGE_TOKEN?.trim();
  if (!Number.isInteger(port) || port < 1 || port > 65535 || !token) {
    throw new Error('HdcCtl host bridge port/token is missing or invalid. Restart the phone Agent engine.');
  }
  return { port, token };
}

function requestJson(route, body, timeoutMs, { signal, onAbort } = {}) {
  const { port, token } = bridgeConfig();
  const encoded = body === undefined ? undefined : JSON.stringify(body);
  if (encoded !== undefined && Buffer.byteLength(encoded) > MAX_REQUEST_BYTES) {
    return Promise.reject(new Error('HdcCtl bridge request body exceeds 512 KiB (serialized UTF-8). Reduce the input size.'));
  }
  if (route === '/v1/tool/execute') {
    // Validate the exact serialized snapshot that will be sent; do not invoke
    // caller-supplied toJSON twice with potentially different results.
    const args = JSON.parse(encoded).args;
    if (!args || typeof args !== 'object' || Array.isArray(args)) {
      return Promise.reject(new Error('HdcCtl bridge tool arguments must be a JSON object.'));
    }
    if (Buffer.byteLength(JSON.stringify(args)) > MAX_ARGS_BYTES) {
      return Promise.reject(new Error('HdcCtl bridge tool arguments exceed 256 KiB (serialized UTF-8). Reduce the input size.'));
    }
  }
  return new Promise((resolve, reject) => {
    let settled = false;
    let req;
    const finish = (error, value) => {
      if (settled) return;
      settled = true;
      signal?.removeEventListener('abort', abort);
      if (error) reject(error); else resolve(value);
    };
    const abort = () => {
      if (settled) return;
      onAbort?.();
      finish(new Error('HdcCtl tool request aborted.'));
      req?.destroy();
    };
    if (signal?.aborted) { abort(); return; }
    signal?.addEventListener('abort', abort, { once: true });
    try {
      req = http.request({
        hostname: '127.0.0.1', port, path: route,
        method: encoded === undefined ? 'GET' : 'POST',
        headers: {
          Authorization: `Bearer ${token}`,
          ...(encoded === undefined ? {} : {
            'Content-Type': 'application/json', 'Content-Length': Buffer.byteLength(encoded)
          })
        },
        timeout: timeoutMs,
      }, res => {
        const chunks = [];
        let size = 0;
        res.on('data', chunk => {
          size += chunk.length;
          if (size > MAX_RESPONSE_BYTES) {
            finish(new Error('HdcCtl bridge response exceeds inline limit.'));
            res.destroy();
            return;
          }
          chunks.push(chunk);
        });
        res.on('error', error => finish(error));
        res.on('end', () => {
          if (settled) return;
          if (res.statusCode < 200 || res.statusCode >= 300) {
            finish(new Error(`HdcCtl bridge rejected request (HTTP ${res.statusCode}).`));
            return;
          }
          try { finish(null, JSON.parse(Buffer.concat(chunks).toString('utf8'))); }
          catch { finish(new Error('HdcCtl bridge returned invalid JSON.')); }
        });
      });
      req.on('error', error => finish(error));
      req.on('timeout', () => {
        onAbort?.();
        finish(new Error('HdcCtl tool request timed out.'));
        req.destroy();
      });
      if (encoded !== undefined) req.write(encoded);
      req.end();
    } catch (error) {
      finish(error);
    }
  });
}

function cancel(requestId) {
  requestJson('/v1/tool/cancel', { requestId }, 1500).catch(() => {});
}

export async function dispatchAgentTool(tool, args = {}, timeoutMs = 60000, { signal } = {}) {
  if (signal?.aborted) throw new Error('HdcCtl tool request aborted.');
  const requestId = `hdc-${randomUUID()}`;
  // AgentState::MAX_DEADLINE_MS is 300000. Keep a transport margin and never
  // submit an otherwise valid operation with an out-of-contract deadline.
  const boundedTimeout = Math.min(295000, Math.max(1000, Number.isFinite(timeoutMs) ? timeoutMs : 60000));
  const result = await requestJson('/v1/tool/execute', {
    requestId, tool, args, deadlineMs: Date.now() + boundedTimeout,
  }, boundedTimeout, { signal, onAbort: () => cancel(requestId) });
  if (!result || typeof result.ok !== 'boolean') throw new Error('Invalid HdcCtl bridge result.');
  if (!result.ok) throw new Error(result.error || 'HdcCtl host tool failed.');
  if (typeof result.output !== 'string') throw new Error('HdcCtl bridge result has no output.');
  return result.output;
}

export function getHostControl() {
  return requestJson('/v1/control', undefined, 2000);
}

export function acknowledgeTaskCancellation(cancelGeneration) {
  return requestJson('/v1/control/cancel-ack', { cancelGeneration }, 2000);
}
