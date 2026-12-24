#!/bin/sh
# Item #232 Phase 1 (Spec 062): regenerates contracts/hsb-golden/vectors.json from the Swift
# HierarchicalSpatialCalibrator at a git ref (default: the ios-1p1-phase2 commit the Rust port follows).
# The ref is checked out read-only in a temporary detached worktree, which is removed at exit.
#   scripts/taipo-core-ffi/gen-hsb-golden.sh [ref]
set -eu
root="$(cd "$(dirname "$0")/../.." && pwd)"
ref="${1:-e43ca21}"
commit="$(git -C "$root" rev-parse --verify "$ref^{commit}")"
blob="$(git -C "$root" rev-parse "$commit:Sources/TaipoIME/HierarchicalSpatialCalibrator.swift")"
work="$(mktemp -d /tmp/taipo-hsb-golden.XXXXXX)"
trap 'git -C "$root" worktree remove --force "$work/src" >/dev/null 2>&1 || true; rm -rf "$work"' EXIT
git -C "$root" worktree add --detach "$work/src" "$commit" >/dev/null
mkdir -p "$work/gen/Sources/gen"
cp "$root/scripts/taipo-core-ffi/hsb-golden-generator/main.swift" "$work/gen/Sources/gen/main.swift"
cat > "$work/gen/Package.swift" <<PKG
// swift-tools-version: 6.2
import PackageDescription
let package = Package(name: "gen", platforms: [.macOS(.v14)],
  dependencies: [.package(name: "Taipo", path: "$work/src")],
  targets: [.executableTarget(name: "gen", dependencies: [.product(name: "TaipoIME", package: "Taipo")],
                              swiftSettings: [.swiftLanguageMode(.v5)])])
PKG
swift build -c release --package-path "$work/gen" --product gen >/dev/null
"$work/gen/.build/release/gen" "$root/contracts/hsb-golden/vectors.json" "$ref" "$commit" "$blob"
