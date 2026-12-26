/* SPDX-License-Identifier: Apache-2.0
 * CoreVision line geometry adapted for HdcCtl from shuwei-ai/swai PhoneOcr.ets,
 * commit cf77620bb6912bea1041b2d3b1082121ff2431d3.
 * Changes: reuse Device screenshots, crop actual ROI before recognition,
 * map each axis using measured PixelMap dimensions, bounded output, and keep
 * in-flight native images alive until recognition settles after cancellation.
 */
import { textRecognition } from '@kit.CoreVisionKit';
import { image } from '@kit.ImageKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { Device, ScreenShot } from './Device';
import { JT_NUM, JT_OBJ, JsonVal } from './Json';

export class OcrRect {
  x: number = 0;
  y: number = 0;
  width: number = 0;
  height: number = 0;
}

export class OcrOptions {
  roi: OcrRect | null = null;
  maxDimension: number = 1600;
  maxLines: number = 100;
}

export class OcrLine {
  text: string = '';
  bbox: OcrRect = new OcrRect();
  center_x: number = 0;
  center_y: number = 0;
}

export class ScreenOcrResult {
  text: string = '';
  lines: OcrLine[] = [];
  screen_width: number = 0;
  screen_height: number = 0;
  roi: OcrRect = new OcrRect();
  decoded_width: number = 0;
  decoded_height: number = 0;
  started_at: number = 0;
  captured_at: number = 0;
  decoded_at: number = 0;
  completed_at: number = 0;
  capture_ms: number = 0;
  transfer_ms: number = 0;
  transfer_bytes: number = 0;
  capture_format: string = '';
  decode_ms: number = 0;
  prepare_ms: number = 0;
  recognition_ms: number = 0;
  duration_ms: number = 0;
  truncated: boolean = false;
  coordinate_space: string = 'screen_pixels';
}

class OcrOperation {
  settled: boolean = false;
  abandoned: boolean = false;
  result: ScreenOcrResult | null = null;
  error: Error | null = null;
  phase: string = '截图和传输';
  deadline: number = Date.now() + 65000;
}

function integer(args: JsonVal, key: string, minimum: number, maximum: number, fallback?: number): number {
  const value: JsonVal | null = args.get(key);
  if (value === null && fallback !== undefined) { return fallback; }
  if (value === null || value.type !== JT_NUM || !Number.isSafeInteger(value.num) ||
    value.num < minimum || value.num > maximum) {
    throw new Error(key + ' 必须是 ' + minimum + '～' + maximum + ' 的整数。');
  }
  return value.num;
}

export function screenOcrOptions(args: JsonVal | null): OcrOptions {
  const options: OcrOptions = new OcrOptions();
  if (args === null) { return options; }
  if (args.type !== JT_OBJ) { throw new Error('screen_ocr arguments 必须是对象。'); }
  for (const key of args.obj.keys()) {
    if (key !== 'roi' && key !== 'max_dimension' && key !== 'max_lines') { throw new Error('未知 OCR 参数：' + key); }
  }
  options.maxDimension = integer(args, 'max_dimension', 320, 4096, 1600);
  options.maxLines = integer(args, 'max_lines', 1, 200, 100);
  const region: JsonVal | null = args.get('roi');
  if (region !== null) {
    if (region.type !== JT_OBJ) { throw new Error('roi 必须包含 x、y、width、height。'); }
    for (const key of region.obj.keys()) {
      if (key !== 'x' && key !== 'y' && key !== 'width' && key !== 'height') { throw new Error('未知 ROI 参数：' + key); }
    }
    const rect: OcrRect = new OcrRect();
    rect.x = integer(region, 'x', 0, 32768);
    rect.y = integer(region, 'y', 0, 32768);
    rect.width = integer(region, 'width', 1, 32768);
    rect.height = integer(region, 'height', 1, 32768);
    options.roi = rect;
  }
  return options;
}

/** Consumes only a freshly captured Device PixelMap, never a cached UI image. */
export class ScreenOcr {
  private static instance: ScreenOcr = new ScreenOcr();
  private busy: boolean = false;

  static getInstance(): ScreenOcr { return ScreenOcr.instance; }

  async recognize(device: Device, options: OcrOptions, isCancelled: () => boolean): Promise<ScreenOcrResult> {
    this.checkCancelled(isCancelled);
    if (!canIUse('SystemCapability.AI.OCR.TextRecognition')) {
      throw new Error('当前设备或系统不支持 CoreVision 屏幕文字识别，请使用 screenshot 或 get_ui_tree。');
    }
    if (this.busy) { throw new Error('上一项 OCR 正在收尾，请稍后重试。取消不会强制终止系统 OCR。'); }
    this.busy = true;
    const operation: OcrOperation = new OcrOperation();
    this.perform(device, options, operation, isCancelled).then((result: ScreenOcrResult) => {
      operation.result = result;
      operation.settled = true;
      this.busy = false;
    }).catch((error: BusinessError) => {
      operation.error = new Error(error.message || '屏幕 OCR 失败。');
      operation.settled = true;
      this.busy = false;
    });
    while (!operation.settled) {
      if (isCancelled()) {
        operation.abandoned = true;
        throw new Error('屏幕 OCR 已取消；已开始的系统识别会在结束后释放图像。');
      }
      if (Date.now() >= operation.deadline) {
        operation.abandoned = true;
        throw new Error('屏幕 OCR 超时（' + operation.phase + '）；系统操作仍可能在收尾，请稍后重试。');
      }
      await new Promise<void>((resolve: () => void) => { setTimeout(resolve, 100); });
    }
    this.checkCancelled(isCancelled);
    if (operation.error !== null) { throw operation.error; }
    if (operation.result === null) { throw new Error('系统 OCR 没有返回识别结果。'); }
    return operation.result;
  }

  private async perform(device: Device, options: OcrOptions, operation: OcrOperation,
    isCancelled: () => boolean): Promise<ScreenOcrResult> {
    const started: number = Date.now();
    let pixelMap: image.PixelMap | null = null;
    const cancelled: () => boolean = (): boolean => operation.abandoned || isCancelled();
    try {
      this.checkCancelled(cancelled);
      const shot: ScreenShot = await device.screenShot('', true);
      operation.phase = '图像预处理';
      pixelMap = shot.pixelMap;
      this.checkCancelled(cancelled);
      if (pixelMap === null) { throw new Error('截屏失败：没有可识别的图像。'); }
      const original: image.ImageInfo = await pixelMap.getImageInfo();
      const width: number = original.size.width;
      const height: number = original.size.height;
      if (width < 1 || height < 1 || width !== shot.width || height !== shot.height) {
        throw new Error('截屏尺寸与图像数据不一致，无法返回可靠坐标。');
      }
      if (original.pixelFormat !== image.PixelMapFormat.RGBA_8888) {
        throw new Error('截屏像素格式不受 CoreVision OCR 支持，需要 RGBA_8888。');
      }
      const region: OcrRect = options.roi || new OcrRect();
      if (options.roi === null) { region.width = width; region.height = height; }
      if (region.x + region.width > width || region.y + region.height > height) {
        throw new Error('ROI 超出实际屏幕 ' + width + '×' + height + '，请重新观察截图尺寸。');
      }
      if (options.roi !== null) {
        const crop: image.Region = { x: region.x, y: region.y, size: { width: region.width, height: region.height } };
        await pixelMap.crop(crop);
        this.checkCancelled(cancelled);
        const cropped: image.ImageInfo = await pixelMap.getImageInfo();
        if (cropped.size.width !== region.width || cropped.size.height !== region.height) {
          throw new Error('图像裁剪未得到预期 ROI，已停止识别以免返回错误坐标。');
        }
      }
      const scale: number = Math.min(1, options.maxDimension / Math.max(region.width, region.height));
      if (scale < 1) { await pixelMap.scale(scale, scale); }
      this.checkCancelled(cancelled);
      const decoded: image.ImageInfo = await pixelMap.getImageInfo();
      if (decoded.size.width < 1 || decoded.size.height < 1) { throw new Error('OCR 缩放图像尺寸无效。'); }
      const recognizeAt: number = Date.now();
      operation.phase = 'CoreVision 识别';
      operation.deadline = recognizeAt + 20000;
      const vision: textRecognition.VisionInfo = { pixelMap: pixelMap };
      const config: textRecognition.TextRecognitionConfiguration = { isDirectionDetectionSupported: false };
      let recognized: textRecognition.TextRecognitionResult;
      try { recognized = await textRecognition.recognizeText(vision, config); }
      catch (error) {
        const failure: BusinessError = error as BusinessError;
        throw new Error('CoreVision OCR 识别失败（' + (failure.code || 'unknown') +
          '）；该设备可能缺少可用 OCR 服务，请稍后重试或使用截图/控件树。');
      }
      this.checkCancelled(cancelled);
      const result: ScreenOcrResult = this.mapResult(recognized, region, width, height,
        decoded.size.width, decoded.size.height, options.maxLines);
      result.started_at = started;
      result.captured_at = shot.takenAt;
      result.decoded_at = shot.decodedAt;
      result.completed_at = Date.now();
      result.capture_ms = shot.takenAt - started;
      result.transfer_ms = shot.transferredAt - shot.takenAt;
      result.transfer_bytes = shot.rawBytes;
      result.capture_format = shot.format;
      result.decode_ms = shot.decodedAt - shot.transferredAt;
      result.prepare_ms = recognizeAt - shot.decodedAt;
      result.recognition_ms = result.completed_at - recognizeAt;
      result.duration_ms = result.completed_at - started;
      return result;
    } finally {
      // A cancelled caller may already have returned. Native OCR must finish
      // before its input PixelMap is released; busy stays true until this point.
      if (pixelMap !== null) { try { await pixelMap.release(); } catch (_) {} }
    }
  }

  private mapResult(recognized: textRecognition.TextRecognitionResult, region: OcrRect,
    screenWidth: number, screenHeight: number, decodedWidth: number, decodedHeight: number,
    maxLines: number): ScreenOcrResult {
    const result: ScreenOcrResult = new ScreenOcrResult();
    result.screen_width = screenWidth;
    result.screen_height = screenHeight;
    result.roi = region;
    result.decoded_width = decodedWidth;
    result.decoded_height = decodedHeight;
    const scaleX: number = region.width / decodedWidth;
    const scaleY: number = region.height / decodedHeight;
    let characters: number = 0;
    for (const block of recognized.blocks) {
      for (const line of block.lines) {
        const value: string = line.value.trim();
        if (value.length === 0) { continue; }
        if (result.lines.length >= maxLines || characters >= 12000) { result.truncated = true; continue; }
        if (line.cornerPoints.length < 2) { result.truncated = true; continue; }
        let left: number = Infinity;
        let top: number = Infinity;
        let right: number = -Infinity;
        let bottom: number = -Infinity;
        for (const point of line.cornerPoints) {
          if (!Number.isFinite(point.x) || !Number.isFinite(point.y)) { continue; }
          left = Math.min(left, point.x);
          top = Math.min(top, point.y);
          right = Math.max(right, point.x);
          bottom = Math.max(bottom, point.y);
        }
        if (!Number.isFinite(left) || right <= left || bottom <= top) { result.truncated = true; continue; }
        const x1: number = Math.max(region.x, Math.min(region.x + region.width, Math.floor(region.x + left * scaleX)));
        const y1: number = Math.max(region.y, Math.min(region.y + region.height, Math.floor(region.y + top * scaleY)));
        const x2: number = Math.max(region.x, Math.min(region.x + region.width, Math.ceil(region.x + right * scaleX)));
        const y2: number = Math.max(region.y, Math.min(region.y + region.height, Math.ceil(region.y + bottom * scaleY)));
        if (x2 <= x1 || y2 <= y1) { result.truncated = true; continue; }
        const output: OcrLine = new OcrLine();
        output.text = value.slice(0, Math.min(2000, 12000 - characters));
        if (output.text.length < value.length) { result.truncated = true; }
        characters += output.text.length;
        output.bbox.x = x1;
        output.bbox.y = y1;
        output.bbox.width = x2 - x1;
        output.bbox.height = y2 - y1;
        output.center_x = Math.min(screenWidth - 1, Math.round((x1 + x2) / 2));
        output.center_y = Math.min(screenHeight - 1, Math.round((y1 + y2) / 2));
        result.lines.push(output);
      }
    }
    result.text = result.lines.map((line: OcrLine): string => line.text).join('\n');
    return result;
  }

  private checkCancelled(isCancelled: () => boolean): void {
    if (isCancelled()) { throw new Error('屏幕 OCR 已取消。'); }
  }
}
