#!/usr/bin/env bash
# Build Taipo iOS (host app + TaipoKeyboard), check it, and upload it once to TestFlight for the internal group.
#
#   scripts/ios/upload-testflight.sh [--dry-run] --build-number YYYYMMDDHHMM --commit SHA [--app-store]
#   scripts/ios/upload-testflight.sh --upload    --build-number YYYYMMDDHHMM --commit SHA [--app-store]
#   scripts/ios/upload-testflight.sh --finish    --build-number YYYYMMDDHHMM
#   scripts/ios/upload-testflight.sh --check-asc --build-number YYYYMMDDHHMM
#   scripts/ios/upload-testflight.sh --archive-only [--build-number NUM] [--archive-path PATH] [--include-v5-exp DIR]
#
# --dry-run (default)  No network, no key, no build. Runs every local check, prints each step. It writes only into its
#                      own temporary folder, and deletes nothing else.
# --upload             Local checks -> App Store Connect and backup checks -> archive through mac-build-queue ->
#                      check the archive -> export an .ipa -> check the .ipa -> App Store Connect again -> write the
#                      attempt record -> iTMSTransporter, once -> back up the archive -> check who can get the build
#                      and save the test notes.
# --app-store          With --upload or --dry-run: a build that can later be submitted to the App Store. Without it, Apple
#                      accepts the build for internal testing only. The script never makes an App Store version, never
#                      submits anything and never adds a group: in both cases only the internal group gets the build.
# --finish             After status 3 or 4: only the steps after the upload. It never uploads.
# --check-asc          Only questions to App Store Connect, with the real key: the groups, the testers, automatic
#                      distribution, and if the build number is free. It changes nothing.
# --archive-only       Archive and check, nothing else. --include-v5-exp DIR also bundles Key2Text v5 (Spec 056); an
#                      upload never does.
#
# Exit status: 0 done. 1 or 2 nothing is on TestFlight. 3 uploaded, but a step after the upload is not complete.
# 4 an upload was tried and the result is not known. After 3 and 4 never upload this commit again: use --finish.
# Steps, settings and stop conditions: docs/ios-testflight-setup.md.
set -euo pipefail

STAGE=before DONE=0 WORK_DIR="" CHILD="" CLAIM="" PACKAGING_LOG=""
# Every way out ends here, also a failure of the next line. Only the two stages after the upload give 3 and 4.
on_exit() {
  local status=$?
  trap - EXIT
  trap '' INT TERM HUP
  case "$status" in 0|1|2|129|130|143) ;; *) status=1 ;; esac  # a tool's own status never looks like 3 or 4
  # After an unset variable, bash 3.2 reports 0. Only a run that reached its end is a success.
  [ "$DONE" = 1 ] || [ "$status" != 0 ] || status=1
  if [ -n "$CHILD" ]; then  # it deletes the key file and stops its own tool
    kill -TERM "$CHILD" 2>/dev/null || true
    wait "$CHILD" 2>/dev/null || true
  fi
  # Everything that this run wrote for itself: the .ipa while it is checked, and logs that can hold a token.
  if [ -n "$WORK_DIR" ] && ! rm -rf "$WORK_DIR" 2>/dev/null; then
    status=1
    printf 'CLEANUP NOT COMPLETE. This can hold a key or a token. Delete it:\n  rm -rf %q\n' "$WORK_DIR" >&2
  fi
  # Xcode can write a token into this file of the archive, also when the export fails.
  if [ -n "$PACKAGING_LOG" ] && ! rm -f "$PACKAGING_LOG" 2>/dev/null; then
    status=1
    printf 'CLEANUP NOT COMPLETE. This can hold a token. Delete it:\n  rm -f %q\n' "$PACKAGING_LOG" >&2
  fi
  [ -z "$CLAIM" ] || rm -rf "$CLAIM" || printf 'Delete this before the next upload:\n  rm -r %q\n' "$CLAIM" >&2
  if [ "$status" != 0 ] && [ "$STAGE" != before ]; then
    if [ "$STAGE" = uploaded ]; then
      status=3
      echo "NOT COMPLETE. Build $MARKETING_VERSION ($BUILD_NUMBER) is uploaded. Do not upload again." >&2
    else
      status=4
      echo "RESULT NOT KNOWN. An upload of $MARKETING_VERSION ($BUILD_NUMBER) was tried. Do not upload again." >&2
    fi
    printf 'Fix the cause above, then run:\n  %q --finish --build-number %q\n' "$ROOT/scripts/ios/upload-testflight.sh" "$BUILD_NUMBER" >&2
  fi
  exit "$status"
}
trap on_exit EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
BACKUP="$ROOT/scripts/ios/backup-archive.py"
IOS_DIR="$ROOT/iOS"
VENDOR_DIR="$IOS_DIR/Vendor"
ICON_SOURCE="$IOS_DIR/App/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png"
# What the checks compare with. An upload replaces this with a copy of the files from the wanted commit (pin_source).
SOURCE="$ROOT" TOOLS="$ROOT/scripts/ios"
NOTES=private/release/ios-1p1-testflight-notes.md
SETTINGS="$ROOT/private/release/testflight-upload.env"
TRANSPORTER="${TAIPO_TRANSPORTER:-/Applications/Transporter.app/Contents/itms/bin/iTMSTransporter}"
# Outside the checkout: a worktree can disappear, and an archive holds the only dSYMs. All worktrees share the records.
OUT_DIR="$HOME/Library/Developer/Xcode/Archives/Taipo"
ATTEMPTS="$OUT_DIR/upload-attempts"
APP_ID=com.unknowntpo.taipo.ios
EXPORT_LIMIT=1800 UPLOAD_LIMIT=3600  # seconds

MODE="dry-run" COMMIT="" ARCHIVE_PATH="" V5_EXP_DIR="" BUNDLE_V5_EXP=0 PROBLEMS=0
AUDIENCE=internal  # or app-store
# iOS/project.yml is the one source of the version. Its build number is only for --print-version and --archive-only:
# an upload takes the number from --build-number. A BUILD_NUMBER in the environment is ignored.
project_setting() { awk -F'"' -v key="$1:" '$0 ~ "^ *" key {print $2; exit}' "$IOS_DIR/project.yml"; }
MARKETING_VERSION="$(project_setting MARKETING_VERSION)"
BUILD_NUMBER=""

usage() { awk 'NR > 1 && /^#/ {sub(/^# ?/, ""); print; next} NR > 1 {exit}' "$0"; }

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run|--upload|--finish|--check-asc|--archive-only|--print-version) MODE="${1#--}"; shift ;;
    --app-store) AUDIENCE=app-store; shift ;;
    --build-number|--commit|--archive-path|--include-v5-exp)
      [ $# -ge 2 ] || { echo "error: $1 requires a value" >&2; exit 2; }
      case "$1" in
        --build-number) BUILD_NUMBER="$2" ;;
        --commit) COMMIT="$2" ;;
        --archive-path) ARCHIVE_PATH="$2" ;;
        *) V5_EXP_DIR="$2" ;;
      esac
      shift 2 ;;
    -h|--help) usage; DONE=1; exit 0 ;;
    *) echo "error: unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

case "$ARCHIVE_PATH" in ''|/*) ;; *) ARCHIVE_PATH="$PWD/$ARCHIVE_PATH" ;; esac

fail() {
  echo "ERROR: $*" >&2
  exit 1
}

case "$MODE" in print-version|archive-only) BUILD_NUMBER="${BUILD_NUMBER:-$(project_setting CURRENT_PROJECT_VERSION)}" ;; esac
case "$BUILD_NUMBER" in
  ''|*[!0-9]*) fail "invalid --build-number '$BUILD_NUMBER' (must be digits only)" ;;
esac
if [ "$MODE" = print-version ]; then
  echo "$MARKETING_VERSION ($BUILD_NUMBER)"
  DONE=1
  exit 0
fi
[ -z "$V5_EXP_DIR" ] || [ "$MODE" = archive-only ] || fail "--include-v5-exp works only with --archive-only; an upload has only v2p9a-30k and v4.2"
case "$AUDIENCE $MODE" in internal\ *|app-store\ upload|app-store\ dry-run) ;; *) fail "--app-store works only with --upload or --dry-run; --finish reads it from the attempt record" ;; esac
export_options() { [ "$AUDIENCE" = app-store ] && echo iOS/ExportOptions-AppStore.plist || echo iOS/ExportOptions-TestFlight.plist; }

RECORD="$ATTEMPTS/$MARKETING_VERSION-$BUILD_NUMBER"
setting() { [ ! -f "$SETTINGS" ] || sed -n "s/^$1=//p" "$SETTINGS"; }
GROUP="$(setting TAIPO_TESTFLIGHT_GROUP)"
TESTERS="$(setting TAIPO_TESTFLIGHT_TESTERS)"
MIN_BUILD="$(setting TAIPO_TESTFLIGHT_MIN_BUILD)"

step() { printf '\n==> %s\n' "$*"; }

# A local check. A dry run goes on after a problem, so that one run shows all of them.
check() {
  if [ "$MODE" = dry-run ]; then ("$@") || PROBLEMS=$((PROBLEMS + 1)); else "$@"; fi
}

# A command that changes something, needs the key or needs the network. A dry run only prints it.
run() {
  if [ "$MODE" = dry-run ]; then printf '    would run:'; printf ' %q' "$@"; echo; else "$@"; fi
}

# ---- Local checks: no network, no key ----

work_folder() { WORK_DIR="$(umask 077; mktemp -d "${TMPDIR:-/tmp}/taipo-upload.$$.XXXXXX")"; }

# A forced stop (kill -9) leaves the temporary folder of that run. Its name has the process number of that run.
sweep_leftovers() {
  local folder pid tmp="${TMPDIR:-/tmp}"
  for folder in "${tmp%/}"/taipo-upload.*.??????; do
    pid="${folder%.*}" pid="${pid##*.}"
    [ -d "$folder" ] && [ ! -L "$folder" ] && [ -O "$folder" ] && [[ "$pid" =~ ^[0-9]+$ ]] || continue
    [ "$folder" != "$WORK_DIR" ] || continue
    case "$(ps -p "$pid" -o command= 2>/dev/null || true)" in *upload-testflight.sh*) continue ;; esac
    [ ! -f "$folder/packaging-log" ] || rm -f "$(cat "$folder/packaging-log")" || fail "cannot delete $(cat "$folder/packaging-log"). It can hold a token"
    rm -rf "$folder" || fail "cannot delete $folder. It can hold a key"
    echo "    Deleted what an earlier forced stop left: $folder"
  done
}

# The wanted commit, not the worktree, says what is exported and what the .ipa is compared with. A changed file or
# another branch during the run changes nothing here.
# All inputs of the Rust core. zh.tsv is one of them: linux/rust/taipo-core/build.rs reads it.
RUST_SOURCE=(scripts/build-taipo-core-xcframework.sh rust linux/rust Sources/TaipoCore/Resources/zh.tsv)
pin_source() {
  SOURCE="$WORK_DIR/source"
  mkdir "$SOURCE"
  git -C "$ROOT" archive "$COMMIT" -- scripts/ios scripts/check-model-os.py "$(export_options)" iOS/App/PrivacyInfo.xcprivacy \
    iOS/Keyboard/PrivacyInfo.xcprivacy THIRD_PARTY_NOTICES.md "$NOTES" "${RUST_SOURCE[@]}" | tar -xf - -C "$SOURCE" ||
    fail "cannot read the files of commit $COMMIT"
  echo "    PASS: export options, manifests, notices, privacy files and test notes come from $COMMIT"
}

check_settings() {
  [ -n "$GROUP" ] || fail "TAIPO_TESTFLIGHT_GROUP is not set in $SETTINGS"
  case "$TESTERS" in ''|*[!0-9]*) fail "TAIPO_TESTFLIGHT_TESTERS is not a number in $SETTINGS" ;; esac
  case "$MIN_BUILD" in ''|*[!0-9]*) fail "TAIPO_TESTFLIGHT_MIN_BUILD is not a number in $SETTINGS" ;; esac
  echo "    PASS: only the internal group '$GROUP' with $TESTERS testers"
}

check_build_number() {
  local again
  again="$(date -j -f %Y%m%d%H%M "$BUILD_NUMBER" +%Y%m%d%H%M 2>/dev/null || true)"
  [ "${#BUILD_NUMBER}" = 12 ] && [ "$again" = "$BUILD_NUMBER" ] || fail "--build-number $BUILD_NUMBER is not a date and time (YYYYMMDDHHMM)"
  [ "$BUILD_NUMBER" -gt "${MIN_BUILD:-0}" ] || fail "--build-number $BUILD_NUMBER must be larger than $MIN_BUILD"
  [ "$BUILD_NUMBER" -le "$(date -v+1d +%Y%m%d%H%M)" ] || fail "--build-number $BUILD_NUMBER is more than one day in the future"
  echo "    PASS: build number $BUILD_NUMBER is larger than ${MIN_BUILD:-0}"
}

check_commit() {
  local head changes
  [[ "$COMMIT" =~ ^[0-9a-f]{40}$ ]] || fail "--commit must be the full 40-character SHA"
  head="$(git -C "$ROOT" rev-parse HEAD)" || fail "cannot read HEAD"
  [ "$head" = "$COMMIT" ] || fail "HEAD is $head, not $COMMIT"
  changes="$(git -C "$ROOT" status --porcelain)" || fail "cannot read the state of the worktree"
  [ -z "$changes" ] || fail "the worktree is not clean:
$changes"
  echo "    PASS: HEAD is $COMMIT and the worktree is clean"
}

# An attempt record has lines NAME=VALUE. The last `result` counts: unknown, uploaded, done or not-uploaded.
field() { sed -n "s/^$2=//p" "$1" | tail -n 1; }  # field FILE NAME
result() { echo "result=$1" >> "$RECORD" || fail "cannot write 'result=$1' to $RECORD"; }

# Two runs for one commit, started by mistake: mkdir lets only one of them go on. It is held until that run ends, so the
# second look at the records and the new record cannot mix with those of another run.
claim_commit() {
  local claim="$OUT_DIR/upload-claims/$COMMIT"
  mkdir -p "$OUT_DIR/upload-claims" || fail "cannot create $OUT_DIR/upload-claims"
  mkdir "$claim" 2>/dev/null || fail "another run for this commit is going on, or was stopped by force (process $(cat "$claim/pid" 2>/dev/null || echo 'not known')).
If no upload-testflight.sh is running, delete this and start again:
  rm -r $(printf %q "$claim")"
  CLAIM="$claim"
  echo "$$" > "$CLAIM/pid"
}

# One commit goes to Apple once. Another build number does not change that: the first upload can still arrive.
check_no_attempt() {
  local file commit
  [ ! -e "$RECORD" ] || fail "an upload of $MARKETING_VERSION ($BUILD_NUMBER) was already tried ($RECORD). Do not upload again; use --finish"
  for file in "$ATTEMPTS"/*; do
    [ -e "$file" ] || continue
    commit="$(field "$file" commit)" || fail "cannot read $file"
    [[ "$commit" =~ ^[0-9a-f]{40}$ ]] || fail "cannot read the commit in $file; look at it before any upload"
    [ "$commit" != "$COMMIT" ] || [ "$(field "$file" result)" = not-uploaded ] ||
      fail "this commit was already sent as ${file##*/} (result: $(field "$file" result)). Do not upload it again with another number; use --finish --build-number ${file##*-}"
  done
  echo "    PASS: no earlier upload attempt for $MARKETING_VERSION ($BUILD_NUMBER) or for this commit"
}

check_tools() {
  local tool target targets
  for tool in xcodegen xcodebuild codesign sips plutil unzip mac-build-queue; do
    command -v "$tool" >/dev/null 2>&1 || fail "required tool not found in PATH: $tool"
  done
  [ -x /usr/libexec/PlistBuddy ] || fail "missing /usr/libexec/PlistBuddy"
  if [ "$MODE" != archive-only ]; then
    targets="$(rustup target list --installed)" && command -v cargo >/dev/null || fail "cargo or rustup not found: an upload builds the Rust core again"
    for target in aarch64-apple-darwin aarch64-apple-ios aarch64-apple-ios-sim; do
      grep -qx "$target" <<< "$targets" || fail "missing Rust target $target (rustup target add $target)"
    done
  fi
  [ "$MODE" = archive-only ] || [ -x "$TRANSPORTER" ] || fail "missing iTMSTransporter: $TRANSPORTER (install Transporter from the Mac App Store)"
  echo "    PASS: the tools are installed"
}

check_export_options() {
  local want internal=true text="for internal testing only" EXPORT_OPTIONS
  EXPORT_OPTIONS="$SOURCE/$(export_options)"
  [ "$AUDIENCE" = internal ] || { internal=false; text="that can be submitted to the App Store"; }
  plutil -lint "$EXPORT_OPTIONS" >/dev/null || fail "invalid plist: $EXPORT_OPTIONS"
  for want in destination=export method=app-store-connect "testFlightInternalTestingOnly=$internal" manageAppVersionAndBuildNumber=false; do
    [ "$(/usr/libexec/PlistBuddy -c "Print :${want%%=*}" "$EXPORT_OPTIONS" 2>/dev/null || true)" = "${want#*=}" ] ||
      fail "${want%%=*} in $EXPORT_OPTIONS must be '${want#*=}'"
  done
  # Not needed: iTMSTransporter gets the .ipa itself.
  ! /usr/libexec/PlistBuddy -c 'Print :generateAppStoreInformation' "$EXPORT_OPTIONS" >/dev/null 2>&1 ||
    fail "generateAppStoreInformation must not be in $EXPORT_OPTIONS"
  echo "    PASS: the export writes a local .ipa $text"
}

check_notes() {
  python3 "$TOOLS/check-testflight-build.py" --print-notes "$SOURCE/$NOTES" >/dev/null || fail "the test notes are not ready (see above)"
  echo "    PASS: the test notes are filled in: $NOTES"
}

check_backup_names() {
  python3 "$BACKUP" --check-names || fail "the archive backup is not ready (see above)"
  echo "    PASS: the backup settings are there"
}

K2T_REQUIRED=(
  "KeyEncoder.mlmodelc"
  "SharedDecoderStep.mlmodelc"
  "coreml_config.json"
  "key_tokenizer.json"
  "output_tokenizer.json"
)
K2T_MAX_BYTES=$((27 * 1024 * 1024))
# Temporary Key2Text v5 experiment (int4_mixed), only with --include-v5-exp.
K2T_V5_ENCODER_WEIGHT_SHA="00f04a2bc20316cb089ab880b019470a8ff5cd04174c694e5c978aac299a9fe9"

# Key2Text v4.2, the fallback model (folder name stays key2text-v4): exactly the files of the manifest.
check_k2t_dir() {  # check_k2t_dir LABEL DIR
  local label="$1" dir="$2" got want="$TOOLS/fallback-key2text.sha256"
  [ -f "$want" ] || fail "missing $want"
  got="$(cd "$dir" && find . ! -type d | sed 's|^\./||' | LC_ALL=C sort | while IFS= read -r file; do shasum -a 256 "$file"; done)" ||
    fail "$label cannot read $dir"
  [ "$got" = "$(cat "$want")" ] || fail "$label the fallback model in $dir does not match ${want##*/}:
$(diff "$want" - <<< "$got" || true)"
}

# No model outside the known folders: not under another name, in another framework, in the keyboard or next to the app.
check_no_other_model() {  # check_no_other_model LABEL ROOT_OF_THE_PACKAGE FOLDER...
  local label="$1" root="$2" hits folder skip=()
  shift 2
  for folder in "$@"; do skip+=(! -path "$folder" ! -path "$folder/*"); done
  hits="$(find "$root" "${skip[@]}" \( -iname '*.mlmodel*' -o -iname '*.mlpackage' -o -iname '*.mil' -o -iname 'coremldata*' \
    -o -iname 'coreml_config*' -o -iname '*weight*' -o -iname '*tokenizer*' -o -iname '*key2text-*' -o -iname '*.onnx' -o -iname '*.ort' \
    -o -iname '*.gguf' -o -iname '*.ggml' -o -iname '*.safetensors' -o -iname '*.tflite' -o -iname '*.pt' -o -iname '*.pth' \
    -o -type f -size +8192k ! -path '*/Frameworks/SherpaOnnxC.framework/SherpaOnnxC' \) -print)" || fail "$label cannot search $root"
  [ -z "$hits" ] || fail "$label files that look like another model:
$hits"
}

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


check_assets() {
  local ICON_W ICON_H ICON_ALPHA
  [ -d "$VENDOR_DIR/SherpaOnnxC.xcframework" ] || fail "missing $VENDOR_DIR/SherpaOnnxC.xcframework (run scripts/ios/prepare-assets.sh)"
  # An upload builds this from the commit; what is in the worktree does not count.
  [ "$MODE" != archive-only ] || [ -d "$IOS_DIR/../Packages/TaipoCoreFFI/Artifacts/TaipoCoreFFI.xcframework" ] || fail "missing TaipoCoreFFI.xcframework (run scripts/build-taipo-core-xcframework.sh)"
  "$TOOLS/check-key2text-v2p9a.sh" "$VENDOR_DIR/key2text-v2p9a-30k" || fail "the default Key2Text model is not ready (see above)"
  [ -d "$VENDOR_DIR/key2text-v4" ] || fail "missing $VENDOR_DIR/key2text-v4 (run scripts/ios/prepare-assets.sh --key2text-v4-dir DIR)"
  check_k2t_dir "[Pre-flight]" "$VENDOR_DIR/key2text-v4"
  [ -f "$ICON_SOURCE" ] || fail "missing AppIcon source at $ICON_SOURCE"
  ICON_W="$(sips -g pixelWidth "$ICON_SOURCE" 2>/dev/null | awk '/pixelWidth:/{print $2}')"
  ICON_H="$(sips -g pixelHeight "$ICON_SOURCE" 2>/dev/null | awk '/pixelHeight:/{print $2}')"
  ICON_ALPHA="$(sips -g hasAlpha "$ICON_SOURCE" 2>/dev/null | awk '/hasAlpha:/{print $2}')"
  [ "$ICON_W" = "1024" ] && [ "$ICON_H" = "1024" ] || fail "AppIcon must be 1024x1024 (got ${ICON_W}x${ICON_H})"
  [ "$ICON_ALPHA" = "no" ] || fail "AppIcon must be opaque with hasAlpha: no (got hasAlpha: $ICON_ALPHA)"
  echo "    PASS: iOS/Vendor assets ready; source AppIcon is ${ICON_W}x${ICON_H}, hasAlpha=${ICON_ALPHA}"
}

# Core ML cannot load a model on a system that is older than the model needs, and the keyboard then types without it.
check_model_os() {  # check_model_os LABEL MINIMUM_IOS_OF_THE_APP FOLDER...
  local label="$1"
  shift
  python3 "$TOOLS/../check-model-os.py" iOS "$@" || fail "$label the app allows an iOS that a bundled model does not support (see above)"
}

check_project_os() {
  local minimum
  minimum="$(sed -n '/^  deploymentTarget:$/,/^[^ ]/s/^    iOS: "\(.*\)"$/\1/p' "$IOS_DIR/project.yml")"
  check_model_os "iOS/project.yml:" "$minimum" "$VENDOR_DIR/key2text-v2p9a-30k" "$VENDOR_DIR/key2text-v4"
  echo "    PASS: iOS/project.yml asks for iOS $minimum, and every bundled model runs on it"
}

stage_v5() {
  local item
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
}

# ---- The app in an archive or an .ipa ----

# '<missing>' only when the file was read and has no such key. A file that cannot be read stops the script.
plist_value() {  # plist_value FILE KEY
  local out
  if out="$(/usr/libexec/PlistBuddy -c "Print :$2" "$1" 2>&1)"; then
    echo "$out"
  elif [ "$out" = "Print: Entry, \":$2\", Does Not Exist" ]; then
    echo '<missing>'
  else
    fail "cannot read $2 in $1: $out"
  fi
}

want() {  # want LABEL FILE KEY VALUE
  local got
  got="$(plist_value "$2" "$3")" || exit 1
  [ "$got" = "$4" ] || fail "$1 $3 is '$got', want '$4' ($2)"
}

# The app and the keyboard are exactly this version, build number, commit and these bundle IDs.
check_identity() {  # check_identity LABEL PATH/Taipo.app
  local plist short="${COMMIT:0:12}"
  for plist in "$2/Info.plist" "$2/PlugIns/TaipoKeyboard.appex/Info.plist"; do
    want "$1" "$plist" CFBundleShortVersionString "$MARKETING_VERSION"
    want "$1" "$plist" CFBundleVersion "$BUILD_NUMBER"
  done
  want "$1" "$2/Info.plist" CFBundleIdentifier "$APP_ID"
  want "$1" "$plist" CFBundleIdentifier "$APP_ID.keyboard"
  [ "$(ls -A "$2/PlugIns")" = TaipoKeyboard.appex ] || fail "$1 PlugIns has more than TaipoKeyboard.appex"
  # The App shows a commit of at most 12 characters (Spec 050), so that is what it holds. Always all 12, and git must
  # find the wanted full commit with them, and no other.
  want "$1" "$2/Info.plist" TaipoGitCommit "$short"
  [ "$(git -C "$ROOT" rev-parse --verify --quiet "$short^{commit}")" = "$COMMIT" ] || fail "$1 '$short' does not stand for $COMMIT alone"
}

# What the archive says about itself, for the export and for Xcode.
check_archive_info() {
  local plist="$ARCHIVE_PATH/Info.plist"
  want "[archive]" "$plist" ApplicationProperties:ApplicationPath Applications/Taipo.app
  want "[archive]" "$plist" ApplicationProperties:CFBundleIdentifier "$APP_ID"
  want "[archive]" "$plist" ApplicationProperties:CFBundleShortVersionString "$MARKETING_VERSION"
  want "[archive]" "$plist" ApplicationProperties:CFBundleVersion "$BUILD_NUMBER"
}

verify_archive() {
  check_archive_info
  verify_app "archive" "$ARCHIVE_PATH/Products/Applications/Taipo.app" "$ARCHIVE_PATH/Products"
}

# One SHA-256 over every path, file and link of the archive. Packaging.log at its root is not a part of it: Xcode can
# write a token there, the backup leaves it out, and drop_packaging_log deletes it.
archive_digest() {
  local list
  list="$(cd "$ARCHIVE_PATH" && find . -type f ! -path ./Packaging.log -exec shasum -a 256 {} + && find . -type l -exec stat -f '%N -> %Y' {} +)" || return 1
  LC_ALL=C sort <<< "$list" | shasum -a 256 | cut -d' ' -f1
}

same_archive() {  # the archive is still the one of the attempt record
  [ -d "$ARCHIVE_PATH" ] || { echo "ERROR: the archive of the attempt is not there: $ARCHIVE_PATH" >&2; return 1; }
  [ "$(archive_digest)" = "$(field "$RECORD" archive_sha256)" ] || { echo "ERROR: the archive changed after the upload attempt: $ARCHIVE_PATH" >&2; return 1; }
}

drop_packaging_log() { rm -f "$ARCHIVE_PATH/Packaging.log"; }

# rustc writes the folder of the source into the library. The folder of this run has a name of its own, so its name in
# the app shows that the app has the Rust core that this run built from the commit, and nothing older.
check_rust() {  # check_rust LABEL PATH/Taipo.app
  local file="$2/Frameworks/TaipoRustCore.framework/TaipoRustCore" part=/linux/rust/taipo-core/src/ all ours
  [ -f "$file" ] || fail "$1 missing TaipoRustCore"
  all="$({ LC_ALL=C grep -aoF "$part" "$file" || true; } | wc -l)"
  ours="$({ LC_ALL=C grep -aoF "/${WORK_DIR##*/}/source$part" "$file" || true; } | wc -l)"
  [ "$all" -gt 0 ] && [ "$all" -eq "$ours" ] || fail "$1 the Rust core was not built from $COMMIT in this run ($((ours)) of $((all)) source paths)"
  echo "    PASS: the Rust core was built from $COMMIT in this run"
}

verify_app() {  # verify_app LABEL PATH/Taipo.app ROOT_OF_THE_PACKAGE
  APP_PATH="$2"
  APP_PLIST="$APP_PATH/Info.plist"
  EXT_PATH="$APP_PATH/PlugIns/TaipoKeyboard.appex"
  EXT_PLIST="$EXT_PATH/Info.plist"
  K2T_V4_FW_DIR="$APP_PATH/Frameworks/TaipoKey2TextCoreML.framework/key2text-v4"
  K2T_V2P9A_FW_DIR="$APP_PATH/Frameworks/TaipoKey2TextCoreML.framework/key2text-v2p9a-30k"
  K2T_V5_FW_DIR="$APP_PATH/Frameworks/TaipoKey2TextCoreML.framework/key2text-v5"

  [ -d "$APP_PATH" ] || fail "missing Taipo.app inside archive: $APP_PATH"
  [ -f "$APP_PLIST" ] || fail "missing Taipo.app/Info.plist"
  [ -d "$EXT_PATH" ] || fail "missing TaipoKeyboard.appex inside archive: $EXT_PATH"
  [ -f "$EXT_PLIST" ] || fail "missing TaipoKeyboard.appex/Info.plist"

  echo "    Checking Taipo.app in the $1"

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
  check_identity "[3/8]" "$APP_PATH"
  echo "    [3/8] PASS: $APP_ID and $APP_ID.keyboard, version $MARKETING_VERSION ($BUILD_NUMBER), commit $COMMIT"

  [ "$MODE" = archive-only ] || check_rust "[3/8]" "$APP_PATH"

  # Check 4: TaipoKey2TextCoreML.framework contains exactly the default model (v2p9a-30k), the fallback (v4.2) and, only
  # with --include-v5-exp, v5. Every file of both models matches its pinned SHA-256 (Spec 054 Behavior 19).
  K2T_WANT="key2text-v2p9a-30k key2text-v4"
  [ "$BUNDLE_V5_EXP" = 0 ] || K2T_WANT="$K2T_WANT key2text-v5"
  K2T_GOT="$(cd "${K2T_V4_FW_DIR%/*}" && find . -mindepth 1 -maxdepth 1 -name 'key2text-*' | sed 's|^\./||' | LC_ALL=C sort | tr '\n' ' ' | sed 's/ $//')"
  [ "$K2T_GOT" = "$K2T_WANT" ] || fail "[4/8] Key2Text folders in the archive: '$K2T_GOT', want '$K2T_WANT'"
  "$TOOLS/check-key2text-v2p9a.sh" "$K2T_V2P9A_FW_DIR" || fail "[4/8] the default Key2Text model in the archive is wrong (see above)"
  check_k2t_dir "[4/8]" "$K2T_V4_FW_DIR"
  [ "$BUNDLE_V5_EXP" = 0 ] || check_k2t_v5_dir "[4/8]" "$K2T_V5_FW_DIR"
  K2T_KNOWN=("$K2T_V2P9A_FW_DIR" "$K2T_V4_FW_DIR")
  [ "$BUNDLE_V5_EXP" = 0 ] || K2T_KNOWN+=("$K2T_V5_FW_DIR")
  check_no_other_model "[4/8]" "$3" "${K2T_KNOWN[@]}"
  local plist minimum
  for plist in "$APP_PLIST" "$EXT_PLIST"; do
    minimum="$(plist_value "$plist" MinimumOSVersion)" || exit 1
    check_model_os "[4/8] $plist:" "$minimum" "${K2T_KNOWN[@]}"
  done
  echo "    [4/8] PASS: the app and the keyboard ask for iOS $minimum, and every bundled model runs on it"
  echo "    [4/8] PASS: the models are exactly: $K2T_WANT; every file matches its pinned SHA-256; no other model in the whole package"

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

  # Check 7: the privacy files and the notices are the files of the commit, byte by byte
  local pair
  for pair in PrivacyInfo.xcprivacy:iOS/App/PrivacyInfo.xcprivacy THIRD_PARTY_NOTICES.md:THIRD_PARTY_NOTICES.md \
      PlugIns/TaipoKeyboard.appex/PrivacyInfo.xcprivacy:iOS/Keyboard/PrivacyInfo.xcprivacy; do
    [ -f "$APP_PATH/${pair%%:*}" ] || fail "[7/8] missing Taipo.app/${pair%%:*}"
    cmp -s "$APP_PATH/${pair%%:*}" "$SOURCE/${pair#*:}" || fail "[7/8] Taipo.app/${pair%%:*} is not ${pair#*:} of the commit"
  done
  plutil -lint "$APP_PATH/PrivacyInfo.xcprivacy" "$EXT_PATH/PrivacyInfo.xcprivacy" >/dev/null || fail "[7/8] a PrivacyInfo.xcprivacy is not a valid plist"
  echo "    [7/8] PASS: PrivacyInfo.xcprivacy (app + appex) and THIRD_PARTY_NOTICES.md are the files of the commit"

  # Check 8: codesign --verify passes cleanly
  codesign --verify --deep --strict --verbose=2 "$APP_PATH" || fail "[8/8] the signature of Taipo.app is not valid"
  codesign --verify --strict --verbose=2 "$EXT_PATH" || fail "[8/8] the signature of TaipoKeyboard.appex is not valid"
  echo "    [8/8] PASS: codesign --verify --deep --strict succeeded for Taipo.app and TaipoKeyboard.appex"
}

ipa_sha() { shasum -a 256 "$1" | cut -d' ' -f1; }

same_ipa() {  # same_ipa WHEN
  [ "$(ipa_sha "$EXPORT_PATH/Taipo.ipa")" = "$IPA_SHA" ] || fail "the .ipa changed $1: $EXPORT_PATH/Taipo.ipa"
  echo "    PASS: the .ipa is still the exported one ($IPA_SHA)"
}

verify_ipa() {
  local folder="$WORK_DIR/ipa" mark
  unzip -q "$EXPORT_PATH/Taipo.ipa" -d "$folder" || fail "cannot unpack $EXPORT_PATH/Taipo.ipa"
  [ "$(ls -A "$folder/Payload")" = Taipo.app ] || fail "the .ipa has more than Taipo.app in Payload"
  verify_app ".ipa" "$folder/Payload/Taipo.app" "$folder"
  mark="$(plist_value "$folder/Payload/Taipo.app/Info.plist" TFInternalTestingOnly)" || exit 1
  case "$AUDIENCE $mark" in
    'internal true') echo "    PASS: the .ipa is for internal testing only" ;;
    'app-store <missing>'|'app-store false') echo "    PASS: the .ipa is not limited to internal testing: it can be submitted to the App Store" ;;
    internal\ *) fail "the .ipa is not marked for internal testing only (TFInternalTestingOnly is '$mark')" ;;
    *) fail "the .ipa cannot go to the App Store (TFInternalTestingOnly is '$mark')" ;;
  esac
  rm -rf "$folder"
}

# ---- Steps with the key, the network or a build ----

# The key is in the Keychain, and only asc_key.py reads it, once for each step below. No step waits for a build or a
# backup. bash runs a trap only after a command in the foreground has ended, so these steps run in the background.
with_key() {
  local status=0
  if [ "$MODE" = dry-run ]; then run "$@"; return; fi
  "$@" & CHILD=$!
  wait "$CHILD" || status=$?
  CHILD=""
  return "$status"
}

asc_check() {  # asc_check [--report | --free-at FILE | --own-export FILE | --after ...]
  with_key python3 "$TOOLS/check-testflight-build.py" \
    --version "$MARKETING_VERSION" --build "$BUILD_NUMBER" --group "$GROUP" --testers "$TESTERS" "$@"
}

# Runs one tool that needs a key file. The tool works in the temporary folder, so that its own logs go there too. Only
# a clean copy of the output stays. In COMMAND, @KEY_FILE@, @KEY_ID@ and @ISSUER_ID@ stand for the real values.
run_private() {  # run_private LOG LIMIT [--same FILE SHA256] -- COMMAND...
  local log="$1" limit="$2"
  shift 2
  if [ "$MODE" = dry-run ]; then
    while [ "$1" != -- ]; do shift; done
    shift
    run "$@"
    return
  fi
  with_key python3 "$TOOLS/asc_key.py" run --folder "$WORK_DIR" --log "$log" --limit "$limit" "$@"
}

# One heavy build at a time on this Mac. Inside a queued job, a second `run` would wait for its own parent forever.
through_queue() {
  local pid=$$ holder
  if [ "$MODE" != dry-run ]; then
    holder="$(mac-build-queue status | awk -F'\t' '$1 == "running" {sub(/^pid=/, "", $2); print $2; exit}')"
    while [ -n "$holder" ] && [ "${pid:-0}" -gt 1 ]; do
      if [ "$pid" = "$holder" ]; then "$@"; return; fi
      pid="$(ps -o ppid= -p "$pid" | tr -d ' ')"
    done
  fi
  run mac-build-queue run -- "$@"
}

head_moves() { git -C "$ROOT" reflog show HEAD | wc -l; }  # every checkout, commit or reset adds a line

make_archive() {
  local moves rust=() generated="$ROOT/Packages/TaipoCoreFFI/Sources/TaipoRustCore/Generated"
  moves="$(head_moves)"
  ARCHIVE_PATH="${ARCHIVE_PATH:-$OUT_DIR/Taipo-$BUILD_NUMBER-$(date -u +%Y%m%dT%H%M%SZ).xcarchive}"
  [ ! -e "$ARCHIVE_PATH" ] || fail "archive path already exists: $ARCHIVE_PATH (pass a new --archive-path)"
  run mkdir -p "$OUT_DIR"
  if [ "$MODE" != archive-only ]; then
    rust=("$TOOLS/with-rust-of-commit.sh" "$SOURCE" "$ROOT")
    # xcodegen lists the files that are there. The queued job writes the real bindings into this one before the build.
    if [ "$MODE" = upload ] && [ ! -e "$generated/taipo_core_ffi.swift" ]; then
      mkdir -p "$generated"
      : > "$generated/taipo_core_ffi.swift"
    fi
  fi
  run xcodegen generate --spec "$IOS_DIR/project.yml" --project "$IOS_DIR"
  [ "$MODE" != upload ] || check_commit  # xcodegen writes files
  through_queue ${rust[@]+"${rust[@]}"} xcodebuild archive \
    -project "$IOS_DIR/TaipoiOS.xcodeproj" \
    -scheme Taipo \
    -configuration Release \
    -destination 'generic/platform=iOS' \
    -archivePath "$ARCHIVE_PATH" \
    CURRENT_PROJECT_VERSION="$BUILD_NUMBER" \
    TAIPO_GIT_COMMIT="${COMMIT:0:12}" \
    TAIPO_BUNDLE_V5_EXP="$BUNDLE_V5_EXP" \
    -quiet
  [ "$(head_moves)" = "$moves" ] || fail "HEAD moved during the build; the archive can hold files of another commit"
}

backup_archive() { run nice -n 10 "$BACKUP" "$ARCHIVE_PATH"; }
check_after() {
  local status=0
  asc_check --after --notes "$SOURCE/$NOTES" --wait 2400 --audience "$AUDIENCE" || status=$?
  if [ "$status" = 3 ]; then
    result not-uploaded
    STAGE=before
    fail "Apple says that this upload failed, so nobody can get it. The attempt record has 'not-uploaded': after you know why, the commit may be uploaded again with a new build number"
  fi
  return "$status"
}

# ---- Main ----

if [ "$MODE" = check-asc ]; then
  check_settings
  check_build_number
  step "Questions to App Store Connect. Nothing is changed"
  asc_check --report
  DONE=1
  exit 0
fi

if [ "$MODE" = finish ]; then
  check_settings
  [ -f "$RECORD" ] || fail "no upload attempt for $MARKETING_VERSION ($BUILD_NUMBER) at $RECORD"
  [ "$(field "$RECORD" result)" != not-uploaded ] || fail "nothing to finish: $RECORD says that this build is not on TestFlight"
  STAGE=attempted
  case "$(field "$RECORD" result)" in uploaded|done) STAGE=uploaded ;; esac
  step "[1/3] Check that the archive is the one of the attempt record"
  COMMIT="$(field "$RECORD" commit)" ARCHIVE_PATH="$(field "$RECORD" archive)"
  [[ "$COMMIT" =~ ^[0-9a-f]{40}$ ]] || fail "no full commit in $RECORD"
  AUDIENCE="$(field "$RECORD" audience)"
  AUDIENCE="${AUDIENCE:-internal}"  # a record from before --app-store has no such line
  case "$AUDIENCE" in internal|app-store) ;; *) fail "unknown audience '$AUDIENCE' in $RECORD" ;; esac
  [ "$(field "$RECORD" version) $(field "$RECORD" build)" = "$MARKETING_VERSION $BUILD_NUMBER" ] || fail "$RECORD is about another version or build number"
  claim_commit
  same_archive || exit 1
  check_archive_info
  check_identity "[archive]" "$ARCHIVE_PATH/Products/Applications/Taipo.app"
  echo "    PASS: commit $COMMIT, version $MARKETING_VERSION ($BUILD_NUMBER) and the SHA-256 are those of $RECORD"
  drop_packaging_log
  work_folder
  sweep_leftovers
  pin_source  # the notes; the scripts stay those of this worktree, so that a repaired one can finish
  check_notes
  step "[2/3] Check who can get the build, and save the test notes"
  check_after
  STAGE=uploaded
  result uploaded
  step "[3/3] Back up the archive"
  backup_archive
  result "done"
  DONE=1
  exit 0
fi

if [ "$MODE" = archive-only ]; then
  check_tools
  COMMIT="$(git -C "$ROOT" rev-parse HEAD)"
  [ -z "$V5_EXP_DIR" ] || stage_v5
  check_assets
  check_project_os
  make_archive
  verify_archive
  echo "==> Archive ready: $ARCHIVE_PATH (nothing was uploaded)"
  DONE=1
  exit 0
fi

step "[1/10] Local checks"
work_folder
[ "$MODE" = dry-run ] || sweep_leftovers
check check_settings
check check_build_number
check check_commit
check pin_source
[ "$MODE" = dry-run ] || claim_commit
SOURCE="$WORK_DIR/source" TOOLS="$WORK_DIR/source/scripts/ios"
check check_no_attempt
check check_tools
check check_export_options
check check_notes
check check_backup_names
check check_assets
check check_project_os

step "[2/10] App Store Connect: the build number is free, and only '$GROUP' with $TESTERS testers gets new builds, by itself"
asc_check

step "[3/10] Backup: the token works and the repository is private"
run "$BACKUP" --check-settings || fail "the archive backup is not ready (see above)"

step "[4/10] Archive through mac-build-queue"
make_archive

step "[5/10] Check the archive"
if [ "$MODE" = dry-run ]; then
  echo "    would check: HEAD and the worktree again, bundle IDs, version, commit, icon, models (only v2p9a-30k and v4.2), privacy files, notices, signature"
else
  check_commit
  verify_archive
fi

step "[6/10] Export a signed .ipa (nothing is uploaded)"
if [ "$MODE" = dry-run ]; then EXPORT_PATH="$OUT_DIR/export-$BUILD_NUMBER"; else EXPORT_PATH="$(mktemp -d "$OUT_DIR/export-$BUILD_NUMBER.XXXXXX")"; fi
# Xcode writes into the temporary folder, and only the .ipa leaves it: Packaging.log can hold a token.
if [ "$MODE" != dry-run ]; then
  PACKAGING_LOG="$ARCHIVE_PATH/Packaging.log"  # on_exit deletes it, however this run ends
  printf '%s' "$PACKAGING_LOG" > "$WORK_DIR/packaging-log"  # and after a forced stop, the next run does
fi
# xcodebuild -exportArchive makes an empty upload with this number on App Store Connect, also with destination=export.
# So right before it the number must still be free, and free-at keeps the time of Apple's answer.
asc_check --free-at "$WORK_DIR/free-at"
run_private "$EXPORT_PATH/export.log" "$EXPORT_LIMIT" -- xcodebuild -exportArchive \
  -archivePath "$ARCHIVE_PATH" \
  -exportPath "$WORK_DIR/export" \
  -exportOptionsPlist "$SOURCE/$(export_options)" \
  -authenticationKeyPath @KEY_FILE@ \
  -authenticationKeyID @KEY_ID@ \
  -authenticationKeyIssuerID @ISSUER_ID@ \
  -allowProvisioningUpdates || fail "the export failed; nothing was uploaded"
if [ "$MODE" = dry-run ]; then
  echo "    would record the SHA-256 of the .ipa at once, and compare it after the checks and right before the upload"
  echo "    would check: the same as step 5 for the .ipa, and who may get it ($AUDIENCE)"
else
  [ -f "$WORK_DIR/export/Taipo.ipa" ] || fail "the export wrote no Taipo.ipa"
  IPA_SHA="$(ipa_sha "$WORK_DIR/export/Taipo.ipa")"
  mv "$WORK_DIR/export/Taipo.ipa" "$EXPORT_PATH/Taipo.ipa"
  rm -rf "$WORK_DIR/export"
  drop_packaging_log
  verify_ipa
  same_ipa "during the checks"
fi

step "[7/10] App Store Connect again: the number has exactly the empty upload of our export, and the group did not change"
asc_check --own-export "$WORK_DIR/free-at"

step "[8/10] Upload once with iTMSTransporter"
if [ "$MODE" = dry-run ]; then
  echo "    would write the attempt record first: $RECORD"
else
  check_no_attempt
  check_archive_info
  ARCHIVE_SHA="$(archive_digest)" || fail "cannot read the archive"
  mkdir -p "$ATTEMPTS"
  # What is sent is a copy that only this run knows. asc_key.py compares it once more when the key is there.
  cp "$EXPORT_PATH/Taipo.ipa" "$WORK_DIR/Taipo.ipa"
  chmod 400 "$WORK_DIR/Taipo.ipa"
  [ "$(ipa_sha "$WORK_DIR/Taipo.ipa")" = "$IPA_SHA" ] || fail "the .ipa changed before the upload: $EXPORT_PATH/Taipo.ipa"
  (set -o noclobber; printf 'time=%s\nversion=%s\nbuild=%s\naudience=%s\ncommit=%s\nipa_sha256=%s\narchive_sha256=%s\narchive=%s\nresult=unknown\n' \
    "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$MARKETING_VERSION" "$BUILD_NUMBER" "$AUDIENCE" "$COMMIT" "$IPA_SHA" "$ARCHIVE_SHA" "$ARCHIVE_PATH" > "$RECORD") 2>/dev/null ||
    fail "cannot create $RECORD; another run may be uploading this build"
  STAGE=attempted
fi
UPLOAD=0
run_private "$EXPORT_PATH/upload.log" "$UPLOAD_LIMIT" --same "$WORK_DIR/Taipo.ipa" "${IPA_SHA:-}" -- \
  "$TRANSPORTER" -m upload -assetFile "$WORK_DIR/Taipo.ipa" \
  -apiKey @KEY_ID@ -apiIssuer @ISSUER_ID@ -v informational || UPLOAD=$?
if [ "$UPLOAD" = 75 ]; then  # asc_key.py: no key, or another file. iTMSTransporter was never started
  result not-uploaded
  STAGE=before
  fail "iTMSTransporter was not started; nothing was uploaded. Use a new build number for the next try"
fi
[ "$UPLOAD" = 0 ] || fail "iTMSTransporter did not end well (status $UPLOAD)"
if [ "$MODE" != dry-run ]; then
  grep -q 'uploaded successfully' "$EXPORT_PATH/upload.log" || fail "iTMSTransporter did not say that the upload was successful"
  STAGE=uploaded
  result uploaded
  drop_packaging_log
fi

step "[9/10] Back up the archive"
FOLLOW_UP=0
if [ "$MODE" != dry-run ] && ! same_archive; then FOLLOW_UP=1; else backup_archive || FOLLOW_UP=1; fi

step "[10/10] App Store Connect: wait for Apple, check that only '$GROUP' has the build, save the test notes"
check_after || FOLLOW_UP=1
[ "$FOLLOW_UP" = 0 ] || exit 1

if [ "$MODE" = dry-run ]; then
  printf '\n==> Dry run complete. Nothing was built, uploaded or deleted. Problems in the local checks: %s\n' "$PROBLEMS"
  [ "$PROBLEMS" = 0 ] || exit 1
else
  result "done"
  printf '\n==> Build %s (%s) is in TestFlight for %s only.\n' "$MARKETING_VERSION" "$BUILD_NUMBER" "$GROUP"
  [ "$AUDIENCE" = internal ] || echo "    It can be submitted to the App Store. No version was made, and nothing was submitted."
fi
DONE=1
