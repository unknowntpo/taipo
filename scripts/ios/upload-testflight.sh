#!/usr/bin/env bash
# Archive, verify, and optionally upload Taipo iOS (Host App + TaipoKeyboard) to TestFlight.
#
# Usage:
#   scripts/ios/upload-testflight.sh [--dry-run] [--build-number NUM] [--archive-path PATH]
#                                    [--include-v5-exp DIR]
#   ASC_API_KEY_ID=<KEY_ID> ASC_API_ISSUER_ID=<ISSUER_ID> scripts/ios/upload-testflight.sh --upload
#
# Modes:
#   --dry-run (default): Verify iOS/Vendor assets, run xcodegen, build a Release .xcarchive with a
#                        synchronized UTC build number, run 8 archive integrity checks, and print
#                        the exact upload command without contacting App Store Connect.
#   --upload:            Require ASC_API_KEY_ID, ASC_API_ISSUER_ID, and
#                        ~/.appstoreconnect/private_keys/AuthKey_${ASC_API_KEY_ID}.p8, run the full
#                        archive + 8 integrity checks, then upload via xcodebuild -exportArchive.
#                        After a successful upload, scripts/ios/backup-archive.py backs up the archive.
#                        Exit status 3 = uploaded, but the backup or the cleanup is not complete.
#   --include-v5-exp DIR: TEMPORARY TestFlight-only experiment. Stage the 5-file Key2Text v5 iOS subset
#                        from DIR into iOS/Vendor/key2text-v5 (git-ignored) and archive with
#                        TAIPO_BUNDLE_V5_EXP=1, so the app bundles key2text-v4 AND key2text-v5. Never
#                        use this for an App Store submission. Without it the archive is built with
#                        TAIPO_BUNDLE_V5_EXP=0 and check 4 requires key2text-v5 to be absent.
set -euo pipefail

UPLOADED=0 DONE=0 BACKUP="" ARCHIVE_PATH="" EXPORT_PATH="" TEMP_KEY=""
# Every way out ends here, also a failure of the next line. Status 3 means only this: the build is uploaded,
# but the backup or the cleanup is not complete. Status 3 of any tool before the upload becomes 1.
on_exit() {
  local status=$? file
  trap - EXIT
  [ "$status" != 3 ] || status=1
  # After an unset variable, bash 3.2 reports 0. Only a run that reached its end is a success.
  [ "$DONE" = 1 ] || [ "$status" != 0 ] || status=1
  # The temporary signing key, and the log of this export: Xcode can write an App Store Connect token into it.
  for file in "$TEMP_KEY" "${EXPORT_PATH:+$EXPORT_PATH/Packaging.log}"; do
    if [ -n "$file" ] && ! rm -f "$file" 2>/dev/null; then
      status=1
      printf 'CLEANUP NOT COMPLETE. This file can hold a key or a token. Delete it:\n  rm -f %q\n' "$file" >&2
    fi
  done
  [ -z "$TEMP_KEY" ] || rmdir "$(dirname "$TEMP_KEY")" 2>/dev/null || true
  if [ "$UPLOADED" = 1 ] && [ "$DONE" = 0 ]; then
    status=1
    printf 'BACKUP NOT COMPLETE. Keep the archive, fix the cause above, then run:\n  %q %q\n' "$BACKUP" "$ARCHIVE_PATH" >&2
  fi
  if [ "$UPLOADED" = 1 ] && [ "$status" != 0 ]; then
    status=3
    echo "Build $APP_SHORT ($APP_VER) is uploaded to App Store Connect. Do not upload again." >&2
  fi
  exit "$status"
}
trap on_exit EXIT

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
BACKUP="$ROOT/scripts/ios/backup-archive.py"
IOS_DIR="$ROOT/iOS"
VENDOR_DIR="$IOS_DIR/Vendor"
EXPORT_OPTIONS="$IOS_DIR/ExportOptions-TestFlight.plist"
ICON_SOURCE="$IOS_DIR/App/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png"

MODE="dry-run"
# iOS/project.yml is the one source of the version and the build number: add 1 to
# CURRENT_PROJECT_VERSION and commit before every build the owner gets (USB install or TestFlight).
project_setting() { awk -F'"' -v key="$1:" '$0 ~ "^ *" key {print $2; exit}' "$IOS_DIR/project.yml"; }
MARKETING_VERSION="$(project_setting MARKETING_VERSION)"
# Only --build-number overrides it; a BUILD_NUMBER in the environment is ignored.
BUILD_NUMBER="$(project_setting CURRENT_PROJECT_VERSION)"
V5_EXP_DIR=""

usage() {
  cat <<'EOF'
Usage:
  scripts/ios/upload-testflight.sh [--dry-run] [--build-number YYYYMMDDHHMM] [--archive-path PATH]
  ASC_API_KEY_ID=<KEY_ID> ASC_API_ISSUER_ID=<ISSUER_ID> scripts/ios/upload-testflight.sh --upload

Options:
  --dry-run                Build & verify Release .xcarchive locally without uploading (default).
  --upload                 Build, verify, and upload to App Store Connect / TestFlight.
  --build-number NUM       Override CFBundleVersion (default: CURRENT_PROJECT_VERSION in iOS/project.yml).
  --print-version          Print "VERSION (BUILD)" and exit; nothing is built.
  --archive-path PATH      Override .xcarchive output path.
  --include-v5-exp DIR     TestFlight-only: also bundle Key2Text v5 from DIR (never for App Store).
  -h, --help               Show this help message.
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) MODE="dry-run"; shift ;;
    --print-version) MODE="print-version"; shift ;;
    --upload) MODE="upload"; shift ;;
    --build-number)
      [ $# -ge 2 ] || { echo "error: --build-number requires a value" >&2; exit 2; }
      BUILD_NUMBER="$2"; shift 2 ;;
    --archive-path)
      [ $# -ge 2 ] || { echo "error: --archive-path requires a value" >&2; exit 2; }
      ARCHIVE_PATH="$2"; shift 2 ;;
    --include-v5-exp)
      [ $# -ge 2 ] || { echo "error: --include-v5-exp requires a directory" >&2; exit 2; }
      V5_EXP_DIR="$2"; shift 2 ;;
    -h|--help) usage; DONE=1; exit 0 ;;
    *) echo "error: unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

# The retry command after a failed backup must work from any folder.
case "$ARCHIVE_PATH" in ''|/*) ;; *) ARCHIVE_PATH="$PWD/$ARCHIVE_PATH" ;; esac

fail() {
  echo "ERROR: $*" >&2
  exit 1
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || fail "required tool not found in PATH: $1"
}

print_upload_setup_guide() {
  cat >&2 <<'EOF'

App Store Connect API Key setup required for --upload (3 steps):
  1. In App Store Connect -> Users and Access -> Integrations -> App Store Connect API,
     create a Team Key (Admin or App Manager), download AuthKey_<KEY_ID>.p8, and note
     the Key ID and Issuer ID.
  2. Install the private key locally (never commit it to git):
       mkdir -p ~/.appstoreconnect/private_keys
       mv ~/Downloads/AuthKey_<KEY_ID>.p8 ~/.appstoreconnect/private_keys/
       chmod 600 ~/.appstoreconnect/private_keys/AuthKey_<KEY_ID>.p8
  3. Save Key ID & Issuer ID once in macOS Keychain (zero secrets in shell history/git):
       security add-generic-password -U -a "$USER" -s taipo.asc.key_id -w '<KEY_ID>'
       security add-generic-password -U -a "$USER" -s taipo.asc.issuer_id -w '<ISSUER_ID>'
     (Optional: also store base64-encoded .p8 in Keychain as service 'taipo.asc.p8_b64'.)
  4. Then run the one-liner anytime:
       ./scripts/ios/upload-testflight.sh --upload
EOF
}

# Validate build number format (digits only).
case "$BUILD_NUMBER" in
  ''|*[!0-9]*) fail "invalid --build-number '$BUILD_NUMBER' (must be digits only)" ;;
esac
if [ "$MODE" = "print-version" ]; then
  echo "$MARKETING_VERSION ($BUILD_NUMBER)"
  DONE=1
  exit 0
fi

require_cmd xcodegen
require_cmd xcodebuild
require_cmd codesign
require_cmd sips
require_cmd plutil
[ -x /usr/libexec/PlistBuddy ] || fail "missing /usr/libexec/PlistBuddy"

# Fail closed before archiving if --upload credentials are missing.
# Automatically reads macOS Keychain (taipo.asc.key_id / taipo.asc.issuer_id / optional taipo.asc.p8_b64)
# when environment variables or on-disk .p8 are not provided.
KEY_PATH=""
if [ "$MODE" = "upload" ]; then
  if [ -z "${ASC_API_KEY_ID:-}" ] && command -v security >/dev/null 2>&1; then
    ASC_API_KEY_ID="$(security find-generic-password -s 'taipo.asc.key_id' -w 2>/dev/null || true)"
  fi
  if [ -z "${ASC_API_ISSUER_ID:-}" ] && command -v security >/dev/null 2>&1; then
    ASC_API_ISSUER_ID="$(security find-generic-password -s 'taipo.asc.issuer_id' -w 2>/dev/null || true)"
  fi
  if [ -z "${ASC_API_KEY_ID:-}" ] || [ -z "${ASC_API_ISSUER_ID:-}" ]; then
    echo "ERROR: --upload requires ASC_API_KEY_ID and ASC_API_ISSUER_ID (env vars or macOS Keychain)." >&2
    print_upload_setup_guide
    exit 1
  fi
  KEY_PATH="$HOME/.appstoreconnect/private_keys/AuthKey_${ASC_API_KEY_ID}.p8"
  if [ ! -f "$KEY_PATH" ] && command -v security >/dev/null 2>&1; then
    KEY_B64="$(security find-generic-password -s 'taipo.asc.p8_b64' -w 2>/dev/null || true)"
    if [ -n "$KEY_B64" ]; then
      KEY_PATH="$(mktemp -d "${TMPDIR:-/tmp}/taipo-key.XXXXXX")/AuthKey_${ASC_API_KEY_ID}.p8"
      TEMP_KEY="$KEY_PATH"
      printf '%s' "$KEY_B64" | base64 --decode > "$KEY_PATH"
      chmod 600 "$KEY_PATH"
      unset KEY_B64
    fi
  fi
  if [ ! -f "$KEY_PATH" ]; then
    echo "ERROR: App Store Connect API key not found at $KEY_PATH (or Keychain 'taipo.asc.p8_b64')" >&2
    print_upload_setup_guide
    exit 1
  fi
  [ -f "$EXPORT_OPTIONS" ] || fail "missing $EXPORT_OPTIONS"
  plutil -lint "$EXPORT_OPTIONS" >/dev/null || fail "invalid plist: $EXPORT_OPTIONS"
  [ "$(/usr/libexec/PlistBuddy -c 'Print :destination' "$EXPORT_OPTIONS" 2>/dev/null || true)" = upload ] ||
    fail "destination in $EXPORT_OPTIONS must be 'upload'; any other value uploads nothing"
  echo "==> [Pre-flight] Checking $MARKETING_VERSION ($BUILD_NUMBER) on App Store Connect..."
  ASC_API_KEY_ID="$ASC_API_KEY_ID" ASC_API_ISSUER_ID="$ASC_API_ISSUER_ID" \
    python3 "$ROOT/scripts/ios/check-testflight-build.py" --version "$MARKETING_VERSION" --build "$BUILD_NUMBER" --key "$KEY_PATH"
  echo "==> [Pre-flight] Checking the backup settings..."
  "$BACKUP" --check-settings ||
    echo "WARNING: the archive backup is not ready (see above). The upload continues; the backup after it will fail until you fix this." >&2
fi

echo "==> [Pre-flight] Checking iOS/Vendor assets and AppIcon source..."
[ -d "$VENDOR_DIR/SherpaOnnxC.xcframework" ] || fail "missing $VENDOR_DIR/SherpaOnnxC.xcframework (run scripts/ios/prepare-assets.sh)"
[ -d "$IOS_DIR/../Packages/TaipoCoreFFI/Artifacts/TaipoCoreFFI.xcframework" ] || fail "missing TaipoCoreFFI.xcframework (run scripts/build-taipo-core-xcframework.sh)"
[ -d "$VENDOR_DIR/key2text-v4" ] || fail "missing $VENDOR_DIR/key2text-v4 (run scripts/ios/prepare-assets.sh --key2text-v4-dir DIR)"

K2T_REQUIRED=(
  "KeyEncoder.mlmodelc"
  "SharedDecoderStep.mlmodelc"
  "coreml_config.json"
  "key_tokenizer.json"
  "output_tokenizer.json"
)
K2T_MAX_BYTES=$((27 * 1024 * 1024))
K2T_V4_CONFIG_SHA="2513b14ff4f613949520ce7f1eeb844061237aa1d222faa1f4b4c7833b02b60e"
K2T_V4_ENCODER_WEIGHT_SHA="c52af933572f93eea1263fc84a5ce468a52ca88c7981fc0df2c68e3194bf2f42"
K2T_V4_KEY_TOKENIZER_SHA="9b351592a7837029d00d37a5e2eb67b21df8aa16412eee4fb32436a8cbadb968"
# Temporary Key2Text v5 experiment (int4_mixed), only with --include-v5-exp.
K2T_V5_ENCODER_WEIGHT_SHA="00f04a2bc20316cb089ab880b019470a8ff5cd04174c694e5c978aac299a9fe9"

# iOS 1.0.1 ships Key2Text v4.2 exclusively (folder name stays key2text-v4): 5 required items,
# pinned v4.2 SHA-256 fingerprints, an `ios` domain id in key_tokenizer.json,
# no SharedDecoderStepB4.mlmodelc, no .mlpackage sources, and <= 27 MiB.
check_k2t_dir() {  # check_k2t_dir LABEL DIR
  local label="$1" dir="$2" item bytes cfg_sha enc_sha tok_sha
  for item in "${K2T_REQUIRED[@]}"; do
    [ -e "$dir/$item" ] || fail "$label missing $item in $dir"
  done
  [ ! -e "$dir/SharedDecoderStepB4.mlmodelc" ] || fail "$label unexpected desktop-only SharedDecoderStepB4.mlmodelc in $dir"
  [ -z "$(find "$dir" -name '*.mlpackage' -print -quit)" ] || fail "$label unexpected .mlpackage in $dir"
  cfg_sha="$(shasum -a 256 "$dir/coreml_config.json" | awk '{print $1}')"
  [ "$cfg_sha" = "$K2T_V4_CONFIG_SHA" ] || fail "$label coreml_config.json sha256 mismatch in $dir (got $cfg_sha, want $K2T_V4_CONFIG_SHA)"
  enc_sha="$(shasum -a 256 "$dir/KeyEncoder.mlmodelc/weights/weight.bin" | awk '{print $1}')"
  [ "$enc_sha" = "$K2T_V4_ENCODER_WEIGHT_SHA" ] || fail "$label KeyEncoder weight.bin sha256 mismatch in $dir (got $enc_sha, want $K2T_V4_ENCODER_WEIGHT_SHA — stale v4 or v3.1?)"
  tok_sha="$(shasum -a 256 "$dir/key_tokenizer.json" | awk '{print $1}')"
  [ "$tok_sha" = "$K2T_V4_KEY_TOKENIZER_SHA" ] || fail "$label key_tokenizer.json sha256 mismatch in $dir (got $tok_sha, want $K2T_V4_KEY_TOKENIZER_SHA)"
  grep -q '"ios": *101' "$dir/key_tokenizer.json" || fail "$label key_tokenizer.json in $dir has no \"ios\": 101 domain id"
  bytes="$(find "$dir" -type f -exec stat -f %z {} + | awk '{s+=$1} END {print s+0}')"
  [ "$bytes" -le "$K2T_MAX_BYTES" ] || fail "$label $dir is $bytes bytes (> 27 MiB limit)"
  K2T_LAST_BYTES="$bytes"
}

check_k2t_dir "[Pre-flight]" "$VENDOR_DIR/key2text-v4"

# The v5 experiment folder: same 5-file shape and limits as v4, its own encoder fingerprint.
check_k2t_v5_dir() {  # check_k2t_v5_dir LABEL DIR
  local label="$1" dir="$2" item bytes enc_sha
  for item in "${K2T_REQUIRED[@]}"; do
    [ -e "$dir/$item" ] || fail "$label missing $item in $dir"
  done
  [ ! -e "$dir/SharedDecoderStepB4.mlmodelc" ] || fail "$label unexpected desktop-only SharedDecoderStepB4.mlmodelc in $dir"
  [ -z "$(find "$dir" -name '*.mlpackage' -print -quit)" ] || fail "$label unexpected .mlpackage in $dir"
  enc_sha="$(shasum -a 256 "$dir/KeyEncoder.mlmodelc/weights/weight.bin" | awk '{print $1}')"
  [ "$enc_sha" = "$K2T_V5_ENCODER_WEIGHT_SHA" ] || fail "$label v5 KeyEncoder weight.bin sha256 mismatch in $dir (got $enc_sha)"
  grep -q '"ios": *101' "$dir/key_tokenizer.json" || fail "$label key_tokenizer.json in $dir has no \"ios\": 101 domain id"
  bytes="$(find "$dir" -type f -exec stat -f %z {} + | awk '{s+=$1} END {print s+0}')"
  [ "$bytes" -le "$K2T_MAX_BYTES" ] || fail "$label $dir is $bytes bytes (> 27 MiB limit)"
  K2T_V5_LAST_BYTES="$bytes"
}

BUNDLE_V5_EXP=0
if [ -n "$V5_EXP_DIR" ]; then
  [ -d "$V5_EXP_DIR" ] || fail "--include-v5-exp: no directory at $V5_EXP_DIR"
  rm -rf "$VENDOR_DIR/key2text-v5"
  mkdir -p "$VENDOR_DIR/key2text-v5"
  for item in "${K2T_REQUIRED[@]}"; do
    [ -e "$V5_EXP_DIR/$item" ] || fail "--include-v5-exp: missing $item in $V5_EXP_DIR"
    ditto "$V5_EXP_DIR/$item" "$VENDOR_DIR/key2text-v5/$item"
  done
  check_k2t_v5_dir "[Pre-flight v5 exp]" "$VENDOR_DIR/key2text-v5"
  BUNDLE_V5_EXP=1
  echo "    EXPERIMENT: Key2Text v5 staged in iOS/Vendor/key2text-v5 (TestFlight only, never App Store)"
fi

[ -f "$ICON_SOURCE" ] || fail "missing AppIcon source at $ICON_SOURCE"
ICON_W="$(sips -g pixelWidth "$ICON_SOURCE" 2>/dev/null | awk '/pixelWidth:/{print $2}')"
ICON_H="$(sips -g pixelHeight "$ICON_SOURCE" 2>/dev/null | awk '/pixelHeight:/{print $2}')"
ICON_ALPHA="$(sips -g hasAlpha "$ICON_SOURCE" 2>/dev/null | awk '/hasAlpha:/{print $2}')"
[ "$ICON_W" = "1024" ] && [ "$ICON_H" = "1024" ] || fail "AppIcon must be 1024x1024 (got ${ICON_W}x${ICON_H})"
[ "$ICON_ALPHA" = "no" ] || fail "AppIcon must be opaque with hasAlpha: no (got hasAlpha: $ICON_ALPHA)"
echo "    PASS: iOS/Vendor assets ready; source AppIcon is ${ICON_W}x${ICON_H}, hasAlpha=${ICON_ALPHA}"

echo "==> [XcodeGen] Generating iOS/TaipoiOS.xcodeproj..."
(cd "$IOS_DIR" && xcodegen generate)

# Outside the checkout: a worktree can disappear, and an archive holds the only dSYMs.
OUT_DIR="$HOME/Library/Developer/Xcode/Archives/Taipo"
mkdir -p "$OUT_DIR"
if [ -z "$ARCHIVE_PATH" ]; then
  RUN_STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
  ARCHIVE_PATH="$OUT_DIR/Taipo-${BUILD_NUMBER}-${RUN_STAMP}.xcarchive"
fi
[ ! -e "$ARCHIVE_PATH" ] || fail "archive path already exists: $ARCHIVE_PATH (pass a new --archive-path)"

echo "==> [Archive] Building Release .xcarchive (CURRENT_PROJECT_VERSION=$BUILD_NUMBER)..."
xcodebuild archive \
  -project "$IOS_DIR/TaipoiOS.xcodeproj" \
  -scheme Taipo \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  -archivePath "$ARCHIVE_PATH" \
  CURRENT_PROJECT_VERSION="$BUILD_NUMBER" \
  TAIPO_GIT_COMMIT="$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || true)" \
  TAIPO_BUNDLE_V5_EXP="$BUNDLE_V5_EXP" \
  TAIPO_BUNDLE_L2C=0 \
  -quiet

APP_PATH="$ARCHIVE_PATH/Products/Applications/Taipo.app"
APP_PLIST="$APP_PATH/Info.plist"
EXT_PATH="$APP_PATH/PlugIns/TaipoKeyboard.appex"
EXT_PLIST="$EXT_PATH/Info.plist"
K2T_V4_FW_DIR="$APP_PATH/Frameworks/TaipoKey2TextCoreML.framework/key2text-v4"
K2T_LEGACY_FW_DIR="$APP_PATH/Frameworks/TaipoKey2TextCoreML.framework/key2text-v2"
K2T_V5_FW_DIR="$APP_PATH/Frameworks/TaipoKey2TextCoreML.framework/key2text-v5"

[ -d "$APP_PATH" ] || fail "missing Taipo.app inside archive: $APP_PATH"
[ ! -e "${K2T_V4_FW_DIR%/*}/key2text-l2c" ] || fail "L2C must not be bundled in a TestFlight archive"
[ -f "$APP_PLIST" ] || fail "missing Taipo.app/Info.plist"
[ -d "$EXT_PATH" ] || fail "missing TaipoKeyboard.appex inside archive: $EXT_PATH"
[ -f "$EXT_PLIST" ] || fail "missing TaipoKeyboard.appex/Info.plist"

echo "==> [Verify] Running 8 archive integrity checks..."

# Check 1: AppIcon compiled & present in Taipo.app
ICON_NAME="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIcons:CFBundlePrimaryIcon:CFBundleIconName' "$APP_PLIST" 2>/dev/null || true)"
[ "$ICON_NAME" = "AppIcon" ] || fail "[1/8] CFBundleIconName expected 'AppIcon', got '${ICON_NAME:-<missing>}'"
[ -f "$APP_PATH/Assets.car" ] || fail "[1/8] compiled Assets.car missing from Taipo.app"
COMPILED_ICONS="$(find "$APP_PATH" -maxdepth 1 -name 'AppIcon*.png' | wc -l | tr -d ' ')"
[ "$COMPILED_ICONS" -ge 1 ] || fail "[1/8] no compiled AppIcon*.png files found in Taipo.app"
echo "    [1/8] PASS: AppIcon compiled (CFBundleIconName=$ICON_NAME, Assets.car present, ${COMPILED_ICONS} AppIcon*.png, source 1024x1024 opaque)"

# Check 2: ITSAppUsesNonExemptEncryption == false
NON_EXEMPT="$(/usr/libexec/PlistBuddy -c 'Print :ITSAppUsesNonExemptEncryption' "$APP_PLIST" 2>/dev/null || true)"
[ "$NON_EXEMPT" = "false" ] || fail "[2/8] ITSAppUsesNonExemptEncryption expected 'false', got '${NON_EXEMPT:-<missing>}'"
echo "    [2/8] PASS: ITSAppUsesNonExemptEncryption == $NON_EXEMPT"

# Check 3: Host app & Keyboard extension CFBundleVersion and CFBundleShortVersionString match
APP_VER="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP_PLIST" 2>/dev/null || true)"
EXT_VER="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$EXT_PLIST" 2>/dev/null || true)"
APP_SHORT="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP_PLIST" 2>/dev/null || true)"
EXT_SHORT="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$EXT_PLIST" 2>/dev/null || true)"
EXPECTED_SHORT="$MARKETING_VERSION"
[ "$APP_SHORT" = "$EXPECTED_SHORT" ] || fail "[3/8] CFBundleShortVersionString ($APP_SHORT) != iOS/project.yml MARKETING_VERSION ($EXPECTED_SHORT)"
[ "$APP_VER" = "$BUILD_NUMBER" ] || fail "[3/8] Taipo.app CFBundleVersion ($APP_VER) != requested ($BUILD_NUMBER)"
[ "$EXT_VER" = "$APP_VER" ] || fail "[3/8] CFBundleVersion mismatch: Taipo.app=$APP_VER vs TaipoKeyboard.appex=$EXT_VER"
[ -n "$APP_SHORT" ] && [ "$EXT_SHORT" = "$APP_SHORT" ] || fail "[3/8] CFBundleShortVersionString mismatch: Taipo.app=$APP_SHORT vs TaipoKeyboard.appex=$EXT_SHORT"
echo "    [3/8] PASS: Version sync verified (CFBundleShortVersionString=$APP_SHORT, CFBundleVersion=$APP_VER on host app + keyboard extension)"

# Check 4: TaipoKey2TextCoreML.framework contains ONLY key2text-v4 (legacy key2text-v2 MUST be absent)
[ -d "$K2T_V4_FW_DIR" ] || fail "[4/8] missing $K2T_V4_FW_DIR in archive"
[ ! -e "$K2T_LEGACY_FW_DIR" ] || fail "[4/8] legacy v3.1 folder key2text-v2 must not be bundled in archive: $K2T_LEGACY_FW_DIR"
check_k2t_dir "[4/8]" "$K2T_V4_FW_DIR"
K2T_COUNT="$(find "$K2T_V4_FW_DIR" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')"
if [ "$BUNDLE_V5_EXP" = "1" ]; then
  [ -d "$K2T_V5_FW_DIR" ] || fail "[4/8] --include-v5-exp but $K2T_V5_FW_DIR is missing in archive"
  check_k2t_v5_dir "[4/8]" "$K2T_V5_FW_DIR"
  echo "    [4/8] PASS: EXPERIMENT build: key2text-v4 (${K2T_COUNT} entries, ${K2T_LAST_BYTES} bytes) AND key2text-v5 (${K2T_V5_LAST_BYTES} bytes) verified, each <= 27 MiB; legacy key2text-v2 absent"
else
  [ ! -e "$K2T_V5_FW_DIR" ] || fail "[4/8] key2text-v5 must not be bundled without --include-v5-exp: $K2T_V5_FW_DIR"
  echo "    [4/8] PASS: TaipoKey2TextCoreML.framework/key2text-v4 verified as sole model (${K2T_COUNT} entries, legacy key2text-v2 and key2text-v5 absent, ${K2T_LAST_BYTES} bytes <= 27 MiB)"
fi

# Check 5: SenseVoice weights (model.int8.onnx) MUST be absent from shipping Taipo.app (Apache-2.0 clean; Qwen3-ASR downloads on demand)
SENSEVOICE_HITS="$(find "$APP_PATH" -name 'model.int8.onnx' -print)"
if [ -n "$SENSEVOICE_HITS" ] || [ -e "$APP_PATH/model/model.int8.onnx" ]; then
  fail "[5/8] unexpected SenseVoice weight model.int8.onnx bundled in shipping Taipo.app: $SENSEVOICE_HITS"
fi
echo "    [5/8] PASS: SenseVoice model.int8.onnx absent from shipping Taipo.app (100% Apache-2.0 clean)"

# Check 6: Solution B — Taipo.app declares UIBackgroundModes = [audio] ONLY; TaipoKeyboard.appex has none
BG_MODES="$(/usr/libexec/PlistBuddy -c 'Print :UIBackgroundModes' "$APP_PLIST" 2>/dev/null | awk 'NR>1 && !/^\}/ {gsub(/^[[:space:]]+|[[:space:]]+$/, ""); print}' | tr '\n' ',' | sed 's/,$//')"
[ "$BG_MODES" = "audio" ] || fail "[6/8] Taipo.app UIBackgroundModes expected 'audio' only, got '${BG_MODES:-<missing>}'"
EXT_BG_MODES="$(/usr/libexec/PlistBuddy -c 'Print :UIBackgroundModes' "$EXT_PLIST" 2>/dev/null || true)"
[ -z "$EXT_BG_MODES" ] || fail "[6/8] TaipoKeyboard.appex must not declare UIBackgroundModes"
echo "    [6/8] PASS: UIBackgroundModes == [audio] only on Taipo.app (none on TaipoKeyboard.appex)"

# Check 7: PrivacyInfo.xcprivacy & THIRD_PARTY_NOTICES.md present & valid
[ -f "$APP_PATH/PrivacyInfo.xcprivacy" ] || fail "[7/8] missing Taipo.app/PrivacyInfo.xcprivacy"
[ -f "$EXT_PATH/PrivacyInfo.xcprivacy" ] || fail "[7/8] missing TaipoKeyboard.appex/PrivacyInfo.xcprivacy"
plutil -lint "$APP_PATH/PrivacyInfo.xcprivacy" >/dev/null || fail "[7/8] invalid plist: Taipo.app/PrivacyInfo.xcprivacy"
plutil -lint "$EXT_PATH/PrivacyInfo.xcprivacy" >/dev/null || fail "[7/8] invalid plist: TaipoKeyboard.appex/PrivacyInfo.xcprivacy"
[ -f "$APP_PATH/THIRD_PARTY_NOTICES.md" ] || fail "[7/8] missing bundled Taipo.app/THIRD_PARTY_NOTICES.md"
grep -q "sherpa-onnx" "$APP_PATH/THIRD_PARTY_NOTICES.md" || fail "[7/8] bundled THIRD_PARTY_NOTICES.md missing sherpa-onnx"
grep -q "ONNX Runtime" "$APP_PATH/THIRD_PARTY_NOTICES.md" || fail "[7/8] bundled THIRD_PARTY_NOTICES.md missing ONNX Runtime"
echo "    [7/8] PASS: PrivacyInfo.xcprivacy (app + appex) and bundled THIRD_PARTY_NOTICES.md verified"

# Check 8: codesign --verify passes cleanly
codesign --verify --deep --strict --verbose=2 "$APP_PATH"
codesign --verify --strict --verbose=2 "$EXT_PATH"
echo "    [8/8] PASS: codesign --verify --deep --strict succeeded for Taipo.app and TaipoKeyboard.appex"

ARCHIVE_SIZE="$(du -sh "$ARCHIVE_PATH" | awk '{print $1}')"
echo ""
echo "==> Archive verified successfully!"
echo "    Path:  $ARCHIVE_PATH"
echo "    Size:  $ARCHIVE_SIZE"
echo "    Build: $APP_SHORT ($APP_VER)"

if [ "$MODE" = "dry-run" ]; then
  cat <<EOF

==> Dry-run complete (nothing uploaded to App Store Connect).
    To upload this configuration to TestFlight Internal Testing, run:

    ASC_API_KEY_ID=<YOUR_KEY_ID> ASC_API_ISSUER_ID=<YOUR_ISSUER_ID> \\
      ./scripts/ios/upload-testflight.sh --upload
EOF
  DONE=1
  exit 0
fi

EXPORT_PATH="$(mktemp -d "$OUT_DIR/export-${BUILD_NUMBER}-$(date -u +%Y%m%dT%H%M%SZ).XXXXXX")"

echo "==> [Upload] Exporting and uploading archive to App Store Connect..."
EXPORT_STATUS=0
xcodebuild -exportArchive \
  -archivePath "$ARCHIVE_PATH" \
  -exportPath "$EXPORT_PATH" \
  -exportOptionsPlist "$EXPORT_OPTIONS" \
  -authenticationKeyPath "$KEY_PATH" \
  -authenticationKeyID "$ASC_API_KEY_ID" \
  -authenticationKeyIssuerID "$ASC_API_ISSUER_ID" \
  -allowProvisioningUpdates || EXPORT_STATUS=$?
[ "$EXPORT_STATUS" = 0 ] || fail "the upload failed (xcodebuild exit status $EXPORT_STATUS); the archive was not backed up"
UPLOADED=1

echo "==> TestFlight upload complete! Build $APP_SHORT ($APP_VER) will appear in App Store Connect -> TestFlight shortly."

# App Store submissions use the same uploaded build, so this one step covers both. on_exit reports a failure.
nice -n 10 "$BACKUP" "$ARCHIVE_PATH" || exit 1
DONE=1
