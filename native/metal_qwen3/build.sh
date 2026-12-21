#!/bin/sh
# Builds libmetal_qwen3.dylib, the native Qwen3-ASR decoder (decoder.h).
# The shaders in decoder.metal are compiled by the system at run time, so the
# library needs decoder.metal beside it or in this directory.
#
#   native/metal_qwen3/build.sh [output.dylib]
#
# Output: $1, else $VELORA_METAL_QWEN3_OUT, else build/native/libmetal_qwen3.dylib.
set -eu
src="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$src/../.." && pwd)"
out="${1:-${VELORA_METAL_QWEN3_OUT:-$repo/build/native/libmetal_qwen3.dylib}}"
mkdir -p "$(dirname "$out")"
# Build beside the destination and rename, so a process that already has the
# old library open never sees a half-written file.
tmp="$out.$$.tmp"
trap 'rm -f "$tmp"' EXIT
/usr/bin/clang++ -arch arm64 -O2 -std=c++17 -fobjc-arc -shared \
  -mmacosx-version-min=14.0 -Wall -Wextra \
  -Wl,-install_name,@rpath/libmetal_qwen3.dylib \
  -framework Foundation -framework Metal \
  "$src/decoder.mm" -o "$tmp"
mv "$tmp" "$out"
echo "$out"
