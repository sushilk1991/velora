#!/bin/sh
# Builds libtinyasr.dylib (Apache-2.0, no Rust dependencies) from the pinned
# upstream commit, and puts the voice-activity model it needs beside it.
# Needs cargo and, the first time, a network connection.
#
#   native/tinyasr/build.sh [output directory]     default: build/native
set -eu
commit=c2e03f26442ab2e4b9e14c3919a85eede2f86d84
vad_sha256=4f4fd094f7d05a852d037c5c190c91fd2c0b87047f4f788da63ad7322e7fbc13
repo="$(cd "$(dirname "$0")/../.." && pwd)"
out="${1:-$repo/build/native}"
src="$repo/build/tinyasr-src"
command -v cargo >/dev/null || { echo "ERROR: TinyASR needs cargo (https://rustup.rs)" >&2; exit 1; }

export CARGO_TARGET_DIR="$repo/build/tinyasr-target"
# A release never trusts a cached checkout or build.
if [ "${VELORA_DISTRIBUTION:-0}" = 1 ]; then rm -rf "$src" "$CARGO_TARGET_DIR"; fi

# The upstream repository carries over 1 GB of models: fetch only the source.
if [ "$(git -C "$src" rev-parse --verify -q HEAD 2>/dev/null)" != "$commit" ] || [ ! -f "$src/src/lib.rs" ]; then
  rm -rf "$src"
  git init -q "$src"
  git -C "$src" remote add origin https://github.com/dkaraush/tinyasr.git
  git -C "$src" config remote.origin.promisor true
  git -C "$src" config remote.origin.partialclonefilter blob:none
  git -C "$src" sparse-checkout set --no-cone /src/ /include/ /Cargo.toml /LICENSE /README.md /models/silero_vad.onnx.gz
  git -C "$src" fetch -q --depth 1 --filter=blob:none origin "$commit"
  git -C "$src" checkout -q --detach "$commit"
fi
# Build exactly the pinned files: cargo would run a stray build.rs.
git -C "$src" checkout -q --force --detach "$commit"
git -C "$src" clean -fdxq
echo "$vad_sha256  $src/models/silero_vad.onnx.gz" | shasum -a 256 -c - >/dev/null

export MACOSX_DEPLOYMENT_TARGET=14.0
# cargo's own strip step leaves a library dyld refuses to load; -x drops the
# local symbols at link time instead.
export CARGO_PROFILE_RELEASE_STRIP=none
export RUSTFLAGS="--remap-path-prefix=$src=tinyasr --remap-path-prefix=$HOME=~ -C link-arg=-Wl,-install_name,@rpath/libtinyasr.dylib,-x"
cargo rustc -q --manifest-path "$src/Cargo.toml" --release --features c-api \
  --target aarch64-apple-darwin --lib --crate-type cdylib

mkdir -p "$out"
# Rename into place, so a process with the old library open keeps a whole file.
tmp="$out/libtinyasr.dylib.$$.tmp"
trap 'rm -f "$tmp"' EXIT
cp "$CARGO_TARGET_DIR/aarch64-apple-darwin/release/libtinyasr.dylib" "$tmp"
codesign --force --sign - "$tmp" 2>/dev/null
python3 -c 'import ctypes, sys; ctypes.CDLL(sys.argv[1]).tinyasr_version()' "$tmp"
mv "$tmp" "$out/libtinyasr.dylib"
cp "$src/models/silero_vad.onnx.gz" "$out/tinyasr-vad.onnx.gz"
cp "$src/LICENSE" "$out/LICENSE.tinyasr"
echo "$out/libtinyasr.dylib"
