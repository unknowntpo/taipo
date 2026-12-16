#!/bin/sh
# Build the native pieces into one directory (used by build-deb.sh and build-fcitx5-deb.sh):
#   libtaipo_core.so  libtaipo_core.a  taipo-ibus-engine  fcitx5-taipo.so
#   linux/packaging/build-native.sh <out-dir>
# Needs cargo, cc/c++, and IBus/GLib/Fcitx5 headers from pkg-config or SYSROOT (see ibus/Makefile,
# fcitx5/build.sh). Build paths are remapped, so no home directory ends up in the binaries.
set -eu
HERE=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
OUT=${1:?usage: build-native.sh <out-dir>}
mkdir -p "$OUT"
OUT=$(CDPATH= cd -- "$OUT" && pwd)
CARGO_HOME=${CARGO_HOME:-$HOME/.cargo}
RUSTUP_HOME=${RUSTUP_HOME:-$HOME/.rustup}
export RUSTFLAGS="--remap-path-prefix=$HERE=/taipo/linux --remap-path-prefix=$CARGO_HOME=/cargo --remap-path-prefix=$RUSTUP_HOME=/rustup ${RUSTFLAGS:-}"
export SOURCE_DATE_EPOCH=${SOURCE_DATE_EPOCH:-1797292800}
(cd "$HERE/rust" && cargo build --release --locked -q)
cp "$HERE/rust/target/release/libtaipo_core.so" "$HERE/rust/target/release/libtaipo_core.a" "$OUT/"
make -s -C "$HERE/ibus" OUT="$OUT/taipo-ibus-engine" CORE="$HERE/rust/target/release" ${SYSROOT:+SYSROOT=$SYSROOT}
if [ "${TAIPO_SKIP_FCITX5:-}" != 1 ]; then
  CXXFLAGS="-ffile-prefix-map=$HERE=/taipo/linux" "$HERE/fcitx5/build.sh" "$OUT/fcitx5" >/dev/null
  mv "$OUT/fcitx5/fcitx5-taipo.so" "$OUT/"
  "$OUT/fcitx5/test_session" >/dev/null
  rm -rf "$OUT/fcitx5"
fi
strip --strip-unneeded "$OUT/taipo-ibus-engine" "$OUT/libtaipo_core.so"
[ -f "$OUT/fcitx5-taipo.so" ] && strip --strip-unneeded "$OUT/fcitx5-taipo.so"
if grep -l "$HOME" "$OUT"/*.so "$OUT/taipo-ibus-engine" 2>/dev/null; then
  echo "build path leaked into a binary" >&2; exit 1
fi
ls "$OUT"
