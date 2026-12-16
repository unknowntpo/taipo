#!/bin/sh
# In-process Fcitx5 E2E (tests/fcitx5_e2e.cpp): a real fcitx::Instance with the testfrontend addon,
# the taipo addon from ./build and the Key2Text pack from TAIPO_ROOT. Private temp XDG dirs; no
# fcitx5 daemon is started and no desktop setting is touched.
#   SYSROOT=$HOME/taipo-build/sysroot TAIPO_ROOT=<install root> linux/fcitx5/e2e.sh
# SYSROOT also supplies the Fcitx5 runtime (fcitx5, fcitx5-modules, fcitx5-data .debs extracted)
# when Fcitx5 is not installed.
set -eu
HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
SYSROOT=${SYSROOT:-}
LIBDIR=${LIBDIR:-/usr/lib/x86_64-linux-gnu}
B=$HERE/build
# Always rebuild: a stale build/fcitx5-taipo.so would test old addon code against new tests.
"$HERE/build.sh" "$B" >/dev/null
mkdir -p "$B/data/addon" "$B/data/inputmethod"
cp "$HERE/taipo-addon.conf" "$B/data/addon/taipo.conf"
cp "$HERE/taipo.conf" "$B/data/inputmethod/taipo.conf"
INC="-I$SYSROOT/usr/include/Fcitx5/Core -I$SYSROOT/usr/include/Fcitx5/Utils -I$SYSROOT/usr/include/Fcitx5/Config \
  -I$SYSROOT/usr/include/Fcitx5/Module"
# shellcheck disable=SC2086
g++ -std=c++17 -O1 -Wall -Wextra -Werror $INC -o "$B/fcitx5_e2e" "$HERE/tests/fcitx5_e2e.cpp" \
  -L"$SYSROOT$LIBDIR" -lFcitx5Core -lFcitx5Utils -lFcitx5Config
T=$(mktemp -d /tmp/taipo-fcitx5-XXXXXX)
trap 'rm -rf "$T"' EXIT
for v in XDG_CONFIG_HOME XDG_DATA_HOME XDG_STATE_HOME XDG_RUNTIME_DIR XDG_CACHE_HOME; do
  d="$T/$(echo "$v" | tr 'A-Z' 'a-z')"; mkdir -p "$d"; chmod 700 "$d"; export "$v=$d"
done
export LD_LIBRARY_PATH="$SYSROOT$LIBDIR${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" DISPLAY= WAYLAND_DISPLAY=
: "${TAIPO_ROOT:?set TAIPO_ROOT to an install root with models/k2t-v42-int8.tpk and data/zh.tsv}"
export TAIPO_ROOT
"$B/fcitx5_e2e" "$B" "$B/data" "$SYSROOT$LIBDIR/fcitx5" "$SYSROOT/usr/share/fcitx5/testing" &
P=$!
PEAK=0
while kill -0 $P 2>/dev/null; do
  h=$(awk '/VmHWM/{print $2}' /proc/$P/status 2>/dev/null || echo 0); [ "${h:-0}" -gt "$PEAK" ] && PEAK=$h
  sleep 0.2
done
wait $P; RC=$?
echo "fcitx5 instance peak VmHWM ${PEAK} kB (fcitx5 core + taipo addon + Key2Text)"
exit $RC
