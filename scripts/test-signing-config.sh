#!/bin/zsh
# Deterministic checks for Velora's restricted iCloud entitlement packaging.
set -euo pipefail
cd "$(dirname "$0")/.."

source scripts/signing-config.sh

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/velora-signing-test.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

REQUESTED="$TMP_DIR/requested.plist"
PROFILE="$TMP_DIR/profile.plist"
INFO="$TMP_DIR/info.plist"

cat > "$REQUESTED" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>com.apple.security.device.audio-input</key><true/>
  <key>com.apple.application-identifier</key>
  <string>JZFVKGDPU4.com.sushil.velora</string>
  <key>com.apple.developer.team-identifier</key>
  <string>JZFVKGDPU4</string>
  <key>com.apple.developer.icloud-container-identifiers</key>
  <array><string>iCloud.com.velora.app</string></array>
  <key>com.apple.developer.ubiquity-container-identifiers</key>
  <array><string>iCloud.com.velora.app</string></array>
  <key>com.apple.developer.icloud-services</key>
  <array><string>CloudDocuments</string></array>
  <key>com.apple.developer.icloud-container-environment</key>
  <string>Production</string>
</dict></plist>
PLIST

cat > "$PROFILE" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Name</key><string>Velora Developer ID</string>
  <key>Platform</key><array><string>OSX</string></array>
  <key>ProvisionsAllDevices</key><true/>
  <key>ExpirationDate</key><date>2035-01-01T00:00:00Z</date>
  <key>Entitlements</key><dict>
    <key>com.apple.application-identifier</key><string>JZFVKGDPU4.com.sushil.velora</string>
    <key>com.apple.developer.team-identifier</key><string>JZFVKGDPU4</string>
    <key>com.apple.developer.icloud-container-identifiers</key>
    <array><string>iCloud.com.velora.app</string></array>
    <key>com.apple.developer.ubiquity-container-identifiers</key>
    <array><string>iCloud.com.velora.app</string></array>
    <key>com.apple.developer.icloud-services</key>
    <array><string>CloudDocuments</string></array>
    <key>com.apple.developer.icloud-container-environment</key>
    <string>Production</string>
    <key>get-task-allow</key><false/>
  </dict>
</dict></plist>
PLIST

cat > "$INFO" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>com.sushil.velora</string>
  <key>NSUbiquitousContainers</key><dict>
    <key>iCloud.com.velora.app</key><dict>
      <key>NSUbiquitousContainerIsDocumentScopePublic</key><true/>
      <key>NSUbiquitousContainerName</key><string>Velora</string>
      <key>NSUbiquitousContainerSupportedFolderLevels</key><string>Any</string>
    </dict>
  </dict>
</dict></plist>
PLIST

expect_failure() {
  local label="$1"
  shift
  if "$@" >"$TMP_DIR/failure.log" 2>&1; then
    echo "FAIL: $label unexpectedly succeeded" >&2
    exit 1
  fi
}

validate_signing_plists "$REQUESTED" "$PROFILE" "$INFO"
validate_developer_id_identity_name \
  'Developer ID Application: Sushil Kumar (JZFVKGDPU4)'
validate_signature_team_value 'JZFVKGDPU4'
expect_failure "wrong Developer ID identity team" \
  validate_developer_id_identity_name \
  'Developer ID Application: Another Team (WRONGTEAM)'
expect_failure "wrong signed-app team" validate_signature_team_value 'WRONGTEAM'

LOCAL_IDENTITIES='  1) AAA "Apple Development: Developer (OTHERTEAM)"
  2) BBB "Developer ID Application: Sushil Kumar (JZFVKGDPU4)"'
[[ "$(select_local_signing_identity "$LOCAL_IDENTITIES")" \
    == 'Developer ID Application: Sushil Kumar (JZFVKGDPU4)' ]]
[[ "$(select_local_signing_identity \
    '  1) AAA "Velora Dev Signing"')" == 'Velora Dev Signing' ]]
[[ "$(select_local_signing_identity \
    '  1) AAA "Apple Development: Developer (OTHERTEAM)"')" \
    == 'Apple Development: Developer (OTHERTEAM)' ]]
expect_failure "local build without a stable identity" \
  select_local_signing_identity '0 valid identities found'
require_bundle_uv 0 ''
require_bundle_uv 1 /usr/bin/true
expect_failure "distribution build without bundled uv" require_bundle_uv 1 ''

cp "$REQUESTED" "$TMP_DIR/wrong-requested-team.plist"
/usr/libexec/PlistBuddy -c \
  'Set :com.apple.developer.team-identifier WRONGTEAM' \
  "$TMP_DIR/wrong-requested-team.plist"
expect_failure "mismatched requested team identifier" \
  validate_signing_plists "$TMP_DIR/wrong-requested-team.plist" "$PROFILE" "$INFO"

cp "$PROFILE" "$TMP_DIR/mismatch.plist"
/usr/libexec/PlistBuddy -c \
  'Set :Entitlements:com.apple.application-identifier WRONG.com.sushil.velora' \
  "$TMP_DIR/mismatch.plist"
expect_failure "mismatched application identifier" \
  validate_signing_plists "$REQUESTED" "$TMP_DIR/mismatch.plist" "$INFO"

cp "$PROFILE" "$TMP_DIR/no-container.plist"
/usr/libexec/PlistBuddy -c \
  'Delete :Entitlements:com.apple.developer.ubiquity-container-identifiers' \
  "$TMP_DIR/no-container.plist"
expect_failure "missing ubiquity authorization" \
  validate_signing_plists "$REQUESTED" "$TMP_DIR/no-container.plist" "$INFO"

cp "$PROFILE" "$TMP_DIR/no-service.plist"
/usr/libexec/PlistBuddy -c \
  'Delete :Entitlements:com.apple.developer.icloud-services' \
  "$TMP_DIR/no-service.plist"
expect_failure "missing CloudDocuments authorization" \
  validate_signing_plists "$REQUESTED" "$TMP_DIR/no-service.plist" "$INFO"

cp "$PROFILE" "$TMP_DIR/debuggable-profile.plist"
/usr/libexec/PlistBuddy -c 'Set :Entitlements:get-task-allow true' \
  "$TMP_DIR/debuggable-profile.plist"
expect_failure "debuggable distribution profile" \
  validate_signing_plists "$REQUESTED" "$TMP_DIR/debuggable-profile.plist" "$INFO"

cp "$PROFILE" "$TMP_DIR/ios-profile.plist"
/usr/libexec/PlistBuddy -c 'Set :Platform:0 iOS' "$TMP_DIR/ios-profile.plist"
expect_failure "iOS profile for macOS app" \
  validate_signing_plists "$REQUESTED" "$TMP_DIR/ios-profile.plist" "$INFO"

cp "$PROFILE" "$TMP_DIR/device-profile.plist"
/usr/libexec/PlistBuddy -c 'Delete :ProvisionsAllDevices' "$TMP_DIR/device-profile.plist"
expect_failure "device-limited profile" \
  validate_signing_plists "$REQUESTED" "$TMP_DIR/device-profile.plist" "$INFO"

cp "$PROFILE" "$TMP_DIR/wrong-cloud-container.plist"
/usr/libexec/PlistBuddy -c \
  'Set :Entitlements:com.apple.developer.icloud-container-identifiers:0 iCloud.com.example.wrong' \
  "$TMP_DIR/wrong-cloud-container.plist"
expect_failure "wrong iCloud container authorization" \
  validate_signing_plists "$REQUESTED" "$TMP_DIR/wrong-cloud-container.plist" "$INFO"

cp "$REQUESTED" "$TMP_DIR/development-environment.plist"
/usr/libexec/PlistBuddy -c \
  'Set :com.apple.developer.icloud-container-environment Development' \
  "$TMP_DIR/development-environment.plist"
expect_failure "non-production requested iCloud environment" \
  validate_signing_plists "$TMP_DIR/development-environment.plist" "$PROFILE" "$INFO"

cp "$PROFILE" "$TMP_DIR/development-profile.plist"
/usr/libexec/PlistBuddy -c \
  'Set :Entitlements:com.apple.developer.icloud-container-environment Development' \
  "$TMP_DIR/development-profile.plist"
expect_failure "non-production profile iCloud environment" \
  validate_signing_plists "$REQUESTED" "$TMP_DIR/development-profile.plist" "$INFO"

cp "$PROFILE" "$TMP_DIR/expired.plist"
plutil -replace ExpirationDate -date '2020-01-01T00:00:00Z' \
  "$TMP_DIR/expired.plist"
expect_failure "expired profile" \
  validate_signing_plists "$REQUESTED" "$TMP_DIR/expired.plist" "$INFO"

cp "$REQUESTED" "$TMP_DIR/no-microphone.plist"
/usr/libexec/PlistBuddy -c 'Delete :com.apple.security.device.audio-input' \
  "$TMP_DIR/no-microphone.plist"
expect_failure "missing microphone entitlement" \
  validate_signing_plists "$TMP_DIR/no-microphone.plist" "$PROFILE" "$INFO"

validate_signing_plists Resources/Velora.entitlements "$PROFILE" Resources/Info.plist

mkdir -p "$TMP_DIR/Velora.app/Contents"
printf 'fixture-profile' > "$TMP_DIR/raw.provisionprofile"
embed_provisioning_profile "$TMP_DIR/raw.provisionprofile" "$TMP_DIR/Velora.app"
cmp -s "$TMP_DIR/raw.provisionprofile" \
  "$TMP_DIR/Velora.app/Contents/embedded.provisionprofile"

grep -Fq 'embed_provisioning_profile "$PROVISIONING_PROFILE" "$APP"' scripts/make-app.sh
grep -Fq 'validate_signed_app_team "$APP"' scripts/make-app.sh
grep -Fq 'validate_signed_app_team "$APP"' scripts/verify-dmg.sh
grep -Fq 'validate_signing_plists "$ENTITLEMENTS_FILE" "$PROFILE_PLIST" "$APP/Contents/Info.plist"' \
  scripts/verify-dmg.sh
grep -Fq 'require_bundle_uv "${VELORA_DISTRIBUTION:-0}" "$UV_BIN"' scripts/make-app.sh
grep -Fq 'test -x "$UV"' scripts/verify-dmg.sh
grep -Fq 'test -x "$CLI"' scripts/verify-dmg.sh
grep -Fq 'test -f "$ENGINE/src/velora_engine/server.py"' scripts/verify-dmg.sh
grep -Fq 'test -f "$ENGINE/src/velora_engine/cleanup_ipc.py"' scripts/verify-dmg.sh
grep -Fq 'test -f "$ENGINE/src/velora_engine/cleanup_process.py"' scripts/verify-dmg.sh
grep -Fq 'CleanupProcess("probe").probe_async()' scripts/verify-dmg.sh
grep -Fq '"$CLI" mcp' scripts/verify-dmg.sh
grep -Fq 'if [[ "${VELORA_DISTRIBUTION:-0}" != "1" ]]; then' scripts/make-app.sh
grep -Fq "Print :VeloraEngineDir" scripts/verify-dmg.sh

# The DMG's executable: stripped, symbols kept in a matching dSYM, and built
# with the self-test harness compiled out.
cat > "$TMP_DIR/fixture.c" <<'C'
static int helper(void) { return 0; }
int main(void) { return helper(); }
C
cat > "$TMP_DIR/harness-fixture.c" <<'C'
const char *harness = "Selftest";
int main(void) { return harness[0] == 'S' ? 0 : 1; }
C
cc -O0 -o "$TMP_DIR/unstripped" "$TMP_DIR/fixture.c"
cc -O0 -o "$TMP_DIR/harness" "$TMP_DIR/harness-fixture.c"
cp "$TMP_DIR/unstripped" "$TMP_DIR/stripped"
strip -x "$TMP_DIR/stripped" "$TMP_DIR/harness"
expect_failure "unstripped distribution executable" \
  validate_distribution_executable "$TMP_DIR/unstripped"
grep -q 'not stripped' "$TMP_DIR/failure.log"
expect_failure "distribution executable with the self-test harness" \
  validate_distribution_executable "$TMP_DIR/harness"
grep -q 'self-test harness' "$TMP_DIR/failure.log"
expect_failure "unreadable distribution executable" \
  validate_distribution_executable "$TMP_DIR/fixture.c"
grep -q 'cannot read the symbol table' "$TMP_DIR/failure.log"
validate_distribution_executable "$TMP_DIR/stripped"

# Exercise the real strip-to-probe steps: changing signed Mach-O bytes must
# leave a valid signature before the metadata check executes the binary.
SHIPPED_BIN="$TMP_DIR/runnable"
IDENTITY="-"
cp "$TMP_DIR/unstripped" "$SHIPPED_BIN"
codesign --force --sign "$IDENTITY" "$SHIPPED_BIN"
eval "$(sed -n '/^strip -x "\$SHIPPED_BIN"$/,/^DSYM_UUID=/{ /^DSYM_UUID=/d; p; }' scripts/make-app.sh)"
codesign --verify --strict "$SHIPPED_BIN"
"$SHIPPED_BIN"

grep -Fq 'SWIFT_BUILD_ARGS+=(-Xswiftc -DVELORA_DISTRIBUTION)' scripts/make-app.sh
grep -Fq 'strip -x "$SHIPPED_BIN"' scripts/make-app.sh
grep -Fq 'dsymutil "$BIN" -o "$DSYM"' scripts/make-app.sh
grep -Fq 'validate_distribution_executable "$SHIPPED_BIN"' scripts/make-app.sh
grep -Fq 'cp "$SHIPPED_BIN" "$APP/Contents/MacOS/Velora"' scripts/make-app.sh
grep -Fq 'validate_distribution_executable "$APP/Contents/MacOS/Velora"' scripts/verify-dmg.sh
grep -Fq 'ditto -c -k --keepParent "$DSYM" "$PENDING_DSYM_ZIP"' scripts/make-dmg.sh
# Each harness file is one block: the guard is its first line of code, its
# only column-0 #if/#endif pair closes on the last line, with no #else.
for source in Sources/Velora/Selftest/**/*.swift; do
  first_code="$(grep -v -m 1 -E '^[[:space:]]*(//.*)?$' "$source" || true)"
  if [[ "$first_code" != '#if !VELORA_DISTRIBUTION' \
      && "$first_code" != '#if DEBUG && !VELORA_DISTRIBUTION' ]] \
      || [[ "$(grep -c '^#if' "$source")" != 1 ]] \
      || [[ "$(grep -c '^#endif' "$source")" != 1 ]] \
      || grep -qE '^#(else|elseif)' "$source" \
      || [[ "$(tail -n 1 "$source")" != '#endif' ]]; then
    echo "FAIL: $source must sit inside one #if !VELORA_DISTRIBUTION ... #endif" >&2
    exit 1
  fi
done

VERSION_HASH="$(shasum VERSION Resources/Info.plist)"
if env -u VELORA_PROVISIONING_PROFILE VELORA_DISTRIBUTION=1 \
  ./scripts/make-app.sh release none >"$TMP_DIR/missing-profile.log" 2>&1; then
  echo "FAIL: distribution build accepted a missing provisioning profile" >&2
  exit 1
fi
grep -q 'VELORA_PROVISIONING_PROFILE' "$TMP_DIR/missing-profile.log"
[[ "$(shasum VERSION Resources/Info.plist)" == "$VERSION_HASH" ]]

# The Qwen3-ASR decoder library is built into the bundle, signed with the same
# arguments as the other nested code, and signed before the app is sealed.
grep -Fq 'native/metal_qwen3/build.sh "$METAL_QWEN3_LIB"' scripts/make-app.sh
grep -Fq 'cp native/metal_qwen3/decoder.metal "$NATIVE_DIR/decoder.metal"' scripts/make-app.sh
METAL_SIGN_LINE="$(grep -nF 'codesign "${SIGN_ARGS[@]}" "$METAL_QWEN3_LIB"' scripts/make-app.sh | cut -d: -f1)"
APP_SIGN_LINE="$(grep -nF 'codesign "${SIGN_ARGS[@]}" "${APP_SIGN_ARGS[@]}" --identifier "$APP_BUNDLE_ID" "$APP"' scripts/make-app.sh | cut -d: -f1)"
[[ -n "$METAL_SIGN_LINE" && -n "$APP_SIGN_LINE" ]] && (( METAL_SIGN_LINE < APP_SIGN_LINE ))
TINYASR_SIGN_LINE="$(grep -nF 'codesign "${SIGN_ARGS[@]}" "$TINYASR_LIB"' scripts/make-app.sh | cut -d: -f1)"
[[ -n "$TINYASR_SIGN_LINE" ]] && (( TINYASR_SIGN_LINE < APP_SIGN_LINE ))
grep -Fq 'for library in "$METAL_QWEN3_LIB" "$TINYASR_LIB"; do' scripts/verify-dmg.sh
METAL_BUILD_OUT="$TMP_DIR/metal/libmetal_qwen3.dylib"
METAL_BUILD_LOG="$(native/metal_qwen3/build.sh "$METAL_BUILD_OUT" 2>&1 >/dev/null)"
if [[ -n "$METAL_BUILD_LOG" ]]; then
  echo "FAIL: native/metal_qwen3 must compile without warnings" >&2
  echo "$METAL_BUILD_LOG" >&2
  exit 1
fi
codesign --force --sign - "$METAL_BUILD_OUT"
codesign --verify --strict "$METAL_BUILD_OUT"
python3 -c 'import ctypes, sys; ctypes.CDLL(sys.argv[1]).qasr_destroy(None)' "$METAL_BUILD_OUT"
[[ "$(otool -D "$METAL_BUILD_OUT" | tail -n 1)" == '@rpath/libmetal_qwen3.dylib' ]]

grep -Fq 'APP="build/Velora Dev.app"' scripts/make-app.sh
grep -Fq 'APP_BUNDLE_ID="$VELORA_DEV_BUNDLE_ID"' scripts/make-app.sh
[[ "$VELORA_DEV_BUNDLE_ID" == "com.sushil.velora.dev" ]]

plutil -lint Resources/Info.plist Resources/Velora.entitlements >/dev/null
echo "signing config tests OK"
