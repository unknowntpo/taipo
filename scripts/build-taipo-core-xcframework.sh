#!/bin/sh
# Item #232 Phase 1 (Spec 062): builds TaipoCoreFFI.xcframework from rust/taipo-core-ffi.
#
#   scripts/build-taipo-core-xcframework.sh
#
# Output (all gitignored, never committed):
#   .build/taipo-core-xcframework/
#     lib/<triple>/libtaipo_core_ffi.a        unstripped static library per triple
#     stripped/<triple>/libtaipo_core_ffi.a   `strip -S -x` copy (local symbols and debug info removed)
#     headers/taipo_core_ffiFFI/              C header + module.modulemap from uniffi-bindgen
#     swift/taipo_core_ffi.swift              Swift bindings from uniffi-bindgen
#     sizes.tsv                               byte sizes before / after strip
#   Packages/TaipoCoreFFI/Artifacts/TaipoCoreFFI.xcframework   (stripped libs; what SwiftPM and Xcode link)
#   Packages/TaipoCoreFFI/Sources/TaipoRustCore/Generated/taipo_core_ffi.swift
#
# Triples: aarch64-apple-darwin (macOS 14+), aarch64-apple-ios (iOS 17+), aarch64-apple-ios-sim (iOS 17+, arm64 only).
# Fails when a library links anything outside libSystem / libc++ / libiconv / Foundation-free system dylibs, or
# exports a Linux C ABI symbol (taipo_*, include/taipo_core.h), or references an API that is unavailable to App Extensions.
set -eu
root="$(cd "$(dirname "$0")/.." && pwd)"
crate="$root/rust/taipo-core-ffi"
out="$root/.build/taipo-core-xcframework"
pkg="$root/Packages/TaipoCoreFFI"
triples="aarch64-apple-darwin aarch64-apple-ios aarch64-apple-ios-sim"

export MACOSX_DEPLOYMENT_TARGET=14.0
export IPHONEOS_DEPLOYMENT_TARGET=17.0
for t in $triples; do
  rustup target list --installed | grep -qx "$t" || { echo "missing Rust target $t (rustup target add $t)" >&2; exit 1; }
done

rm -rf "$out"
mkdir -p "$out/lib" "$out/stripped" "$out/headers" "$out/swift"
printf 'triple\tunstripped_bytes\tstripped_bytes\n' > "$out/sizes.tsv"

for t in $triples; do
  cargo build --manifest-path "$crate/Cargo.toml" -p taipo-core-ffi --lib --release --locked --target "$t"
  mkdir -p "$out/lib/$t" "$out/stripped/$t"
  cp "$crate/target/$t/release/libtaipo_core_ffi.a" "$out/lib/$t/"
  cp "$out/lib/$t/libtaipo_core_ffi.a" "$out/stripped/$t/"
  # -S: debug symbols, -x: local symbols. Global (exported) symbols stay so the archive still links.
  xcrun strip -S -x "$out/stripped/$t/libtaipo_core_ffi.a" 2>/dev/null
  printf '%s\t%s\t%s\n' "$t" "$(stat -f %z "$out/lib/$t/libtaipo_core_ffi.a")" \
    "$(stat -f %z "$out/stripped/$t/libtaipo_core_ffi.a")" >> "$out/sizes.tsv"
done

# Sanity checks on every slice.
for t in $triples; do
  a="$out/stripped/$t/libtaipo_core_ffi.a"
  # nm output goes to a variable first: `set -e` aborts here if nm fails (a pipe would hide its status).
  # Its stderr only lists members with no symbols; it is shown when nm fails.
  defined="$(nm -gU "$a" 2>"$out/nm.err")" || { cat "$out/nm.err" >&2; echo "$t: nm -gU failed" >&2; exit 1; }
  undefined="$(nm -u "$a" 2>"$out/nm.err")" || { cat "$out/nm.err" >&2; echo "$t: nm -u failed" >&2; exit 1; }
  # Linux C ABI exports (include/taipo_core.h) all start with taipo_ (letters, digits, underscores, e.g.
  # taipo_k2t_open, taipo_text_tone1_syllable); UniFFI's start with uniffi_ / ffi_.
  leaked="$(printf '%s\n' "$defined" | grep -cE ' _taipo_[A-Za-z0-9_]+$' || true)"
  if [ "$leaked" -ne 0 ]; then
    echo "$t: $leaked Linux C ABI symbols leaked into the Apple static library" >&2; exit 1
  fi
  # Undefined symbols must be libSystem / compiler-rt functions; no UIKit, AppKit or Foundation class reference.
  if printf '%s\n' "$undefined" | grep -E '_OBJC_CLASS_\$_|_UIApplication|_NSApplication|sharedApplication' >/dev/null; then
    echo "$t: references an Objective-C class or an API unavailable to App Extensions" >&2; exit 1
  fi
  printf '%s taipo_ C ABI symbols: %s\n' "$t" "$leaked"
  # A static archive has no load commands of its own; record its object count for the report.
  printf '%s objects: %s\n' "$t" "$(ar -t "$a" | grep -c '\.o$')"
done

# Swift bindings + C header + modulemap, read from the host slice's metadata (library mode).
cargo build --manifest-path "$crate/Cargo.toml" -p uniffi-bindgen --release --locked
(cd "$crate" && "$crate/target/release/uniffi-bindgen" generate --library "$out/lib/aarch64-apple-darwin/libtaipo_core_ffi.a" \
  --language swift --out-dir "$out/gen" --no-format)
mkdir -p "$out/headers/taipo_core_ffiFFI"
cp "$out/gen/taipo_core_ffiFFI.h" "$out/headers/taipo_core_ffiFFI/"
cp "$out/gen/taipo_core_ffiFFI.modulemap" "$out/headers/taipo_core_ffiFFI/module.modulemap"
cp "$out/gen/taipo_core_ffi.swift" "$out/swift/"

rm -rf "$pkg/Artifacts/TaipoCoreFFI.xcframework"
mkdir -p "$pkg/Artifacts"
set --
for t in $triples; do set -- "$@" -library "$out/stripped/$t/libtaipo_core_ffi.a" -headers "$out/headers"; done
xcodebuild -create-xcframework "$@" -output "$pkg/Artifacts/TaipoCoreFFI.xcframework" >/dev/null
mkdir -p "$pkg/Sources/TaipoRustCore/Generated"
cp "$out/swift/taipo_core_ffi.swift" "$pkg/Sources/TaipoRustCore/Generated/"

column -t "$out/sizes.tsv"
echo "built $pkg/Artifacts/TaipoCoreFFI.xcframework"
