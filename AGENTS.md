# Agent notes for Taipo

- Before you explain a typing or candidate bug, reproduce it with the simulator:
  `swift build -c release --product taipo`, then
  `.build/release/taipo trace '<keys>' [--model DIR] [--domain none|mac|ios] [--profile mac|ios] [--mode pause|fast-enter]`.
  Quote its rule-engine, Key2Text B1/B4, `↓`, `Tab`, guard and commit lines as evidence.
- Add a regression case to `Tests/TaipoSimTests/Cases/` and run `.build/release/taipo sim <file>`.
  Use `seedLearned` or `--dirty-memory` for returning-user memory. Do not loosen an expectation to get green.
- Never read the real personal dictionary (`user.json` in Application Support).
  `taipo sim|trace|model` use an empty temporary one. `taipo explain|query|batch` read the real file
  by default, so always pass `--user-dict <temp file>`.
- Never install the app or touch Finder from an agent session.
- Do not add a `Co-Authored-By` trailer to commits.
- Before you commit: run the relevant `swift test --filter ...`, `swift run taipo-dev check-traceability`,
  and `scripts/public-sync.sh --dry-run` (it gates the committed tree; it must report 0 findings).
- Specs live in `docs/specs/NNN-name/spec.md`; every untagged acceptance ID needs a test named with it.
