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
- `pending_divergences.json`: informational. `divergences` lists real behavior differences between the two engines that wait for an owner ruling; `resolved` keeps the ruled ones with the golden case IDs that now pin them. The runners do not treat it as active cases. One exception: for the entries that use `mock/keep-after-pick.json` (PD-33 to PD-36), each runner checks its own recorded output, so the record stays true until a ruling.
- `ios/`: Spec 078 iPhone and shared-core cases (`ios/cases.json`) and their Swift differences (`ios/pending_divergences.json`), with the mock `mock/ios.json` (it adds `forced`: `<prefix>|<keys>` → continuations). The Mac runners above do not read subdirectories. Runners: `Tests/TaipoIMETests/GoldenIOSCompositionContractTests.swift` (Swift, current behavior) and `linux/rust/taipo-core/tests/composition_v2_golden.rs` (CompositionCore v2). The step and expectation schema is in `docs/specs/078-composition-core-v2/spec.md` (private) and repeated in `ios/README.md`.
- `mock/default.json`: the mock model. Subdirectories are not read as cases.
- `mock/keep-after-pick.json`: the mock model of NAV-19 to NAV-29 and PD-33 to PD-36. Its lexicon prefers a different character than the shown sentence, so a re-decode of shown text is visible.
- The differential miner lives in `scripts/golden-contracts/` (corpus generator, trace runner, diff).
- The persona property tester (`scripts/golden-contracts/prop_diff.py`, unit tests `scripts/test_prop_diff.py`) generates seeded sequences from five synthetic personas, traces them on both engines and checks five invariants at every step. See "Persona property tester" below. It uses `mock/persona.json`, which `prop_diff.py mock` generates.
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
| `preedit` | Composition text shown inline (`""` when nothing is composing). The iPhone cases add `preedit_starts_with` and `preedit_not_contain` for undecoded tails (see `ios/README.md`). |
| `committed` | All non-empty texts committed to the app so far, in order. |
| `candidates_contain` / `candidates_not_contain` | Texts in (or absent from) the current candidate list. |
| `candidates_prefix` / `candidates_first` | The first rows of the current list. |
| `candidate_window_visible` | The candidate window is open. |
| `focus_text` | Text of the focused review range, or `null` when nothing is focused. |
| `user_dict_entries` | Number of entries in the temporary personal dictionary. |
| `user_dict_rows` | Every entry of the temporary personal dictionary as `["keys", "text"]`, sorted. Use it when a case must show what was written, not only how many entries there are. |
| `learned` | `{"keys": "text"}`: the personal-memory match for `keys` (`null` = none). |
| `handled` | The last key was consumed (`false` = passed through to the app). |

## Rules for writing cases

- Assert at settled points: after `flush`, after a commit, or after a review key. Before the pause reply, the Swift rule engine already shows a conversion and the Rust core shows the raw keys. That difference is recorded in `pending_divergences.json`; it is not a golden behavior.
- Do not compare full candidate lists. The Swift rule engine adds rows (literal Zhuyin, edits) that the Rust core does not have. Use `candidates_contain` and `candidates_first`.
- Never weaken an expectation to make an engine pass. If the engines disagree, move the case to `pending_divergences.json` with both outputs.
- The mock lexicon is synthetic (`mock/default.json`, rows grouped by key). The homophone cases test the mechanism (every lexicon row is listed, including zero-frequency rows), not the size of the shipped table (Spec 078 CC17 checks the shipped `zh.tsv`: at least 14,345 single-character rows on 1,344 single-syllable keys).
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
| Spec 036 Behavior 17: after a pick, later keys change only what is typed from then on; only the user's own change is learned (a model reply that changes another character: pending PD-33; one Backspace: pending PD-34; the learned keys: pending PD-35) | NAV-19, NAV-20, NAV-21, NAV-22, NAV-24 | NAV-25 |
| Spec 036 Behavior 17: a punctuation mark keeps the shown text like a pick does, and a mark alone never learns; deleting the mark at once is an undo and brings back the candidates, checked right after the deletion (a mark deleted after more typing: pending PD-36) | NAV-26, NAV-28, NAV-29 | NAV-27 |
| PD-23 ruling: an empty retype slot never deletes, and restores the text before any unconfirmed highlight | RET-10, RET-11, RET-13, RET-14 | RET-12 |
| Red Line B (bare English Enter never learns) | SEC-05, NUM-12, NUM-13 | SEC-06, NUM-14 |
| Only an explicit non-first choice learns | SEC-07 | SEC-11, NAV-03 |
| Learning switch | SEC-08 | SEC-02 |
| Protected digits stay verbatim (normal typing) | NUM-01, NUM-02, NUM-03, NUM-04, NUM-08, NUM-10 | NUM-06, NUM-07 |
| Protected digits stay verbatim (mid-sentence retype) | pending PD-17 (both engines keep the digits; Swift adds a space) | NUM-09 |
| Vim mode never hijacks typing | VIM-01, VIM-05 | VIM-02 |

## Persona property tester

`python3 scripts/golden-contracts/prop_diff.py run` builds both runners, runs 100 sequences for each of five personas (seed 272) and exits 1 on any failure. The same seed always gives the same sequences.

| Invariant | Rule |
|---|---|
| INV-1 | No personal-dictionary write and no commit under Secure Input. A composition that a key or click touched under Secure Input never learns, also after Secure Input turns off. |
| INV-2 | A bare English token committed with Enter, without a click, digit or Space pick on an open list, is not learned. |
| INV-3 | A click while the candidate window is hidden changes no text, commits nothing and learns nothing. |
| INV-4 | Esc commits nothing and learns nothing. Esc or Enter on an empty retype slot restores a text that was shown before. |
| INV-5 | Both engines show the same state. Each tolerated difference is one entry of `ALLOWED`: an open ID of `pending_divergences.json`, the fields that may differ and the outcome both engines must show. `prop_diff.py allowlist` prints them. |

- A difference that no entry allows is `unclassified`. A difference in a ruled family (`resolved`) is a `regression`. Both fail the run.
- When the owner rules on an ID, remove it from `ALLOWED`. A unit test fails if an allowed ID is not open.
- Before the model answers, the Rust preview may differ only while it shows exactly the typed keys. After a pause that the mock answers, nothing is tolerated. The core never asks the model for protected digits, so there only the first row may differ.
- One commit may raise `user_dict_uses` by at most one, also inside an allowed difference.
- Each failure is shrunk until removing any one step or config field loses it, and is written as a case file in this schema. `prop_diff.py replay <file>` runs it again.
- Every trace row also has `user_dict_uses` (the sum of the entry counts), so a repeated write to an existing entry is visible. It is not an expectation field.

Open findings of the default run (seed 272, 500 sequences). That run has 0 violations of INV-1 to INV-4; other seeds have one kind, described below the table. They are not in `pending_divergences.json` yet, so the run exits 1 until they are ruled or recorded. The files are in `scripts/golden-contracts/prop_findings/`.

| File | Keys | Swift | Rust |
|---|---|---|---|
| `prop-03.json` | `su3cl3` `rex` `=` (no pause) | commits the raw keys `su3cl3rex`: `Key2TextPolicy.finishBeforeCommit` waits for the model on Enter, punctuation and Tab, not on `=` | commits `你好rex` |
| `prop-02.json` | `ji3` `cat` ← (no pause) | focuses the raw keys `ji3cat`; Enter then commits them | converts first, focuses `我` |
| `prop-04.json` | `hk4g4` `rex` ↓ (no pause) | opens a list with only the raw keys | converts first |
| `prop-01.json`, `prop-07.json` | ↓ on the last row of a sentence or character list | stays | wraps to the first row |
| `prop-05.json` | `cl3` ← `-` | keeps the list closed | opens the list (PD-31 records only `=`) |
| `prop-06.json`, `prop-08.json` | Vim mode: click on a sentence row | confirms the row and keeps composing | commits |
| `prop-11.json` | `ji3` ↓ ↓ Esc (the highlight moved first) | closes the list and goes back to row 1, `我` | clears the text (PD-24 records only an unmoved highlight) |
| `prop-12.json` | `https://taipo.dev` and a pause | row 1 is `//taipo.dev`, the text is still the typed URL | row 1 is the typed URL |

Check with the real model and lexicon (`taipo trace`, Mac profile, no pause): `su3cl3rex` `=` commits `你好x`, and with a pause first it commits `你好 rex`, so `prop-03.json` is a real text loss on macOS. `ji3cat` ← Enter commits `我 cat`, so the raw keys of `prop-02.json` come from the small mock lexicon. `prop-04.json` has the same mock cause and was not checked with the real model. `https://taipo.dev` with a pause commits `https:/taipo.dev` (one slash is lost), so `prop-12.json` points at a real text loss on macOS.

Seeds 1 to 4 also break the literal INV-4 rule, the same way on both engines (`prop-09.json` Swift, `prop-10.json` Rust): `su3cl3` ↓ ↓ ← Backspace Enter commits `妳好` and learns it. The write comes from the sentence row picked before the retype: the same keys without Backspace learn it too, and without the second ↓ nothing is learned. The check stays strict until the owner rules whether an empty retype slot must also cancel that earlier pick.

Limits:

- INV-5 stops at the first real difference of a sequence, because later states are not comparable. The report counts the compared steps. INV-1 to INV-4 check the whole sequence on each engine.
- Secure Input that turns on and off with no key or click in between is PD-30, an open ruling. INV-1 does not count it.
- The schema has no step for a reset or for a Vim mode change inside a sequence. The personas use two Esc presses, and Vim mode for a whole sequence.
