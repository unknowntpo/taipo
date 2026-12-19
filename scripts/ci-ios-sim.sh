#!/bin/sh
# Spec 019 G42: the iOS unit tests on an iOS Simulator for the public ios-sim job, with no model, no signing and
# no secret. iOS/Vendor/ must be absent: the project comes from the CI-only overlay scripts/ci-ios-sim/project.yml
# (SherpaOnnxC link stub, no model folders) with the pinned XcodeGen of scripts/ci-xcodegen.sh. The simulator is a
# fresh device of the type and runtime scripts/ci_matrix.py ios-simulator picks, deleted at exit. The run passes
# only when scripts/ci_matrix.py ios-results accepts the result bundle: xcodebuild exit 0, passed > 0, 0 failed,
# and only the model tests skipped.
set -eu
XCODEGEN_VERSION=2.46.0
root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

test ! -e iOS/Vendor || { echo "ci-ios-sim.sh: iOS/Vendor/ exists; this job runs without models" >&2; exit 1; }
test "$(xcodegen --version)" = "Version: $XCODEGEN_VERSION" \
  || { echo "ci-ios-sim.sh: needs xcodegen $XCODEGEN_VERSION (scripts/ci-xcodegen.sh)" >&2; exit 1; }
work="${RUNNER_TEMP:?}/ios-sim"
rm -rf "$work"
mkdir -p "$work"

# XcodeGen rewrites the Info.plist files under iOS/; the generated content must be what the tree already holds.
tree() { { git diff -- iOS; git ls-files --others --exclude-standard -- iOS; } | shasum -a 256; }
before="$(tree)"
xcodegen generate --quiet --spec scripts/ci-ios-sim/project.yml
test "$(tree)" = "$before" || { echo "ci-ios-sim.sh: xcodegen changed files under iOS/" >&2; exit 1; }

xcrun simctl list devices available -j > "$work/devices.json"
pick="$(python3 -I scripts/ci_matrix.py ios-simulator "$work/devices.json")"
udid="$(xcrun simctl create "taipo-ios-sim-$$" ${pick})"
trap 'xcrun simctl delete "$udid" >/dev/null 2>&1 || true' EXIT
# A new device's first boot can take minutes; boot it before the build so the test phase does not wait on it.
xcrun simctl bootstatus "$udid" -b > /dev/null

# TEST_RUNNER_ variables reach the test host without the prefix: the Qwen3-ASR smoke test then looks in a folder
# that does not exist and skips, instead of loading a host copy of the model (SIMULATOR_HOST_HOME) on a dev Mac.
set +e
TEST_RUNNER_TAIPO_REPOSITORY="${TAIPO_REPOSITORY:-}" TEST_RUNNER_TAIPO_QWEN3_ASR_MODEL_DIR="$work/no-model" xcodebuild test -quiet -project scripts/ci-ios-sim/TaipoiOS.xcodeproj -scheme Taipo -destination "id=$udid" \
  -derivedDataPath "$work/DerivedData" -resultBundlePath "$work/ios-sim.xcresult" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO
code=$?
set -e
xcrun xcresulttool get test-results summary --path "$work/ios-sim.xcresult" > "$work/summary.json"
xcrun xcresulttool get test-results tests --path "$work/ios-sim.xcresult" > "$work/tests.json"
python3 -I scripts/ci_matrix.py ios-results "$work/summary.json" "$work/tests.json" --xcodebuild-exit "$code"
