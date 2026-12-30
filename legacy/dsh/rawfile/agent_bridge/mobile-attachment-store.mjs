/* Mobile image backend: real PNG/JPEG codecs, bounded worker isolation, and
 * the upstream immutable content-addressed store. File attachments retain
 * LocalAttachmentStore's original streaming implementation. */
import { createHash } from 'node:crypto';
import { open } from 'node:fs/promises';
import { Worker } from 'node:worker_threads';
import LocalAttachmentStore, { commitPreparedImageFile } from '@deepseek-ai/dsh-attachment-local';
import { AttachmentError } from '@deepseek-ai/dsh-attachment';
import { inspectImage, IMAGE_LIMITS } from './image-metadata.mjs';

const NORMALIZED = Object.freeze({ width: 4096, height: 4096, maxPixels: 4_194_304,
  maxBytes: 4 * 1024 * 1024, preferredBytes: 4 * 1024 * 1024 });
const digest = data => createHash('sha256').update(data).digest('hex');
const attachmentError = message => new AttachmentError(message, 'INVALID_IMAGE');
function displayName(value) {
  if (typeof value !== 'string') return undefined;
  const name = value.slice(Math.max(value.lastIndexOf('/'), value.lastIndexOf('\\')) + 1)
    .replace(/[\u0000-\u001f\u007f]/g, '').trim().slice(0, 255);
  return name || undefined;
}
function targetPolicy(target) {
  for (const key of ['width', 'height', 'maxImageBytes', 'imageTargetBytes']) {
    if (!Number.isSafeInteger(target?.[key]) || target[key] < 1) throw attachmentError('Invalid image request target.');
  }
  if (target.imageTargetBytes > target.maxImageBytes) throw attachmentError('Image target bytes exceed hard limit.');
  return { width: Math.min(4096, target.width), height: Math.min(4096, target.height), maxPixels: 4_194_304,
    maxBytes: Math.min(IMAGE_LIMITS.maxImageBytes, target.maxImageBytes),
    preferredBytes: Math.min(IMAGE_LIMITS.maxImageBytes, target.imageTargetBytes) };
}

export default class MobileAttachmentStore extends LocalAttachmentStore {
  constructor(ctx, config) {
    super(ctx, config);
    this.imageLimits = IMAGE_LIMITS;
    this.codecTail = Promise.resolve();
    this.queuedCodecs = 0;
    this.closed = false;
    this.workers = new Set();
    ctx.effect(() => () => {
      this.closed = true;
      return Promise.all([...this.workers].map(worker => worker.terminate()));
    });
  }

  async codec(input, target, signal) {
    signal?.throwIfAborted();
    if (this.closed) throw attachmentError('Image attachment service is closing.');
    if (this.queuedCodecs >= 3) throw attachmentError('Image processing queue is full; submit fewer images at once.');
    // Reject hostile dimensions before allocating a worker or copying bytes.
    try { inspectImage(input.data, input.mediaType); }
    catch (error) { throw attachmentError(String(error.message)); }
    this.queuedCodecs++;
    const previous = this.codecTail;
    let release;
    const done = new Promise(resolve => { release = resolve; });
    // A cancelled queued item must not unlock a following item while the
    // previous worker is still active.
    this.codecTail = previous.then(() => done);
    try {
      await new Promise((resolve, reject) => {
        const abort = () => { cleanup(); reject(signal.reason instanceof Error ? signal.reason : attachmentError('Image processing cancelled.')); };
        const cleanup = () => signal?.removeEventListener('abort', abort);
        signal?.addEventListener('abort', abort, { once: true });
        previous.then(() => { cleanup(); resolve(); }, error => { cleanup(); reject(error); });
        if (signal?.aborted) abort();
      });
      signal?.throwIfAborted();
      if (this.closed) throw attachmentError('Image attachment service is closing.');
      return await new Promise((resolve, reject) => {
        const worker = new Worker(new URL('./image-codec-worker.mjs', import.meta.url), {
          workerData: { data: input.data, mediaType: input.mediaType, target },
          resourceLimits: { maxOldGenerationSizeMb: 128, maxYoungGenerationSizeMb: 16 },
        });
        this.workers.add(worker);
        let settled = false;
        const finish = async (error, value) => {
          if (settled) return;
          settled = true;
          clearTimeout(timer);
          signal?.removeEventListener('abort', abort);
          await worker.terminate().catch(() => {});
          this.workers.delete(worker);
          if (error) reject(error); else resolve(value);
        };
        const abort = () => { void finish(signal.reason instanceof Error ? signal.reason : attachmentError('Image processing cancelled.')); };
        const timer = setTimeout(() => { void finish(attachmentError('Image processing exceeded 45 seconds.')); }, 45000);
        signal?.addEventListener('abort', abort, { once: true });
        worker.on('message', result => { void finish(result?.ok ? null : attachmentError(result?.error || 'Image decoder failed.'), result); });
        worker.on('error', error => { void finish(attachmentError('Image worker failed: ' + error.message)); });
        worker.on('exit', code => { if (!settled) void finish(attachmentError('Image worker exited before completing (' + code + ').')); });
        if (signal?.aborted) abort();
      });
    } finally { this.queuedCodecs--; release(); }
  }

  async prepare(input) {
    const normalized = await this.codec(input, NORMALIZED);
    const ref = { attachmentId: 'sha256:' + digest(normalized.data), mediaType: normalized.mediaType,
      width: normalized.width, height: normalized.height, bytes: normalized.data.byteLength };
    const name = displayName(input.name);
    if (name) ref.name = name;
    if (normalized.width !== normalized.originalWidth || normalized.height !== normalized.originalHeight) {
      ref.originalDimensions = { width: normalized.originalWidth, height: normalized.originalHeight };
    }
    return { ref, data: normalized.data };
  }

  async validateImage(input) { await this.prepare(input); }
  async saveImage(input) { return commitPreparedImageFile(this.root, await this.prepare(input)); }
  async saveImages(inputs) {
    this.validateImageBatch(inputs);
    const prepared = [];
    // Validate the whole batch before publishing any reference, one worker at a time.
    for (const input of inputs) prepared.push(await this.prepare(input));
    const refs = [];
    for (const item of prepared) refs.push(await commitPreparedImageFile(this.root, item));
    return refs;
  }

  async readImage(ref, signal) {
    signal?.throwIfAborted();
    const filePath = this.imageHostPath(ref); // upstream validates sha256 identity/path
    let handle;
    let data;
    try {
      handle = await open(filePath, 'r');
      const stat = await handle.stat();
      if (!stat.isFile() || stat.size < 20 || stat.size > IMAGE_LIMITS.maxImageBytes) throw attachmentError('Stored image exceeds size limits.');
      data = new Uint8Array(await handle.readFile({ signal }));
    } catch (error) {
      signal?.throwIfAborted();
      if (error?.code === 'ENOENT') throw new AttachmentError('Attachment object is missing.', 'ATTACHMENT_NOT_FOUND');
      throw new AttachmentError('Unable to read stored attachment.', 'ATTACHMENT_READ_FAILED', { cause: error });
    } finally { await handle?.close(); }
    signal?.throwIfAborted();
    if ('sha256:' + digest(data) !== ref.attachmentId) throw new AttachmentError('Stored image digest does not match.', 'ATTACHMENT_CORRUPT');
    const metadata = inspectImage(data, ref.mediaType);
    if (data.byteLength !== ref.bytes || metadata.width !== ref.width || metadata.height !== ref.height || metadata.orientation !== 1) {
      throw new AttachmentError('Stored image metadata does not match its reference.', 'ATTACHMENT_CORRUPT');
    }
    return { ref, data };
  }

  async readImageRequest(ref, target, signal) {
    const policy = targetPolicy(target);
    const stored = await this.readImage(ref, signal);
    const metadata = inspectImage(stored.data, ref.mediaType);
    let result = { data: stored.data, mediaType: ref.mediaType, width: ref.width, height: ref.height, hasAlpha: metadata.hasAlpha };
    if (ref.width > policy.width || ref.height > policy.height || ref.width * ref.height > policy.maxPixels || ref.bytes > policy.preferredBytes) {
      result = await this.codec({ data: stored.data, mediaType: ref.mediaType }, policy, signal);
    }
    signal?.throwIfAborted();
    if (result.data.byteLength > policy.maxBytes) throw new AttachmentError('Image exceeds the model request byte limit.', 'IMAGE_REQUEST_TOO_LARGE');
    return { variantId: 'sha256:' + digest(JSON.stringify({ version: 'hdcctl-js-image-v1', ref: ref.attachmentId,
      target, digest: digest(result.data) })), attachment: ref, data: result.data, mediaType: result.mediaType,
      bytes: result.data.byteLength, width: result.width, height: result.height, depth: 'uchar', space: 'srgb', hasAlpha: result.hasAlpha };
  }
}
