#!/usr/bin/env bash
# Spec 066: runs the settings tests that need no simulator (source guards, landing, slip state, letter) on the
# Mac. `swift test` does not see them: they are in the iOS test target.
#
#   scripts/ios/settings-mac-tests.sh [repository]      (default: this one)
set -euo pipefail

TOOLS="$(cd "$(dirname "$0")/../.." && pwd)"
ROOT="$(cd "${1:-$TOOLS}" && pwd)"
PLATFORM="$(xcode-select -p)/Platforms/MacOSX.platform/Developer"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/settings-mac-tests.XXXXXX")"
trap 'cd / && rm -rf "$WORK"' EXIT
trap 'exit 143' TERM INT HUP
BIN="$WORK/M.xctest/Contents/MacOS"
mkdir -p "$BIN"
cat > "$WORK/M.xctest/Contents/Info.plist" <<PLIST
<plist version="1.0"><dict><key>CFBundleExecutable</key><string>M</string><key>CFBundleIdentifier</key><string>taipo.settings.mac-tests</string><key>CFBundlePackageType</key><string>BNDL</string></dict></plist>
PLIST
cd "$WORK"
xcrun swiftc -swift-version 5 -emit-library -static -emit-module -module-name TaipoVoiceIPC \
  "$ROOT"/Sources/TaipoVoiceIPC/*.swift -o "$WORK/libTaipoVoiceIPC.a"
xcrun swiftc -swift-version 5 -emit-library -module-name M -I "$WORK" -L "$WORK" -lTaipoVoiceIPC \
  -F "$PLATFORM/Library/Frameworks" -I "$PLATFORM/usr/lib" -L "$PLATFORM/usr/lib" \
  -Xlinker -rpath -Xlinker "$PLATFORM/Library/Frameworks" -Xlinker -rpath -Xlinker "$PLATFORM/usr/lib" \
  "$ROOT"/iOS/App/Settings/SettingsVersionDetails.swift "$ROOT"/iOS/UnitTests/IOSSettingsVersionDetailsTests.swift \
  "$ROOT"/iOS/App/Settings/FeedbackLetter.swift "$ROOT"/iOS/UnitTests/IOSFeedbackLetterTests.swift \
  "$ROOT"/iOS/App/Settings/SettingsState.swift \
  "$ROOT"/iOS/UnitTests/IOSSettingsMapTests.swift "$ROOT"/iOS/UnitTests/IOSSettingsStateTests.swift -o "$BIN/M"
xcrun xctest "$WORK/M.xctest" 2>&1 | grep -E "error:|' (passed|failed)|Executed"
