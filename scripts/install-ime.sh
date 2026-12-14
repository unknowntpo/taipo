#!/bin/bash
# Build Taipo.app (input method) and the Taipo desktop app (settings), then install them
# (Spec 002 Behavior 13, Spec 034 Behavior 15, Spec 043 Behavior 13). xcodebuild is required so
# TaipoQwenHelper's MLX Metal shaders are compiled (`xcodebuild -downloadComponent MetalToolchain`
# once per machine).
#   scripts/install-ime.sh            build + install
#   scripts/install-ime.sh --build    build only (output: .build/Taipo.app, .build/app/Taipo.app)
set -euo pipefail
cd "$(dirname "$0")/.."
PRODUCTS=.build/xcode/Build/Products/Release
APP=.build/Taipo.app
SETTINGS=".build/app/Taipo.app"
DEST="$HOME/Library/Input Methods/Taipo.app"
SETTINGS_DEST="$HOME/Applications/Taipo.app"

for scheme in TaipoIMEApp TaipoSettingsApp; do
  xcodebuild -scheme "$scheme" -configuration Release -destination 'platform=macOS,arch=arm64' \
    -derivedDataPath .build/xcode -skipPackagePluginValidation -skipMacroValidation -quiet build
done
# Spec 033 Behavior 13: SenseVoice runs in a helper process. It only needs TaipoSherpa (no Metal),
# so SwiftPM builds it.
swift build -c release --product taipo-voice-helper
HELPER_BIN="$(swift build -c release --show-bin-path)/taipo-voice-helper"
HELPER="$APP/Contents/Helpers/TaipoVoiceHelper"
# Spec 043 Behavior 13: Key2Text runs in TaipoKey2TextHelper (CoreML only, no Metal shaders), so
# SwiftPM builds it. The model folder is never written here.
swift build -c release --product taipo-key2text-helper
KEY2TEXT_HELPER_BIN="$(swift build -c release --show-bin-path)/taipo-key2text-helper"
KEY2TEXT_HELPER="$APP/Contents/Helpers/TaipoKey2TextHelper"
# Spec 034 Behavior 15: Qwen3-ASR runs in TaipoQwenHelper, its own SwiftPM package (isolated from
# the root package, which links no MLX). xcodebuild compiles its Metal shaders; the
# helper loads them from Contents/Resources/TaipoQwenHelper.metallib by an explicit path.
# Models are never downloaded here: the helper reads ~/Library/Application Support/Taipo/models/.
(cd Packages/TaipoQwenHelper && xcodebuild -scheme TaipoQwenHelper -configuration Release \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath ../../.build/xcode-qwen \
  -skipPackagePluginValidation -skipMacroValidation -quiet build)
QWEN_PRODUCTS=.build/xcode-qwen/Build/Products/Release
QWEN_HELPER="$APP/Contents/Helpers/TaipoQwenHelper"

bundle_resources() {  # $1 = .app path
  cp -R "$PRODUCTS"/*.bundle "$1/Contents/Resources/"
  cp Sources/TaipoCore/Resources/zh.tsv Sources/TaipoCore/Resources/en.tsv THIRD_PARTY_NOTICES.md "$1/Contents/Resources/"
}

rm -rf "$APP" "$SETTINGS"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks" "$APP/Contents/Helpers" "$SETTINGS/Contents/MacOS" "$SETTINGS/Contents/Resources"
cp "$PRODUCTS/TaipoIMEApp" "$APP/Contents/MacOS/Taipo"
# Spec 012: whisper.cpp ships as a dynamic framework (@rpath/whisper.framework); embed it.
cp -R "$PRODUCTS/whisper.framework" "$APP/Contents/Frameworks/"
install_name_tool -add_rpath @executable_path/../Frameworks "$APP/Contents/MacOS/Taipo"
# Spec 033: sign the helper on its own first, ad-hoc and without hardened runtime (library
# validation would block the sherpa-onnx dylib in ~/Library/Application Support/Taipo/runtimes/).
# The bundle's --deep signing below signs it again the same way (ad-hoc, no runtime).
cp "$HELPER_BIN" "$HELPER"
codesign --force --sign - "$HELPER"
cp "$QWEN_PRODUCTS/TaipoQwenHelper" "$QWEN_HELPER"
cp "$QWEN_PRODUCTS/mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib" "$APP/Contents/Resources/TaipoQwenHelper.metallib"
codesign --force --sign - "$QWEN_HELPER"
cp "$KEY2TEXT_HELPER_BIN" "$KEY2TEXT_HELPER"
codesign --force --sign - "$KEY2TEXT_HELPER"
cp Packaging/Info.plist "$APP/Contents/Info.plist"
cp -R Packaging/*.lproj "$APP/Contents/Resources/"
bundle_resources "$APP"
# Spec 050 Behavior 1/7: carry the Key2Text model inside the input method, as the release DMG does,
# so a fresh account types with Key2Text before any user model exists. Skipped (with a warning) when
# the 6 files are not on this machine, e.g. on a CI runner.
KEY2TEXT_MODEL_DIR="${KEY2TEXT_MODEL_DIR:-$HOME/Library/Application Support/Taipo/models/key2text-int4}"
KEY2TEXT_FILES=(KeyEncoder.mlmodelc SharedDecoderStep.mlmodelc SharedDecoderStepB4.mlmodelc
                coreml_config.json key_tokenizer.json output_tokenizer.json)
key2text_complete=1
for f in "${KEY2TEXT_FILES[@]}"; do [[ -e "$KEY2TEXT_MODEL_DIR/$f" ]] || key2text_complete=0; done
if [[ "$key2text_complete" == 1 ]]; then
  # Same check as the release DMG: the soft-key model only; prints (and optionally pins) the encoder SHA-256.
  scripts/check-key2text-model.sh "$KEY2TEXT_MODEL_DIR"
  mkdir -p "$APP/Contents/Resources/models/key2text-int4"
  for f in "${KEY2TEXT_FILES[@]}"; do ditto "$KEY2TEXT_MODEL_DIR/$f" "$APP/Contents/Resources/models/key2text-int4/$f"; done
else
  echo "warning: Key2Text model incomplete in $KEY2TEXT_MODEL_DIR; the build carries no bundled model" >&2
fi
swift scripts/make-icon.swift "$APP/Contents/Resources/taipo.tiff"
cp "$PRODUCTS/TaipoSettingsApp" "$SETTINGS/Contents/MacOS/Taipo"
cp Packaging/Settings-Info.plist "$SETTINGS/Contents/Info.plist"
scripts/make-app-icon.sh "$SETTINGS/Contents/Resources/AppIcon.icns"  # Spec 050 Behavior 6
bundle_resources "$SETTINGS"
for app in "$APP" "$SETTINGS"; do
  plutil -lint "$app/Contents/Info.plist" >/dev/null
  codesign --force --deep --sign - "$app"
  codesign --verify --strict --deep "$app"
done
scripts/check-helper-signature.sh "$HELPER"
scripts/check-helper-signature.sh "$QWEN_HELPER"
scripts/check-helper-signature.sh "$KEY2TEXT_HELPER"
echo "built $APP and $SETTINGS"
[[ "${1:-}" == "--build" ]] && exit 0

pkill -x Taipo 2>/dev/null || true  # input method and desktop app share the process name
mkdir -p "$HOME/Library/Input Methods" "$HOME/Applications"
rm -rf "$DEST" "$SETTINGS_DEST"
cp -R "$APP" "$DEST"
cp -R "$SETTINGS" "$SETTINGS_DEST"
echo "installed $DEST and $SETTINGS_DEST"
swift scripts/register-ime.swift "$DEST"
echo "Enable: System Settings → Keyboard → Text Input → Edit… → + → 繁體中文 → Taipo"
