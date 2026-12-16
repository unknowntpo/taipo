#!/bin/sh
# Build the Fcitx5 addon and its unit tests without CMake (hosts with only gcc/g++/make), against
# Fcitx5 headers from the system or from an extracted sysroot:
#   apt download libfcitx5core-dev libfcitx5utils-dev libfcitx5config-dev libfcitx5core7 \
#     libfcitx5utils2 libfcitx5config6 && for d in *.deb; do dpkg-deb -x "$d" "$SYSROOT"; done
#   SYSROOT=$HOME/taipo-build/sysroot linux/fcitx5/build.sh [out-dir]
# Outputs: fcitx5-taipo.so (libtaipo_core.a linked in, Rust symbols hidden) and test_session.
# The distro build is CMakeLists.txt; this script exists for build hosts without CMake.
set -eu
HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
OUT=${1:-$HERE/build}
SYSROOT=${SYSROOT:-}
LIBDIR=${LIBDIR:-/usr/lib/x86_64-linux-gnu}
CORE=${CORE:-$HERE/../rust/target/release}
ROOT_DEFAULT=${TAIPO_ROOT_DEFAULT:-/usr/lib/taipo}
mkdir -p "$OUT"
INC="-I$SYSROOT/usr/include/Fcitx5/Core -I$SYSROOT/usr/include/Fcitx5/Utils -I$SYSROOT/usr/include/Fcitx5/Config \
  -I$HERE/src -I$HERE/../rust/taipo-core/include"
CXXFLAGS="-std=c++17 -O2 -fPIC -Wall -Wextra -Werror -fvisibility=hidden -ffile-prefix-map=$HERE=. ${CXXFLAGS:-}"
FCITX_LIBS="-L$SYSROOT$LIBDIR -lFcitx5Core -lFcitx5Utils -lFcitx5Config"
CORE_A="$CORE/libtaipo_core.a"
[ -f "$CORE_A" ] || { echo "missing $CORE_A (cargo build --release in linux/rust)" >&2; exit 1; }
# shellcheck disable=SC2086
g++ $CXXFLAGS $INC -DTAIPO_ROOT_DEFAULT="\"$ROOT_DEFAULT\"" -shared -o "$OUT/fcitx5-taipo.so" \
  "$HERE/src/taipo.cpp" "$HERE/src/session.cpp" -Wl,--exclude-libs,ALL -Wl,--no-undefined -Wl,--build-id=none \
  -Wl,-z,relro,-z,now "$CORE_A" $FCITX_LIBS -lpthread -ldl -lm
# shellcheck disable=SC2086
g++ $CXXFLAGS $INC -o "$OUT/test_session" "$HERE/tests/test_session.cpp" "$HERE/src/session.cpp" "$CORE_A" \
  -lpthread -ldl -lm
echo "$OUT/fcitx5-taipo.so"
