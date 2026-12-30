/* Bounded raster header inspection; full admission decoding happens in the
 * isolated codec worker. Digest-verified stored reads need only these facts. */
export const IMAGE_LIMITS = Object.freeze({
  maxImageBytes: 16 * 1024 * 1024, maxImagesPerMessage: 10,
  maxMessageImageBytes: 48 * 1024 * 1024, maxImagePixels: 8_000_000,
  maxImageDimension: 8192, mediaTypes: Object.freeze(['image/png', 'image/jpeg']),
});
function invalid(message) { throw new Error(message); }
function dimensions(width, height) {
  if (!Number.isSafeInteger(width) || !Number.isSafeInteger(height) || width < 1 || height < 1 ||
    Math.max(width, height) > IMAGE_LIMITS.maxImageDimension || width * height > IMAGE_LIMITS.maxImagePixels) {
    invalid('Image exceeds the mobile 8-megapixel / 8192-pixel side limit.');
  }
}
function orientation(segment) {
  if (segment.length < 14 || segment.toString('ascii', 0, 6) !== 'Exif\0\0') return 1;
  const tiff = segment.subarray(6);
  const little = tiff.toString('ascii', 0, 2) === 'II';
  if (!little && tiff.toString('ascii', 0, 2) !== 'MM') invalid('Invalid JPEG EXIF byte order.');
  const read16 = offset => little ? tiff.readUInt16LE(offset) : tiff.readUInt16BE(offset);
  const read32 = offset => little ? tiff.readUInt32LE(offset) : tiff.readUInt32BE(offset);
  if (read16(2) !== 42) invalid('Invalid JPEG EXIF header.');
  const start = read32(4);
  if (start > tiff.length - 2) invalid('Invalid JPEG EXIF directory.');
  const count = read16(start);
  if (count > 1024 || start + 2 + count * 12 > tiff.length) invalid('Invalid JPEG EXIF entries.');
  for (let i = 0; i < count; i++) {
    const at = start + 2 + i * 12;
    if (read16(at) !== 0x112) continue;
    if (read16(at + 2) !== 3 || read32(at + 4) !== 1) invalid('Invalid EXIF orientation.');
    const value = read16(at + 8);
    if (value < 1 || value > 8) invalid('Invalid EXIF orientation.');
    return value;
  }
  return 1;
}

export function inspectImage(input, declaredMediaType) {
  const data = Buffer.from(input.buffer, input.byteOffset, input.byteLength);
  if (data.length < 20 || data.length > IMAGE_LIMITS.maxImageBytes) invalid('Image is empty, truncated or exceeds 16 MiB.');
  let result;
  if (data.subarray(0, 8).equals(Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]))) {
    if (data.toString('ascii', 12, 16) !== 'IHDR' || data.readUInt32BE(8) !== 13 || data.length < 33) invalid('Invalid PNG header.');
    const width = data.readUInt32BE(16), height = data.readUInt32BE(20);
    dimensions(width, height);
    const depth = data[24], color = data[25];
    if (depth !== 8 || ![0, 2, 3, 4, 6].includes(color) || data[26] !== 0 || data[27] !== 0 || data[28] !== 0) {
      invalid('Mobile attachments support 8-bit non-interlaced PNG; convert other PNG variants first.');
    }
    let offset = 8, chunks = 0, idat = false, ended = false, hasAlpha = [4, 6].includes(color);
    while (offset < data.length) {
      if (++chunks > 50000 || offset + 12 > data.length) invalid('Invalid PNG chunk framing.');
      const length = data.readUInt32BE(offset), type = data.toString('ascii', offset + 4, offset + 8);
      if (length > data.length - offset - 12 || !/^[A-Za-z]{4}$/.test(type)) invalid('Invalid PNG chunk size.');
      if (type === 'acTL') invalid('Animated PNG is not supported by the mobile attachment codec.');
      if (type === 'iCCP' || type === 'cHRM') invalid('PNG with a custom color profile must first be converted to sRGB.');
      if (type === 'gAMA' && (length !== 4 || data.readUInt32BE(offset + 8) !== 45455)) invalid('PNG gamma is not sRGB-compatible.');
      if (type === 'tRNS') hasAlpha = true;
      if (type === 'IDAT') idat = true;
      if (type === 'IEND') {
        if (length !== 0 || offset + 12 !== data.length || !idat) invalid('Invalid PNG end marker.');
        ended = true;
      }
      offset += length + 12;
    }
    if (!ended) invalid('PNG is missing its end marker.');
    result = { mediaType: 'image/png', width, height, orientation: 1, hasAlpha };
  } else if (data[0] === 0xff && data[1] === 0xd8) {
    if (data[data.length - 2] !== 0xff || data[data.length - 1] !== 0xd9) invalid('JPEG is missing its end marker.');
    let offset = 2, width = 0, height = 0, rotate = 1, segments = 0, scan = false;
    while (offset < data.length - 2) {
      if (++segments > 50000 || data[offset++] !== 0xff) invalid('Invalid JPEG marker.');
      while (data[offset] === 0xff) offset++;
      const marker = data[offset++];
      if (offset + 2 > data.length) invalid('Truncated JPEG segment.');
      const length = data.readUInt16BE(offset);
      if (length < 2 || offset + length > data.length) invalid('Invalid JPEG segment size.');
      const segment = data.subarray(offset + 2, offset + length);
      if ([0xc0, 0xc1, 0xc2].includes(marker)) {
        if (segment.length < 6 || segment[0] !== 8 || ![1, 3].includes(segment[5])) invalid('Only 8-bit grayscale/RGB JPEG is supported.');
        height = segment.readUInt16BE(1); width = segment.readUInt16BE(3); dimensions(width, height);
      }
      if (marker === 0xe1 && segment.toString('ascii', 0, 6) === 'Exif\0\0') rotate = orientation(segment);
      if (marker === 0xe2 && segment.toString('ascii', 0, 11) === 'ICC_PROFILE') invalid('JPEG ICC profiles require conversion to sRGB first.');
      if (marker === 0xda) { scan = true; break; }
      offset += length;
    }
    if (!width || !height || !scan) invalid('JPEG has no supported image frame.');
    result = { mediaType: 'image/jpeg', width, height, orientation: rotate, hasAlpha: false };
  } else invalid('Mobile image attachments support PNG and JPEG only.');
  if (declaredMediaType !== undefined && result.mediaType !== declaredMediaType) invalid('Declared image type does not match its bytes.');
  return result;
}
