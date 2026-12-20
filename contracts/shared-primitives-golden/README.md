# Shared primitives golden contract

Spec 070. Two runners read the same files and must pass every case:

| Engine | Runner | Command |
|---|---|---|
| Swift (`TaipoCore`, `TaipoKey2Text`) | `Tests/TaipoKey2TextTests/SharedPrimitivesGoldenTests.swift` | `swift test --filter SharedPrimitives` |
| Rust (`taipo-core`) | `linux/rust/taipo-core/tests/shared_primitives_golden.rs` | `cd linux/rust && cargo test --test shared_primitives_golden` |

- `digit-guard.json`: `PureDigitVerbatimGuard`.
- `key-codec.json`: `KeyTokenizer`, `ByteLevelDecoder` and `ByteLevelBPEEncoder` over a small synthetic vocabulary.
  `encode_keys_swift_only` holds keys that Swift counts as one `Character` and Rust as several scalars. Rust must reject them.
- `scoring.json`: logit top-k, the Beam loop over `logits[position][last token][next token]`, and `Key2TextScoring`.

`expect` always comes from the Swift code. To add a case, write its input fields and run
`TAIPO_GOLDEN_REGEN=1 swift test --filter SharedPrimitives`, then review the diff.

Strings compare byte for byte. Numbers may differ by a relative `1e-12`, because `pow`, `exp` and `log` round their last bit
differently between math libraries. Non-finite numbers are the strings `"nan"`, `"inf"` and `"-inf"`.
Do not start a string with U+FEFF: `JSONSerialization` drops it. The live tests cover that input.
