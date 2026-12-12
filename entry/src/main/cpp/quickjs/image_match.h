#pragma once
#include <cstddef>
#include <cstdint>
#include <string>
namespace hdcctl {
struct MatchResult { bool valid = false, found = false; int x = 0, y = 0; double score = 0; std::string error; };
// Packed RGBA buffers; fully transparent template pixels are ignored.
MatchResult MatchImage(const uint8_t *screen, size_t screen_bytes, int width, int height,
                       const uint8_t *pattern, size_t pattern_bytes, int pw, int ph,
                       int rx, int ry, int rw, int rh, double threshold);
}
