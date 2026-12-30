/* SPDX-License-Identifier: Apache-2.0. Workspace-only Node search; no shell or device fallback. */
import fs from 'node:fs';
import path from 'node:path';
import { parentPort, workerData } from 'node:worker_threads';
import picomatch from 'picomatch';

const VCS = new Set(['.git', '.hg', '.svn', '.bzr', '.jj', '.sl']);
export const SEARCH_LIMITS = Object.freeze({ entries: 20000, files: 10000, depth: 32,
  fileBytes: 2 * 1024 * 1024, totalBytes: 32 * 1024 * 1024, results: 2000, outputBytes: 2 * 1024 * 1024,
  lineBytes: 2000 });
const slash = value => value.split(path.sep).join('/');
function inside(root, candidate) {
  const relative = path.relative(root, candidate);
  return relative === '' || (relative !== '..' && !relative.startsWith(`..${path.sep}`) && !path.isAbsolute(relative));
}
function canonical(root, candidate) {
  if (!inside(root, candidate)) throw new Error('Search path is outside the phone workspace.');
  let current = root;
  if (fs.realpathSync(root) !== root || fs.lstatSync(root).isSymbolicLink()) throw new Error('Search workspace changed.');
  for (const part of path.relative(root, candidate).split(path.sep).filter(Boolean)) {
    current = path.join(current, part);
    if (fs.lstatSync(current).isSymbolicLink() || fs.realpathSync(current) !== current) {
      throw new Error('Search does not follow symbolic links.');
    }
  }
  return candidate;
}
function matcher(pattern) {
  if (!pattern || pattern.length > 2048 || pattern.includes('\0')) throw new Error('Invalid or oversized glob pattern.');
  return picomatch(pattern.replace(/^\.\//, ''), { dot: true, basename: !pattern.includes('/'), strictBrackets: true });
}
function regex(pattern) {
  if (!pattern || pattern.length > 2048 || pattern.includes('\0')) throw new Error('Invalid or oversized regular expression.');
  const prefix = /^\(\?([ims]+)\)/.exec(pattern);
  const flags = 'u' + (prefix ? [...new Set(prefix[1])].join('') : '');
  try { return new RegExp(prefix ? pattern.slice(prefix[0].length) : pattern, flags); }
  catch (error) { throw new Error(`Phone grep uses JavaScript Unicode regular expressions (leading (?i), (?m), (?s) supported): ${error.message}`); }
}
function preview(value, limit) {
  const bytes = Buffer.from(value);
  if (bytes.length <= limit) return value;
  let end = limit;
  while (end > 0 && (bytes[end] & 0xc0) === 0x80) end--;
  return bytes.subarray(0, end).toString('utf8') + ' (line truncated; use read)';
}

export function searchWorkspace({ root, cwd, kind, input, limits: overrides = {} }) {
  const limits = { ...SEARCH_LIMITS };
  // Tests may lower budgets; callers can never raise the production bounds.
  for (const key of Object.keys(limits)) if (Number.isInteger(overrides[key]) && overrides[key] > 0) {
    limits[key] = Math.min(limits[key], overrides[key]);
  }
  root = path.resolve(root); cwd = path.resolve(cwd);
  canonical(root, cwd);
  const requested = input.path ?? '.';
  if (typeof requested !== 'string' || requested.includes('\0') || requested.split(/[\\/]/).includes('..')) {
    throw new Error('Invalid search path; parent traversal is not allowed.');
  }
  const start = canonical(root, path.resolve(cwd, requested));
  const stat = fs.lstatSync(start);
  if (!stat.isFile() && !stat.isDirectory()) throw new Error('Search path must be a regular file or directory.');
  if (kind === 'glob' && !stat.isDirectory()) throw new Error('glob path must be a directory.');
  const pattern = kind === 'glob' ? matcher(input.pattern) : regex(input.pattern);
  const include = kind === 'grep' && input.include ? matcher(input.include) : undefined;
  const result = { paths: [], matches: [], complete: true, notes: [], scannedFiles: 0, scannedBytes: 0 };
  const notes = new Set();
  const incomplete = reason => { result.complete = false; notes.add(reason); };
  const candidates = [];
  let entries = 0, stopped = false, outputBytes = 0;
  const display = filename => slash(path.relative(cwd, filename)) || path.basename(filename);
  const relative = filename => slash(path.relative(stat.isDirectory() ? start : path.dirname(start), filename));
  function appendMatch(file, lineNumber, line) {
    const match = { path: display(file), lineNumber, line: preview(line, limits.lineBytes) };
    const bytes = Buffer.byteLength(JSON.stringify(match));
    if (result.matches.length >= limits.results || outputBytes + bytes > limits.outputBytes) {
      incomplete('Result budget reached; narrow pattern/path/include and retry.'); stopped = true; return;
    }
    result.matches.push(match); outputBytes += bytes;
  }
  function visitFile(file, metadata) {
    if (++result.scannedFiles > limits.files) {
      result.scannedFiles--; incomplete('File-count budget reached; narrow the search path.'); stopped = true; return;
    }
    const name = relative(file);
    if (kind === 'glob') {
      if (pattern(name)) candidates.push({ path: display(file), mtime: metadata.mtimeMs });
      return;
    }
    if (include && !include(name)) return;
    if (metadata.size > limits.fileBytes) { incomplete('Files larger than 2 MiB were skipped; use read on a specific file.'); return; }
    if (result.scannedBytes + metadata.size > limits.totalBytes) {
      incomplete('Content-byte budget reached; narrow path/include.'); stopped = true; return;
    }
    let fd;
    try {
      canonical(root, file);
      const expected = fs.lstatSync(file, { bigint: true });
      fd = fs.openSync(file, fs.constants.O_RDONLY | (fs.constants.O_NOFOLLOW || 0) | (fs.constants.O_NONBLOCK || 0));
      const before = fs.fstatSync(fd, { bigint: true });
      if (!expected.isFile() || !before.isFile() || before.size > BigInt(limits.fileBytes) || expected.ino !== before.ino || expected.dev !== before.dev) {
        incomplete('Files changed during search; rerun for a fresh result.'); return;
      }
      canonical(root, file);
      if (process.platform !== 'win32' && fs.realpathSync(`/proc/self/fd/${fd}`) !== file) throw new Error('Search file descriptor escaped its workspace.');
      const buffer = Buffer.alloc(Number(before.size) + 1);
      let size = 0;
      while (size < buffer.length) {
        const read = fs.readSync(fd, buffer, size, buffer.length - size, size);
        if (!read) break;
        size += read;
      }
      result.scannedBytes += size;
      const after = fs.fstatSync(fd, { bigint: true });
      if (size !== Number(before.size) || before.size !== after.size || before.mtimeNs !== after.mtimeNs) {
        incomplete('Files changed during search; rerun for a fresh result.'); return;
      }
      const bytes = buffer.subarray(0, size);
      if (bytes.includes(0)) { notes.add('Binary/non-UTF-8 files are excluded from text search.'); return; }
      let text;
      try { text = new TextDecoder('utf-8', { fatal: true }).decode(bytes); }
      catch { notes.add('Binary/non-UTF-8 files are excluded from text search.'); return; }
      let offset = 0, lineNumber = 1;
      while (offset < text.length && !stopped) {
        const next = text.indexOf('\n', offset);
        const end = next < 0 ? text.length : next;
        const line = text.slice(offset, end).replace(/\r$/, '');
        if (pattern.test(line)) appendMatch(file, lineNumber, line);
        if (next < 0) break;
        offset = next + 1; lineNumber++;
      }
    } catch (error) {
      if (['ENOENT', 'EACCES', 'EPERM', 'ELOOP'].includes(error.code)) incomplete('Some files changed or could not be read.');
      else throw error;
    } finally { if (fd !== undefined) fs.closeSync(fd); }
  }
  function walk(directory, depth) {
    if (depth > limits.depth) { incomplete('Directory-depth budget reached; narrow the search path.'); return; }
    canonical(root, directory);
    let handle;
    try {
      handle = fs.opendirSync(directory);
      while (!stopped) {
        const entry = handle.readSync(); if (!entry) break;
        if (++entries > limits.entries) { incomplete('Directory-entry budget reached; narrow the search path.'); stopped = true; break; }
        if (VCS.has(entry.name)) continue;
        const child = path.join(directory, entry.name);
        if (entry.isSymbolicLink()) { notes.add('Symbolic links are excluded.'); continue; }
        canonical(root, child);
        const childStat = fs.lstatSync(child);
        if (childStat.isDirectory()) walk(child, depth + 1);
        else if (childStat.isFile()) visitFile(child, childStat);
      }
    } catch (error) {
      if (['ENOENT', 'EACCES', 'EPERM'].includes(error.code)) incomplete('Some directories changed or could not be read.');
      else throw error;
    } finally { handle?.closeSync(); }
  }
  if (stat.isDirectory()) walk(start, 0); else visitFile(start, stat);
  if (kind === 'glob') {
    candidates.sort((a, b) => b.mtime - a.mtime || a.path.localeCompare(b.path));
    for (const entry of candidates) {
      const bytes = Buffer.byteLength(entry.path);
      if (result.paths.length >= limits.results || outputBytes + bytes > limits.outputBytes) {
        incomplete('Result budget reached; narrow the glob/path and retry.'); break;
      }
      result.paths.push(entry.path); outputBytes += bytes;
    }
  }
  result.notes = [...notes];
  return result;
}

if (parentPort && workerData?.hdcctlSearch === true) {
  try { parentPort.postMessage({ result: searchWorkspace(workerData) }); }
  catch (error) { parentPort.postMessage({ error: error.message }); }
}
