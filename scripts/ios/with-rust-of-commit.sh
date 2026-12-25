#!/bin/bash
# Builds the Rust core from SOURCE, a copy of one commit, puts it into the worktree ROOT, and then runs COMMAND.
#
#   scripts/ios/with-rust-of-commit.sh SOURCE ROOT COMMAND...
#
# The Rust core is not in git, so a worktree can hold one that was built from another branch. upload-testflight.sh runs
# this as one job of mac-build-queue: a new copy has no old build products, so everything is compiled from SOURCE.
set -euo pipefail
source="$1" package="$2/Packages/TaipoCoreFFI"
built="$source/Packages/TaipoCoreFFI"
shift 2
parts=(Artifacts/TaipoCoreFFI.xcframework Sources/TaipoRustCore/Generated)

unset CARGO_TARGET_DIR RUSTFLAGS CARGO_ENCODED_RUSTFLAGS
"$source/scripts/build-taipo-core-xcframework.sh"
for part in "${parts[@]}"; do
  rm -rf "${package:?}/$part"
  mkdir -p "$package/${part%/*}"
  cp -R "$built/$part" "$package/$part"
done

"$@"

for part in "${parts[@]}"; do
  diff -rq "$built/$part" "$package/$part" >&2 || { echo "ERROR: the Rust core changed during the build: $package/$part" >&2; exit 1; }
done
