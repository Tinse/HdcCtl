/* Test-only complete-profile plugin. It is outside rawfile and never packaged. */
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import path from 'node:path';
import { createRequire } from 'node:module';
export const inject = ['attachments'];
export async function apply(ctx) {
  const require = createRequire(path.join(process.env.HDCCTL_TEST_RUNTIME_ROOT, 'package.json'));
  const png = require('pngjs').PNG, jpeg = require('jpeg-js');
  const evidence = { ok: false, sharpLoaded: false, cases: [] };
  const store = ctx.attachments;
  try {
    assert.equal(store.constructor.name, 'MobileAttachmentStore');
    const savedRefPath = path.join(process.env.HDCCTL_AGENT_ROOT, 'attachment-ref.json');
    let savedRef;
    try { savedRef = JSON.parse(await fs.readFile(savedRefPath, 'utf8')); } catch (error) { if (error.code !== 'ENOENT') throw error; }
    if (savedRef) {
      const previous = await store.readImage(savedRef);
      assert.equal(jpeg.decode(previous.data).width, savedRef.width);
      evidence.reopenedStoredImage = true;
    }
    for (const mediaType of ['image/png', 'image/jpeg']) {
      const raster = { width: 160, height: 100, data: Buffer.alloc(160 * 100 * 4) };
      for (let i = 0; i < raster.data.length; i += 4) {
        raster.data[i] = (i / 4) % 160; raster.data[i + 1] = 180; raster.data[i + 2] = 45;
        raster.data[i + 3] = mediaType === 'image/png' ? (i / 4) % 256 : 255;
      }
      const bytes = mediaType === 'image/png' ? png.sync.write(raster) : jpeg.encode(raster, 85).data;
      const ref = await store.saveImage({ data: bytes, mediaType, name: '/private/path/fixture' });
      if (mediaType === 'image/jpeg') await fs.writeFile(savedRefPath, JSON.stringify(ref));
      assert.match(ref.attachmentId, /^sha256:[a-f0-9]{64}$/); assert.equal(ref.name, 'fixture');
      const stored = await store.readImage(ref);
      const decoded = mediaType === 'image/png' ? png.sync.read(Buffer.from(stored.data)) : jpeg.decode(stored.data);
      assert.equal(decoded.width, 160); assert.equal(decoded.height, 100);
      const request = await store.readImageRequest(ref, { width: 40, height: 30, maxImageBytes: 65536, imageTargetBytes: 32768 });
      const small = mediaType === 'image/png' ? png.sync.read(Buffer.from(request.data)) : jpeg.decode(request.data);
      assert.equal(small.width, 40); assert.equal(small.height, 25);
      assert.equal(request.width, small.width); assert.equal(request.height, small.height);
      assert.equal(request.depth, 'uchar'); assert.equal(request.space, 'srgb');
      assert.equal(request.hasAlpha, mediaType === 'image/png');
      const again = await store.readImageRequest(ref, { width: 40, height: 30, maxImageBytes: 65536, imageTargetBytes: 32768 });
      assert.equal(again.variantId, request.variantId); assert.deepEqual(again.data, request.data);
      if (mediaType === 'image/png') {
        const corrupt = Buffer.from(bytes); corrupt[29] ^= 1; // IHDR CRC, dimensions remain valid.
        await assert.rejects(store.saveImage({ data: corrupt, mediaType }), /crc|unrecognised content/i);
      } else {
        const exif = Buffer.alloc(36);
        exif.writeUInt16BE(0xffe1, 0); exif.writeUInt16BE(34, 2); exif.write('Exif\0\0', 4, 'binary');
        exif.write('II', 10); exif.writeUInt16LE(42, 12); exif.writeUInt32LE(8, 14);
        exif.writeUInt16LE(1, 18); exif.writeUInt16LE(0x112, 20); exif.writeUInt16LE(3, 22);
        exif.writeUInt32LE(1, 24); exif.writeUInt16LE(6, 28);
        const unrelatedApp1 = Buffer.from([255, 225, 0, 6, 88, 77, 80, 0]);
        const oriented = await store.saveImage({ data: Buffer.concat([bytes.subarray(0, 2), exif, unrelatedApp1, bytes.subarray(2)]), mediaType });
        const rotated = jpeg.decode((await store.readImage(oriented)).data);
        assert.equal(rotated.width, 100); assert.equal(rotated.height, 160);
        evidence.orientationNormalized = true;
      }
      const aborted = new AbortController(); aborted.abort(Error('fixture cancelled'));
      await assert.rejects(store.readImageRequest(ref, { width: 20, height: 20, maxImageBytes: 10000, imageTargetBytes: 10000 }, aborted.signal), /cancelled/);
      await assert.rejects(store.readImage({ ...ref, width: 999 }), /metadata/);
      await assert.rejects(store.saveImage({ data: bytes.subarray(0, bytes.length - 8), mediaType }), /end marker|chunk|truncated/i);
      await assert.rejects(store.saveImage({ data: bytes, mediaType: mediaType === 'image/png' ? 'image/jpeg' : 'image/png' }), /does not match/);
      evidence.cases.push({ mediaType, bytes: ref.bytes, width: ref.width, height: ref.height,
        projectedWidth: request.width, projectedHeight: request.height, alpha: request.hasAlpha });
    }
    await assert.rejects(store.saveImage({ data: Buffer.from('GIF89a' + 'x'.repeat(40)), mediaType: 'image/gif' }), /PNG and JPEG/);
    const invalid = Buffer.alloc(33); Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]).copy(invalid);
    invalid.writeUInt32BE(13, 8); invalid.write('IHDR', 12); invalid.writeUInt32BE(100000, 16); invalid.writeUInt32BE(100000, 20);
    await assert.rejects(store.saveImage({ data: invalid, mediaType: 'image/png' }), /limit/);
    const file = await store.saveFile({ data: Buffer.from('real file attachment'), name: 'fixture.txt' });
    const parts = []; for await (const part of store.readFileStream(file)) parts.push(Buffer.from(part));
    assert.equal(Buffer.concat(parts).toString(), 'real file attachment');
    evidence.fileStoragePreserved = true;
    if (!savedRef) {
      // Phone-size image exercises actual decode/encode and downsampling under
      // --jitless, not only thumbnail fixtures. Its time is evidence, not an SLA.
      const width = 1280, height = 2800;
      const data = Buffer.alloc(width * height * 4, 255);
      for (let y = 0; y < height; y++) for (let x = 0; x < width; x++) {
        const at = (y * width + x) * 4;
        data[at] = (x >> 3) % 256; data[at + 1] = (y >> 3) % 256; data[at + 2] = 120;
      }
      const input = jpeg.encode({ width, height, data }, 85).data;
      const activeAbort = new AbortController(), queuedAbort = new AbortController();
      const policy = { width: 320, height: 700, maxPixels: 4_194_304, maxBytes: 200000, preferredBytes: 100000 };
      const active = assert.rejects(store.codec({ data: input, mediaType: 'image/jpeg' }, policy, activeAbort.signal), /cancelled/);
      const queued = assert.rejects(store.codec({ data: input, mediaType: 'image/jpeg' }, policy, queuedAbort.signal), /cancelled/);
      queuedAbort.abort(Error('queued cancelled'));
      await queued;
      activeAbort.abort(Error('active cancelled'));
      await active;
      assert.equal(store.workers.size, 0); assert.equal(store.queuedCodecs, 0);
      evidence.activeAndQueuedCancellation = true;
      const started = Date.now();
      const phone = await store.saveImage({ data: input, mediaType: 'image/jpeg' });
      const request = await store.readImageRequest(phone, { width: 320, height: 700, maxImageBytes: 200000, imageTargetBytes: 100000 });
      const decoded = jpeg.decode(request.data);
      assert.equal(decoded.width, 320); assert.equal(decoded.height, 700);
      evidence.phoneSize = { width, height, projectedWidth: decoded.width, projectedHeight: decoded.height,
        elapsedMs: Date.now() - started, outputBytes: request.bytes };
    }
    evidence.sharpLoaded = Object.keys(require.cache).some(file => /[\\/]node_modules[\\/](sharp|@img)[\\/]/.test(file));
    assert.equal(evidence.sharpLoaded, false);
    evidence.ok = true;
  } catch (error) { evidence.error = String(error.stack || error); throw error; }
  finally { await fs.writeFile(path.join(process.env.HDCCTL_AGENT_ROOT, 'attachment-evidence.json'), JSON.stringify(evidence, null, 2)); }
}
