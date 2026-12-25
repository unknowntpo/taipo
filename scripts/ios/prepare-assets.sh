#!/bin/bash
# Spec 037 Behavior 1: put the large iOS assets under iOS/Vendor/ (git-ignored). Every file is
# untrusted until its sha256 matches the pinned value below; a mismatch stops the script.
#
#   scripts/ios/prepare-assets.sh --key2text-v2p9a-dir DIR [--key2text-v4-dir DIR] [--cache DIR] [--corpus DIR]
#                                 [--shipping-only]
#
#   --cache DIR            look for archives in DIR first; otherwise download them.
#   --corpus DIR           Tier 1 public clips (Common Voice zh-TW, ASCEND), 16 kHz mono wav, checked against
#                          scripts/ios/corpus.sha256. Only the UI-test app bundles them (Behavior 10).
#   --key2text-v2p9a-dir DIR  stage the 5-item Key2Text v2p9a-30k iOS subset, the default iPhone model, into
#                          iOS/Vendor/key2text-v2p9a-30k/. Every file must match scripts/ios/default-key2text.sha256.
#                          Needed once; without it, and with nothing staged before, this script fails.
#   --key2text-v4-dir DIR  stage the 5-file Key2Text v4.2 CoreML iOS subset (excluding desktop-only
#                          SharedDecoderStepB4.mlmodelc) into iOS/Vendor/key2text-v4/ (the fallback model).
#                          (--key2text-dir is accepted as an alias.)
#   --shipping-only        skip the UI-test-only SenseVoice model (shipping Taipo.app downloads
#                          Apache-2.0 Qwen3-ASR 0.6B int8 on demand and never bundles Vendor/model).
set -euo pipefail

XCF_ZIP="sherpa-onnx-v2.0.3-ios-shared-onnxruntime-static.xcframework.zip"
XCF_URL="https://github.com/k2-fsa/sherpa-onnx/releases/download/v2.0.3/$XCF_ZIP"
XCF_SHA="6e35088e42c7ccbacea6377d198cca5e0e05262b11f17c9225af445a5bbb5c5e"
MODEL_TAR="sherpa-onnx-sense-voice-zh-en-ja-ko-yue-int8-2025-09-09.tar.bz2"
MODEL_URL="https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/$MODEL_TAR"
MODEL_SHA="7305f7905bfcf77fa0b39388a313f3da35c68d971661a65475b56fb2162c8e63"
# Pinned Key2Text v4.2 fingerprints so a stale v4 or legacy v3.1 directory fails fast.
K2T_V4_CONFIG_SHA="2513b14ff4f613949520ce7f1eeb844061237aa1d222faa1f4b4c7833b02b60e"
K2T_V4_ENCODER_WEIGHT_SHA="c52af933572f93eea1263fc84a5ce468a52ca88c7981fc0df2c68e3194bf2f42"
K2T_V4_KEY_TOKENIZER_SHA="9b351592a7837029d00d37a5e2eb67b21df8aa16412eee4fb32436a8cbadb968"

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
VENDOR="$ROOT/iOS/Vendor"
CACHE=""
CORPUS=""
KEY2TEXT_DIR=""
KEY2TEXT_V4_DIR=""
KEY2TEXT_V2P9A_DIR=""
SHIPPING_ONLY=0
while [ $# -gt 0 ]; do
  case "$1" in
    --cache) CACHE="$2"; shift 2 ;;
    --corpus) CORPUS="$2"; shift 2 ;;
    --key2text-dir) KEY2TEXT_DIR="$2"; shift 2 ;;
    --key2text-v4-dir) KEY2TEXT_V4_DIR="$2"; shift 2 ;;
    --key2text-v2p9a-dir) KEY2TEXT_V2P9A_DIR="$2"; shift 2 ;;
    --shipping-only) SHIPPING_ONLY=1; shift ;;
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

# A copy of a file or folder to a path that does not exist yet, the same on macOS and Linux (`ditto` is macOS only):
# hidden files, permissions, times and links inside are kept; a link given as SRC is followed.
copy() {  # copy SRC DST
  cp -RpH "$1" "$2"
}

mkdir -p "$VENDOR"

if [ ! -d "$VENDOR/SherpaOnnxC.xcframework" ]; then
  zip="$(fetch "$XCF_ZIP" "$XCF_URL" "$XCF_SHA")"
  mkdir "$WORK/xcf"
  if command -v ditto >/dev/null; then ditto -x -k "$zip" "$WORK/xcf"; else unzip -q "$zip" -d "$WORK/xcf"; fi
  src="$(find "$WORK/xcf" -maxdepth 3 -type d -name 'SherpaOnnxC.xcframework' | head -1)"
  [ -n "$src" ] || { echo "SherpaOnnxC.xcframework not in $XCF_ZIP" >&2; exit 1; }
  copy "$src" "$VENDOR/SherpaOnnxC.xcframework"
fi

# SenseVoice weights are used strictly by TaipoUITestApp (never bundled in shipping Taipo.app).
if [ "$SHIPPING_ONLY" -eq 0 ] && [ ! -f "$VENDOR/model/model.int8.onnx" ]; then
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

# Key2Text v4.2 CoreML iOS 5-file subset (~26.6 MiB, the fallback model in 「開發者選項」; legacy v3.1 removed).
# Explicitly excludes desktop-only SharedDecoderStepB4.mlmodelc.
V4_SRC="${KEY2TEXT_V4_DIR:-$KEY2TEXT_DIR}"
if [ -n "$V4_SRC" ]; then
  K2T_FILES=(
    "KeyEncoder.mlmodelc"
    "SharedDecoderStep.mlmodelc"
    "coreml_config.json"
    "key_tokenizer.json"
    "output_tokenizer.json"
  )
  for item in "${K2T_FILES[@]}"; do
    [ -e "$V4_SRC/$item" ] || { echo "missing Key2Text v4 file $item in $V4_SRC" >&2; exit 1; }
  done
  check "$V4_SRC/coreml_config.json" "$K2T_V4_CONFIG_SHA"
  check "$V4_SRC/KeyEncoder.mlmodelc/weights/weight.bin" "$K2T_V4_ENCODER_WEIGHT_SHA"
  check "$V4_SRC/key_tokenizer.json" "$K2T_V4_KEY_TOKENIZER_SHA"
  # Start from an empty folder so no file from an earlier model stays behind.
  rm -rf "$VENDOR/key2text-v4"
  mkdir -p "$VENDOR/key2text-v4"
  for item in "${K2T_FILES[@]}"; do
    copy "$V4_SRC/$item" "$VENDOR/key2text-v4/$item"
  done
  if [ -e "$VENDOR/key2text-v4/SharedDecoderStepB4.mlmodelc" ]; then
    echo "unexpected desktop-only SharedDecoderStepB4.mlmodelc in $VENDOR/key2text-v4" >&2
    exit 1
  fi
  echo "Key2Text v4.2 iOS subset staged in iOS/Vendor/key2text-v4"
elif [ ! -d "$VENDOR/key2text-v4" ]; then
  mkdir -p "$VENDOR/key2text-v4"
  echo "note: Key2Text v4 model directory not found; created empty iOS/Vendor/key2text-v4 (this build has no v4.2 fallback)" >&2
fi

# Key2Text v2p9a-30k, the default iPhone model (Spec 054 Behavior 19). Check the source first, so a bad folder never
# replaces a good one.
V2P9A="$VENDOR/key2text-v2p9a-30k"
if [ -n "$KEY2TEXT_V2P9A_DIR" ]; then
  "$ROOT/scripts/ios/check-key2text-v2p9a.sh" "$KEY2TEXT_V2P9A_DIR"
  rm -rf "$WORK/v2p9a"
  copy "$KEY2TEXT_V2P9A_DIR" "$WORK/v2p9a"
  rm -rf "$V2P9A"
  mv "$WORK/v2p9a" "$V2P9A"
  echo "Key2Text v2p9a-30k iOS subset staged in iOS/Vendor/key2text-v2p9a-30k"
fi
"$ROOT/scripts/ios/check-key2text-v2p9a.sh" "$V2P9A"

echo "iOS assets ready in iOS/Vendor"
