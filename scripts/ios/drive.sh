#!/usr/bin/env bash
# Spec 062 HX2: types on the real Taipo keyboard in its own simulator, one action at a time.
# See docs/ios-keyboard-drive.md.
#
#   scripts/ios/drive.sh setup                 create the simulator, build and install
#   scripts/ios/drive.sh start [FIELD]         open FIELD: taipo (default), textfield, texteditor, textview
#   scripts/ios/drive.sh do 'ACTION' [...]     run the actions in order and print what the screen shows
#   scripts/ios/drive.sh stop                  end the session and shut the simulator down
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
NAME="${TAIPO_DRIVE_SIM:-taipo-drive}"
WORK="${TAIPO_DRIVE_WORK:-/tmp/taipo-drive}"
DD="${TAIPO_DRIVE_DD:-$WORK/dd}"
APP_ID=com.unknowntpo.taipo.ios
KEYBOARD=$APP_ID.keyboard
GROUP=group.com.unknowntpo.taipo.ios
mkdir -p "$WORK"

udid() {
  xcrun simctl list devices -j | python3 -c '
import json, sys
for devices in json.load(sys.stdin)["devices"].values():
    for d in devices:
        if d["name"] == sys.argv[1] and d.get("isAvailable"): print(d["udid"]); sys.exit()' "$NAME"
}

boot() {
  SIM="$(udid)"
  [ -n "$SIM" ] || { echo "no simulator $NAME: run setup first" >&2; exit 1; }
  xcrun simctl boot "$SIM" 2>/dev/null || true
  xcrun simctl bootstatus "$SIM" >/dev/null
}

# iOS shows a third-party keyboard only when it is elected and listed, and reads both at boot.
keyboard_on() {
  xcrun simctl spawn "$SIM" pluginkit -m -p com.apple.keyboard-service | grep -q "^+.*$KEYBOARD" &&
    xcrun simctl spawn "$SIM" defaults read -g AppleKeyboards 2>/dev/null | grep -q "$KEYBOARD"
}

configure() {
  # Only this simulator: English + Taipo keyboards, no slide-to-type tip.
  xcrun simctl spawn "$SIM" pluginkit -e use -i "$KEYBOARD"
  xcrun simctl spawn "$SIM" defaults write -g AppleKeyboards -array "en_US@sw=QWERTY;hw=Automatic" "$KEYBOARD"
  xcrun simctl spawn "$SIM" defaults write com.apple.keyboard.preferences DidShowContinuousPathIntroduction -bool YES
  local box
  box="$(xcrun simctl get_app_container "$SIM" "$APP_ID" "$GROUP")"
  # 「分段上字」 on (TAIPO_DRIVE_SEGMENT=0 turns it off).
  local on=YES; [ "${TAIPO_DRIVE_SEGMENT:-1}" = 1 ] || on=NO
  xcrun simctl spawn "$SIM" defaults write "$box/Library/Preferences/$GROUP" ios.trial1p1.segmentPrefixCommit -bool $on
}

# Returns only when the Taipo keyboard can be shown and apps launch; restarts the simulator up to 3 times.
ready() {
  for _ in 1 2 3; do
    boot; configure
    if [ "${RESTARTED:-0}" = 1 ] && keyboard_on \
      && xcrun simctl launch "$SIM" com.apple.Preferences >/dev/null 2>&1; then return 0; fi
    xcrun simctl shutdown "$SIM" 2>/dev/null || true
    RESTARTED=1
  done
  boot
  keyboard_on || { echo "the Taipo keyboard is not elected in $NAME; is the Mac very busy?" >&2; exit 1; }
}

case "${1:-}" in
  setup)
    if [ -z "$(udid)" ]; then
      RUNTIME="$(xcrun simctl list runtimes -j | python3 -c '
import json, sys
print([r["identifier"] for r in json.load(sys.stdin)["runtimes"] if r["isAvailable"] and r["platform"] == "iOS"][-1])')"
      xcrun simctl create "$NAME" "iPhone 17 Pro" "$RUNTIME" >/dev/null
    fi
    boot
    (cd "$ROOT/iOS" && xcodegen generate -q)
    xcodebuild build-for-testing -project "$ROOT/iOS/TaipoiOS.xcodeproj" -scheme TaipoDrive \
      -destination "platform=iOS Simulator,id=$SIM" -derivedDataPath "$DD" > "$WORK/build.log" 2>&1 \
      || { grep 'error:' "$WORK/build.log" | sort -u | head; exit 1; }
    for app in Taipo TaipoTestHost; do
      xcrun simctl install "$SIM" "$DD/Build/Products/Debug-iphonesimulator/$app.app"
    done
    ready
    echo "ready: $NAME $SIM" ;;
  start)
    [ ! -f "$WORK/session" ] || ! kill -0 "$(sed -n 1p "$WORK/session")" 2>/dev/null \
      || { echo "a session is running: $(sed -n 2p "$WORK/session"). Run stop first." >&2; exit 1; }
    RESTARTED=1 ready
    DIR="$WORK/$(date +%Y%m%d-%H%M%S)"; mkdir "$DIR"
    TEST_RUNNER_TAIPO_DRIVE_DIR="$DIR" TEST_RUNNER_TAIPO_DRIVE_FIELD="${2:-taipo}" \
      nohup xcodebuild test-without-building -project "$ROOT/iOS/TaipoiOS.xcodeproj" -scheme TaipoDrive \
      -destination "platform=iOS Simulator,id=$SIM" -derivedDataPath "$DD" \
      -only-testing:TaipoDriveTests/DriveSession/testDrive > "$DIR/xcodebuild.log" 2>&1 &
    printf '%s\n%s\n%s\n' "$!" "$DIR" 1 > "$WORK/session"
    exec "$0" _show 0 ;;
  do)
    shift
    [ -f "$WORK/session" ] || { echo "no session: run start first" >&2; exit 1; }
    for action in "$@"; do
      N="$(sed -n 3p "$WORK/session")"; DIR="$(sed -n 2p "$WORK/session")"
      printf '%s\n' "$action" > "$DIR/.next" && mv "$DIR/.next" "$DIR/$N.action"
      sed -i '' "3s/.*/$((N + 1))/" "$WORK/session"
      "$0" _show "$N"
    done ;;
  _show)
    DIR="$(sed -n 2p "$WORK/session")"; PID="$(sed -n 1p "$WORK/session")"
    until [ -f "$DIR/$2.json" ]; do
      kill -0 "$PID" 2>/dev/null || { echo "the session ended; see $DIR/xcodebuild.log" >&2; exit 1; }
      sleep 0.2
    done
    python3 - "$DIR/$2.json" <<'PY'
import json, sys
r = json.load(open(sys.argv[1])); s = r["state"]
print(f'[{r["step"]}] {r["action"]}  {"ok" if r["ok"] else "FAILED: " + r["error"]}  ({r["actionMs"]} ms, {r["totalMs"]} ms with reading)')
print(f'  host   「{s["hostText"]}」' + (f'  underlined 「{s["hostMarked"]}」' if s.get("hostMarked") is not None else ""))
for key in ("candidates", "grains", "grid"):
    chips = s[key]
    if chips: print(f'  {key:6} ' + " | ".join(c["text"] for c in chips if c["visible"]) + (f'  (+{sum(not c["visible"] for c in chips)} off screen)' if any(not c["visible"] for c in chips) else ""))
print(f'  shot   {r["screenshot"]}')
sys.exit(not r["ok"])
PY
    ;;
  stop)
    if [ -f "$WORK/session" ]; then
      "$0" do quit || true
      PID="$(sed -n 1p "$WORK/session")"
      for _ in $(seq 60); do kill -0 "$PID" 2>/dev/null || break; sleep 0.5; done
      rm -f "$WORK/session"
    fi
    SIM="$(udid)"; [ -z "$SIM" ] || xcrun simctl shutdown "$SIM" 2>/dev/null || true ;;
  *) sed -n '2,10p' "$0"; exit 2 ;;
esac
