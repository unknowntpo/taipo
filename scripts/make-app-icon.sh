#!/usr/bin/env bash
# Spec 050 Behavior 6: AppIcon.icns for the Taipo desktop app, from the iOS 1024 pt app icon placed in
# a macOS rounded square with transparent margins (scripts/make-mac-icon.swift).
#   scripts/make-app-icon.sh <out.icns>
set -euo pipefail
out="${1:?usage: make-app-icon.sh <out.icns>}"
repo="$(cd "$(dirname "$0")/.." && pwd)"
art="$repo/iOS/App/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png"
set_dir="$(mktemp -d)/AppIcon.iconset"
trap 'rm -rf "$(dirname "$set_dir")"' EXIT
mkdir -p "$set_dir"
src="$(dirname "$set_dir")/base.png"
swift "$repo/scripts/make-mac-icon.swift" "$art" "$src"
for size in 16 32 128 256 512; do
  sips -z "$size" "$size" "$src" --out "$set_dir/icon_${size}x${size}.png" >/dev/null
  double=$((size * 2))
  sips -z "$double" "$double" "$src" --out "$set_dir/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$set_dir" -o "$out"
