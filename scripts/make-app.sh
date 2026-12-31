#!/bin/zsh
# Builds Velora.app by hand from the SwiftPM binary (no Xcode).
#
# - Release build via swift build
# - Bundle layout: Velora.app/Contents/{MacOS,Resources}
# - Info.plist copied from Resources/Info.plist (authoritative for the bundle;
#   the binary also embeds a copy in __TEXT,__info_plist for bare-binary runs)
# - Self-contained: the Python engine project is copied into
#   Contents/Resources/engine (with a .velora-build stamp) and the uv binary
#   into Contents/Resources/bin/uv. On first launch the app syncs the engine
#   to ~/Library/Application Support/Velora/engine and bootstraps the venv
#   there with the bundled uv — the .app works on machines with nothing but
#   the .app (models still download from Hugging Face on first run).
# - Development bundles may carry VeloraEngineDir as a checkout fallback.
#   Distribution bundles never expose a builder-local path and use only their
#   bundled engine (or an explicit VELORA_ENGINE_DIR runtime override).
# - UI sounds (every cue in every set: start/stop/error/prestop/noresult,
#   Classic plus soft-* and chime-*) generated if missing, copied in, and
#   verified present in the bundle
# - The bundled executable is stripped; its symbols stay in build/Velora.app.dSYM
#   for symbolicating crash reports. Distribution builds also compile out the
#   self-test harness (Sources/Velora/Selftest).
# - Development builds require a stable signing identity so TCC grants survive
#   rebuilds. make-dmg.sh sets
#   VELORA_DISTRIBUTION=1, which requires a Developer ID Application identity
#   and an Apple-issued Developer ID provisioning profile that authorizes the
#   microphone and iCloud Documents entitlements. Restricted entitlements fail
#   closed before version stamping or compilation.
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/signing-config.sh

CONFIG="${1:-release}"
# Second arg = version bump level for this build (default patch). A new build
# never reuses a version: patch for rebuilds/fixes, minor for feature rounds,
# major for big releases, none to leave VERSION untouched (throwaway dev builds).
BUMP="${2:-patch}"

# A public bundle must bootstrap its private engine on a clean Mac. Resolve
# this before version stamping so a missing packaging dependency fails closed.
UV_BIN="$(command -v uv || true)"
require_bundle_uv "${VELORA_DISTRIBUTION:-0}" "$UV_BIN"

# Resolve and validate distribution credentials before bumping the version or
# doing an expensive build, so missing/mismatched provisioning cannot leave
# release metadata in a half-finished state.
PROVISIONING_PROFILE=""
PROFILE_PLIST=""
SIGNED_ENTITLEMENTS=""
trap '[[ -z "${PROFILE_PLIST:-}" ]] || rm -f "$PROFILE_PLIST"; [[ -z "${SIGNED_ENTITLEMENTS:-}" ]] || rm -f "$SIGNED_ENTITLEMENTS"' EXIT
if [[ "${VELORA_DISTRIBUTION:-0}" == "1" ]]; then
  if [[ -z "${VELORA_PROVISIONING_PROFILE:-}" ]]; then
    echo "ERROR: distribution builds require VELORA_PROVISIONING_PROFILE" >&2
    exit 1
  fi
  PROVISIONING_PROFILE="${VELORA_PROVISIONING_PROFILE}"
  PROFILE_PLIST="$(mktemp "${TMPDIR:-/tmp}/velora-profile.XXXXXX")"
  decode_and_validate_provisioning_profile \
    "$PROVISIONING_PROFILE" Resources/Velora.entitlements Resources/Info.plist "$PROFILE_PLIST"

  IDENTITY="${DEVELOPER_ID_APPLICATION:-$(
    security find-identity -v -p codesigning 2>/dev/null \
      | grep -F "(${VELORA_TEAM_ID})\"" \
      | sed -n 's/.*"\(Developer ID Application: [^"]*\)".*/\1/p' \
      | head -n 1
  )}"
  if [[ -z "$IDENTITY" ]]; then
    echo "ERROR: distribution builds require a Developer ID Application identity" >&2
    exit 1
  fi
  validate_developer_id_identity_name "$IDENTITY"
else
  IDENTITY="$(select_local_signing_identity)"
  echo "Local signing with: $IDENTITY"
fi

VERSION="$(./scripts/bump-version.sh "$BUMP")"
# Monotonic build number for CFBundleVersion (commit count; always increases).
BUILD_NUM="$(git rev-list --count HEAD 2>/dev/null || echo 1)"
echo "Building Velora $VERSION (build $BUILD_NUM)"

# Keep the source Info.plist in sync BEFORE swift build so the binary's embedded
# __info_plist section (bare-binary runs) reports the same version as the bundle.
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" Resources/Info.plist 2>/dev/null \
  || /usr/libexec/PlistBuddy -c "Add :CFBundleShortVersionString string $VERSION" Resources/Info.plist
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUM" Resources/Info.plist 2>/dev/null \
  || /usr/libexec/PlistBuddy -c "Add :CFBundleVersion string $BUILD_NUM" Resources/Info.plist

# SwiftPM does not track the plist consumed only through the linker's
# `-sectcreate` flag. Removing the executable forces a real relink against the
# freshly stamped plist; touching a source file is insufficient under whole-
# module optimization because SwiftPM can still reuse the old linked product.
rm -f ".build/$CONFIG/Velora"
SWIFT_BUILD_ARGS=(-c "$CONFIG")
if [[ "${VELORA_DISTRIBUTION:-0}" == "1" ]]; then
  # The DMG leaves out the test harness (Sources/Velora/Selftest sits behind
  # #if !VELORA_DISTRIBUTION). Local bundles keep it, so permission-gated
  # runs of build/Velora.app --selftest still work.
  SWIFT_BUILD_ARGS+=(-Xswiftc -DVELORA_DISTRIBUTION)
fi
swift build "${SWIFT_BUILD_ARGS[@]}"

BIN=".build/$CONFIG/Velora"
SHIPPED_BIN=".build/$CONFIG/Velora-stripped"
IS_DEV_BUNDLE=0
if [[ "$CONFIG" == "debug" && "${VELORA_DISTRIBUTION:-0}" != "1" ]]; then
  IS_DEV_BUNDLE=1
fi
if (( IS_DEV_BUNDLE )); then
  APP="build/Velora Dev.app"
  DSYM="build/Velora Dev.app.dSYM"
  APP_BUNDLE_ID="$VELORA_DEV_BUNDLE_ID"
  APP_DISPLAY_NAME="Velora Dev"
else
  APP="build/Velora.app"
  DSYM="build/Velora.app.dSYM"
  APP_BUNDLE_ID="$VELORA_BUNDLE_ID"
  APP_DISPLAY_NAME="Velora"
fi

# Ship a stripped executable and keep its symbols in a dSYM beside the bundle
# (make-dmg.sh archives it next to the DMG) so crash reports stay
# symbolicatable. -x drops only local symbols and the debug map: the Swift and
# Objective-C metadata sections, the export trie (_main), and LC_UUID, which
# matches a crash report to this dSYM, are untouched. The SwiftPM product
# stays unstripped for .build/$CONFIG/Velora runs.
mkdir -p build
# Drop the previous app with its dSYM so a failed build never leaves one
# paired with the other's symbols.
rm -rf "$APP" "$DSYM"
dsymutil "$BIN" -o "$DSYM"
cp "$BIN" "$SHIPPED_BIN"
strip -x "$SHIPPED_BIN"

# Stripping invalidates Swift's signature. Re-sign before executing the bare
# metadata probe; the app receives its entitlements and final seal below.
codesign --force --sign "$IDENTITY" "$SHIPPED_BIN"

DSYM_UUID="$(dwarfdump --uuid "$DSYM" | awk '{print $2}')"
SHIPPED_UUID="$(dwarfdump --uuid "$SHIPPED_BIN" | awk '{print $2}')"
if [[ -z "$SHIPPED_UUID" || "$DSYM_UUID" != "$SHIPPED_UUID" ]]; then
  echo "ERROR: $DSYM ($DSYM_UUID) does not match the shipped executable ($SHIPPED_UUID)" >&2
  exit 1
fi
# A dSYM without debug info still has the right UUID; resolving _main to its
# source file proves dsymutil found the object files' DWARF.
MAIN_ADDRESS="$(nm "$BIN" | awk '$3 == "_main" { print "0x" $1 }')"
if [[ "$(atos -o "$DSYM" -arch arm64 -l 0x100000000 "$MAIN_ADDRESS")" != *'(main.swift:'* ]]; then
  echo "ERROR: $DSYM has no debug info for _main; check dsymutil's output above" >&2
  exit 1
fi
if [[ "${VELORA_DISTRIBUTION:-0}" == "1" ]]; then
  validate_distribution_executable "$SHIPPED_BIN"
fi

# Exercise the headless path that reads the binary's embedded plist. The outer
# bundle can have the right version while CLI/MCP still reports stale metadata,
# so fail the build before signing if the two diverge. This runs the stripped
# bytes that ship.
MCP_CHECK_ROOT=".build/$CONFIG/mcp-version-check"
mkdir -p "$MCP_CHECK_ROOT/Resources/bin"
ln -sf "$(pwd)/$SHIPPED_BIN" "$MCP_CHECK_ROOT/Resources/bin/velora"
MCP_METADATA="$(printf '%s\n' \
  '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' \
  | "$MCP_CHECK_ROOT/Resources/bin/velora" mcp)"
rm -rf "$MCP_CHECK_ROOT"
if [[ "$MCP_METADATA" != *'"version":"'"$VERSION"'"'* ]]; then
  echo "ERROR: embedded MCP version does not match $VERSION: $MCP_METADATA" >&2
  exit 1
fi

# Ensure sounds exist (checked-in normally; regenerate when absent).
#
# SOUND_CUES mirrors `SoundPlayer.Cue.allCases` and SOUND_SETS mirrors
# `SoundSet.allCases`; `--selftest` asserts the same pairing on the asset
# names. A cue added to one list and not the others fails this build, which
# is how a missing classic cue used to reach the bundle unnoticed.
SOUND_CUES=(start stop error prestop noresult)
SOUND_SETS=(soft chime)
SOUND_ASSETS=()
for cue in $SOUND_CUES; do
  SOUND_ASSETS+=("Resources/$cue.caf")
  for set in $SOUND_SETS; do SOUND_ASSETS+=("Resources/$set-$cue.caf"); done
done
missing_sound=0
for asset in $SOUND_ASSETS; do
  [[ -f "$asset" ]] || missing_sound=1
done
if (( missing_sound )); then
  ./scripts/make-sounds.sh
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cp "$SHIPPED_BIN" "$APP/Contents/MacOS/Velora"
cp Resources/Info.plist "$APP/Contents/Info.plist"
# Every cue in every set, then a hard check that each expected file landed:
# a cue that is missing here plays as silence at runtime, which no test on
# the checkout can see.
cp Resources/*.caf "$APP/Contents/Resources/"
for asset in $SOUND_ASSETS; do
  [[ -f "$APP/Contents/Resources/${asset:t}" ]] || {
    echo "ERROR: ${asset:t} missing from $APP/Contents/Resources" >&2
    exit 1
  }
done
cp -R Resources/en.lproj Resources/es.lproj "$APP/Contents/Resources/"
python3 scripts/app-intents-metadata.py
cp -R Resources/Metadata.appintents "$APP/Contents/Resources/"
cp Resources/AppIcon.icns "$APP/Contents/Resources/"  # CFBundleIconFile = AppIcon
mkdir -p "$APP/Contents/Resources/SublimeText"
cp Resources/SublimeText/VeloraVoiceEdit.py \
  Resources/SublimeText/.python-version \
  "$APP/Contents/Resources/SublimeText/"

# Bake the absolute engine directory only into local development bundles. A
# public artifact must not disclose or depend on the builder's checkout path.
ENGINE_DIR="$(pwd)/engine"
/usr/libexec/PlistBuddy -c "Delete :VeloraEngineDir" "$APP/Contents/Info.plist" 2>/dev/null || true
if [[ "${VELORA_DISTRIBUTION:-0}" != "1" ]]; then
  /usr/libexec/PlistBuddy -c "Add :VeloraEngineDir string $ENGINE_DIR" "$APP/Contents/Info.plist"
fi

# Version keys, from the VERSION source of truth (make-dmg.sh names the image
# after CFBundleShortVersionString). The bundle plist was just copied from
# Resources/Info.plist, which we already stamped above — set explicitly anyway
# so the bundle is correct even if the copy source drifts.
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$APP/Contents/Info.plist" 2>/dev/null \
  || /usr/libexec/PlistBuddy -c "Add :CFBundleShortVersionString string $VERSION" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUM" "$APP/Contents/Info.plist" 2>/dev/null \
  || /usr/libexec/PlistBuddy -c "Add :CFBundleVersion string $BUILD_NUM" "$APP/Contents/Info.plist"
if (( IS_DEV_BUNDLE )); then
  /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $APP_BUNDLE_ID" "$APP/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Set :CFBundleName $APP_DISPLAY_NAME" "$APP/Contents/Info.plist"
  /usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName $APP_DISPLAY_NAME" "$APP/Contents/Info.plist"
fi

# Bundle the engine project (sources + lockfile; no venv/tests/caches) so the
# .app is self-contained. ResourceLocator syncs this to Application Support
# on first launch and uv bootstraps the venv there.
BUNDLED_ENGINE="$APP/Contents/Resources/engine"
mkdir -p "$BUNDLED_ENGINE"
rsync -a \
  --exclude '.venv' --exclude 'tests' \
  --exclude '__pycache__' --exclude '.pytest_cache' \
  engine/pyproject.toml engine/uv.lock engine/README.md engine/src \
  "$BUNDLED_ENGINE/"
cp LICENSE "$BUNDLED_ENGINE/LICENSE"

# Build stamp: lets the app detect a new engine version and re-sync it to
# Application Support (preserving the existing venv).
GIT_REV="$(git rev-parse HEAD 2>/dev/null || echo unknown)"
printf '%s %s\n' "$GIT_REV" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$BUNDLED_ENGINE/.velora-build"

# Bundle uv (self-contained static binary; arm64-only app) so the engine can
# bootstrap on machines without uv installed.
mkdir -p "$APP/Contents/Resources/bin"
# Default macOS volumes are case-insensitive, so `Velora` and `velora` cannot
# coexist in Contents/MacOS. Keep the lowercase CLI in Resources/bin and point
# it at the one signed app executable; argv[0] still selects headless mode.
ln -s ../../MacOS/Velora "$APP/Contents/Resources/bin/velora"
if [[ -n "$UV_BIN" ]]; then
  cp "$UV_BIN" "$APP/Contents/Resources/bin/uv"
  chmod 755 "$APP/Contents/Resources/bin/uv"
else
  echo "WARNING: uv not found on PATH — development bundle will use a system uv"
fi

# Ship the native LFM3 worker (the default writing model's runtime) beside
# its supervisor. Only the exact build pinned in native_runtime.py is
# accepted; the app exports Resources/native as VELORA_NATIVE_BINARY_DIR.
NATIVE_RUNTIME_PY=engine/src/velora_engine/native_runtime.py
NATIVE_BINARY_PIN="$(sed -n 's/^BINARY_SHA256 = "\([0-9a-f]\{64\}\)"$/\1/p' "$NATIVE_RUNTIME_PY")"
NATIVE_SUPERVISOR_PIN="$(sed -n 's/^SUPERVISOR_SHA256 = "\([0-9a-f]\{64\}\)"$/\1/p' "$NATIVE_RUNTIME_PY")"
NATIVE_SRC=""
NATIVE_SRC_VERIFIED_SIGNED=0
for candidate in build/native/velora-cleanup-native /tmp/velora-native-research/build/velora-cleanup-native; do
  if [[ -f "$candidate" ]]; then NATIVE_SRC="$candidate"; break; fi
done
if [[ -z "$NATIVE_SRC" ]]; then
  SIGNED_NATIVE_DIR="${VELORA_SIGNED_NATIVE_DIR:-/Applications/Velora.app/Contents/Resources/native}"
  if [[ -f "$SIGNED_NATIVE_DIR/velora-cleanup-native" && -f "$SIGNED_NATIVE_DIR/manifest.json" ]]; then
    if python3 - "$SIGNED_NATIVE_DIR" "$NATIVE_BINARY_PIN" "$NATIVE_SUPERVISOR_PIN" <<'PY'
import hashlib, json, pathlib, sys
root, bin_pin, sup_pin = pathlib.Path(sys.argv[1]), sys.argv[2], sys.argv[3]
manifest = json.loads((root / "manifest.json").read_text())
actual = hashlib.sha256((root / "velora-cleanup-native").read_bytes()).hexdigest()
ok = (
    manifest.get("schema") == 1
    and manifest.get("binary_sha256") == bin_pin
    and manifest.get("supervisor_sha256") == sup_pin
    and manifest.get("signed_binary_sha256") == actual
)
sys.exit(0 if ok else 1)
PY
    then
      if codesign --verify --strict "$SIGNED_NATIVE_DIR/velora-cleanup-native" >/dev/null 2>&1; then
        SIGNED_SIG="$(codesign -dvvv "$SIGNED_NATIVE_DIR/velora-cleanup-native" 2>&1)"
        if grep -q '^Authority=Developer ID Application:' <<< "$SIGNED_SIG" \
           && validate_signature_team_value "$(sed -n 's/^TeamIdentifier=//p' <<< "$SIGNED_SIG" | head -n 1)" >/dev/null 2>&1 \
           && "$SIGNED_NATIVE_DIR/velora-cleanup-native" --selftest >/dev/null 2>&1; then
          NATIVE_SRC="$SIGNED_NATIVE_DIR/velora-cleanup-native"
          NATIVE_SRC_VERIFIED_SIGNED=1
        fi
      fi
    fi
  fi
fi
NATIVE_DIR="$APP/Contents/Resources/native"
if [[ -n "$NATIVE_SRC" ]]; then
  if [[ "$NATIVE_SRC_VERIFIED_SIGNED" != "1" ]] \
     && [[ "$(shasum -a 256 "$NATIVE_SRC" | awk '{print $1}')" != "$NATIVE_BINARY_PIN" ]]; then
    echo "ERROR: $NATIVE_SRC is not the native worker pinned in $NATIVE_RUNTIME_PY" >&2
    exit 1
  fi
  if [[ "$(shasum -a 256 native/cleanup/supervise.py | awk '{print $1}')" != "$NATIVE_SUPERVISOR_PIN" ]]; then
    echo "ERROR: native/cleanup/supervise.py does not match SUPERVISOR_SHA256" >&2
    exit 1
  fi
  mkdir -p "$NATIVE_DIR"
  cp "$NATIVE_SRC" "$NATIVE_DIR/velora-cleanup-native"
  chmod 755 "$NATIVE_DIR/velora-cleanup-native"
  cp native/cleanup/supervise.py native/cleanup/LICENSE.llama.cpp "$NATIVE_DIR/"
  chmod 644 "$NATIVE_DIR/supervise.py" "$NATIVE_DIR/LICENSE.llama.cpp"
elif [[ "${VELORA_DISTRIBUTION:-0}" == "1" ]]; then
  echo "ERROR: distribution builds require the pinned native worker (LFM3 Fast is the default writing model)." >&2
  echo "       Build it per native/cleanup/README.md into build/native/velora-cleanup-native." >&2
  exit 1
else
  echo "WARNING: native worker not found — LFM3 Fast will be unavailable in this bundle"
fi

# Ship the native Qwen3-ASR decoder in the same directory, built from source
# for every bundle. The engine compiles decoder.metal when it loads the model,
# so the shader source travels beside the library (qwen3_metal.py finds both
# through VELORA_NATIVE_BINARY_DIR). Without them Qwen3-ASR still decodes on MLX.
mkdir -p "$NATIVE_DIR"
METAL_QWEN3_LIB="$NATIVE_DIR/libmetal_qwen3.dylib"
native/metal_qwen3/build.sh "$METAL_QWEN3_LIB" >/dev/null
cp native/metal_qwen3/decoder.metal "$NATIVE_DIR/decoder.metal"
chmod 755 "$METAL_QWEN3_LIB"
chmod 644 "$NATIVE_DIR/decoder.metal"

# Ship the TinyASR library for the single-language speech models. It is built
# from a pinned upstream commit, so it needs cargo and, once, the network.
TINYASR_LIB="$NATIVE_DIR/libtinyasr.dylib"
if ! native/tinyasr/build.sh "$NATIVE_DIR" >/dev/null; then
  if [[ "${VELORA_DISTRIBUTION:-0}" == "1" ]]; then
    echo "ERROR: distribution builds require TinyASR; see the error above." >&2
    exit 1
  fi
  echo "WARNING: TinyASR did not build; its speech models will not load in this bundle"
fi

printf 'APPL????' > "$APP/Contents/PkgInfo"

if [[ "${VELORA_DISTRIBUTION:-0}" == "1" ]]; then
  embed_provisioning_profile "$PROVISIONING_PROFILE" "$APP"
fi

# Sign inside-out. The bundle Info.plist takes precedence over the binary's
# __info_plist section once inside a bundle.
SIGN_ARGS=(--force)
APP_SIGN_ARGS=()
if [[ "${VELORA_DISTRIBUTION:-0}" == "1" ]]; then
  SIGN_ARGS+=(--sign "$IDENTITY" --options runtime --timestamp)
  APP_SIGN_ARGS+=(--entitlements Resources/Velora.entitlements)
  echo "Distribution signing with: $IDENTITY"
else
  SIGN_ARGS+=(--sign "$IDENTITY")
  # Unrestricted entitlements only (no profile in dev): Apple Events must be
  # in the signature or macOS refuses every send promptlessly (-1743).
  APP_SIGN_ARGS+=(--entitlements Resources/Velora-dev.entitlements)
fi
# Sign the nested uv binary explicitly (Resources/ binaries are sealed as
# resources, not nested code; re-sign it before the outer seal is computed).
if [[ -x "$APP/Contents/Resources/bin/uv" ]]; then
  codesign "${SIGN_ARGS[@]}" "$APP/Contents/Resources/bin/uv"
fi
if [[ -f "$NATIVE_DIR/velora-cleanup-native" ]]; then
  codesign "${SIGN_ARGS[@]}" "$NATIVE_DIR/velora-cleanup-native"
  # Signing rewrites the binary. Record its signed SHA beside the verified
  # build pin; the outer seal below covers this manifest.
  NATIVE_SIGNED_SHA="$(shasum -a 256 "$NATIVE_DIR/velora-cleanup-native" | awk '{print $1}')"
  printf '{"schema": 1, "binary_sha256": "%s", "signed_binary_sha256": "%s", "supervisor_sha256": "%s"}\n' \
    "$NATIVE_BINARY_PIN" "$NATIVE_SIGNED_SHA" "$NATIVE_SUPERVISOR_PIN" > "$NATIVE_DIR/manifest.json"
  chmod 644 "$NATIVE_DIR/manifest.json"
  "$NATIVE_DIR/velora-cleanup-native" --selftest >/dev/null
fi
# Like uv and the worker, the decoder library is sealed as a resource, so it
# needs its own signature before the outer seal. Then load the signed bytes.
codesign "${SIGN_ARGS[@]}" "$METAL_QWEN3_LIB"
python3 -c 'import ctypes, sys; ctypes.CDLL(sys.argv[1]).qasr_destroy(None)' "$METAL_QWEN3_LIB"
if [[ -f "$TINYASR_LIB" ]]; then
  codesign "${SIGN_ARGS[@]}" "$TINYASR_LIB"
  python3 -c 'import ctypes, sys; ctypes.CDLL(sys.argv[1]).tinyasr_version()' "$TINYASR_LIB"
fi
codesign "${SIGN_ARGS[@]}" "${APP_SIGN_ARGS[@]}" --identifier "$APP_BUNDLE_ID" "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"
if [[ "${VELORA_DISTRIBUTION:-0}" == "1" ]]; then
  SIGNED_ENTITLEMENTS="$(mktemp "${TMPDIR:-/tmp}/velora-signed-entitlements.XXXXXX")"
  codesign -d --entitlements - --xml "$APP" > "$SIGNED_ENTITLEMENTS" 2>/dev/null
  validate_signing_plists "$SIGNED_ENTITLEMENTS" "$PROFILE_PLIST" "$APP/Contents/Info.plist"
  validate_signed_app_team "$APP"
fi
echo "OK: $APP (v$VERSION, build $BUILD_NUM); symbols in $DSYM"
