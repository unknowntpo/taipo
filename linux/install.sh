#!/bin/sh
# Taipo for Linux installer (Ubuntu 24.04 verified; Debian untested; x86_64).
# Not hosted yet: https://taipo.dev/install.sh goes live with the first published Linux release.
# Until then, run this file with --local-dir or --base-url. Use after publication:
#   curl --proto '=https' --tlsv1.2 -fsSL https://taipo.dev/install.sh | sh
#   curl --proto '=https' --tlsv1.2 -fsSL https://taipo.dev/install.sh | sh -s -- --framework fcitx5
# Steps: detect the system -> download the .deb packages and SHA256SUMS -> check every SHA-256 ->
# install with apt (asks for your password once: IBus reads engine components only from the system
# directory, and the desktop Fcitx5 loads addons from its system addon directory) -> as you, not root:
# add Taipo to your input sources, check. The release taipo-ibus package already contains the offline
# typing model, so there is no separate model download.
#
# Options:
#   --framework ibus|fcitx5   input method framework (default: detected; GNOME = ibus, KDE = fcitx5)
#   --base-url URL            where the packages and SHA256SUMS are (default: the release URL below)
#   --local-dir DIR           use the packages and SHA256SUMS from DIR (offline install)
#   --model-path FILE         developers: also install this typing model (.tpk) for your user
#   --model-url URL           developers: also download a typing model (SHA256SUMS next to URL)
#   --prefix DIR              no root: unpack the packages into DIR (to try Taipo or test this script;
#                             IBus will not see it, because IBus has no per-user component directory)
#   --no-enable               do not change your input sources
#   --allow-http-localhost    allow a plain-http --base-url on this machine (a local mirror, tests)
#   --require-signature       fail unless SHA256SUMS has a verified signature (see INSTALL-UX.md)
#   --dry-run                 print what would happen, change nothing
# Environment: TAIPO_BASE_URL (same as --base-url), TAIPO_MINISIGN_PUBKEY, TAIPO_GPG_KEYRING.
set -euf # -f: no pathname expansion anywhere; nothing from SHA256SUMS is ever a glob

# The release URL and the signing key are filled in when install.sh is published next to the packages.
DEFAULT_BASE_URL="@BASE_URL@"
DEFAULT_MINISIGN_PUBKEY="@MINISIGN_PUBKEY@"
ALLOW_HTTP_LOCAL=0

say() { printf '%s\n' "taipo: $*"; }
die() { printf '%s\n' "taipo: error: $*" >&2; exit 1; }

# check_url URL: https://host[:port][/path], or with --allow-http-localhost exactly
# http://127.0.0.1|localhost|[::1][:port][/path]. No userinfo (@), backslash, space or control
# characters, so curl and this check cannot read a different host out of the same string.
check_url() {
  case $1 in
    *[!A-Za-z0-9._~:/?#%+=,\[\]-]*) die "refusing $1: unexpected characters in URL" ;;
  esac
  case $1 in
    https://*) rest=${1#https://} ;;
    http://*)
      [ "$ALLOW_HTTP_LOCAL" = 1 ] || die "refusing $1: use https (or --allow-http-localhost for a local mirror)"
      rest=${1#http://} ;;
    *) die "refusing $1: use https" ;;
  esac
  auth=${rest%%/*}
  case $auth in
    ''|*@*) die "refusing $1: bad host" ;;
  esac
  case $1 in
    http://*)
      case $auth in
        127.0.0.1|localhost|'[::1]') ;;
        127.0.0.1:*|localhost:*|'[::1]':*)
          case ${auth##*:} in ''|*[!0-9]*) die "refusing $1: bad port" ;; esac ;;
        *) die "refusing $1: plain http only to this machine" ;;
      esac ;;
  esac
  return 0
}

fetch() { # url dest
  check_url "$1"
  command -v curl >/dev/null 2>&1 || die "need curl (sudo apt install curl)"
  # Redirects may only go to https, even when the start is a local http mirror.
  if [ "$ALLOW_HTTP_LOCAL" = 1 ]; then proto='=https,http'; else proto='=https'; fi
  curl -fsSL --proto "$proto" --proto-redir '=https' -o "$2" -- "$1"
}

sha_of() { sha256sum "$1" | cut -d' ' -f1; }

# check_sums FILE: every non-empty line is "<64 hex> <space|*><name>" with a plain file name,
# and no name or hash appears twice. Anything else means the manifest was damaged or changed.
check_sums() {
  awk '
    BEGIN { p = "^"; for (i = 0; i < 64; i++) p = p "[0-9a-fA-F]"; p = p " [ *][A-Za-z0-9][A-Za-z0-9._+~-]*$" }
    /^$/ { next }
    $0 !~ p { printf "line %d is malformed\n", NR; bad = 1; exit }
    { h = tolower(substr($0, 1, 64)); f = substr($0, 67)
      if (f in names) { printf "%s is listed twice\n", f; bad = 1; exit }
      if (h in hashes) { printf "%s and %s have the same SHA-256\n", hashes[h], f; bad = 1; exit }
      names[f] = 1; hashes[h] = f }
    END { exit bad }' "$1" >"$1.err" 2>&1 || die "SHA256SUMS: $(cat "$1.err")"
  rm -f "$1.err"
}

expected_sha() { # sums-file name (after check_sums)
  awk -v n="$2" '{ f = substr($0, 67); if (f == n) { print tolower(substr($0, 1, 64)); exit } }' "$1"
}

# verify_sums DIR: optional signature on DIR/SHA256SUMS. SHA256SUMS.minisig with minisign and a
# public key (TAIPO_MINISIGN_PUBKEY or the key published with this script), or SHA256SUMS.sig with
# gpgv and TAIPO_GPG_KEYRING. A signature that is present but does not verify always fails.
verify_sums() {
  key=${TAIPO_MINISIGN_PUBKEY:-$DEFAULT_MINISIGN_PUBKEY}
  case $key in @*) key="" ;; esac
  if [ -f "$1/SHA256SUMS.minisig" ] && [ -n "$key" ]; then
    command -v minisign >/dev/null 2>&1 || { [ "$REQUIRE_SIG" = 1 ] && die "need minisign to check SHA256SUMS.minisig"; say "minisign not installed: SHA256SUMS signature not checked"; return 0; }
    minisign -Vm "$1/SHA256SUMS" -x "$1/SHA256SUMS.minisig" -P "$key" >/dev/null 2>&1 || die "SHA256SUMS signature does not verify"
    say "signature ok (minisign)"; return 0
  fi
  if [ -f "$1/SHA256SUMS.sig" ] && [ -n "${TAIPO_GPG_KEYRING:-}" ]; then
    command -v gpgv >/dev/null 2>&1 || die "need gpgv to check SHA256SUMS.sig"
    gpgv --keyring "$TAIPO_GPG_KEYRING" "$1/SHA256SUMS.sig" "$1/SHA256SUMS" >/dev/null 2>&1 || die "SHA256SUMS signature does not verify"
    say "signature ok (gpg)"; return 0
  fi
  [ "$REQUIRE_SIG" = 1 ] && die "--require-signature: no verifiable signature for SHA256SUMS"
  return 0
}

running() ( # process name; a subshell, so the /proc glob works under set -f
  set +f
  for c in /proc/[0-9]*/comm; do
    [ -r "$c" ] && [ "$(cat "$c" 2>/dev/null)" = "$1" ] && exit 0
  done
  exit 1
)

detect_framework() {
  if running fcitx5 && ! running ibus-daemon; then echo fcitx5; return; fi
  if running ibus-daemon && ! running fcitx5; then echo ibus; return; fi
  case "${GTK_IM_MODULE:-}${QT_IM_MODULE:-}${XMODIFIERS:-}" in
    *fcitx*) echo fcitx5; return ;;
    *ibus*) echo ibus; return ;;
  esac
  case "${XDG_CURRENT_DESKTOP:-}" in
    *KDE*|*kde*) echo fcitx5 ;;
    *) echo ibus ;;
  esac
}

# The last install step. A failing doctor fails the install with doctor's exit code (never swallowed):
# the packages are in place, but Taipo is not ready to type until the fixes doctor printed are done.
run_doctor() {
  rc=0
  "$SETUP" doctor --framework "$FW" || rc=$?
  [ "$rc" = 0 ] && return 0
  printf '%s\n' "taipo: error: taipo-setup doctor found problems (exit $rc); run the fixes above, then: taipo-setup doctor" >&2
  exit "$rc"
}

main() {
  FW="" BASE="${TAIPO_BASE_URL:-$DEFAULT_BASE_URL}" LOCAL="" MODEL="" MODEL_URL="" PREFIX="" ENABLE=1 DRY=0 REQUIRE_SIG=0
  while [ $# -gt 0 ]; do
    case $1 in
      --framework) FW=${2:?}; shift ;;
      --base-url) BASE=${2:?}; shift ;;
      --local-dir) LOCAL=${2:?}; shift ;;
      --model-path) MODEL=${2:?}; shift ;;
      --model-url) MODEL_URL=${2:?}; shift ;;
      --prefix) PREFIX=${2:?}; shift ;;
      --no-enable) ENABLE=0 ;;
      --allow-http-localhost) ALLOW_HTTP_LOCAL=1 ;;
      --require-signature) REQUIRE_SIG=1 ;;
      --dry-run) DRY=1 ;;
      -h|--help) sed -n '2,23p' "$0" 2>/dev/null || true; return 0 ;;
      *) die "unknown option: $1 (see --help)" ;;
    esac
    shift
  done

  # 1. System
  ARCH=$(uname -m)
  [ "$ARCH" = x86_64 ] || die "Taipo for Linux needs x86_64 (this is $ARCH)"
  OSR=${TAIPO_OS_RELEASE:-/etc/os-release}
  ID="" ID_LIKE="" VERSION_ID=""
  # shellcheck disable=SC1090
  [ -r "$OSR" ] && . "$OSR"
  case " $ID $ID_LIKE " in
    *" debian "*|*" ubuntu "*) ;;
    *" arch "*) die "Arch Linux: use the PKGBUILD in linux/packaging/arch/ (template, not yet CI-tested)" ;;
    *" fedora "*|*" rhel "*) die "Fedora: use linux/packaging/fedora/taipo.spec (template, not yet CI-tested)" ;;
    *) die "unsupported distribution '$ID'; Ubuntu 24.04 is supported (Debian is untested)" ;;
  esac
  [ -n "$FW" ] || FW=$(detect_framework)
  case $FW in ibus|fcitx5) ;; *) die "--framework must be ibus or fcitx5" ;; esac
  say "system: $ID ${VERSION_ID:-} $ARCH, input method framework: $FW"

  # 2. Packages and checksums
  WORK=$(mktemp -d "${TMPDIR:-/tmp}/taipo-install.XXXXXX")
  trap 'rm -rf "$WORK"' EXIT INT TERM
  chmod 755 "$WORK" # apt reads local .deb files as the _apt user
  if [ -n "$LOCAL" ]; then
    SRC=$(CDPATH='' cd -- "$LOCAL" && pwd)
    [ -f "$SRC/SHA256SUMS" ] || die "$SRC/SHA256SUMS not found"
    cp "$SRC/SHA256SUMS" "$WORK/SHA256SUMS"
    for s in SHA256SUMS.minisig SHA256SUMS.sig; do [ -f "$SRC/$s" ] && cp "$SRC/$s" "$WORK/$s"; done
  else
    case $BASE in
      @*) die "no download location yet: pass --local-dir DIR or --base-url URL (or set TAIPO_BASE_URL)" ;;
    esac
    check_url "$BASE/"
    SRC=""
    fetch "$BASE/SHA256SUMS" "$WORK/SHA256SUMS" || die "cannot download $BASE/SHA256SUMS"
    fetch "$BASE/SHA256SUMS.minisig" "$WORK/SHA256SUMS.minisig" 2>/dev/null || rm -f "$WORK/SHA256SUMS.minisig"
    fetch "$BASE/SHA256SUMS.sig" "$WORK/SHA256SUMS.sig" 2>/dev/null || rm -f "$WORK/SHA256SUMS.sig"
  fi
  check_sums "$WORK/SHA256SUMS"
  verify_sums "$WORK"
  # Package names: taipo-ibus_<version>_amd64.deb, version = Debian version characters only.
  IBUS_DEB=$(awk '{ f = substr($0, 67); if (f ~ /^taipo-ibus_[0-9][A-Za-z0-9.+~-]*_amd64\.deb$/) print f }' "$WORK/SHA256SUMS" | sort | tail -n 1)
  [ -n "$IBUS_DEB" ] || die "SHA256SUMS lists no taipo-ibus package"
  FC_DEB=""
  if [ "$FW" = fcitx5 ]; then
    FC_DEB="fcitx5-taipo_${IBUS_DEB#taipo-ibus_}"
    [ -n "$(expected_sha "$WORK/SHA256SUMS" "$FC_DEB")" ] || die "SHA256SUMS lists no $FC_DEB"
  fi
  DEBS="$IBUS_DEB${FC_DEB:+ $FC_DEB}"
  [ -z "$MODEL_URL" ] || check_url "$MODEL_URL"
  for f in "$IBUS_DEB" ${FC_DEB:+"$FC_DEB"}; do
    if [ -n "$SRC" ]; then cp "$SRC/$f" "$WORK/$f" || die "$SRC/$f not found"
    else say "downloading $f"; fetch "$BASE/$f" "$WORK/$f" || die "cannot download $BASE/$f"; fi
    want=$(expected_sha "$WORK/SHA256SUMS" "$f")
    [ "$(sha_of "$WORK/$f")" = "$want" ] || die "SHA-256 mismatch for $f: the download is damaged or was changed"
  done
  say "SHA-256 ok: $DEBS"

  # 3. Install
  if [ -n "$PREFIX" ]; then
    ROOT="$PREFIX/usr/lib/taipo"
    if [ "$DRY" = 1 ]; then say "would unpack $DEBS into $PREFIX"; else
      mkdir -p "$PREFIX"
      for f in "$IBUS_DEB" ${FC_DEB:+"$FC_DEB"}; do dpkg-deb -x "$WORK/$f" "$PREFIX"; done
      say "unpacked into $PREFIX (no root; IBus cannot load it from there)"
    fi
  else
    ROOT=/usr/lib/taipo
    SUDO=""
    [ "$(id -u)" = 0 ] || SUDO=sudo
    set --
    for f in "$IBUS_DEB" ${FC_DEB:+"$FC_DEB"}; do set -- "$@" "$WORK/$f"; done
    if [ "$DRY" = 1 ]; then say "would run: $SUDO apt-get install -y $*"; else
      say "installing with apt (your password may be asked once)"
      $SUDO apt-get install -y "$@" # sudo reads the password from the terminal, also under curl | sh
    fi
  fi
  SETUP="$ROOT/bin/taipo-setup"

  # 4. Per-user steps: never as root, they change only your own settings.
  if [ "$(id -u)" = 0 ]; then
    say "installed. Now, as your desktop user (not root), run: taipo-setup enable"
    return 0
  fi
  if [ "$DRY" = 1 ]; then
    say "would run: ${MODEL:+$SETUP model install --model-path …, }${MODEL_URL:+$SETUP model install --url …, }$SETUP enable --framework $FW, $SETUP doctor"
    return 0
  fi
  # The typing model ships inside taipo-ibus. Only a developer adds one by hand (weight-free builds).
  if [ -n "$MODEL" ]; then "$SETUP" model install --model-path "$MODEL"; fi
  if [ -n "$MODEL_URL" ]; then "$SETUP" model install --url "$MODEL_URL"; fi
  if [ "$ENABLE" = 1 ]; then "$SETUP" enable --framework "$FW"; fi
  run_doctor
  say "done. Open 「Taipo 設定」 from the app launcher, or press Super+Space to switch to Taipo (T)."
}

# Tests source this file with TAIPO_INSTALL_LIB=1 to call the checks above without installing.
[ "${TAIPO_INSTALL_LIB:-}" = 1 ] || main "$@"
