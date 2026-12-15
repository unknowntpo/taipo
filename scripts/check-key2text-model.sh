#!/usr/bin/env bash
# Checks the Key2Text model folder that a build bundles (docs/process/release-checklist.md).
#   scripts/check-key2text-model.sh DIR
# Fails when a required file is missing, or when coreml_config.json lacks "soft_key_input": true
# (the soft-key model the current release ships; an older model without it must never be bundled),
# or when key_tokenizer.json lacks special_ids.mac (Key2Text v4.2; the IME sends --domain mac).
# Prints the SHA-256 of KeyEncoder.mlmodelc/weights/weight.bin. When EXPECTED_KEY2TEXT_ENCODER_SHA256
# is set, fails unless it matches.
set -euo pipefail

dir="${1:?usage: $0 KEY2TEXT_MODEL_DIR}"
for f in KeyEncoder.mlmodelc SharedDecoderStep.mlmodelc SharedDecoderStepB4.mlmodelc \
         coreml_config.json key_tokenizer.json output_tokenizer.json; do
  [[ -e "$dir/$f" ]] || { echo "Key2Text model file missing: $dir/$f" >&2; exit 1; }
done

python3 - "$dir/coreml_config.json" <<'PY' || exit 1
import json, sys
try:
    config = json.load(open(sys.argv[1], encoding="utf-8"))
except (OSError, ValueError) as error:
    sys.exit(f"Key2Text coreml_config.json is unreadable: {error}")
if config.get("soft_key_input") is not True:
    sys.exit('Key2Text coreml_config.json lacks "soft_key_input": true (an older model); refusing to bundle it')
PY

python3 - "$dir/key_tokenizer.json" <<'PY' || exit 1
import json, sys
try:
    special = json.load(open(sys.argv[1], encoding="utf-8")).get("special_ids", {})
except (OSError, ValueError) as error:
    sys.exit(f"Key2Text key_tokenizer.json is unreadable: {error}")
if not isinstance(special.get("mac"), int):
    sys.exit("Key2Text key_tokenizer.json lacks special_ids.mac (older than v4.2); refusing to bundle it")
PY

weights="$dir/KeyEncoder.mlmodelc/weights/weight.bin"
[[ -f "$weights" ]] || { echo "Key2Text encoder weights missing: $weights" >&2; exit 1; }
sha="$(shasum -a 256 "$weights" | awk '{ print $1 }')"
echo "Key2Text encoder weight.bin SHA-256: $sha"
if [[ -n "${EXPECTED_KEY2TEXT_ENCODER_SHA256:-}" && "$sha" != "$EXPECTED_KEY2TEXT_ENCODER_SHA256" ]]; then
  echo "Key2Text encoder SHA-256 mismatch: expected $EXPECTED_KEY2TEXT_ENCODER_SHA256" >&2
  exit 1
fi
