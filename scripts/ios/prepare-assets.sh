#!/bin/bash
# Spec 037 Behavior 1: put the large iOS assets under iOS/Vendor/ (git-ignored). Every file is
# untrusted until its sha256 matches the pinned value below; a mismatch stops the script.
#
#   scripts/ios/prepare-assets.sh [--cache DIR] [--corpus DIR]
#
#   --cache DIR   look for the two archives in DIR first; otherwise download them.
#   --corpus DIR  Tier 1 public clips (Common Voice zh-TW, ASCEND), 16 kHz mono wav, checked against
#                 scripts/ios/corpus.sha256. Only the UI-test app bundles them (Behavior 10).
set -euo pipefail

XCF_ZIP="sherpa-onnx-v2.0.3-ios-shared-onnxruntime-static.xcframework.zip"
XCF_URL="https://github.com/k2-fsa/sherpa-onnx/releases/download/v2.0.3/$XCF_ZIP"
XCF_SHA="6e35088e42c7ccbacea6377d198cca5e0e05262b11f17c9225af445a5bbb5c5e"
MODEL_TAR="sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2025-09-09.tar.bz2"
MODEL_URL="https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/$MODEL_TAR"
MODEL_SHA="7305f7905bfcf77fa0b39388a313f3da35c68d971661a65475b56fb2162c8e63"

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
VENDOR="$ROOT/iOS/Vendor"
CACHE=""
CORPUS=""
while [ $# -gt 0 ]; do
  case "$1" in
    --cache) CACHE="$2"; shift 2 ;;
    --corpus) CORPUS="$2"; shift 2 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

check() {  # check FILE SHA
  local got
  got="$(shasum -a 256 "$1" | cut -d' ' -f1)"
  if [ "$got" != "$2" ]; then
    echo "sha256 mismatch for $(basename "$1"): got $got, want $2. Stopping." >&2
    exit 1
  fi
}

fetch() {  # fetch NAME URL SHA -> prints the verified path
  local name="$1" url="$2" sha="$3"
  if [ -n "$CACHE" ] && [ -f "$CACHE/$name" ]; then
    cp "$CACHE/$name" "$WORK/$name"
  else
    echo "downloading $name" >&2
    curl -fL --proto '=https' --retry 2 -o "$WORK/$name" "$url"
  fi
  check "$WORK/$name" "$sha"
  echo "$WORK/$name"
}

mkdir -p "$VENDOR"

if [ ! -d "$VENDOR/SherpaOnnxC.xcframework" ]; then
  zip="$(fetch "$XCF_ZIP" "$XCF_URL" "$XCF_SHA")"
  mkdir "$WORK/xcf"
  ditto -x -k "$zip" "$WORK/xcf"
  src="$(find "$WORK/xcf" -maxdepth 3 -type d -name 'SherpaOnnxC.xcframework' | head -1)"
  [ -n "$src" ] || { echo "SherpaOnnxC.xcframework not in $XCF_ZIP" >&2; exit 1; }
  ditto "$src" "$VENDOR/SherpaOnnxC.xcframework"
fi

if [ ! -f "$VENDOR/model/model.int8.onnx" ]; then
  tarball="$(fetch "$MODEL_TAR" "$MODEL_URL" "$MODEL_SHA")"
  mkdir "$WORK/model"
  dir="${MODEL_TAR%.tar.bz2}"
  tar -xjf "$tarball" -C "$WORK/model" --no-same-owner --no-same-permissions "$dir/model.int8.onnx" "$dir/tokens.txt"
  mkdir -p "$VENDOR/model"
  cp "$WORK/model/$dir/model.int8.onnx" "$WORK/model/$dir/tokens.txt" "$VENDOR/model/"
fi

if [ -n "$CORPUS" ]; then
  mkdir -p "$VENDOR/corpus"
  while read -r sha name; do
    [ -f "$CORPUS/$name" ] || { echo "missing corpus clip $name" >&2; exit 1; }
    check "$CORPUS/$name" "$sha"
    cp "$CORPUS/$name" "$VENDOR/corpus/$name"
  done < "$ROOT/scripts/ios/corpus.sha256"
fi

echo "iOS assets ready in iOS/Vendor"
