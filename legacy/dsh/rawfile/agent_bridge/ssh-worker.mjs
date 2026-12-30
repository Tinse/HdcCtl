/* SPDX-License-Identifier: Apache-2.0. SSH protocol runs in Node; never invokes a local ssh executable. */
import { parentPort, workerData } from 'node:worker_threads';
import { createHash, timingSafeEqual } from 'node:crypto';
import { Client } from './ssh-runtime.mjs';

const OUTPUT_LIMIT = 64 * 1024;
export function fingerprint(key) { return 'SHA256:' + createHash('sha256').update(key).digest('base64').replace(/=+$/, ''); }
function scrub(text, profile) {
  const secrets = [profile.password, profile.passphrase, profile.privateKey,
    ...(profile.privateKey || '').split(/\r?\n/).filter(line => line && !line.startsWith('-----'))].filter(Boolean);
  for (const secret of secrets.sort((a, b) => b.length - a.length)) {
    text = text.split(secret).join('[REDACTED]');
    // A bounded output can end midway through an echoed credential.
    for (let size = Math.min(secret.length - 1, text.length); size >= 1; size--) {
      if (text.endsWith(secret.slice(0, size))) { text = text.slice(0, -size) + '[REDACTED]'; break; }
    }
  }
  return text;
}
function truncate(text, maxBytes) {
  const bytes = Buffer.from(text);
  if (bytes.length <= maxBytes) return text;
  let end = maxBytes;
  while (end > 0 && (bytes[end] & 0xc0) === 0x80) end--;
  return bytes.subarray(0, end).toString('utf8');
}
export function validateProfile(profile) {
  if (!profile || profile.enabled !== true) throw new Error('SSH is disabled. Enable it in 手机 Agent → SSH 设置.');
  if (typeof profile.host !== 'string' || !profile.host || profile.host.length > 253 || /[\s\x00-\x1f]/.test(profile.host)) throw new Error('Invalid configured SSH host.');
  if (!Number.isInteger(profile.port) || profile.port < 1 || profile.port > 65535) throw new Error('Invalid configured SSH port.');
  if (typeof profile.username !== 'string' || !profile.username || profile.username.length > 128 || /[\x00-\x1f]/.test(profile.username)) throw new Error('Invalid configured SSH username.');
  if (typeof profile.fingerprint !== 'string' || !/^SHA256:[A-Za-z0-9+/]{43}$/.test(profile.fingerprint)) throw new Error('A verified SHA256 host fingerprint is required; SSH never trusts an unknown host automatically.');
  for (const [name, limit] of [['password', 4096], ['passphrase', 4096], ['privateKey', 16384]]) {
    if (typeof profile[name] !== 'string' || Buffer.byteLength(profile[name]) > limit || profile[name].includes('\0')) throw new Error('Invalid or oversized SSH credential.');
  }
  if (!profile.password && !profile.privateKey) throw new Error('SSH credentials are not set for this app session. Re-enter them in SSH settings after restarting the app.');
  if (profile.password && profile.privateKey) throw new Error('Choose password or private-key authentication, not both.');
  if (typeof profile.defaultCwd !== 'string' || profile.defaultCwd.length > 1024 || profile.defaultCwd.includes('\0')) throw new Error('Invalid SSH default directory.');
}

export function runSsh(profile, { command, cwd, timeoutMs = 30000 }, control = {}) {
  validateProfile(profile);
  if (typeof command !== 'string' || !command.trim() || Buffer.byteLength(command) > 16384 || command.includes('\0')) throw new Error('SSH command must be nonempty and at most 16 KiB.');
  cwd ??= profile.defaultCwd;
  if (typeof cwd !== 'string' || cwd.length > 1024 || cwd.includes('\0')) throw new Error('Invalid remote working directory.');
  if (!Number.isInteger(timeoutMs) || timeoutMs < 1000 || timeoutMs > 120000) throw new Error('SSH timeout must be 1000..120000 milliseconds.');
  const actualCommand = cwd ? `cd -- '${cwd.replace(/'/g, `'\\''`)}' && ${command}` : command;
  return new Promise(resolve => {
    const started = Date.now();
    const connection = new Client();
    let stream, settled = false, hostMismatch = '', expectedClose = false, rawBytes = 0;
    const chunks = { stdout: [], stderr: [] };
    const result = { ok: false, stdout: '', stderr: '', exitCode: null, signal: '', error: '',
      truncated: false, cancelled: false, timedOut: false, remoteMayStillRun: false, elapsedMs: 0 };
    let shutdown;
    const finish = error => {
      if (settled) return; settled = true;
      clearTimeout(timer); clearTimeout(shutdown); control.unsubscribe?.();
      result.error = scrub(error || result.error, profile);
      const stdout = scrub(new TextDecoder().decode(Buffer.concat(chunks.stdout), { stream: true }), profile);
      const stderr = scrub(new TextDecoder().decode(Buffer.concat(chunks.stderr), { stream: true }), profile);
      result.stdout = truncate(stdout, OUTPUT_LIMIT);
      result.stderr = truncate(stderr, Math.max(0, OUTPUT_LIMIT - Buffer.byteLength(result.stdout)));
      if (result.stdout !== stdout || result.stderr !== stderr) result.truncated = true;
      result.elapsedMs = Date.now() - started;
      expectedClose = true;
      try { connection.destroy(); } catch {}
      resolve(result);
    };
    const stop = (reason, field) => {
      if (settled || expectedClose) return;
      expectedClose = true; result[field] = true; result.remoteMayStillRun = Boolean(stream);
      result.error = reason;
      try { stream?.signal('TERM'); stream?.close(); connection.end(); } catch {}
      shutdown = setTimeout(() => finish(reason), 150);
    };
    const timer = setTimeout(() => stop('SSH timed out. The remote process may continue; cancellation is not a remote rollback.', 'timedOut'), timeoutMs);
    control.subscribe?.(() => stop('SSH cancelled. The remote process may continue; cancellation is not a remote rollback.', 'cancelled'));
    const onData = channel => data => {
      if (settled || expectedClose) return;
      const bytes = Buffer.from(data);
      // Retain a small look-ahead so secrets crossing the visible output cap can
      // be redacted before UTF-8 truncation. No unbounded stream accumulation.
      const available = OUTPUT_LIMIT + 16384 - rawBytes;
      if (available > 0) { chunks[channel].push(bytes.subarray(0, available)); rawBytes += Math.min(available, bytes.length); }
      if (rawBytes >= OUTPUT_LIMIT + 16384 || bytes.length > available) {
        result.truncated = true; stop('SSH output exceeded 64 KiB; the connection was stopped. The remote process may continue.', 'truncated');
      }
    };
    connection.on('error', error => finish(result.error || hostMismatch || `SSH connection failed: ${error.message}`));
    connection.on('close', () => {
      if (!settled) finish(result.error || 'SSH connection closed before a command exit status was received.');
    });
    connection.on('ready', () => {
      if (settled || expectedClose) return;
      connection.exec(actualCommand, { pty: false }, (error, channel) => {
        if (error) { finish(`SSH command could not start: ${error.message}`); return; }
        stream = channel;
        if (settled || expectedClose) { try { channel.close(); } catch {} return; }
        channel.on('data', onData('stdout')); channel.stderr.on('data', onData('stderr'));
        channel.on('error', error => finish(`SSH command stream failed: ${error.message}`));
        channel.on('close', (code, signal) => {
          if (settled) return;
          result.exitCode = Number.isInteger(code) ? code : null;
          result.signal = typeof signal === 'string' ? signal : '';
          if (!result.error && result.exitCode !== 0) result.error = `Remote command exited with ${result.exitCode === null ? 'no status' : result.exitCode}${result.signal ? ' (' + result.signal + ')' : ''}.`;
          result.ok = !result.error && result.exitCode === 0;
          finish();
        });
      });
    });
    try {
      connection.connect({
        host: profile.host, port: profile.port, username: profile.username,
        ...(profile.privateKey ? { privateKey: profile.privateKey, ...(profile.passphrase ? { passphrase: profile.passphrase } : {}) } : { password: profile.password }),
        readyTimeout: Math.min(15000, timeoutMs), keepaliveInterval: 5000, keepaliveCountMax: 2,
        tryKeyboard: false, agent: undefined, agentForward: false,
        hostVerifier: key => {
          const received = fingerprint(key);
          const expected = Buffer.from(profile.fingerprint);
          const actual = Buffer.from(received);
          if (expected.length === actual.length && timingSafeEqual(expected, actual)) return true;
          hostMismatch = `SSH host key rejected. Expected ${profile.fingerprint}; received ${received}. Verify the server fingerprint through a trusted channel before editing SSH settings.`;
          return false;
        },
      });
    } catch (error) { finish(`SSH setup failed: ${error.message}`); }
  });
}

if (parentPort && workerData?.hdcctlSsh === true) {
  let listener;
  try {
    const result = await runSsh(workerData.profile, workerData.options, {
      subscribe(callback) { listener = () => callback(); parentPort.on('message', listener); },
      unsubscribe() { if (listener) parentPort.off('message', listener); },
    });
    parentPort.postMessage({ result });
  } catch (error) { parentPort.postMessage({ error: error.message }); }
}
