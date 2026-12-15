#!/usr/bin/env bash
# Item #188: checks the installer window of a built DMG without opening Finder.
#   scripts/check-installer-dmg.sh <Taipo.dmg>
# Attaches read-only with -nobrowse and checks: Taipo.app (its signature, when signed), an Applications symlink to /Applications,
# the Retina background, and the .DS_Store layout (icon view, 112 pt icons, toolbar and sidebar
# hidden, Taipo.app left of Applications on one row, background picture set). Detaches afterwards.
set -euo pipefail
DMG="${1:?usage: check-installer-dmg.sh <Taipo.dmg>}"
DMGBUILD_VERSION=2.0.0
MNT="$(mktemp -d)"
trap 'hdiutil detach "$MNT" -quiet 2>/dev/null || hdiutil detach "$MNT" -force -quiet 2>/dev/null || true; rmdir "$MNT" 2>/dev/null || true' EXIT
hdiutil attach -nobrowse -readonly -noautoopen -mountpoint "$MNT" "$DMG" -quiet

[[ -d "$MNT/Taipo.app" ]] || { echo "DMG lacks Taipo.app" >&2; exit 1; }
# The copy into the image keeps the signature (dmgbuild copies with ditto).
if codesign -dv "$MNT/Taipo.app" >/dev/null 2>&1; then
  codesign --verify --deep --strict "$MNT/Taipo.app" || { echo "Taipo.app signature broken in the DMG" >&2; exit 1; }
fi
[[ -L "$MNT/Applications" && "$(readlink "$MNT/Applications")" == /Applications ]] \
  || { echo "DMG lacks the Applications -> /Applications symlink" >&2; exit 1; }
[[ -s "$MNT/.background.tiff" ]] || { echo "DMG lacks .background.tiff" >&2; exit 1; }
bg_info="$(tiffutil -info "$MNT/.background.tiff" 2>/dev/null)"
[[ "$bg_info" == *"Image Width: 600 Image Length: 400"* && "$bg_info" == *"Image Width: 1200 Image Length: 800"* ]] \
  || { echo "background.tiff lacks the 600 x 400 @1x + 1200 x 800 @2x representations" >&2; exit 1; }

uvx --quiet --from "dmgbuild==$DMGBUILD_VERSION" python - "$MNT/.DS_Store" <<'PY'
import plistlib, sys
from ds_store import DSStore
loc, bwsp, icvp = {}, None, None
with DSStore.open(sys.argv[1], "r") as d:
    for e in d:
        if e.code == b"Iloc":
            loc[e.filename] = e.value
        elif e.filename == "." and e.code == b"bwsp":
            bwsp = e.value
        elif e.filename == "." and e.code == b"icvp":
            icvp = e.value
def need(ok, msg):
    if not ok:
        sys.exit(f"installer layout: {msg}")
need("Taipo.app" in loc and "Applications" in loc, f"icon positions missing: {loc}")
(ax, ay), (bx, by) = loc["Taipo.app"], loc["Applications"]
need(ax < bx and ay == by, f"Taipo.app {loc['Taipo.app']} must be left of Applications {loc['Applications']}")
need(bwsp and not bwsp.get("ShowToolbar") and not bwsp.get("ShowSidebar") and not bwsp.get("ShowStatusBar"),
     f"window chrome: {bwsp}")
need(icvp and int(icvp.get("iconSize", 0)) == 112, f"icon size: {icvp and icvp.get('iconSize')}")
need(icvp.get("backgroundType") == 2 and icvp.get("backgroundImageAlias"), "background picture not set")
print(f"installer layout ok: Taipo.app {loc['Taipo.app']}, Applications {loc['Applications']}, "
      f"window {bwsp.get('WindowBounds')}, icons {int(icvp['iconSize'])} pt")
PY
