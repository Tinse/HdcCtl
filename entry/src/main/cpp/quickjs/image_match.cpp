#include "image_match.h"
#include <cmath>
#include <limits>
namespace hdcctl {
MatchResult MatchImage(const uint8_t *screen, size_t screen_bytes, int width, int height,
                       const uint8_t *pattern, size_t pattern_bytes, int pw, int ph,
                       int rx, int ry, int rw, int rh, double threshold) {
  MatchResult out;
  auto bad = [&](const char *message) { out.error = message; return out; };
  if (!screen || !pattern || width <= 0 || height <= 0 || pw <= 0 || ph <= 0 ||
      width > 8192 || height > 8192 || pw > width || ph > height ||
      rx < 0 || ry < 0 || rw < pw || rh < ph || rx > width - rw || ry > height - rh ||
      !std::isfinite(threshold) || threshold < 0 || threshold > 1)
    return bad("图像尺寸、区域或阈值无效");
  const uint64_t pixels = uint64_t(width) * uint64_t(height);
  const uint64_t pattern_pixels = uint64_t(pw) * uint64_t(ph);
  if (pixels > 16000000 || pattern_pixels > 1000000 ||
      screen_bytes != pixels * 4 || pattern_bytes != pattern_pixels * 4)
    return bad("图像像素缓冲区无效或过大");
  uint64_t active = 0;
  for (uint64_t i = 0; i < pattern_pixels; ++i) {
    const uint8_t alpha = pattern[4 * i + 3];
    if (alpha != 0 && alpha != 255) return bad("模板不支持半透明像素");
    if (alpha) ++active;
  }
  if (!active) return bad("模板没有可见像素");
  const uint64_t positions = uint64_t(rw - pw + 1) * uint64_t(rh - ph + 1);
  if (positions > 90000000 / pattern_pixels) return bad("匹配范围过大；请缩小区域或模板");
  uint64_t best = std::numeric_limits<uint64_t>::max();
  for (int y = ry; y <= ry + rh - ph; ++y) {
    for (int x = rx; x <= rx + rw - pw; ++x) {
      uint64_t sum = 0;
      for (int j = 0; j < ph && sum < best; ++j) {
        for (int i = 0; i < pw; ++i) {
          const size_t p = (size_t(j) * pw + i) * 4;
          if (!pattern[p + 3]) continue;
          const size_t s = (size_t(y + j) * width + x + i) * 4;
          for (int channel = 0; channel < 3; ++channel) {
            const int delta = int(screen[s + channel]) - int(pattern[p + channel]);
            sum += uint64_t(delta < 0 ? -delta : delta);
          }
        }
      }
      if (sum < best) { best = sum; out.x = x; out.y = y; }
    }
  }
  out.valid = true;
  out.score = 1.0 - double(best) / double(active * 3 * 255);
  out.found = out.score >= threshold;
  return out;
}
}
