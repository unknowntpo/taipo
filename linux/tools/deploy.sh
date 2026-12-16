#!/bin/sh
# Copy the linux/ module to a Linux host for a source install (no sudo):
#   linux/tools/deploy.sh <ssh-host> [remote-dir]      (default remote-dir: taipo-linux, i.e. ~/taipo-linux)
# Never deletes on the remote side, so models/, lib/, libexec/, .venv/ and logs/ there stay as they are.
# Build outputs (rust/target, fcitx5/build) are not copied: build them on the host (packaging/build-native.sh). Also copies
# the public Zhuyin table (Sources/TaipoCore/Resources/zh.tsv) to <remote-dir>/data/zh.tsv and
# LICENSE + THIRD_PARTY_NOTICES.md to <remote-dir>/doc/ (build-deb.sh ships them).
set -eu
HOST=${1:?usage: deploy.sh <ssh-host> [remote-dir]}
DIR=${2:-taipo-linux}
HERE=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
REPO=$(CDPATH= cd -- "$HERE/.." && pwd)
rsync -a --exclude __pycache__ --exclude .pytest_cache --exclude dist/ --exclude models/ --exclude .venv/ \
  --exclude rust/target/ --exclude fcitx5/build/ --exclude fcitx5/cbuild/ --exclude '*.tpk' \
  "$HERE/" "$HOST:$DIR/"
rsync -a "$REPO/Sources/TaipoCore/Resources/zh.tsv" "$HOST:$DIR/data/zh.tsv"
ssh "$HOST" "mkdir -p '$DIR/doc'"
rsync -a "$REPO/LICENSE" "$REPO/THIRD_PARTY_NOTICES.md" "$HOST:$DIR/doc/"
echo "deployed to $HOST:$DIR"
