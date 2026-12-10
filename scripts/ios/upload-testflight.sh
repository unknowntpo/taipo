#!/usr/bin/env bash
# Archive, verify, and optionally upload Taipo iOS (Host App + TaipoKeyboard) to TestFlight.
#
# Usage:
#   scripts/ios/upload-testflight.sh [--dry-run] [--build-number YYYYMMDDHHMM] [--archive-path PATH]
#   ASC_API_KEY_ID=<KEY_ID> ASC_API_ISSUER_ID=<ISSUER_ID> scripts/ios/upload-testflight.sh --upload
#
# Modes:
#   --dry-run (default): Verify iOS/Vendor assets, run xcodegen, build a Release .xcarchive with a
#                        synchronized UTC build number, run 6 archive integrity checks, and print
#                        the exact upload command without contacting App Store Connect.
#   --upload:            Require ASC_API_KEY_ID, ASC_API_ISSUER_ID, and
#                        ~/.appstoreconnect/private_keys/AuthKey_${ASC_API_KEY_ID}.p8, run the full
#                        archive + 6 integrity checks, then upload via xcodebuild -exportArchive.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
IOS_DIR="$ROOT/iOS"
VENDOR_DIR="$IOS_DIR/Vendor"
EXPORT_OPTIONS="$IOS_DIR/ExportOptions-TestFlight.plist"
ICON_SOURCE="$IOS_DIR/App/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png"

MODE="dry-run"
BUILD_NUMBER="${BUILD_NUMBER:-$(date -u +%Y%m%d%H%M)}"
ARCHIVE_PATH=""

usage() {
  cat <<'EOF'
Usage:
  scripts/ios/upload-testflight.sh [--dry-run] [--build-number YYYYMMDDHHMM] [--archive-path PATH]
  ASC_API_KEY_ID=<KEY_ID> ASC_API_ISSUER_ID=<ISSUER_ID> scripts/ios/upload-testflight.sh --upload

Options:
  --dry-run                Build & verify Release .xcarchive locally without uploading (default).
  --upload                 Build, verify, and upload to App Store Connect / TestFlight.
  --build-number NUM       Override CFBundleVersion (default: UTC YYYYMMDDHHMM).
  --archive-path PATH      Override .xcarchive output path.
  -h, --help               Show this help message.
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) MODE="dry-run"; shift ;;
    --upload) MODE="upload"; shift ;;
    --build-number)
      [ $# -ge 2 ] || { echo "error: --build-number requires a value" >&2; exit 2; }
      BUILD_NUMBER="$2"; shift 2 ;;
    --archive-path)
      [ $# -ge 2 ] || { echo "error: --archive-path requires a value" >&2; exit 2; }
      ARCHIVE_PATH="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "error: unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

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

See docs/ios-testflight-setup.md for the full 5-minute checklist.
EOF
}

# Validate build number format (digits only, monotonic integer/timestamp for CFBundleVersion).
case "$BUILD_NUMBER" in
  ''|*[!0-9]*) fail "invalid --build-number '$BUILD_NUMBER' (must be digits only, e.g. YYYYMMDDHHMM)" ;;
esac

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
TEMP_KEY_DIR=""
cleanup_temp_key() {
  if [ -n "$TEMP_KEY_DIR" ] && [ -d "$TEMP_KEY_DIR" ]; then
    rm -f "$TEMP_KEY_DIR"/*.p8 2>/dev/null || true
    rmdir "$TEMP_KEY_DIR" 2>/dev/null || true
  fi
}
trap cleanup_temp_key EXIT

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
      TEMP_KEY_DIR="$(mktemp -d)"
      chmod 700 "$TEMP_KEY_DIR"
      KEY_PATH="$TEMP_KEY_DIR/AuthKey_${ASC_API_KEY_ID}.p8"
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
fi

echo "==> [Pre-flight] Checking iOS/Vendor assets and AppIcon source..."
[ -d "$VENDOR_DIR/SherpaOnnxC.xcframework" ] || fail "missing $VENDOR_DIR/SherpaOnnxC.xcframework (run scripts/ios/prepare-assets.sh)"
[ -d "$VENDOR_DIR/key2text-v2" ] || fail "missing $VENDOR_DIR/key2text-v2 (run scripts/ios/prepare-assets.sh)"

K2T_REQUIRED=(
  "KeyEncoder.mlmodelc"
  "SharedDecoderStep.mlmodelc"
  "coreml_config.json"
  "key_tokenizer.json"
  "output_tokenizer.json"
)
for item in "${K2T_REQUIRED[@]}"; do
  [ -e "$VENDOR_DIR/key2text-v2/$item" ] || fail "missing $VENDOR_DIR/key2text-v2/$item"
done
if [ -e "$VENDOR_DIR/key2text-v2/SharedDecoderStepB4.mlmodelc" ]; then
  fail "unexpected desktop-only SharedDecoderStepB4.mlmodelc in $VENDOR_DIR/key2text-v2"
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

OUT_DIR="$ROOT/DerivedData/TestFlight"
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
  -quiet

APP_PATH="$ARCHIVE_PATH/Products/Applications/Taipo.app"
APP_PLIST="$APP_PATH/Info.plist"
EXT_PATH="$APP_PATH/PlugIns/TaipoKeyboard.appex"
EXT_PLIST="$EXT_PATH/Info.plist"
K2T_FW_DIR="$APP_PATH/Frameworks/TaipoKey2TextCoreML.framework/key2text-v2"

[ -d "$APP_PATH" ] || fail "missing Taipo.app inside archive: $APP_PATH"
[ -f "$APP_PLIST" ] || fail "missing Taipo.app/Info.plist"
[ -d "$EXT_PATH" ] || fail "missing TaipoKeyboard.appex inside archive: $EXT_PATH"
[ -f "$EXT_PLIST" ] || fail "missing TaipoKeyboard.appex/Info.plist"

echo "==> [Verify] Running 6 archive integrity checks..."

# Check 1: AppIcon compiled & present in Taipo.app
ICON_NAME="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIcons:CFBundlePrimaryIcon:CFBundleIconName' "$APP_PLIST" 2>/dev/null || true)"
[ "$ICON_NAME" = "AppIcon" ] || fail "[1/6] CFBundleIconName expected 'AppIcon', got '${ICON_NAME:-<missing>}'"
[ -f "$APP_PATH/Assets.car" ] || fail "[1/6] compiled Assets.car missing from Taipo.app"
COMPILED_ICONS="$(find "$APP_PATH" -maxdepth 1 -name 'AppIcon*.png' | wc -l | tr -d ' ')"
[ "$COMPILED_ICONS" -ge 1 ] || fail "[1/6] no compiled AppIcon*.png files found in Taipo.app"
echo "    [1/6] PASS: AppIcon compiled (CFBundleIconName=$ICON_NAME, Assets.car present, ${COMPILED_ICONS} AppIcon*.png, source 1024x1024 opaque)"

# Check 2: ITSAppUsesNonExemptEncryption == false
NON_EXEMPT="$(/usr/libexec/PlistBuddy -c 'Print :ITSAppUsesNonExemptEncryption' "$APP_PLIST" 2>/dev/null || true)"
[ "$NON_EXEMPT" = "false" ] || fail "[2/6] ITSAppUsesNonExemptEncryption expected 'false', got '${NON_EXEMPT:-<missing>}'"
echo "    [2/6] PASS: ITSAppUsesNonExemptEncryption == $NON_EXEMPT"

# Check 3: Host app & Keyboard extension CFBundleVersion and CFBundleShortVersionString match
APP_VER="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP_PLIST" 2>/dev/null || true)"
EXT_VER="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$EXT_PLIST" 2>/dev/null || true)"
APP_SHORT="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP_PLIST" 2>/dev/null || true)"
EXT_SHORT="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$EXT_PLIST" 2>/dev/null || true)"
[ "$APP_VER" = "$BUILD_NUMBER" ] || fail "[3/6] Taipo.app CFBundleVersion ($APP_VER) != requested ($BUILD_NUMBER)"
[ "$EXT_VER" = "$APP_VER" ] || fail "[3/6] CFBundleVersion mismatch: Taipo.app=$APP_VER vs TaipoKeyboard.appex=$EXT_VER"
[ -n "$APP_SHORT" ] && [ "$EXT_SHORT" = "$APP_SHORT" ] || fail "[3/6] CFBundleShortVersionString mismatch: Taipo.app=$APP_SHORT vs TaipoKeyboard.appex=$EXT_SHORT"
echo "    [3/6] PASS: Version sync verified (CFBundleShortVersionString=$APP_SHORT, CFBundleVersion=$APP_VER on host app + keyboard extension)"

# Check 4: TaipoKey2TextCoreML.framework contains 5-file key2text-v2 subset and NOT SharedDecoderStepB4.mlmodelc
[ -d "$K2T_FW_DIR" ] || fail "[4/6] missing $K2T_FW_DIR in archive"
for item in "${K2T_REQUIRED[@]}"; do
  [ -e "$K2T_FW_DIR/$item" ] || fail "[4/6] missing $item in $K2T_FW_DIR"
done
if [ -e "$K2T_FW_DIR/SharedDecoderStepB4.mlmodelc" ]; then
  fail "[4/6] unexpected desktop-only SharedDecoderStepB4.mlmodelc found in $K2T_FW_DIR"
fi
K2T_COUNT="$(find "$K2T_FW_DIR" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')"
echo "    [4/6] PASS: TaipoKey2TextCoreML.framework/key2text-v2 verified (${K2T_COUNT} entries, all 5 required present, SharedDecoderStepB4.mlmodelc absent)"

# Check 5: SenseVoice weights (model.int8.onnx) MUST be absent from shipping Taipo.app (Apache-2.0 clean; Qwen3-ASR downloads on demand)
SENSEVOICE_HITS="$(find "$APP_PATH" -name 'model.int8.onnx' -print)"
if [ -n "$SENSEVOICE_HITS" ] || [ -e "$APP_PATH/model/model.int8.onnx" ]; then
  fail "[5/6] unexpected SenseVoice weight model.int8.onnx bundled in shipping Taipo.app: $SENSEVOICE_HITS"
fi
echo "    [5/6] PASS: SenseVoice model.int8.onnx absent from shipping Taipo.app (100% Apache-2.0 clean)"

# Check 6: codesign --verify passes cleanly
codesign --verify --deep --strict --verbose=2 "$APP_PATH"
codesign --verify --strict --verbose=2 "$EXT_PATH"
echo "    [6/6] PASS: codesign --verify --deep --strict succeeded for Taipo.app and TaipoKeyboard.appex"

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
  exit 0
fi

EXPORT_PATH="$OUT_DIR/export-${BUILD_NUMBER}-$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -p "$EXPORT_PATH"

echo "==> [Upload] Exporting and uploading archive to App Store Connect..."
xcodebuild -exportArchive \
  -archivePath "$ARCHIVE_PATH" \
  -exportPath "$EXPORT_PATH" \
  -exportOptionsPlist "$EXPORT_OPTIONS" \
  -authenticationKeyPath "$KEY_PATH" \
  -authenticationKeyID "$ASC_API_KEY_ID" \
  -authenticationKeyIssuerID "$ASC_API_ISSUER_ID" \
  -allowProvisioningUpdates

echo "==> TestFlight upload complete! Build $APP_SHORT ($APP_VER) will appear in App Store Connect -> TestFlight shortly."
