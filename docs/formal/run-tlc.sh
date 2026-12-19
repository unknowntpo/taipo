#!/usr/bin/env bash
# Spec 053 MF15: model-check IOSKeyboardLifecycle.tla one property at a time.
#
#   docs/formal/run-tlc.sh Current            # origin/main model: expect counterexamples
#   docs/formal/run-tlc.sh Fixed              # MF15 model: expect 0 violations
#   docs/formal/run-tlc.sh Fixed Inv_NoStalePoolEntries
#   FIXES='{"deinitCleanup", "activityGuard"}' docs/formal/run-tlc.sh Fixed   # mutation: 6751841
#
# Expected: Current and every mutation FAIL some checks; Fixed FAILs only
# Inv_StrictLiveModelObjects and Liveness_IdleModelUnloadsLiteral (both by design), so the
# script exits 1 for every variant. Read the PASS/FAIL lines, not the exit code.
#
# Needs Java 11+ and tla2tools.jar (tlaplus/tlaplus v1.8.0, SHA-256
# 23fd7a13617b05a86f2ed3de0d86776968fa1f4096bbff2f5db98190728d091d).
# The jar is never committed: set TLA2TOOLS or put it in ~/.cache/taipo-tla/.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
variant="${1:?usage: run-tlc.sh Current|Fixed [PROPERTY...]}"
shift
jar="${TLA2TOOLS:-$HOME/.cache/taipo-tla/tla2tools.jar}"
java="${JAVA:-java}"
expected_sha="23fd7a13617b05a86f2ed3de0d86776968fa1f4096bbff2f5db98190728d091d"
actual_sha="$(shasum -a 256 "$jar" | cut -d' ' -f1)"
[[ "$actual_sha" == "$expected_sha" ]] || { echo "tla2tools.jar SHA-256 mismatch: $actual_sha" >&2; exit 2; }

base="$here/IOSKeyboardLifecycle_${variant}.cfg"
[[ -f "$base" ]] || { echo "no $base" >&2; exit 2; }
work="$(mktemp -d "${TMPDIR:-/tmp}/taipo-tla.XXXXXX")"
trap 'rm -rf "$work"' EXIT
cp "$here/IOSKeyboardLifecycle.tla" "$work/"

invariants=(TypeOK Inv_BoundedLiveModels Inv_BoundedLiveModelObjects Inv_PoolConsistent
            Inv_NoBlankVisibleKeyboard Inv_NoEvictionCascade Inv_AttachedTimerOff Inv_TimerNeverStale Inv_NoStalePoolEntries)
strict=(Inv_StrictLiveModelObjects)
properties=(Liveness_IdleModelUnloads Liveness_PoolEmptyUnloads Liveness_IdleModelUnloadsLiteral)
selected=("$@")
[[ ${#selected[@]} -gt 0 ]] || selected=("${invariants[@]}" "${strict[@]}" "${properties[@]}")

# The constants block of the variant's .cfg, without its INVARIANTS/PROPERTIES.
constants="$(sed -n '/^CONSTANTS/,/^SPECIFICATION/p' "$base" | sed '$d')"
if [[ -n "${FIXES:-}" ]]; then
  constants="$(printf '%s\n' "$constants" | sed "s/^    Fixes = .*/    Fixes = ${FIXES}/")"
  variant="$variant[Fixes=${FIXES}]"
fi

status=0
for name in "${selected[@]}"; do
  kind=INVARIANT
  [[ "$name" == Liveness_* ]] && kind=PROPERTY
  cfg="$work/$name.cfg"
  printf '%s\nSPECIFICATION Spec\n%s %s\n' "$constants" "$kind" "$name" > "$cfg"
  out="$work/$name.out"
  (cd "$work" && "$java" -XX:+UseParallelGC -Xmx2g -cp "$jar" tlc2.TLC -workers auto \
      -metadir "$work/meta-$name" -config "$cfg" IOSKeyboardLifecycle.tla > "$out" 2>&1) || true
  stats="$(grep -E '^[0-9,]+ states generated, [0-9,]+ distinct states found' "$out" | tail -1 || true)"
  depth="$(grep -E 'The depth of the complete state graph search is' "$out" | grep -oE '[0-9]+' | tail -1 || true)"
  if grep -q "Model checking completed. No error has been found." "$out"; then
    echo "PASS  $variant $name  [$stats; diameter $depth]"
  else
    status=1
    states="$(grep -cE '^State [0-9]+:' "$out" || true)"
    echo "FAIL  $variant $name  (counterexample: $states states)"
    grep -E '^Error:|^State [0-9]+: <|Back to state' "$out" | sed 's/ line [0-9].*//; s/^/      /'
  fi
  [[ -n "${KEEP_TLC_OUTPUT:-}" ]] && cp "$out" "${KEEP_TLC_OUTPUT}/${variant}-${name}.out"
done
exit $status
