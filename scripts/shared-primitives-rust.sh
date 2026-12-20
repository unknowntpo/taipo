#!/bin/sh
# Spec 070: builds the Rust library of the shared primitives and compares it with the Swift code.
#
#   scripts/shared-primitives-rust.sh            build, then run the Swift tests with the library required
#   scripts/shared-primitives-rust.sh --build    build only
#
# Output: rust/taipo-shared-primitives-ffi/target/release/ (gitignored). The root Swift package never links it.
set -eu
root="$(cd "$(dirname "$0")/.." && pwd)"
nice -n 15 cargo build --manifest-path "$root/rust/taipo-shared-primitives-ffi/Cargo.toml" --release --locked -j 2
[ "${1:-}" = "--build" ] && exit 0
cd "$root"
TAIPO_SHARED_RUST_REQUIRED=1 nice -n 15 swift test -j 2 --filter 'TaipoKey2TextTests.SharedPrimitives'
