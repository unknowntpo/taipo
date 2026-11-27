#!/usr/bin/env bash
# Spec 033 C10: stop the install when a helper is missing, unsigned, or signed with hardened
# runtime (TaipoVoiceHelper loads unsigned sherpa-onnx dylibs, which hardened runtime blocks).
# Spec 034 Behavior 15: the same check for TaipoQwenHelper (Spec 033 Behavior 13).
# codesign output is stored before matching: `codesign | grep -q` under pipefail can SIGPIPE
# codesign and let a hardened helper pass.
set -euo pipefail
helper="${1:?usage: check-helper-signature.sh <path to TaipoVoiceHelper or TaipoQwenHelper>}"
name=$(basename "$helper")
[[ -f "$helper" ]] || { echo "$name missing: $helper" >&2; exit 1; }
info=$(codesign -d --verbose=2 "$helper" 2>&1) || { echo "$name is not signed" >&2; exit 1; }
flags=$(printf '%s\n' "$info" | sed -n 's/^CodeDirectory .*\(flags=[^ ]*\).*/\1/p')
[[ -n "$flags" ]] || { echo "$name signature has no flags line" >&2; exit 1; }
if [[ "$flags" == *runtime* ]]; then
  echo "$name must not use hardened runtime" >&2; exit 1
fi
