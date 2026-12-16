#!/bin/sh
# Spec 019 G42: installs one pinned XcodeGen release for the public ios-sim job (scripts/ci-ios-sim.sh) on a
# GitHub-hosted macOS arm64 runner. The archive comes from the XcodeGen GitHub release and must match
# XCODEGEN_SHA256 before anything in it runs. Never brew or a floating version. The whole release folder is
# kept (bin/ and share/xcodegen/SettingPresets/, which xcodegen reads next to its binary); its bin/ goes first
# on PATH for the later steps (GITHUB_PATH).
set -eu
XCODEGEN_VERSION=2.46.0
XCODEGEN_SHA256=4d9e34b62172d645eed6457cac13fc222569974098ef4ee9c3368bedf0196806

test "$(uname -s) $(uname -m)" = "Darwin arm64" || { echo "ci-xcodegen.sh: macOS arm64 only" >&2; exit 1; }
dest="${RUNNER_TEMP:?}/xcodegen-$XCODEGEN_VERSION"
rm -rf "$dest"
mkdir -p "$dest"
curl -sSfL --proto '=https' --tlsv1.2 -o "$dest/xcodegen.zip" \
  "https://github.com/yonaskolb/XcodeGen/releases/download/$XCODEGEN_VERSION/xcodegen.zip"
(cd "$dest" && echo "$XCODEGEN_SHA256  xcodegen.zip" | shasum -a 256 -c -)
ditto -x -k "$dest/xcodegen.zip" "$dest"
rm "$dest/xcodegen.zip"
test -d "$dest/xcodegen/share/xcodegen/SettingPresets" || { echo "ci-xcodegen.sh: SettingPresets missing" >&2; exit 1; }
test "$("$dest/xcodegen/bin/xcodegen" --version)" = "Version: $XCODEGEN_VERSION" \
  || { echo "ci-xcodegen.sh: unexpected xcodegen version" >&2; exit 1; }
echo "$dest/xcodegen/bin" >> "${GITHUB_PATH:?}"
"$dest/xcodegen/bin/xcodegen" --version
