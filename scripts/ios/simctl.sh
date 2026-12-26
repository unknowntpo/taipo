# Source this file. `simctl ARGS` is `xcrun simctl ARGS` with a time limit (Spec 062 HX9-HX11).
# On 2026-12-23 one `simctl launch` that never answered held the build queue for 45 minutes.
# A call over its limit is ended and returns 124. No caller may hide that: use `simctl_try` where a normal failure is
# fine, and give the result of `$(...)` that may fail to `stop_if_late`.

case "${TAIPO_SIMCTL_LIMIT:-1}" in
  0* | *[!0-9]*) echo "TAIPO_SIMCTL_LIMIT must be whole seconds above 0, not \"$TAIPO_SIMCTL_LIMIT\"" >&2; exit 2 ;;
esac

simctl() {
  local code=0 limit=90
  # Measured 2026-12-23 at load 280-310: everything `drive.sh setup` does after the build took at most 229 s.
  case "$1" in boot | bootstatus | install) limit=240 ;; esac
  limit="${TAIPO_SIMCTL_LIMIT:-$limit}"
  # macOS has no `timeout`. The alarm stays set through exec and ends the call with SIGALRM (128 + 14).
  perl -e '$SIG{ALRM} = "DEFAULT"; alarm shift; exec @ARGV or die "$ARGV[0]: $!\n"' "$limit" xcrun simctl "$@" || code=$?
  if [ "$code" = 142 ]; then echo "simctl $* did not finish in $limit s; ended it" >&2; code=124; fi
  return "$code"
}

stop_if_late() { [ "$1" != 124 ] || exit 124; }

# For a call that may fail: returns its code without its error text, but a call over its limit ends the script.
simctl_try() {
  local code=0 err
  { err="$(simctl "$@" 2>&1 >&3)" || code=$?; } 3>&1
  [ "$code" != 124 ] || echo "$err" >&2
  stop_if_late "$code"
  return "$code"
}

# Prints the identifier of the simulator with this name, or nothing. Two with one name: stops, so that it is never a guess.
simulator() {
  local json
  json="$(simctl list devices -j)" || return
  python3 -c '
import json, sys
found = [d["udid"] for ds in json.load(sys.stdin)["devices"].values() for d in ds if d["name"] == sys.argv[1] and d.get("isAvailable")]
if len(found) > 1: sys.exit("more than one simulator is named " + sys.argv[1] + ": " + " ".join(found))
print(*found)' "$1" <<<"$json"
}

# Creates a simulator with this name and prints its identifier.
new_simulator() {
  local json runtime
  json="$(simctl list runtimes -j)" || return
  runtime="$(python3 -c '
import json, sys
print([r["identifier"] for r in json.load(sys.stdin)["runtimes"] if r["isAvailable"] and r["platform"] == "iOS"][-1])' <<<"$json")" || return
  simctl create "$1" "iPhone 17 Pro" "$runtime"
}
