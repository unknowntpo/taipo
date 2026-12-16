#!/bin/sh
# Spec 019 G38: installs one pinned uv release for scripts/asr/s2twp.py (Y4) on a public macOS arm64 runner.
# The archive comes from the uv GitHub release and must match UV_SHA256 before anything in it runs. Never brew
# or a floating version. The folder goes first on PATH for the later steps (GITHUB_PATH).
set -eu
UV_VERSION=0.13.5
UV_SHA256=743f85035a1996ecb350659e01cd9faea9709829be09b1b4b03c73eaf3c9cd73
ASSET=uv-aarch64-apple-darwin

test "$(uname -s) $(uname -m)" = "Darwin arm64" || { echo "ci-uv.sh: macOS arm64 only" >&2; exit 1; }
dest="${RUNNER_TEMP:?}/uv-$UV_VERSION"
rm -rf "$dest"
mkdir -p "$dest"
curl -sSfL --proto '=https' --tlsv1.2 -o "$dest/$ASSET.tar.gz" \
  "https://github.com/astral-sh/uv/releases/download/$UV_VERSION/$ASSET.tar.gz"
(cd "$dest" && echo "$UV_SHA256  $ASSET.tar.gz" | shasum -a 256 -c -)
tar -xzf "$dest/$ASSET.tar.gz" -C "$dest" --strip-components 1 "$ASSET/uv" "$ASSET/uvx"
rm "$dest/$ASSET.tar.gz"
case "$("$dest/uv" --version)" in
  "uv $UV_VERSION"|"uv $UV_VERSION "*) ;;
  *) echo "ci-uv.sh: unexpected uv version" >&2; exit 1 ;;
esac
echo "$dest" >> "${GITHUB_PATH:?}"
"$dest/uv" --version
