# Composition golden contract

This directory is the single behavioral source of truth for Taipo composition (ADR-008, Proposed).
Two runners read the same files and must pass every active case:

| Engine | Runner | Command |
|---|---|---|
| macOS `CompositionSession` (Swift, v0.1.3) | `Tests/TaipoIMETests/GoldenCompositionContractTests.swift` | `swift test --filter GoldenCompositionContractTests` |
| Linux `Composer` (Rust `taipo-core`, 0.2.1) | `linux/rust/taipo-core/tests/golden_contracts.rs` | `cd linux/rust/taipo-core && cargo test --test golden_contracts` |

Both runners use a deterministic mock model (no weights) and a fresh temporary personal dictionary per case.
They never read the real `user.json`. One run takes well under 2 s.

## Files

- `a-security-privacy.json` … `f-vim-mode.json`: active cases, one file per group. Every `*.json` file in this directory is active, except `pending_divergences.json`.
- `pending_divergences.json`: informational. `divergences` lists real behavior differences between the two engines that wait for an owner ruling; `resolved` keeps the ruled ones with the golden case IDs that now pin them. The runners skip it, so it never breaks CI.
- `mock/default.json`: the mock model. Subdirectories are not read as cases.
- The differential miner lives in `scripts/golden-contracts/` (corpus generator, trace runner, diff).
- The Rust bounded BFS invariant explorer (`linux/rust/taipo-core/src/composer_explore.rs`, `cargo test --lib explore`) walks every reachable `Composer` state from the empty state with a deterministic stub model and checks the global invariants (index safety, empty-state cleanliness, Secure Input, hidden-window click, Red Line B, empty retype slot measured against the state before Backspace, totality, `=` never learns). Its dedup key holds the full personal-dictionary contents (entries, counts and recency order), and the dictionary checks compare contents, not sizes. Default bounds: full alphabet depth 4 and a compact alphabet depth 6, both Vim off and on (about 4 s in a debug build). `TAIPO_BFS_DEPTH` and `TAIPO_BFS_DEEP` raise the bounds for a deeper local run.

## Group file schema

```json
{
  "schema": 1,
  "group": "security-privacy",
  "cases": [ { "...case..." } ]
}
```

## Case schema

| Field | Required | Meaning |
|---|---|---|
| `id` | yes | Unique ID, `<GROUP>-<NN>` (for example `SEC-01`). IDs are never reused. |
| `group` | yes | Group name: `security-privacy`, `numeric-verbatim`, `sentence-navigation`, `homophone-fallback`, `retype-escape`, `vim-mode`. |
| `description` | yes | One sentence: the behavior the case pins. |
| `force` | no | The design force the case protects (for example `Red Line A (Secure Input never learns)`). |
| `control` | no | `positive` or `negative`. Each hard force has at least one of each. |
| `source` | no | Where the case comes from (a `linux/tests/fixtures/composer_cases.json` case, a shipped macOS behavior, a bug). |
| `config` | no | `learning` (bool, default `true`) and `vim_mode` (bool, default `false`). Any other key is an error. |
| `mock_model` | no | Mock file name under `mock/` (default `default`). |
| `steps` | yes | Ordered list of one-key objects (see below). |
| `expect` | yes | Checked after the last step. Same fields as an `expect` step. |

Unknown case keys, step ops and expectation fields fail the run. Runners must not ignore them.

### Steps

| Step | Meaning |
|---|---|
| `{"type": "su3cl3"}` | Press each character as a key. A space is the Zhuyin tone-1 / Space key. |
| `{"key": "Down"}` | Press one named key: `Enter`, `Esc`, `Backspace`, `Up`, `Down`, `Left`, `Right`, `Tab`, `Space`, or one printable character (`2`, `h`, `=`, `-`). |
| `{"flush": true}` | The 150 ms pause elapses: the model answers the Beam=4 request from `mock.beam`. |
| `{"select": 2}` | Click candidate row 2 (1-based). |
| `{"secure": true}` | The focused field enters (or leaves) Secure Input. |
| `{"seed": {"keys": "su3cl3", "text": "妳好"}}` | An established personal memory entry exists before typing. |
| `{"expect": {...}}` | Check the observable state now. |

### Expectations

The fields are the language-neutral observable state. Each runner maps its engine to them.

| Field | Meaning |
|---|---|
| `preedit` | Composition text shown inline (`""` when nothing is composing). |
| `committed` | All non-empty texts committed to the app so far, in order. |
| `candidates_contain` / `candidates_not_contain` | Texts in (or absent from) the current candidate list. |
| `candidates_prefix` / `candidates_first` | The first rows of the current list. |
| `candidate_window_visible` | The candidate window is open. |
| `focus_text` | Text of the focused review range, or `null` when nothing is focused. |
| `user_dict_entries` | Number of entries in the temporary personal dictionary. |
| `learned` | `{"keys": "text"}`: the personal-memory match for `keys` (`null` = none). |
| `handled` | The last key was consumed (`false` = passed through to the app). |

## Rules for writing cases

- Assert at settled points: after `flush`, after a commit, or after a review key. Before the pause reply, the Swift rule engine already shows a conversion and the Rust core shows the raw keys. That difference is recorded in `pending_divergences.json`; it is not a golden behavior.
- Do not compare full candidate lists. The Swift rule engine adds rows (literal Zhuyin, edits) that the Rust core does not have. Use `candidates_contain` and `candidates_first`.
- Never weaken an expectation to make an engine pass. If the engines disagree, move the case to `pending_divergences.json` with both outputs.
- The mock lexicon is synthetic (`mock/default.json`, rows grouped by key). The homophone cases test the mechanism (every lexicon row is listed, including zero-frequency rows), not the size of the shipped 5,652-syllable table.
- Debug-log privacy has no common observable surface, so it is not in this contract. The Rust core writes a commit log; its rule (the log never holds learned text) is tested by the `debug_log_*` cases of `linux/tests/fixtures/composer_cases.json` through `linux/rust/taipo-core/tests/contract.rs`. The Swift session writes no commit log; the closest Swift rule (the typing trace holds no text and writes nothing under Secure Input) is `Tests/TaipoIMETests/TypingTraceTests.swift` KP2, KP6 and KP10.

## Hard forces and their controls

Each hard force has at least one negative control (the forbidden outcome does not happen) and one positive control (the same steps without the guard condition do the normal thing).

| Force | Negative control | Positive control |
|---|---|---|
| Red Line A (Secure Input never learns) | SEC-01, SEC-04, SEC-12, SEC-14, SEC-18 | SEC-02, SEC-03, SEC-13, SEC-19 |
| PD-04 ruling: Secure Input passes every key through | SEC-12, SEC-14 | SEC-13 |
| PD-06 ruling: a click only targets a shown window | SEC-15, SEC-17 | SEC-16 |
| PD-02/PD-03 ruling: typed English token stays #1 and commits verbatim | NUM-11, NUM-12, NUM-13 | NUM-14 |
| PD-05/PD-27 ruling: with nothing focused and no list open (including an empty retype slot), `=` commits without learning and passes through; an open list pages; a focused segment with the list closed consumes it (list visibility: pending PD-31) | NAV-10, NAV-11, NAV-18 | NAV-12 |
| PD-08 ruling: `←` focuses one character, list closed; no hidden pick | NAV-16, SEC-17 | NAV-13, NAV-14, NAV-15 |
| PD-23 ruling: an empty retype slot never deletes, and restores the text before any unconfirmed highlight | RET-10, RET-11, RET-13, RET-14 | RET-12 |
| Red Line B (bare English Enter never learns) | SEC-05, NUM-12, NUM-13 | SEC-06, NUM-14 |
| Only an explicit non-first choice learns | SEC-07 | SEC-11, NAV-03 |
| Learning switch | SEC-08 | SEC-02 |
| Protected digits stay verbatim (normal typing) | NUM-01, NUM-02, NUM-03, NUM-04, NUM-08, NUM-10 | NUM-06, NUM-07 |
| Protected digits stay verbatim (mid-sentence retype) | pending PD-17 (both engines keep the digits; Swift adds a space) | NUM-09 |
| Vim mode never hijacks typing | VIM-01, VIM-05 | VIM-02 |
