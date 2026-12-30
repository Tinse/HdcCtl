/* Real pure-JS raster decoding/encoding in a bounded, disposable worker.
 * No sharp/libvips, native addon, WebAssembly, or network access. */
import { parentPort, workerData } from 'node:worker_threads';
import jpeg from 'jpeg-js';
import pngjs from 'pngjs';
import { inspectImage, IMAGE_LIMITS } from './image-metadata.mjs';

function orient(image, direction) {
  if (direction === 1) return image;
  const width = direction >= 5 ? image.height : image.width;
  const height = direction >= 5 ? image.width : image.height;
  const data = Buffer.alloc(width * height * 4);
  for (let y = 0; y < image.height; y++) for (let x = 0; x < image.width; x++) {
    let dx = x, dy = y;
    if (direction === 2) dx = image.width - 1 - x;
    if (direction === 3) { dx = image.width - 1 - x; dy = image.height - 1 - y; }
    if (direction === 4) dy = image.height - 1 - y;
    if (direction === 5) { dx = y; dy = x; }
    if (direction === 6) { dx = image.height - 1 - y; dy = x; }
    if (direction === 7) { dx = image.height - 1 - y; dy = image.width - 1 - x; }
    if (direction === 8) { dx = y; dy = image.width - 1 - x; }
    const from = (y * image.width + x) * 4, to = (dy * width + dx) * 4;
    for (let c = 0; c < 4; c++) data[to + c] = image.data[from + c];
  }
  return { data, width, height };
}

// Bilinear interpolation in premultiplied alpha preserves transparent edges.
function resize(image, width, height) {
  if (image.width === width && image.height === height) return image;
  const data = Buffer.alloc(width * height * 4);
  for (let y = 0; y < height; y++) for (let x = 0; x < width; x++) {
    const sx = Math.max(0, (x + 0.5) * image.width / width - 0.5);
    const sy = Math.max(0, (y + 0.5) * image.height / height - 0.5);
    const x0 = Math.floor(sx), y0 = Math.floor(sy), fx = sx - x0, fy = sy - y0;
    const x1 = Math.min(image.width - 1, x0 + 1), y1 = Math.min(image.height - 1, y0 + 1);
    const p0 = (y0 * image.width + x0) * 4, p1 = (y0 * image.width + x1) * 4;
    const p2 = (y1 * image.width + x0) * 4, p3 = (y1 * image.width + x1) * 4;
    const a0 = (1 - fx) * (1 - fy) * image.data[p0 + 3], a1 = fx * (1 - fy) * image.data[p1 + 3];
    const a2 = (1 - fx) * fy * image.data[p2 + 3], a3 = fx * fy * image.data[p3 + 3];
    const alpha = a0 + a1 + a2 + a3;
    const at = (y * width + x) * 4;
    for (let c = 0; c < 3; c++) data[at + c] = alpha ? Math.round((a0 * image.data[p0 + c] +
      a1 * image.data[p1 + c] + a2 * image.data[p2 + c] + a3 * image.data[p3 + c]) / alpha) : 0;
    data[at + 3] = Math.round(alpha);
  }
  return { data, width, height };
}

try {
  const data = Buffer.from(workerData.data);
  const metadata = inspectImage(data, workerData.mediaType);
  let decoded = metadata.mediaType === 'image/png'
    ? pngjs.PNG.sync.read(data, { checkCRC: true })
    : jpeg.decode(data, { useTArray: true, formatAsRGBA: true, tolerantDecoding: false,
      maxResolutionInMP: IMAGE_LIMITS.maxImagePixels / 1e6, maxMemoryUsageInMB: 128 });
  if (decoded.width !== metadata.width || decoded.height !== metadata.height || decoded.data.length !== decoded.width * decoded.height * 4) {
    throw new Error('Decoded image dimensions do not match its header.');
  }
  decoded = orient(decoded, metadata.orientation);
  const originalWidth = decoded.width, originalHeight = decoded.height;
  const target = workerData.target;
  let ratio = Math.min(1, target.width / decoded.width, target.height / decoded.height,
    Math.sqrt(target.maxPixels / (decoded.width * decoded.height)));
  let width = Math.max(1, Math.floor(decoded.width * ratio)), height = Math.max(1, Math.floor(decoded.height * ratio));
  let encoded;
  for (let attempt = 0; attempt < 12; attempt++) {
    const raster = resize(decoded, width, height);
    if (metadata.mediaType === 'image/png') {
      encoded = pngjs.PNG.sync.write(raster, { colorType: metadata.hasAlpha ? 6 : 2,
        inputColorType: 6, inputHasAlpha: true, bitDepth: 8, deflateLevel: 6 });
    } else {
      for (const quality of [88, 72, 55]) {
        encoded = jpeg.encode(raster, quality).data;
        if (encoded.length <= target.preferredBytes) break;
      }
    }
    if (encoded.length <= target.maxBytes) break;
    if (width === 1 && height === 1) throw new Error('Image cannot fit the requested byte limit even at 1x1.');
    ratio *= Math.min(0.8, Math.sqrt(target.maxBytes / encoded.length) * 0.9);
    width = Math.max(1, Math.floor(decoded.width * ratio)); height = Math.max(1, Math.floor(decoded.height * ratio));
  }
  if (!encoded || encoded.length > target.maxBytes) throw new Error('Image cannot fit the requested byte limit.');
  const checked = inspectImage(encoded, metadata.mediaType);
  if (checked.width !== width || checked.height !== height) throw new Error('Encoded image dimensions are invalid.');
  // Copy to a standalone ArrayBuffer before transfer; pooled prefixes are never sent.
  const output = Uint8Array.from(encoded);
  parentPort.postMessage({ ok: true, data: output, mediaType: metadata.mediaType, width, height,
    originalWidth, originalHeight, hasAlpha: checked.hasAlpha }, [output.buffer]);
} catch (error) {
  parentPort.postMessage({ ok: false, error: String(error?.message || error).slice(0, 600) });
}
