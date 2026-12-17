#!/bin/sh
# Rootless, reproducible .deb for the Fcitx5 addon:
#   linux/packaging/build-fcitx5-deb.sh [out-dir]          (default: linux/dist)
# Contents: /usr/lib/x86_64-linux-gnu/fcitx5/fcitx5-taipo.so (libtaipo_core linked in statically,
# its symbols hidden) and the addon + input method entries under /usr/share/fcitx5. It uses the
# Taipo root /usr/lib/taipo from taipo-ibus (lexicon, Key2Text pack location, taipo-settings,
# voice helper), so it depends on that package of the same version.
# Native binary: TAIPO_NATIVE_DIR=<dir from build-native.sh>, else it is built here.
set -eu
HERE=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
OUT=${1:-$HERE/dist}
VERSION=$(sed -n 's/^__version__ = "\(.*\)"/\1/p' "$HERE/src/taipo_linux/__init__.py")
ARCH=amd64
PKG=fcitx5-taipo
if [ -z "${SOURCE_DATE_EPOCH:-}" ]; then
  if [ "$(git -C "$HERE" rev-parse --show-prefix 2>/dev/null)" = "linux/" ]; then
    SOURCE_DATE_EPOCH=$(git -C "$HERE" log -1 --format=%ct -- .)
  fi
  : "${SOURCE_DATE_EPOCH:=1797292800}"
fi
export SOURCE_DATE_EPOCH
LIC=$(for f in "$HERE/../LICENSE" "$HERE/doc/LICENSE"; do [ -f "$f" ] && { echo "$f"; break; }; done)
[ -n "$LIC" ] || { echo "LICENSE not found" >&2; exit 1; }

STAGE=$(mktemp -d "${TMPDIR:-/tmp}/taipo-fcitx5-deb.XXXXXX")
trap 'rm -rf "$STAGE"' EXIT
NATIVE=${TAIPO_NATIVE_DIR:-}
if [ -z "$NATIVE" ]; then
  NATIVE="$STAGE/native"
  "$HERE/packaging/build-native.sh" "$NATIVE" >/dev/null
fi
R="$STAGE/root"
ADDON=usr/lib/x86_64-linux-gnu/fcitx5
install -d "$R/$ADDON" "$R/usr/share/fcitx5/addon" "$R/usr/share/fcitx5/inputmethod" "$R/usr/share/doc/$PKG" "$R/DEBIAN"
install -m 644 "$NATIVE/fcitx5-taipo.so" "$R/$ADDON/"
install -m 644 "$HERE/fcitx5/taipo-addon.conf" "$R/usr/share/fcitx5/addon/taipo.conf"
install -m 644 "$HERE/fcitx5/taipo.conf" "$R/usr/share/fcitx5/inputmethod/taipo.conf"
{ printf 'Format: https://www.debian.org/doc/packaging-manuals/copyright-format/1.0/\n'
  printf 'Upstream-Name: Taipo\nSource: https://taipo.dev\n\nFiles: *\nLicense: Apache-2.0\n\n'
  printf 'License: Apache-2.0\n'; sed 's/^/ /; s/^ $/ ./' "$LIC"; } > "$R/usr/share/doc/$PKG/copyright"
chmod 644 "$R/usr/share/doc/$PKG/copyright"
SIZE=$(du -sk --apparent-size "$R/usr" | cut -f1)
cat > "$R/DEBIAN/control" <<CTL
Package: $PKG
Version: $VERSION
Architecture: $ARCH
Maintainer: Taipo <hello@taipo.dev>
Installed-Size: $SIZE
Depends: fcitx5 (>= 5.0), libfcitx5core7 (>= 5.0), libfcitx5utils2 (>= 5.0), libc6 (>= 2.35), libstdc++6, taipo-ibus (= $VERSION)
Section: utils
Priority: optional
Homepage: https://taipo.dev
Description: Taipo Dachen Zhuyin + English mixed input method for Fcitx5
 Fcitx5 addon on the same native core as the Taipo IBus engine: offline
 neural sentence conversion in pure Rust (~50 MB RAM), personal dictionary,
 exact single-character homophones. Password and sensitive fields bypass the
 input method. The offline typing model comes with taipo-ibus.
CTL
cat > "$R/DEBIAN/postinst" <<'PI'
#!/bin/sh
set -e
if [ "$1" = configure ]; then
  # Runs as root: never edit a user's Fcitx5 profile here.
  cat <<'MSG'
Taipo for Fcitx5 installed. As your desktop user (no sudo), run once:
  taipo-setup enable --framework fcitx5    # adds Taipo to your Fcitx5 group; then Ctrl+Space
Status: taipo-setup doctor --framework fcitx5
MSG
fi
exit 0
PI
chmod 755 "$R/DEBIAN/postinst"
find "$R" -exec touch -h -d "@$SOURCE_DATE_EPOCH" {} +
mkdir -p "$OUT"
DEB="$OUT/${PKG}_${VERSION}_${ARCH}.deb"
dpkg-deb --root-owner-group -Zxz --build "$R" "$DEB" >/dev/null
echo "$DEB"
sha256sum "$DEB"
