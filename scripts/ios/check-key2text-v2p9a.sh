#!/bin/bash
# Spec 054 Behavior 19: stops unless DIR holds exactly the iOS files of Key2Text v2p9a-30k, the default iPhone model.
#
#   scripts/ios/check-key2text-v2p9a.sh DIR
#
# prepare-assets.sh, every build of TaipoKey2TextCoreML and upload-testflight.sh run it. "error:" lines show in Xcode.
set -euo pipefail

DIR="${1:?usage: $0 DIR}"
MANIFEST="$(cd "$(dirname "$0")" && pwd)/default-key2text.sha256"
BAD=0
problem() { echo "error: Key2Text v2p9a-30k, the default iPhone model: $*" >&2; BAD=1; }

if [ ! -d "$DIR" ]; then
  problem "missing folder $DIR"
else
  while read -r sha name; do
    if [ ! -f "$DIR/$name" ]; then
      problem "missing $DIR/$name"
    elif [ "$(shasum -a 256 "$DIR/$name" | cut -d' ' -f1)" != "$sha" ]; then
      problem "sha256 mismatch for $DIR/$name"
    fi
  done < "$MANIFEST"
  while IFS= read -r file; do
    cut -c67- "$MANIFEST" | grep -qxF -- "${file#"$DIR"/}" || problem "unexpected file $file"
  done < <(find "$DIR" -type f)
fi
if [ "$BAD" != 0 ]; then
  echo "error: stage it with: scripts/ios/prepare-assets.sh --key2text-v2p9a-dir DIR" >&2
  exit 1
fi
