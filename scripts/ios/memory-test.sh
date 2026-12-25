#!/usr/bin/env bash
# Runs IOSKey2TextSmokeTests/test0SustainedTypingMemoryStability alone, in a new simulator, and prints its numbers.
# The test compares the memory of its whole process with 80 MiB. After other tests in the same process it measures what
# they left behind, so a full run must skip it (-skip-testing) and run it here.
#
#   scripts/ios/memory-test.sh        (needs iOS/Vendor/, see scripts/ios/prepare-assets.sh)
set -euo pipefail

TEST=TaipoIOSUnitTests/IOSKey2TextSmokeTests/test0SustainedTypingMemoryStability
cd "$(dirname "$0")/../.."
test -d iOS/Vendor || { echo "memory-test.sh: iOS/Vendor/ is missing" >&2; exit 1; }
WORK="$(mktemp -d "${TMPDIR:-/tmp}/taipo-memory-test.XXXXXX")"
UDID=""
trap 'test -z "$UDID" || xcrun simctl delete "$UDID" >/dev/null 2>&1 || true; rm -rf "$WORK"' EXIT

(cd iOS && xcodegen generate --quiet)
xcrun simctl list devices available -j > "$WORK/devices.json"
pick="$(python3 -I scripts/ci_matrix.py ios-simulator "$WORK/devices.json")"
# shellcheck disable=SC2086  # the device type and the runtime are two words
UDID="$(xcrun simctl create "taipo-memory-test-$$" $pick)"
xcrun simctl bootstatus "$UDID" -b > /dev/null
code=0
xcodebuild test -project iOS/TaipoiOS.xcodeproj -scheme Taipo -destination "id=$UDID" -derivedDataPath "$WORK/DerivedData" \
  -parallel-testing-enabled NO "-only-testing:$TEST" > "$WORK/log" 2>&1 || code=$?
grep -E "IOS_MEM_AUDIT|error: |Test Case .*(passed|failed|skipped)" "$WORK/log" || true
# A skipped or missing test is not a pass.
test "$code" = 0 && grep -q "test0SustainedTypingMemoryStability\]' passed" "$WORK/log"
