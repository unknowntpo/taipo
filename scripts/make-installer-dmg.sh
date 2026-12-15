#!/usr/bin/env bash
# Item #188: the drag-to-install DMG window. Taipo.app on the left, a centred arrow, and an
# Applications link on the right, in a fixed 600 x 400 icon view without toolbar, sidebar or status bar, and a one-line install hint below.
#   scripts/make-installer-dmg.sh <Taipo.app> <volume-name> <out.dmg>
# Headless: dmgbuild (pinned, run with uvx) writes .DS_Store with the image attached --nobrowse,
# so no Finder window opens. The background comes from scripts/make-dmg-background.swift (@1x + @2x).
# dmgbuild writes an uncompressed UDRO image; hdiutil converts it to UDZO zlib level 9 (dmgbuild 2.0
# ignores compression_level and its default compression made the DMG about 82 MiB). The conversion
# copies the HFS+ volume block for block, so .DS_Store and the layout stay intact.
# Signing, notarization and the Sparkle appcast stay in scripts/release-macos-dmg.sh.
set -euo pipefail
APP="${1:?usage: make-installer-dmg.sh <Taipo.app> <volume-name> <out.dmg>}"
VOLNAME="${2:?volume name}"
OUT="${3:?out.dmg}"
DMGBUILD_VERSION=2.0.0
repo="$(cd "$(dirname "$0")/.." && pwd)"
[[ -d "$APP" && "$(basename "$APP")" == Taipo.app ]] || { echo "not a Taipo.app: $APP" >&2; exit 1; }
command -v uvx >/dev/null || { echo "uvx not found (brew install uv)" >&2; exit 1; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

swift "$repo/scripts/make-dmg-background.swift" "$WORK/bg"
uvx --quiet --from "dmgbuild==$DMGBUILD_VERSION" dmgbuild \
  -s "$repo/Packaging/dmg/settings.py" \
  -D app="$APP" -D background="$WORK/bg/background.png" \
  "$VOLNAME" "$WORK/raw.dmg"
hdiutil convert "$WORK/raw.dmg" -format UDZO -imagekey zlib-level=9 -ov -quiet -o "$WORK/Taipo.dmg"
mv -f "$WORK/Taipo.dmg" "$OUT"
