#!/usr/bin/env bash
# Spec 050: build the Developer ID signed (and optionally notarized and stapled) macOS DMG.
#   scripts/release-macos-dmg.sh --dry-run    build, bundle Key2Text, sign inside-out, make and sign the DMG, verify locally
#   scripts/release-macos-dmg.sh --notarize   the above, with offline tickets stapled to TaipoIME.app, Taipo.app and
#                                             the DMG (three notarizations), then check the mounted DMG
# Environment: SIGN_IDENTITY (default: the first valid "Developer ID Application" identity),
#   KEY2TEXT_MODEL_DIR and EXPECTED_KEY2TEXT_ENCODER_SHA256: a private checkout pins both in
#   private/release/macos-model.env and stops when a variable says something else. A public checkout uses the
#   variables (default: ~/Library/Application Support/Taipo/models/key2text-int4, no expected SHA-256),
#   VERSION (default 0.1.4), BUILD_NUMBER (default YYYYMMDDHHMM; Sparkle compares it as sparkle:version).
# Sparkle (Spec 050 Behavior 14): the EdDSA private key stays in the login Keychain (account
# taipo-sparkle, from Sparkle's generate_keys). --notarize writes the signed DMG into site/appcast.xml;
# --dry-run writes .build/release/appcast-dry-run.xml and leaves site/ untouched.
# Notarization reads the App Store Connect API key from the login Keychain (generic passwords
# taipo.asc.key_id, taipo.asc.issuer_id, taipo.asc.p8_b64). The key never touches the repo or the log.
# The DMG window layout needs uvx (Homebrew uv): dmgbuild runs pinned through it (scripts/make-installer-dmg.sh).
# Installs nothing and never touches the running input method.
set -euo pipefail
cd "$(dirname "$0")/.."

case "${1:-}" in
  --dry-run) NOTARIZE=0 ;;
  --notarize) NOTARIZE=1 ;;
  *) echo "usage: $0 --dry-run|--notarize" >&2; exit 2 ;;
esac

VERSION="${VERSION:-0.1.4}"
BUILD_NUMBER="${BUILD_NUMBER:-$(date +%Y%m%d%H%M)}"
# The model this release ships is pinned in the private checkout, so the build never bundles whatever
# model the release Mac happens to use for typing.
PINNED_MODEL="$(python3 -I scripts/release_model.py pin)"
{ IFS= read -r KEY2TEXT_MODEL_DIR; IFS= read -r EXPECTED_KEY2TEXT_ENCODER_SHA256 || true; } <<< "$PINNED_MODEL"
export KEY2TEXT_MODEL_DIR EXPECTED_KEY2TEXT_ENCODER_SHA256
if [[ -z "${SIGN_IDENTITY:-}" ]]; then
  SIGN_IDENTITY="$(security find-identity -v -p codesigning \
    | awk -F'"' '/Developer ID Application/ && !/CSSMERR/ { print $2; exit }')"
fi
[[ -n "$SIGN_IDENTITY" ]] || { echo "no Developer ID Application identity; set SIGN_IDENTITY" >&2; exit 1; }

PRODUCTS=.build/xcode/Build/Products/Release
QWEN_PRODUCTS=.build/xcode-qwen/Build/Products/Release
STAGE=.build/dmg-stage
IME="$STAGE/TaipoIME.app"
ROOT="$STAGE/root"
APP="$ROOT/Taipo.app"
NESTED="$APP/Contents/Resources/TaipoIME.app"
HELPER_ENT=Packaging/TaipoHelper-Release.entitlements
IME_ENT=Packaging/TaipoIME-Release.entitlements
SETTINGS_ENT=Packaging/TaipoSettings-Release.entitlements

KEYDIR="" MNT=""
cleanup() {
  [[ -n "$KEYDIR" ]] && rm -rf "$KEYDIR"
  if [[ -n "$MNT" ]]; then hdiutil detach "$MNT" -quiet 2>/dev/null || true; rmdir "$MNT" 2>/dev/null || true; fi
}
trap cleanup EXIT
step() { echo "==> $*"; }

step "release $VERSION ($BUILD_NUMBER), identity: $SIGN_IDENTITY"

# 0. Release consistency gate (docs/process/release-checklist.md, Layer 1): versions, CHANGELOG,
#    site i18n, license notices and public phrases agree before anything is built.
step "release consistency"
python3 scripts/check-release-consistency.py
# The DMG window (step 6) runs dmgbuild through uvx; fail now, not after two notarizations.
uvx --quiet --from dmgbuild==2.0.0 dmgbuild --help >/dev/null \
  || { echo "dmgbuild 2.0.0 via uvx is unavailable (brew install uv; network needed once)" >&2; exit 1; }
# The Sparkle public key in Settings-Info.plist must match the Keychain key that signs the appcast.
SPARKLE_BIN="$(dirname "$(find .build -path '*/artifacts/sparkle/Sparkle/bin/sign_update' -print -quit 2>/dev/null)")"
[[ -x "$SPARKLE_BIN/sign_update" ]] || { swift package resolve; SPARKLE_BIN="$(dirname "$(find .build -path '*/artifacts/sparkle/Sparkle/bin/sign_update' -print -quit)")"; }
SPARKLE_BIN="$SPARKLE_BIN" scripts/check-sparkle-key.sh

# 1. The Key2Text model shipped inside the input method: all files present, the soft-key model
#    ("soft_key_input": true in coreml_config.json), and the encoder SHA-256 printed (and pinned when
#    EXPECTED_KEY2TEXT_ENCODER_SHA256 is set). Record the printed SHA-256 in the release pull request.
#    release_model.py compares every file, both decoders included, with the list of the pinned model. The copy
#    in the app is compared again after assembly, before the DMG is made, and in the mounted DMG.
step "Key2Text model"
scripts/check-key2text-model.sh "$KEY2TEXT_MODEL_DIR"
python3 -I scripts/release_model.py verify "$KEY2TEXT_MODEL_DIR"
check_bundled_model() {  # $1 = TaipoIME.app
  python3 -I scripts/release_model.py verify "$KEY2TEXT_MODEL_DIR" --bundled "$1/Contents/Resources/models/key2text-int4"
}

# 2. Build (the same commands as scripts/install-ime.sh), arm64 Release.
#    C/C++ dependencies (mlx-swift, mlx-c, fmt) compile __FILE__ into the binary. The prefix maps
#    rewrite the checkout root to "." so no local workspace path ships; check_path_leaks enforces it.
PREFIX_MAP=()
for root in "$PWD" "$(pwd -P)"; do
  [[ "$root" != *[[:space:]]* ]] || { echo "build path must not contain whitespace: $root" >&2; exit 1; }
  PREFIX_MAP+=("-ffile-prefix-map=$root=." "-fmacro-prefix-map=$root=.")
done
XC_PREFIX_MAP=("OTHER_CFLAGS=\$(inherited) ${PREFIX_MAP[*]}" "OTHER_CPLUSPLUSFLAGS=\$(inherited) ${PREFIX_MAP[*]}")
SPM_PREFIX_MAP=()
for flag in "${PREFIX_MAP[@]}"; do SPM_PREFIX_MAP+=(-Xcc "$flag" -Xcxx "$flag"); done
step "build"
# TaipoIMEApp last: it copies whisper.framework into $PRODUCTS, and each scheme build drops the other's copies.
for scheme in TaipoSettingsApp TaipoIMEApp; do
  xcodebuild -scheme "$scheme" -configuration Release -destination 'platform=macOS,arch=arm64' \
    -derivedDataPath .build/xcode -skipPackagePluginValidation -skipMacroValidation -quiet build \
    "${XC_PREFIX_MAP[@]}"
done
for product in taipo-voice-helper taipo-key2text-helper taipo-key2text-smoke; do
  swift build -c release --arch arm64 --product "$product" "${SPM_PREFIX_MAP[@]}"
done
BIN="$(swift build -c release --arch arm64 --show-bin-path)"
(cd Packages/TaipoQwenHelper && xcodebuild -scheme TaipoQwenHelper -configuration Release \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath ../../.build/xcode-qwen \
  -skipPackagePluginValidation -skipMacroValidation -quiet build "${XC_PREFIX_MAP[@]}")

# 3. Assemble TaipoIME.app (the input method) and Taipo.app (the desktop app that carries it).
step "assemble"
rm -rf "$STAGE"
mkdir -p "$IME/Contents/MacOS" "$IME/Contents/Resources" "$IME/Contents/Frameworks" "$IME/Contents/Helpers" \
         "$APP/Contents/MacOS" "$APP/Contents/Resources"
bundle_resources() {  # $1 = .app path
  cp -R "$PRODUCTS"/*.bundle "$1/Contents/Resources/"
  cp Sources/TaipoCore/Resources/zh.tsv Sources/TaipoCore/Resources/en.tsv THIRD_PARTY_NOTICES.md \
     LICENSE NOTICE MODEL_LICENSE.md "$1/Contents/Resources/"
}
set_version() {  # $1 = Info.plist
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" -c "Set :CFBundleVersion $BUILD_NUMBER" "$1"
}
cp "$PRODUCTS/TaipoIMEApp" "$IME/Contents/MacOS/Taipo"
ditto "$PRODUCTS/whisper.framework" "$IME/Contents/Frameworks/whisper.framework"
install_name_tool -add_rpath @executable_path/../Frameworks "$IME/Contents/MacOS/Taipo"
cp "$BIN/taipo-voice-helper" "$IME/Contents/Helpers/TaipoVoiceHelper"
cp "$BIN/taipo-key2text-helper" "$IME/Contents/Helpers/TaipoKey2TextHelper"
cp "$QWEN_PRODUCTS/TaipoQwenHelper" "$IME/Contents/Helpers/TaipoQwenHelper"
cp "$QWEN_PRODUCTS/mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib" "$IME/Contents/Resources/TaipoQwenHelper.metallib"
cp Packaging/Info.plist "$IME/Contents/Info.plist"
cp -R Packaging/*.lproj "$IME/Contents/Resources/"
bundle_resources "$IME"
swift scripts/make-icon.swift "$IME/Contents/Resources/taipo.tiff"
mkdir -p "$IME/Contents/Resources/models"
ditto "$KEY2TEXT_MODEL_DIR" "$IME/Contents/Resources/models/key2text-int4"
# display_name is a working title for the Developer Mode model list; it never ships.
python3 - "$IME/Contents/Resources/models/key2text-int4/coreml_config.json" <<'PY'
import json, sys
config = json.load(open(sys.argv[1], encoding="utf-8"))
if config.pop("display_name", None) is not None:
    with open(sys.argv[1], "w", encoding="utf-8") as f:
        json.dump(config, f, ensure_ascii=False, indent=2)
PY
check_bundled_model "$IME"
set_version "$IME/Contents/Info.plist"

cp "$PRODUCTS/TaipoSettingsApp" "$APP/Contents/MacOS/Taipo"
# Spec 050 Behavior 14: Sparkle.framework, in the desktop app only (the input method never links it).
mkdir -p "$APP/Contents/Frameworks"
# Copied from the resolved xcframework, not $PRODUCTS: each xcodebuild scheme build removes the
# other scheme's copied frameworks from $PRODUCTS (building TaipoSettingsApp drops whisper.framework,
# building TaipoIMEApp drops Sparkle.framework).
SPARKLE_FRAMEWORK="$(find .build/xcode/SourcePackages/artifacts -path '*/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework' -maxdepth 6 -print -quit)"
[[ -n "$SPARKLE_FRAMEWORK" ]] || { echo "Sparkle.xcframework not resolved under .build/xcode/SourcePackages" >&2; exit 1; }
ditto "$SPARKLE_FRAMEWORK" "$APP/Contents/Frameworks/Sparkle.framework"
otool -l "$APP/Contents/MacOS/Taipo" | grep -q "path @executable_path/../Frameworks " \
  || install_name_tool -add_rpath @executable_path/../Frameworks "$APP/Contents/MacOS/Taipo"
cp Packaging/Settings-Info.plist "$APP/Contents/Info.plist"
bundle_resources "$APP"
scripts/make-app-icon.sh "$APP/Contents/Resources/AppIcon.icns"
set_version "$APP/Contents/Info.plist"
plutil -lint "$IME/Contents/Info.plist" "$APP/Contents/Info.plist" >/dev/null
xattr -cr "$IME" "$APP"

# Path-leak gate: no shipped Mach-O may embed a local home-directory path such as
# /Users/<name>/... . whisper.framework is a third-party prebuilt binary and is excluded.
check_path_leaks() {  # $@ = bundles to scan
  local f hits leaks=0
  while IFS= read -r -d '' f; do
    file -b "$f" | grep -q 'Mach-O' || continue
    hits="$(strings -a "$f" | grep -E '/Users/[A-Za-z0-9._-]+/' || true)"
    if [[ -n "$hits" ]]; then
      echo "local path leak in $f ($(printf '%s\n' "$hits" | wc -l | tr -d ' ') strings):" >&2
      printf '%s\n' "$hits" | head -5 >&2
      leaks=1
    fi
  done < <(find "$@" -type f -perm +111 -not -path '*/whisper.framework/*' -print0)
  [[ "$leaks" == 0 ]] || exit 1
}
step "path-leak check"
check_path_leaks "$IME" "$APP"

# Notarization (only --notarize): the API key is read once, into a private temporary folder.
auth=()
if [[ "$NOTARIZE" == 1 ]]; then
  KEYDIR="$(mktemp -d)"
  chmod 700 "$KEYDIR"
  KEY_ID="$(security find-generic-password -s taipo.asc.key_id -w)"
  ISSUER_ID="$(security find-generic-password -s taipo.asc.issuer_id -w)"
  TMPKEY="$KEYDIR/AuthKey.p8"
  (umask 077; security find-generic-password -s taipo.asc.p8_b64 -w | base64 -D > "$TMPKEY")
  chmod 600 "$TMPKEY"
  auth=(--key "$TMPKEY" --key-id "$KEY_ID" --issuer "$ISSUER_ID")
fi
# notarize <file> <name>: submits, waits, and exits non-zero with the notary log unless Accepted.
notarize() {
  local result="$STAGE/notary-$2.json" sub status
  xcrun notarytool submit "$1" "${auth[@]}" --wait --output-format json > "$result" || true
  sub="$(plutil -extract id raw -o - "$result" 2>/dev/null || true)"
  status="$(plutil -extract status raw -o - "$result" 2>/dev/null || true)"
  echo "$2 submission: ${sub:-?} status: ${status:-?}"
  if [[ "$status" != Accepted ]]; then
    [[ -n "$sub" ]] && xcrun notarytool log "$sub" "${auth[@]}"
    cat "$result" >&2
    exit 1
  fi
  xcrun notarytool log "$sub" "${auth[@]}" > "$STAGE/notary-$2-log.json"
}
# notarize_app <app> <name>: zip, notarize, staple the offline ticket to the app itself, validate.
# The zip stays in $STAGE, outside the DMG root.
notarize_app() {
  local zip="$STAGE/$2.zip"
  ditto -c -k --keepParent "$1" "$zip"
  notarize "$zip" "$2"
  rm -f "$zip"
  xcrun stapler staple "$1"
  xcrun stapler validate "$1"
}

# 4. Sign inside-out with hardened runtime and a secure timestamp (no --deep signing).
#    With --notarize, TaipoIME.app is notarized and stapled before it is embedded: stapling adds
#    Contents/CodeResources to it, which would break the seal of an already signed Taipo.app.
step "sign"
sign() { codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$@"; }
sign "$IME/Contents/Frameworks/whisper.framework"
sign --entitlements "$HELPER_ENT" --identifier com.unknowntpo.inputmethod.Taipo.VoiceHelper "$IME/Contents/Helpers/TaipoVoiceHelper"
sign --entitlements "$HELPER_ENT" --identifier com.unknowntpo.inputmethod.Taipo.QwenHelper "$IME/Contents/Helpers/TaipoQwenHelper"
sign --entitlements "$HELPER_ENT" --identifier com.unknowntpo.inputmethod.Taipo.Key2TextHelper "$IME/Contents/Helpers/TaipoKey2TextHelper"
sign --entitlements "$IME_ENT" "$IME"
if [[ "$NOTARIZE" == 1 ]]; then
  step "notarize TaipoIME.app"
  notarize_app "$IME" TaipoIME
fi
ditto "$IME" "$NESTED"
# Sparkle inside-out (Sparkle's documented order), each with runtime + timestamp for notarization.
SPARKLE_FW="$APP/Contents/Frameworks/Sparkle.framework/Versions/B"
sign "$SPARKLE_FW/XPCServices/Installer.xpc"
sign --preserve-metadata=entitlements "$SPARKLE_FW/XPCServices/Downloader.xpc"
sign "$SPARKLE_FW/Autoupdate"
sign "$SPARKLE_FW/Updater.app"
sign "$APP/Contents/Frameworks/Sparkle.framework"
sign --entitlements "$SETTINGS_ENT" "$APP"
if [[ "$NOTARIZE" == 1 ]]; then
  step "notarize Taipo.app"
  notarize_app "$APP" Taipo
  xcrun stapler validate "$NESTED"
fi

# 5. Verify both bundles, then every Mach-O inside: Developer ID, hardened runtime, timestamp.
step "verify signatures"
codesign --verify --deep --strict --verbose=2 "$NESTED"
codesign --verify --deep --strict --verbose=2 "$APP"
team="$(codesign -dv "$APP" 2>&1 | sed -n 's/^TeamIdentifier=//p')"
macho=0
while IFS= read -r -d '' f; do
  file -b "$f" | grep -q 'Mach-O' || continue
  macho=$((macho + 1))
  info="$(codesign -dvv "$f" 2>&1)"
  [[ "$info" == *"Authority=Developer ID Application"* ]] || { echo "not Developer ID signed: $f" >&2; exit 1; }
  [[ "$info" == *"TeamIdentifier=$team"* ]] || { echo "wrong team: $f" >&2; exit 1; }
  [[ "$info" == *"Timestamp="* ]] || { echo "no secure timestamp: $f" >&2; exit 1; }
  flags="$(printf '%s\n' "$info" | sed -n 's/^CodeDirectory .*flags=\([^ ]*\).*/\1/p')"
  [[ "$flags" == *runtime* ]] || { echo "no hardened runtime: $f" >&2; exit 1; }
done < <(find "$APP" -type f -perm +111 -print0)
echo "$macho Mach-O files: Developer ID, hardened runtime, timestamp"
codesign -d --entitlements - --xml "$NESTED" 2>/dev/null | grep -q 'com.apple.security.device.audio-input' \
  || { echo "input method lacks the audio-input entitlement" >&2; exit 1; }
codesign -d --entitlements - --xml "$NESTED/Contents/Helpers/TaipoVoiceHelper" 2>/dev/null \
  | grep -q 'com.apple.security.cs.disable-library-validation' \
  || { echo "TaipoVoiceHelper lacks disable-library-validation" >&2; exit 1; }

smoke() {  # $1 = TaipoIME.app; the signed, hardened helper loads the bundled v4.2 model with --domain mac and converts.
  "$BIN/taipo-key2text-smoke" "$1/Contents/Helpers/TaipoKey2TextHelper" "$1/Contents/Resources/models/key2text-int4"
}
step "Key2Text smoke test (staged bundle)"
check_bundled_model "$NESTED"
smoke "$NESTED"

# 6. The DMG: the drag-to-install window (Taipo.app left, arrow, Applications right), built headlessly
#    by scripts/make-installer-dmg.sh (no Finder window opens), compressed, checked, then signed.
step "dmg"
mkdir -p .build/release
DMG=".build/release/Taipo-${VERSION}-arm64.dmg"
scripts/make-installer-dmg.sh "$APP" "Taipo ${VERSION}" "$DMG"
scripts/check-installer-dmg.sh "$DMG"
codesign --force --timestamp --sign "$SIGN_IDENTITY" "$DMG"
codesign --verify --strict --verbose=2 "$DMG"

# appcast <feed or --output path>: sign the final DMG bytes with sign_update (Keychain key) and write the item.
appcast() {
  python3 scripts/update-appcast.py --dmg "$DMG" --version "$VERSION" --build "$BUILD_NUMBER" \
    --sign-update "$SPARKLE_BIN/sign_update" --account taipo-sparkle "$@"
}

if [[ "$NOTARIZE" == 0 ]]; then
  step "appcast (dry run, site/ untouched)"
  appcast --output .build/release/appcast-dry-run.xml
  step "dry run done: $DMG ($(stat -f %z "$DMG" | awk '{ printf "%.1f", $1 / 1048576 }') MiB), not notarized"
  exit 0
fi

# 7. Notarize and staple the DMG, then check what a user downloads.
step "notarize DMG"
notarize "$DMG" dmg
rm -rf "$KEYDIR"; KEYDIR=""

step "staple DMG"
xcrun stapler staple "$DMG"
xcrun stapler validate "$DMG"
spctl --assess -vvv --type open --context context:primary-signature "$DMG"

step "check the mounted DMG"
MNT="$(mktemp -d)"
hdiutil attach -nobrowse -readonly -mountpoint "$MNT" "$DMG" -quiet
for app in "$MNT/Taipo.app" "$MNT/Taipo.app/Contents/Resources/TaipoIME.app"; do
  spctl --assess -vvv --type execute "$app"
  xcrun stapler validate "$app"
done
codesign --verify --deep --strict --verbose=2 "$MNT/Taipo.app"
check_bundled_model "$MNT/Taipo.app/Contents/Resources/TaipoIME.app"
smoke "$MNT/Taipo.app/Contents/Resources/TaipoIME.app"
hdiutil detach "$MNT" -quiet; rmdir "$MNT"; MNT=""

# 8. Sparkle appcast: after stapling, so length and signature match the bytes users download.
step "appcast"
appcast --appcast site/appcast.xml

step "done: $DMG ($(stat -f %z "$DMG" | awk '{ printf "%.1f", $1 / 1048576 }') MiB)"
shasum -a 256 "$DMG"
