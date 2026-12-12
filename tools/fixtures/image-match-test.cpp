#include "image_match.h"
#include <cassert>
#include <iostream>
#include <vector>
int main() {
  std::vector<uint8_t> screen(8 * 7 * 4, 255), pattern(2 * 2 * 4, 255);
  for (int j = 0; j < 2; ++j) for (int i = 0; i < 2; ++i) {
    size_t p = (j * 2 + i) * 4, s = ((j + 3) * 8 + i + 4) * 4;
    pattern[p] = screen[s] = uint8_t(10 + i * 50 + j * 20);
    pattern[p + 1] = screen[s + 1] = 33;
    pattern[p + 2] = screen[s + 2] = 100;
  }
  auto result = hdcctl::MatchImage(screen.data(), screen.size(), 8, 7, pattern.data(), pattern.size(), 2, 2, 0, 0, 8, 7, 1);
  assert(result.valid && result.found && result.x == 4 && result.y == 3 && result.score == 1);
  result = hdcctl::MatchImage(screen.data(), screen.size(), 8, 7, pattern.data(), pattern.size(), 2, 2, 0, 0, 3, 3, 1);
  assert(result.valid && !result.found && result.score < 1);
  for (size_t p = 3; p < pattern.size(); p += 4) pattern[p] = 0;
  result = hdcctl::MatchImage(screen.data(), screen.size(), 8, 7, pattern.data(), pattern.size(), 2, 2, 0, 0, 8, 7, 0.8);
  assert(!result.valid);
  pattern[3] = 255;
  result = hdcctl::MatchImage(screen.data(), screen.size(), 8, 7, pattern.data(), pattern.size(), 2, 2, 0, 0, 8, 7, 1);
  assert(result.valid && result.found && result.x == 4 && result.y == 3);
  pattern[7] = 100;
  result = hdcctl::MatchImage(screen.data(), screen.size(), 8, 7, pattern.data(), pattern.size(), 2, 2, 0, 0, 8, 7, 0.8);
  assert(!result.valid);
  pattern[7] = 0;
  result = hdcctl::MatchImage(screen.data(), screen.size() - 1, 8, 7, pattern.data(), pattern.size(), 2, 2, 0, 0, 8, 7, 0.8);
  assert(!result.valid);
  std::vector<uint8_t> large(1000 * 1000 * 4, 255), template_image(20 * 20 * 4, 255);
  result = hdcctl::MatchImage(large.data(), large.size(), 1000, 1000, template_image.data(), template_image.size(), 20, 20, 0, 0, 1000, 1000, 0.8);
  assert(!result.valid);
  std::cout << "image match: PASS\n";
}
