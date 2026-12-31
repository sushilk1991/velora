#!/bin/zsh
# Verifies the trust chain a downloaded Velora DMG needs to pass Gatekeeper.
set -euo pipefail
CALLER_PWD="$PWD"
SCRIPT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
source "$SCRIPT_ROOT/scripts/signing-config.sh"

DMG="${1:-}"
if [[ -z "$DMG" ]]; then
  echo "usage: verify-dmg.sh <path-to-Velora.dmg>" >&2
  exit 2
fi
[[ "$DMG" == /* ]] || DMG="$CALLER_PWD/$DMG"
if [[ ! -f "$DMG" ]]; then
  echo "DMG not found: $DMG" >&2
  exit 2
fi
DMG="$(cd "$(dirname "$DMG")" && pwd)/$(basename "$DMG")"

echo "Verifying disk image integrity and signature..."
hdiutil verify "$DMG" >/dev/null
codesign --verify --strict --verbose=2 "$DMG"

DMG_SIGNATURE="$(codesign -dvvv --verbose=4 "$DMG" 2>&1)"
grep -q '^Authority=Developer ID Application:' <<< "$DMG_SIGNATURE"
validate_signature_team_value "$(sed -n 's/^TeamIdentifier=//p' <<< "$DMG_SIGNATURE" | head -n 1)"
grep -q '^Timestamp=' <<< "$DMG_SIGNATURE"

echo "Verifying notarization ticket and Gatekeeper assessment..."
xcrun stapler validate "$DMG"
spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG"

MOUNT_POINT="$(mktemp -d "${TMPDIR:-/tmp}/velora-dmg.XXXXXX")"
ENTITLEMENTS_FILE="$(mktemp "${TMPDIR:-/tmp}/velora-entitlements.XXXXXX")"
PROFILE_PLIST="$(mktemp "${TMPDIR:-/tmp}/velora-profile.XXXXXX")"
cleanup() {
  hdiutil detach "$MOUNT_POINT" -quiet 2>/dev/null || true
  rmdir "$MOUNT_POINT" 2>/dev/null || true
  rm -f "$ENTITLEMENTS_FILE" "$PROFILE_PLIST"
}
trap cleanup EXIT

hdiutil attach "$DMG" -readonly -nobrowse -mountpoint "$MOUNT_POINT" -quiet
APP="$MOUNT_POINT/Velora.app"
if [[ ! -d "$APP" ]]; then
  echo "Velora.app is missing from $DMG" >&2
  exit 1
fi
if /usr/libexec/PlistBuddy -c 'Print :VeloraEngineDir' \
    "$APP/Contents/Info.plist" >/dev/null 2>&1; then
  echo "Velora.app exposes a builder-local VeloraEngineDir" >&2
  exit 1
fi

echo "Verifying bundled app signature and hardened runtime..."
codesign --verify --deep --strict --verbose=2 "$APP"
APP_SIGNATURE="$(codesign -dvvv --verbose=4 "$APP" 2>&1)"
grep -q '^Authority=Developer ID Application:' <<< "$APP_SIGNATURE"
validate_signed_app_team "$APP"
grep -q 'flags=.*runtime' <<< "$APP_SIGNATURE"
grep -q '^Timestamp=' <<< "$APP_SIGNATURE"

codesign -d --entitlements - --xml "$APP" > "$ENTITLEMENTS_FILE" 2>/dev/null
test -s "$ENTITLEMENTS_FILE"
plutil -lint "$ENTITLEMENTS_FILE" >/dev/null

EMBEDDED_PROFILE="$APP/Contents/embedded.provisionprofile"
if [[ ! -f "$EMBEDDED_PROFILE" ]]; then
  echo "Velora.app is missing Contents/embedded.provisionprofile" >&2
  exit 1
fi
security cms -D -i "$EMBEDDED_PROFILE" > "$PROFILE_PLIST" 2>/dev/null
validate_signing_plists "$ENTITLEMENTS_FILE" "$PROFILE_PLIST" "$APP/Contents/Info.plist"

echo "Verifying the executable is stripped and has no self-test harness..."
validate_distribution_executable "$APP/Contents/MacOS/Velora"

echo "Verifying bundled offline runtime and command surfaces..."
UV="$APP/Contents/Resources/bin/uv"
CLI="$APP/Contents/Resources/bin/velora"
ENGINE="$APP/Contents/Resources/engine"
SUBLIME_PLUGIN="$APP/Contents/Resources/SublimeText/VeloraVoiceEdit.py"
SUBLIME_PYTHON="$APP/Contents/Resources/SublimeText/.python-version"
test -x "$UV"
test -x "$CLI"
test -s "$SUBLIME_PLUGIN"
test "$(cat "$SUBLIME_PYTHON")" = "3.8"
if find "$APP/Contents/Resources/SublimeText" \
  \( -name '__pycache__' -o -name '*.pyc' \) -print -quit | grep -q .; then
  echo "Velora.app contains generated Sublime Python bytecode" >&2
  exit 1
fi
test -f "$ENGINE/pyproject.toml"
test -f "$ENGINE/uv.lock"
test -s "$ENGINE/.velora-build"
test -f "$ENGINE/src/velora_engine/server.py"
test -f "$ENGINE/src/velora_engine/cleanup_ipc.py"
test -f "$ENGINE/src/velora_engine/cleanup_process.py"
test -f "$ENGINE/src/velora_engine/cleanup_worker.py"
codesign --verify --strict --verbose=2 "$UV"
"$UV" --version >/dev/null
NATIVE_DIR="$APP/Contents/Resources/native"
NATIVE="$NATIVE_DIR/velora-cleanup-native"
if [[ -e "$NATIVE" ]]; then
  echo "Verifying bundled native writing worker..."
  codesign --verify --strict --verbose=2 "$NATIVE"
  NATIVE_SIGNATURE="$(codesign -dvvv --verbose=4 "$NATIVE" 2>&1)"
  grep -q '^Authority=Developer ID Application:' <<< "$NATIVE_SIGNATURE"
  validate_signature_team_value "$(sed -n 's/^TeamIdentifier=//p' <<< "$NATIVE_SIGNATURE" | head -n 1)"
  grep -q 'flags=.*runtime' <<< "$NATIVE_SIGNATURE"
  grep -q '^Timestamp=' <<< "$NATIVE_SIGNATURE"
  test -s "$NATIVE_DIR/supervise.py"
  python3 - "$NATIVE_DIR" <<'PY'
import hashlib, json, pathlib, sys
root = pathlib.Path(sys.argv[1])
manifest = json.loads((root / "manifest.json").read_text())
digest = lambda name: hashlib.sha256((root / name).read_bytes()).hexdigest()
assert manifest["signed_binary_sha256"] == digest("velora-cleanup-native"), "native worker SHA mismatch"
assert manifest["supervisor_sha256"] == digest("supervise.py"), "native supervisor SHA mismatch"
PY
  "$NATIVE" --selftest >/dev/null
fi
echo "Verifying bundled speech libraries..."
test -s "$NATIVE_DIR/decoder.metal"
test -s "$NATIVE_DIR/tinyasr-vad.onnx.gz"
METAL_QWEN3_LIB="$NATIVE_DIR/libmetal_qwen3.dylib"
TINYASR_LIB="$NATIVE_DIR/libtinyasr.dylib"
for library in "$METAL_QWEN3_LIB" "$TINYASR_LIB"; do
  codesign --verify --strict --verbose=2 "$library"
  LIBRARY_SIGNATURE="$(codesign -dvvv --verbose=4 "$library" 2>&1)"
  grep -q '^Authority=Developer ID Application:' <<< "$LIBRARY_SIGNATURE"
  validate_signature_team_value "$(sed -n 's/^TeamIdentifier=//p' <<< "$LIBRARY_SIGNATURE" | head -n 1)"
  grep -q 'flags=.*runtime' <<< "$LIBRARY_SIGNATURE"
  grep -q '^Timestamp=' <<< "$LIBRARY_SIGNATURE"
done
python3 -c 'import ctypes, sys; ctypes.CDLL(sys.argv[1]).qasr_destroy(None)' "$METAL_QWEN3_LIB"
python3 -c 'import ctypes, sys; ctypes.CDLL(sys.argv[1]).tinyasr_version()' "$TINYASR_LIB"
"$CLI" --help >/dev/null
PROBE_PYTHON="$("$UV" python find 3.12)"
PYTHONPATH="$ENGINE/src" "$PROBE_PYTHON" -c \
  'import asyncio; from velora_engine.cleanup_process import CleanupProcess; asyncio.run(CleanupProcess("probe").probe_async())'
# The probe above pins 3.12; users get whatever Python uv picks for the app.
(cd "$SCRIPT_ROOT" && ./scripts/verify-engine-bootstrap.sh "$APP")
APP_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' \
  "$APP/Contents/Info.plist")"
MCP_METADATA="$(printf '%s\n' \
  '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' \
  | "$CLI" mcp)"
if [[ "$MCP_METADATA" != *'"version":"'"$APP_VERSION"'"'* ]]; then
  echo "bundled MCP version does not match app version $APP_VERSION" >&2
  exit 1
fi

spctl --assess --type execute --verbose=2 "$APP"

echo "OK: $DMG is complete, provisioned for iCloud, Developer ID-signed, notarized, stapled, and Gatekeeper-approved"
