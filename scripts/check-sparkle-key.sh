#!/usr/bin/env bash
# Spec 050 Behavior 14 (MB30): the SUPublicEDKey in Packaging/Settings-Info.plist belongs to the
# Sparkle private key in this Mac's login Keychain (account taipo-sparkle). Signs a throwaway payload
# with Sparkle's sign_update and verifies it with the plist key alone (scripts/verify-ed25519.swift).
# Prints the public key only; the private key never leaves the Keychain.
#   scripts/check-sparkle-key.sh    (run locally and by scripts/release-macos-dmg.sh; needs Keychain access)
set -euo pipefail
cd "$(dirname "$0")/.."
ACCOUNT="${SPARKLE_ACCOUNT:-taipo-sparkle}"
SPARKLE_BIN="${SPARKLE_BIN:-$(dirname "$(find .build -path '*/artifacts/sparkle/Sparkle/bin/sign_update' -print -quit 2>/dev/null)")}"
[[ -x "$SPARKLE_BIN/sign_update" && -x "$SPARKLE_BIN/generate_keys" ]] \
  || { echo "Sparkle tools not found; run 'swift package resolve' first (or set SPARKLE_BIN)" >&2; exit 1; }
plist_key="$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' Packaging/Settings-Info.plist)"
keychain_key="$("$SPARKLE_BIN/generate_keys" --account "$ACCOUNT" -p)"
[[ "$plist_key" == "$keychain_key" ]] \
  || { echo "SUPublicEDKey ($plist_key) is not the Keychain key for account $ACCOUNT ($keychain_key)" >&2; exit 1; }
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
head -c 4096 /dev/urandom > "$tmp/payload.bin"
signature="$("$SPARKLE_BIN/sign_update" --account "$ACCOUNT" -p "$tmp/payload.bin")"
swift scripts/verify-ed25519.swift "$plist_key" "$tmp/payload.bin" "$signature"
echo "sparkle key ok: account $ACCOUNT, SUPublicEDKey $plist_key"
