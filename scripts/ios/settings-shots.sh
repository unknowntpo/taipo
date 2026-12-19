#!/usr/bin/env bash
# Spec 066 HP8: opens every settings row in its own simulator and takes screenshots in light, dark and
# at about 200 % text size. Needs a TaipoDrive build-for-testing in TAIPO_SHOTS_DD.
# Also what the keyboard's voice link shows without the voice model (no-model-*) and without the
# microphone (mic-denied-*). The test puts a stand-in model into the app's container for the second.
#
#   scripts/ios/settings-shots.sh [light|dark|large ...]      (default: all three)
#   TAIPO_SHOTS_TEST=testVoiceNotices scripts/ios/settings-shots.sh light      (one part only)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
NAME="${TAIPO_SHOTS_SIM:-taipo-settings}"
OUT="${TAIPO_SHOTS_OUT:-/tmp/taipo-settings-shots}"
DD="${TAIPO_SHOTS_DD:-$ROOT/.build/dd-ios}"
GROUP=group.com.unknowntpo.taipo.ios
APP_ID=com.unknowntpo.taipo.ios

udid() {
  xcrun simctl list devices -j | python3 -c '
import json, sys
for devices in json.load(sys.stdin)["devices"].values():
    for d in devices:
        if d["name"] == sys.argv[1] and d.get("isAvailable"): print(d["udid"]); sys.exit()' "$NAME"
}
if [ -z "$(udid)" ]; then
  RUNTIME="$(xcrun simctl list runtimes -j | python3 -c '
import json, sys
print([r["identifier"] for r in json.load(sys.stdin)["runtimes"] if r["isAvailable"] and r["platform"] == "iOS"][-1])')"
  xcrun simctl create "$NAME" "iPhone 17 Pro" "$RUNTIME" >/dev/null
fi
SIM="$(udid)"
xcrun simctl boot "$SIM" 2>/dev/null || true
xcrun simctl bootstatus "$SIM" >/dev/null
# The UI-test app answers to taipo:// too.
xcrun simctl uninstall "$SIM" com.unknowntpo.taipo.ios.uitest 2>/dev/null || true
xcrun simctl install "$SIM" "$DD/Build/Products/Debug-iphonesimulator/Taipo.app"
# A still clock, so two screenshots of the same screen are equal.
xcrun simctl status_bar "$SIM" override --time 9:41 --batteryState charged --batteryLevel 100

failed=0
for MODE in "${@:-light dark large}"; do for mode in $MODE; do
  look=light size=large links=0
  case "$mode" in
    light) links=1 ;;
    dark) look=dark ;;
    # Body text 33 pt instead of 17 pt.
    large) size=accessibility-large ;;
    *) echo "unknown mode $mode" >&2; exit 2 ;;
  esac
  dir="$OUT/$mode"; mkdir -p "$dir"
  xcrun simctl terminate "$SIM" "$APP_ID" 2>/dev/null || true
  xcrun simctl ui "$SIM" appearance "$look"
  xcrun simctl ui "$SIM" content_size "$size"
  xcrun simctl privacy "$SIM" revoke microphone "$APP_ID"
  # Touch counts of the current reset generation, so 「重設個人握姿」 has something to reset.
  plist="$(xcrun simctl get_app_container "$SIM" "$APP_ID" "$GROUP")/Library/Preferences/$GROUP"
  generation="$(xcrun simctl spawn "$SIM" defaults read "$plist" ios.keyboard.gripCalibration.resetGeneration 2>/dev/null || echo 0)"
  json='{"generation":'$generation',"hierarchical":{"backspaces":1,"divergences":3,"taps":40},"twoZone":{"backspaces":2,"divergences":4,"taps":120}}'
  xcrun simctl spawn "$SIM" defaults write "$plist" ios.keyboard.spatialCalibration.telemetryRecord \
    -data "$(printf %s "$json" | xxd -p | tr -d '\n')"
  containers="$(dirname "$(xcrun simctl get_app_container "$SIM" "$APP_ID" data)")"
  if TEST_RUNNER_TAIPO_SHOTS_DIR="$dir" TEST_RUNNER_TAIPO_SHOTS_CONTAINERS="$containers" TEST_RUNNER_TAIPO_SHOTS_LINKS="$links" \
    xcodebuild test-without-building -project "$ROOT/iOS/TaipoiOS.xcodeproj" -scheme TaipoDrive \
      -destination "platform=iOS Simulator,id=$SIM" -derivedDataPath "$DD" \
      -only-testing:"TaipoDriveTests/SettingsWalkTests${TAIPO_SHOTS_TEST:+/$TAIPO_SHOTS_TEST}" > "$dir/xcodebuild.log" 2>&1
  then
    if [ -s "$dir/no-model-voice-1.png" ]
    then echo "$mode: passed, $(find "$dir" -name '*.png' | wc -l | tr -d ' ') screenshots in $dir"
    else failed=1; echo "$mode: FAILED, no screenshot of the voice key without the model"; fi
  else failed=1; echo "$mode: FAILED"; grep -E "error:" "$dir/xcodebuild.log" | sort -u | cut -c1-220 | head -20; fi
done; done
exit $failed
