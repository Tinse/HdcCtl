#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
src="$root/entry/src/main/cpp/quickjs"
obj="$(mktemp -d)"
trap 'rm -rf "$obj"' EXIT
for f in quickjs dtoa libregexp libunicode cutils; do
  gcc -O0 -g -D_GNU_SOURCE -DCONFIG_VERSION='"2026-06-04"' -I"$src/vendor" -c "$src/vendor/$f.c" -o "$obj/$f.o"
done
g++ -std=c++17 -O0 -g -I"$src" -I"$src/vendor" "$src/script_engine.cpp" "$src/device_queue.cpp" \
  "$root/tools/fixtures/quickjs-engine-test.cpp" "$obj"/*.o -lm -lpthread -ldl -o "$obj/test"
"$obj/test"
