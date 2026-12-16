#!/bin/sh
# Rootless, reproducible .deb for Taipo on IBus:
#   linux/packaging/build-deb.sh [out-dir]          (default: linux/dist)
# Contents under /usr/lib/taipo: the native IBus engine (libexec/taipo-ibus-engine on
# lib/libtaipo_core.so: no Python, no ONNX Runtime while typing), the Python fallback engine,
# taipo-settings + .desktop + icon, taipo-setup / taipo-uninstall (per-user setup and removal),
# taipo-models, taipo-bootstrap and taipo-voice-helper; plus the IBus component. fcitx5-taipo (build-fcitx5-deb.sh) reuses this root. No model weights: Key2Text goes in
# ~/.local/share/taipo/k2t/ (then `taipo-models k2t pack`), and the opt-in voice model is downloaded
# on demand by taipo-settings or `taipo-models voice download`.
# Native binaries: TAIPO_NATIVE_DIR=<dir from build-native.sh>, else they are built here.
# Reproducible: fixed mtimes (SOURCE_DATE_EPOCH), root:root ownership, no __pycache__, sorted input.
set -eu
HERE=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
OUT=${1:-$HERE/dist}
VERSION=$(sed -n 's/^__version__ = "\(.*\)"/\1/p' "$HERE/src/taipo_linux/__init__.py")
ARCH=amd64
PKG=taipo-ibus
# Inside the Taipo repo: time of the last commit that touched linux/; elsewhere a fixed date.
if [ -z "${SOURCE_DATE_EPOCH:-}" ]; then
  if [ "$(git -C "$HERE" rev-parse --show-prefix 2>/dev/null)" = "linux/" ]; then
    SOURCE_DATE_EPOCH=$(git -C "$HERE" log -1 --format=%ct -- .)
  fi
  : "${SOURCE_DATE_EPOCH:=1797292800}"
fi
export SOURCE_DATE_EPOCH

first() { for f in "$@"; do [ -f "$f" ] && { echo "$f"; return 0; }; done; return 1; }
LEX=$(first "${TAIPO_LEXICON:-}" "$HERE/../Sources/TaipoCore/Resources/zh.tsv" "$HERE/data/zh.tsv") \
  || { echo "zh.tsv not found (set TAIPO_LEXICON)" >&2; exit 1; }
LIC=$(first "$HERE/../LICENSE" "$HERE/doc/LICENSE") || { echo "LICENSE not found" >&2; exit 1; }
TPN=$(first "$HERE/../THIRD_PARTY_NOTICES.md" "$HERE/doc/THIRD_PARTY_NOTICES.md") \
  || { echo "THIRD_PARTY_NOTICES.md not found" >&2; exit 1; }

STAGE=$(mktemp -d "${TMPDIR:-/tmp}/taipo-deb.XXXXXX")
trap 'rm -rf "$STAGE"' EXIT
R="$STAGE/root"
LIB="$R/usr/lib/taipo"
NATIVE=${TAIPO_NATIVE_DIR:-}
if [ -z "$NATIVE" ]; then
  NATIVE="$STAGE/native"
  TAIPO_SKIP_FCITX5=1 "$HERE/packaging/build-native.sh" "$NATIVE" >/dev/null
fi
install -d "$LIB/bin" "$LIB/src/taipo_linux" "$LIB/data" "$LIB/component" "$LIB/lib" "$LIB/libexec" "$R/usr/bin" \
  "$R/usr/share/ibus/component" "$R/usr/share/applications" "$R/usr/share/icons/hicolor/scalable/apps" \
  "$R/usr/share/doc/$PKG" "$R/DEBIAN"

install -m 755 "$HERE/bin/ibus-engine-taipo" "$HERE/bin/taipo-settings" "$HERE/bin/taipo-models" \
  "$HERE/bin/taipo-bootstrap" "$HERE/bin/taipo-voice-helper" "$HERE/bin/taipo-setup" "$HERE/bin/taipo-uninstall" "$LIB/bin/"
install -m 755 "$NATIVE/taipo-ibus-engine" "$LIB/libexec/"
install -m 644 "$NATIVE/libtaipo_core.so" "$LIB/lib/"
install -m 644 "$HERE/bin/_taipo-python" "$LIB/bin/"
install -m 644 "$HERE"/src/taipo_linux/*.py "$LIB/src/taipo_linux/"
install -m 644 "$LEX" "$LIB/data/zh.tsv"
install -m 644 "$HERE/component/taipo.xml.in" "$LIB/component/"
install -m 644 "$HERE/data/taipo-settings.desktop.in" "$HERE/data/dev.taipo.Settings.svg" "$LIB/data/"
install -m 644 "$HERE/data/dev.taipo.Settings.svg" "$R/usr/share/icons/hicolor/scalable/apps/"
sed -e "s#@ROOT@#/usr/lib/taipo#g" -e "s#@VERSION@#$VERSION#g" "$HERE/component/taipo.xml.in" \
  > "$R/usr/share/ibus/component/taipo.xml"
sed -e "s#@ROOT@#/usr/lib/taipo#g" "$HERE/data/taipo-settings.desktop.in" \
  > "$R/usr/share/applications/dev.taipo.Settings.desktop"
for b in taipo-settings taipo-setup taipo-uninstall taipo-models taipo-bootstrap; do ln -s "../lib/taipo/bin/$b" "$R/usr/bin/$b"; done
install -m 644 "$HERE/README.md" "$R/usr/share/doc/$PKG/README.md"
install -m 644 "$TPN" "$R/usr/share/doc/$PKG/THIRD_PARTY_NOTICES.md"
{ printf 'Format: https://www.debian.org/doc/packaging-manuals/copyright-format/1.0/\n'
  printf 'Upstream-Name: Taipo\nSource: https://taipo.dev\n\nFiles: *\nLicense: Apache-2.0\n\n'
  printf 'Files: usr/lib/taipo/data/zh.tsv\nLicense: MIT and BSD (see THIRD_PARTY_NOTICES.md)\n\n'
  printf 'License: Apache-2.0\n'; sed 's/^/ /; s/^ $/ ./' "$LIC"; } > "$R/usr/share/doc/$PKG/copyright"
chmod 644 "$R/usr/share/ibus/component/taipo.xml" "$R/usr/share/applications/dev.taipo.Settings.desktop" \
  "$R/usr/share/doc/$PKG/copyright"

SIZE=$(du -sk --apparent-size "$R/usr" | cut -f1)
cat > "$R/DEBIAN/control" <<CTL
Package: $PKG
Version: $VERSION
Architecture: $ARCH
Maintainer: Taipo <hello@taipo.dev>
Installed-Size: $SIZE
Depends: ibus (>= 1.5), libibus-1.0-5 (>= 1.5), libglib2.0-0t64 | libglib2.0-0, libc6 (>= 2.35), python3 (>= 3.10), python3-gi, gir1.2-ibus-1.0, gir1.2-gtk-4.0, gir1.2-adw-1, python3-venv
Recommends: pipewire-bin | pulseaudio-utils
Section: utils
Priority: optional
Homepage: https://taipo.dev
Description: Taipo Dachen Zhuyin + English mixed input method for IBus
 Native engine: Key2Text sentence conversion in pure Rust (int8 weights, about
 50 MB resident), personal dictionary, single-syllable homophones. GTK4/Libadwaita
 settings app; opt-in offline voice (Qwen3-ASR 0.6B via sherpa-onnx in a separate
 helper process, downloaded on demand; off by default).
 Model weights are not included in this package.
CTL
cat > "$R/DEBIAN/postinst" <<'PI'
#!/bin/sh
set -e
if [ "$1" = configure ]; then
  # Runs as root: never touch a user's gsettings or IBus here. Each user enables Taipo for themselves.
  cat <<'MSG'
Taipo installed. As your desktop user (no sudo), run once:
  taipo-setup enable      # adds Taipo to your input sources and restarts IBus; then Super+Space
Or open 「Taipo 設定」 from the app launcher and press 「啟用 Taipo」.
Key2Text pack: taipo-setup model install --model-path <k2t-v42-int8.tpk>   Status: taipo-setup doctor
MSG
fi
exit 0
PI
chmod 755 "$R/DEBIAN/postinst"

find "$R" -name __pycache__ -prune -exec rm -rf {} +
find "$R" -exec touch -h -d "@$SOURCE_DATE_EPOCH" {} +
mkdir -p "$OUT"
DEB="$OUT/${PKG}_${VERSION}_${ARCH}.deb"
dpkg-deb --root-owner-group -Zxz --build "$R" "$DEB" >/dev/null
echo "$DEB"
sha256sum "$DEB"
