#!/bin/bash
# Usage: scripts/ios/prepare-l2c-assets.sh DIR
# Then build Debug for the simulator or Release for a personal device with TAIPO_BUNDLE_L2C=1.
set -euo pipefail

if [ "$#" -ne 1 ] || [ ! -d "$1" ]; then
  echo "usage: $0 L2C_IOS_5FILE_DIR" >&2
  exit 2
fi

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
VENDOR="$ROOT/iOS/Vendor"
SRC="$(cd "$1" && pwd -P)"
ITEMS=(KeyEncoder.mlmodelc SharedDecoderStep.mlmodelc coreml_config.json key_tokenizer.json output_tokenizer.json)
for item in "${ITEMS[@]}"; do
  [ -e "$SRC/$item" ] || { echo "Missing $SRC/$item" >&2; exit 1; }
done

mkdir -p "$VENDOR"
WORK="$(mktemp -d "$VENDOR/.l2c-stage.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
for item in "${ITEMS[@]}"; do
  ditto "$SRC/$item" "$WORK/$item"
done

# The export keeps desktop B4 metadata. The iOS subset contains only the single-step decoder.
# Replace the staged config by writing a new file, even if the source config was a symlink.
python3 - "$WORK" <<'PYTHON'
import json
from pathlib import Path
import sys

directory = Path(sys.argv[1])
config_path = directory / "coreml_config.json"
config = json.loads(config_path.read_text(encoding="utf-8"))
config["has_decoder_b4"] = False
config.pop("decoder_b4_file", None)
normalized = directory / "normalized.json"
normalized.write_text(json.dumps(config, indent=2) + "\n", encoding="utf-8")
normalized.replace(config_path)
PYTHON

rm -rf "$VENDOR/key2text-l2c"
mv "$WORK" "$VENDOR/key2text-l2c"
echo "Staged Key2Text L2C in iOS/Vendor/key2text-l2c"
