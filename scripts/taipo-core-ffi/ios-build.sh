#!/bin/sh
# Spec 062 UF7, UF10, UF29: builds the real app and TaipoKeyboard extension twice per platform, without and with
# TaipoCoreFFI.xcframework, and records the Mach-O sizes of TaipoKeyboard and of the TaipoRustCore framework that the
# app and the keyboard share. No signing, no install, no upload. Fails on any linker warning.
#   scripts/build-taipo-core-xcframework.sh && scripts/taipo-core-ffi/ios-build.sh
# base = scripts/ci-ios-sim/project.yml (shipping iOS/project.yml, no iOS/Vendor/); ffi = scripts/taipo-core-ffi/ios-project.yml.
# Output: .build/taipo-core-xcframework/ios/sizes.tsv (DerivedData under $TMPDIR).
set -eu
root="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$root"
test ! -e iOS/Vendor || { echo "ios-build.sh: iOS/Vendor/ exists; this build uses the no-model CI overlay" >&2; exit 1; }
test -d Packages/TaipoCoreFFI/Artifacts/TaipoCoreFFI.xcframework || { echo "run scripts/build-taipo-core-xcframework.sh first" >&2; exit 1; }
out="$root/.build/taipo-core-xcframework/ios"
dd="${TMPDIR:-/tmp}/taipo-core-ffi-ios"
mkdir -p "$out"
tree() { { git diff -- iOS; git ls-files --others --exclude-standard -- iOS; } | shasum -a 256; }
before="$(tree)"
xcodegen generate --quiet --spec scripts/ci-ios-sim/project.yml
xcodegen generate --quiet --spec scripts/taipo-core-ffi/ios-project.yml
test "$(tree)" = "$before" || { echo "ios-build.sh: xcodegen changed files under iOS/" >&2; exit 1; }

printf 'arm\tplatform\tbinary\tbytes\tstrip_x_bytes\tuniffi_symbols\n' > "$out/sizes.tsv"
for arm in base ffi; do
  case $arm in
    base) proj=scripts/ci-ios-sim/TaipoiOS.xcodeproj ;;
    ffi) proj=scripts/taipo-core-ffi/TaipoiOS.xcodeproj ;;
  esac
  for plat in iphoneos iphonesimulator; do
    case $plat in
      iphoneos) set -- -destination 'generic/platform=iOS' ;;
      iphonesimulator) set -- -destination 'generic/platform=iOS Simulator' ARCHS=arm64 ONLY_ACTIVE_ARCH=NO ;;
    esac
    log="$out/$arm-$plat.log"
    xcodebuild clean build -project "$proj" -scheme Taipo -configuration Release "$@" \
      -derivedDataPath "$dd/$arm" CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO > "$log" 2>&1 \
      || { grep -E 'error:' "$log" | sort -u | head -20 >&2; echo "ios-build.sh: build failed, see $log" >&2; exit 1; }
    warnings="$(grep -c 'ld: warning' "$log" || true)"
    test "$warnings" = 0 || { echo "ios-build.sh: $warnings linker warnings, see $log" >&2; exit 1; }
    app="$dd/$arm/Build/Products/Release-$plat/Taipo.app"
    for name in TaipoKeyboard TaipoRustCore; do
      case $name in
        TaipoKeyboard) bin="$app/PlugIns/TaipoKeyboard.appex/TaipoKeyboard" ;;
        TaipoRustCore) bin="$app/Frameworks/TaipoRustCore.framework/TaipoRustCore" ;;
      esac
      xcrun strip -x -o "$out/$arm-$plat-$name.stripped" "$bin" 2>/dev/null
      syms="$(nm "$bin" | grep -c ' T _uniffi_taipo_core_ffi_fn' || true)"
      printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$arm" "$plat" "$name" "$(stat -f %z "$bin")" \
        "$(stat -f %z "$out/$arm-$plat-$name.stripped")" "$syms" >> "$out/sizes.tsv"
      otool -L "$bin" | tail -n +2 | awk '{print $1}' | sort > "$out/$arm-$plat-$name-dylibs.txt"
      case $arm-$name in
        ffi-TaipoRustCore) test "$syms" -gt 0 || { echo "ios-build.sh: no Rust code in TaipoRustCore ($plat)" >&2; exit 1; } ;;
        *) test "$syms" = 0 || { echo "ios-build.sh: unexpected Rust code in $arm $name ($plat)" >&2; exit 1; } ;;
      esac
      if [ "$arm" = ffi ]; then
        # The generated binding adds only the Concurrency library of iOS itself, which the keyboard already loads.
        grep -qx /usr/lib/swift/libswift_Concurrency.dylib "$out/base-$plat-TaipoKeyboard-dylibs.txt"
        added="$(comm -13 "$out/base-$plat-$name-dylibs.txt" "$out/ffi-$plat-$name-dylibs.txt" | grep -vx /usr/lib/swift/libswift_Concurrency.dylib || true)"
        test -z "$added" || { echo "ios-build.sh: Rust added a dynamic dependency to $name ($plat): $added" >&2; exit 1; }
      fi
    done
  done
done
column -t "$out/sizes.tsv"
