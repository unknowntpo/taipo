#!/bin/sh
# E2E against a PRIVATE ibus-daemon (own D-Bus session, own socket, own XDG config/data/state dirs).
# The desktop's ibus-daemon, the user's real config and user.json are never touched, and only the
# engine process attached to this private daemon is stopped afterwards.
#   tools/isolated_ibus_e2e.sh            # uses the install root that contains this script
set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
VERSION=$(sed -n 's/^__version__ = "\(.*\)"/\1/p' "$ROOT/src/taipo_linux/__init__.py")
T=$(mktemp -d /tmp/taipo-ibus-XXXXXX)
export XDG_CONFIG_HOME="$T/config" XDG_CACHE_HOME="$T/cache" XDG_DATA_HOME="$T/data" XDG_STATE_HOME="$T/state"
export WAYLAND_DISPLAY=taipo-e2e DISPLAY= GSETTINGS_BACKEND=memory IBUS_COMPONENT_PATH="$T/component"
mkdir -p "$IBUS_COMPONENT_PATH" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME"
sed -e "s#@ROOT@#$ROOT#g" -e "s#@VERSION@#$VERSION#g" "$ROOT/component/taipo.xml.in" > "$IBUS_COMPONENT_PATH/taipo.xml"
. "$ROOT/bin/_taipo-python"
export T PY ROOT
dbus-run-session -- sh -c '
  export IBUS_ADDRESS="unix:path=$T/ibus.sock"
  ibus-daemon --address="$IBUS_ADDRESS" --panel=disable --emoji-extension=disable --cache=none --config=disable --single >"$T/daemon.log" 2>&1 &
  D=$!; sleep 2
  "$PY" -I "$ROOT/tools/ibus_e2e.py"; RC=$?
  for p in $(pgrep -u "$(id -u)" -f "engine.py --ibus|taipo-ibus-engine --ibus"); do
    if tr "\0" "\n" < /proc/$p/environ 2>/dev/null | grep -qx "IBUS_ADDRESS=unix:path=$T/ibus.sock"; then
      echo "rss_kb $(awk "/VmHWM/{print \$2}" /proc/$p/status) (engine peak RSS)"; kill $p
    fi
  done
  kill $D 2>/dev/null; wait $D 2>/dev/null; exit $RC'
RC=$?
echo "--- engine.log"; cat "$T/state/taipo/engine.log" 2>/dev/null | tail -5
rm -rf "$T"; echo "isolated e2e rc=$RC"; exit $RC
