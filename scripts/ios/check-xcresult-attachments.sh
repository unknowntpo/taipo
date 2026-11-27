#!/bin/bash
# Spec 037 Behavior 10, Owner decision J: a UI-test result bundle must hold no attachments at all
# (screenshots, screen recordings or text). They could show recognized text.
#
#   scripts/ios/check-xcresult-attachments.sh RESULT.xcresult
#
# Exit 0 when the bundle has no attachments; exit 1 (and name the export folder) otherwise.
# The export folder is moved to ~/.Trash when it is clean; it is kept when it is not; do not open it, move it to ~/.Trash.
set -euo pipefail

[ $# -eq 1 ] && [ -d "$1" ] || { echo "usage: $0 RESULT.xcresult" >&2; exit 2; }
out=$(mktemp -d "${TMPDIR:-/tmp}/taipo-xcresult-attachments.XXXXXX")
xcrun xcresulttool export attachments --path "$1" --output-path "$out" >/dev/null
count=$(find "$out" -type f ! -name manifest.json | wc -l | tr -d ' ')
if [ "$count" -ne 0 ]; then
  echo "FAIL: $count attachment(s) in $1; exported to $out (do not open it: the files may hold recognized text; move it to ~/.Trash)" >&2
  exit 1
fi
mv "$out" "$HOME/.Trash/" 2>/dev/null || true
echo "ok: 0 attachments in $1"
