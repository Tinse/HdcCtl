import { image } from '@kit.ImageKit';
import { util } from '@kit.ArkTS';
import native, { ImageMatchResult } from 'libhdcagent.so';
import { Device, ScreenShot } from './Device';
import { JsonVal, JT_NUM, JT_OBJ, JT_STR } from './Json';

export class MatchOutput {
  found: boolean = false;
  score: number = 0;
  x: number = 0;
  y: number = 0;
  width: number = 0;
  height: number = 0;
  center_x: number = 0;
  center_y: number = 0;
  coordinate_space: string = 'screen_pixels';
}

function integer(args: JsonVal, key: string, fallback: number): number {
  const value: JsonVal | null = args.get(key);
  if (value === null) { return fallback; }
  if (value.type !== JT_NUM || !Number.isSafeInteger(value.num) || value.num < 0 || value.num > 8192) {
    throw new Error(key + ' 必须为 0–8192 的整数');
  }
  return value.num;
}
function check(cancelled: () => boolean): void { if (cancelled()) { throw new Error('图像匹配已取消'); } }
let matchBusy: boolean = false;

export async function matchScreen(device: Device, args: JsonVal | null,
  cancelled: () => boolean): Promise<MatchOutput> {
  if (args === null || args.type !== JT_OBJ) { throw new Error('图像匹配参数必须是对象'); }
  const template: JsonVal | null = args.get('template_base64');
  if (template === null || template.type !== JT_STR || template.str.length === 0 || template.str.length > 2 * 1024 * 1024 ||
      !/^[A-Za-z0-9+/]*={0,2}$/.test(template.str) || template.str.length % 4 !== 0) {
    throw new Error('template_base64 必须是 2 MiB 以内的标准 Base64 图片');
  }
  const thresholdValue: JsonVal | null = args.get('threshold');
  const threshold: number = thresholdValue === null ? 0.95 : thresholdValue.num;
  if (thresholdValue !== null && (thresholdValue.type !== JT_NUM || !Number.isFinite(threshold) || threshold < 0 || threshold > 1)) {
    throw new Error('threshold 必须为 0–1');
  }
  if (matchBusy) { throw new Error('图像匹配正在进行，请稍后重试'); }
  matchBusy = true;
  let screen: image.PixelMap | null = null;
  let pattern: image.PixelMap | null = null;
  let source: image.ImageSource | null = null;
  try {
    check(cancelled);
    const bytes: Uint8Array = new util.Base64Helper().decodeSync(template.str);
    source = image.createImageSource(bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength));
    const metadata: image.ImageInfo = await source.getImageInfo();
    if (metadata.size.width < 1 || metadata.size.height < 1 || metadata.size.width * metadata.size.height > 1000000) {
      throw new Error('模板尺寸无效或超过 100 万像素');
    }
    pattern = await source.createPixelMap({ desiredPixelFormat: image.PixelMapFormat.RGBA_8888 });
    const shot: ScreenShot = await device.screenShot();
    screen = shot.pixelMap;
    check(cancelled);
    if (screen === null) { throw new Error('截屏失败'); }
    const info: image.ImageInfo = await screen.getImageInfo();
    const pi: image.ImageInfo = await pattern.getImageInfo();
    const w: number = info.size.width, h: number = info.size.height;
    const pw: number = pi.size.width, ph: number = pi.size.height;
    if (info.pixelFormat !== image.PixelMapFormat.RGBA_8888 || pi.pixelFormat !== image.PixelMapFormat.RGBA_8888 ||
        w * h > 16000000) { throw new Error('图像像素格式或尺寸不受支持'); }
    const x: number = integer(args, 'x', 0), y: number = integer(args, 'y', 0);
    const rw: number = integer(args, 'width', w - x), rh: number = integer(args, 'height', h - y);
    const screenPixels: ArrayBuffer = new ArrayBuffer(w * h * 4);
    const patternPixels: ArrayBuffer = new ArrayBuffer(pw * ph * 4);
    await screen.readPixelsToBuffer(screenPixels);
    await pattern.readPixelsToBuffer(patternPixels);
    check(cancelled);
    const result: ImageMatchResult = await native.imageMatch(screenPixels, w, h, patternPixels, pw, ph, x, y, rw, rh, threshold);
    check(cancelled);
    if (!result.valid) { throw new Error(result.error || '图像匹配失败'); }
    const out: MatchOutput = new MatchOutput();
    out.found = result.found; out.score = result.score; out.x = result.x; out.y = result.y;
    out.width = pw; out.height = ph; out.center_x = result.x + Math.floor(pw / 2); out.center_y = result.y + Math.floor(ph / 2);
    return out;
  } finally {
    try { if (screen !== null) { await screen.release(); } }
    finally {
      try { if (pattern !== null) { await pattern.release(); } }
      finally {
        try { if (source !== null) { await source.release(); } }
        finally { matchBusy = false; }
      }
    }
  }
}
