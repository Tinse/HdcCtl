/* SPDX-License-Identifier: Apache-2.0. Bounded, canonical workspace data I/O. */
import fs from 'node:fs';
import path from 'node:path';
import { createHash, randomUUID } from 'node:crypto';

export function configuredWorkspace() {
  const configured = process.env.HDCCTL_WORKSPACE_ROOT;
  if (!configured || !path.isAbsolute(configured)) throw new Error('Phone Agent workspace is not configured.');
  if (fs.lstatSync(configured).isSymbolicLink()) throw new Error('Phone workspace root cannot be a symbolic link.');
  const root = fs.realpathSync(configured);
  if (!fs.statSync(root).isDirectory()) throw new Error('Phone Agent workspace is not a directory.');
  if (process.env.HDCCTL_AGENT_ROOT) {
    const base = fs.realpathSync(process.env.HDCCTL_AGENT_ROOT);
    const workspaces = path.join(base, 'workspaces');
    const expected = path.join(workspaces, 'default');
    if (fs.lstatSync(workspaces).isSymbolicLink() || fs.lstatSync(expected).isSymbolicLink() ||
      root !== expected || fs.realpathSync(expected) !== expected) throw new Error('Unexpected phone Agent workspace.');
  }
  return root;
}

export class WorkspaceData {
  constructor(root) {
    this.anchor = path.resolve(root);
    this.root = fs.realpathSync(this.anchor);
    if (!fs.statSync(this.root).isDirectory()) throw new Error('Workspace is not a directory.');
  }

  resolve(relative, { createParents = false } = {}) {
    if (typeof relative !== 'string' || path.isAbsolute(relative) || relative.includes('\\') ||
      relative.includes('\0') || relative.split('/').some(p => !p || p === '.' || p === '..')) {
      throw new Error('Invalid workspace data path.');
    }
    if (fs.realpathSync(this.anchor) !== this.root) throw new Error('Workspace root changed.');
    const parts = relative.split('/');
    let current = this.root;
    for (let i = 0; i < parts.length; i++) {
      if (/[\x00-\x1f\x7f:]/.test(parts[i])) throw new Error('Invalid workspace path segment.');
      current = path.join(current, parts[i]);
      let stat;
      try { stat = fs.lstatSync(current); }
      catch (error) {
        if (error.code !== 'ENOENT') throw error;
        if (i === parts.length - 1) return current;
        if (!createParents) return current + path.sep + parts.slice(i + 1).join(path.sep);
        fs.mkdirSync(current, { mode: 0o700 }); stat = fs.lstatSync(current);
      }
      if (stat.isSymbolicLink() || fs.realpathSync(current) !== current) throw new Error('Workspace data cannot follow symbolic links.');
      if (i < parts.length - 1 && !stat.isDirectory()) throw new Error('Workspace parent is not a directory.');
    }
    return current;
  }

  read(relative, limit = 65536) {
    const target = this.resolve(relative);
    let descriptor;
    try { descriptor = fs.openSync(target, fs.constants.O_RDONLY | (fs.constants.O_NOFOLLOW || 0)); }
    catch (error) {
      if (error.code === 'ENOENT') return { exists: false, revision: 'missing', text: '', path: target };
      throw error;
    }
    try {
      const before = fs.fstatSync(descriptor, { bigint: true });
      if (!before.isFile() || before.size > BigInt(limit)) throw new Error('Workspace data is not a bounded regular file.');
      if (fs.realpathSync(target) !== target) throw new Error('Workspace file changed while opening.');
      if (process.platform !== 'win32' && fs.realpathSync(`/proc/self/fd/${descriptor}`) !== target) {
        throw new Error('Workspace file descriptor escaped its directory.');
      }
      const buffer = Buffer.alloc(limit + 1);
      let count = 0;
      while (count < buffer.length) {
        const read = fs.readSync(descriptor, buffer, count, buffer.length - count, count);
        if (read === 0) break;
        count += read;
      }
      const bytes = buffer.subarray(0, count);
      const after = fs.fstatSync(descriptor, { bigint: true });
      if (bytes.length > limit || before.ino !== after.ino || before.size !== after.size || before.mtimeNs !== after.mtimeNs) {
        throw new Error('Workspace data changed during reading.');
      }
      const text = new TextDecoder('utf-8', { fatal: true }).decode(bytes);
      return { exists: true, revision: createHash('sha256').update(bytes).digest('hex'), text, path: target };
    } finally { fs.closeSync(descriptor); }
  }

  write(relative, text, expectedRevision, limit = 65536) {
    if (typeof expectedRevision !== 'string' || !expectedRevision) throw new Error('Read the current revision before writing.');
    const bytes = Buffer.from(text, 'utf8');
    if (bytes.length > limit) throw new Error(`Workspace data exceeds ${limit} bytes.`);
    const current = this.read(relative, limit);
    if (current.revision !== expectedRevision) throw new Error('Version conflict: file changed; read the latest revision before writing.');
    const target = this.resolve(relative, { createParents: true });
    const temporary = path.join(path.dirname(target), `.hdcctl-write-${randomUUID()}`);
    const descriptor = fs.openSync(temporary, 'wx', 0o600);
    try {
      try { fs.writeFileSync(descriptor, bytes); fs.fsyncSync(descriptor); }
      finally { fs.closeSync(descriptor); }
      if (this.read(relative, limit).revision !== expectedRevision) throw new Error('Version conflict before commit.');
      this.resolve(relative);
      if (current.exists) fs.renameSync(temporary, target);
      else fs.linkSync(temporary, target); // Atomic no-replace for a new file.
      return this.read(relative, limit);
    } finally {
      try { if (fs.realpathSync(temporary) === temporary) fs.unlinkSync(temporary); } catch {}
    }
  }

  remove(relative, expectedRevision, limit = 65536) {
    const current = this.read(relative, limit);
    if (!current.exists) throw new Error('File no longer exists.');
    if (typeof expectedRevision !== 'string' || current.revision !== expectedRevision) {
      throw new Error('Version conflict: read the latest revision before deleting.');
    }
    fs.unlinkSync(this.resolve(relative));
  }
}

export function rejectCredentials(text) {
  if (/(?:password|passwd|api[ _-]?key|access[ _-]?token|authorization|cookie|secret|密码|口令|验证码)\s*[:=：]\s*\S/i.test(text) ||
    /-----BEGIN (?:[A-Z ]*PRIVATE KEY)|\bBearer\s+[A-Za-z0-9._~-]{12,}|\bsk-[A-Za-z0-9_-]{16,}/i.test(text)) {
    throw new Error('Do not save passwords, API keys, tokens or sensitive input logs in Agent memory/skills.');
  }
}
