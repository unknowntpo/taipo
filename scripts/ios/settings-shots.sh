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
. "$ROOT/scripts/ios/simctl.sh"
NAME="${TAIPO_SHOTS_SIM:-taipo-settings}"
OUT="${TAIPO_SHOTS_OUT:-/tmp/taipo-settings-shots}"
DD="${TAIPO_SHOTS_DD:-$ROOT/.build/dd-ios}"
GROUP=group.com.unknowntpo.taipo.ios
APP_ID=com.unknowntpo.taipo.ios

SIM="$(simulator "$NAME")"
[ -n "$SIM" ] || SIM="$(new_simulator "$NAME")"
simctl_try boot "$SIM" || true
simctl bootstatus "$SIM" >/dev/null
# The UI-test app answers to taipo:// too.
simctl_try uninstall "$SIM" com.unknowntpo.taipo.ios.uitest || true
simctl install "$SIM" "$DD/Build/Products/Debug-iphonesimulator/Taipo.app"
# A still clock, so two screenshots of the same screen are equal.
simctl status_bar "$SIM" override --time 9:41 --batteryState charged --batteryLevel 100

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
  simctl_try terminate "$SIM" "$APP_ID" || true
  simctl ui "$SIM" appearance "$look"
  simctl ui "$SIM" content_size "$size"
  simctl privacy "$SIM" revoke microphone "$APP_ID"
  # Touch counts of the current reset generation, so 「重設個人握姿」 has something to reset.
  plist="$(simctl get_app_container "$SIM" "$APP_ID" "$GROUP")/Library/Preferences/$GROUP"
  generation="$(simctl_try spawn "$SIM" defaults read "$plist" ios.keyboard.gripCalibration.resetGeneration)" \
    || { stop_if_late $?; generation=0; }
  json='{"generation":'$generation',"hierarchical":{"backspaces":1,"divergences":3,"taps":40},"twoZone":{"backspaces":2,"divergences":4,"taps":120}}'
  simctl spawn "$SIM" defaults write "$plist" ios.keyboard.spatialCalibration.telemetryRecord \
    -data "$(printf %s "$json" | xxd -p | tr -d '\n')"
  containers="$(simctl get_app_container "$SIM" "$APP_ID" data)"; containers="$(dirname "$containers")"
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
