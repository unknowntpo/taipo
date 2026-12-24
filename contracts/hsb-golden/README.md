# HSB golden vectors

`vectors.json` is the behavioral source of truth for the Rust port of the Hierarchical Spatial Backoff touch
calibrator (Spec 058, Spec 062). It is written by the Swift `HierarchicalSpatialCalibrator` and replayed by:

| Engine | Runner | Command |
|---|---|---|
| Rust `taipo_core::hsb` | `linux/rust/taipo-core/tests/hsb_golden.rs` | `cd linux/rust/taipo-core && cargo test --test hsb_golden` |
| Rust through UniFFI (Swift caller) | `Tests/TaipoCoreFFITests/SpatialCalibratorParityTests.swift` | `scripts/build-taipo-core-xcframework.sh && swift test --package-path Packages/TaipoCoreFFI` |

`source` records the git ref, commit and file blob the vectors came from. The Swift HSB is not on `main` yet
(branch `ios-1p1-phase2`), so regenerate with `scripts/taipo-core-ffi/gen-hsb-golden.sh [ref]`: it checks the ref out
in a temporary detached worktree, builds `scripts/taipo-core-ffi/hsb-golden-generator/main.swift` against it, and
removes the worktree. A change to the Swift HSB must regenerate this file, and both runners must pass.

## Schema (`schema: 1`)

- `layouts.<name>`: `gridWidth` and `frames` (`[x, y, width, height]` in points, key order = layout index).
- `scenarios[]`: `name`, `config` (`default` | `fourTierResearch`), `steps[]`. Each step has `op`
  (`tap` | `backspace` | `confirm` | `secureConfirm` | `reset`), its inputs (`x`, `y`, `index`, `secure` for a tap),
  the expected `accepted` (observation built) / `returned` / `pending` values. Every 40th step and the last also hold
  `snapshot` (in-memory statistics), `persisted` (what disk gets), and `probes` (decode index, offset in points and
  compensated point at 6 touches, plus `kind: keyOffset` rows).
- `decodeCases[]`: snapshot JSON text → sanitized snapshot. `migrateCases[]`: two-zone values → seeded snapshot
  (`leftDx: "nan"` means NaN).
- Numbers compare with tolerance `1e-9` (relative); both sides call the same libm on Apple, so the observed difference is 0.

## Spatial pipeline and Zhuyin lexicon

`spatial-pipeline.json` records 64 Swift results across 41-key Zhuyin and 36-key English grids.
Each case stores the input, the literal geometric key index, and the ordered soft-key indices and probabilities.
The two layouts include a Swift-trained snapshot and cover calibrated taps, ties, and secure input.

The three `zhuyin-*.tsv` files capture the bundled Swift lexicon. They cover ordered exact candidates for all
1,361 toned syllables, ordered readings for all 13,159 Swift characters, and character order and weight
for the 1,344 syllables used in the nearby-reading grid. The reverse fixture represents the space used for
first tone as `_`.

Regenerate all four files with the Swift oracle:

```sh
TAIPO_REGENERATE_SPATIAL_GOLDEN=1 nice -n 15 swift test -j 2 --filter RustSpatialZhuyinGoldenTests
```

Replay on the Rust verification host:

```sh
cargo test --manifest-path linux/rust/Cargo.toml --locked --release --test spatial_zhuyin_golden -- --nocapture
cargo test --manifest-path linux/rust/Cargo.toml --locked --release --test spatial_zhuyin_golden rz1_morefine_latency -- --ignored --nocapture --test-threads=1
```
