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
- When you change any UI or copy under `iOS/`, follow `docs/adr/007-ios-uiux-and-accessibility-standard.md`
  (contrast is computed, helper hit areas ≥ 24 pt, 「」 quotes, no internal jargon). `IOSUIUXGuardTests` guards it.
- Specs live in `docs/specs/NNN-name/spec.md`; every untagged acceptance ID needs a test named with it.

## Asset durability and visibility

A laptop is a single point of failure. Every durable artifact must live in a pushed git repository or a backed-up store.

- **Public durable** (`Sources/`, `docs/`, `scripts/`, `benchmarks/`): commit to `main`. The public mirror receives it through `scripts/public-sync.sh`.
- **Private durable** (`private/`, excluded by `.public-exclude`): commit and push to the private repository before you close a task.
  Never leave it only in local agent memory, `~/.cache/`, or an unpushed local branch.
  This covers training recipes (`private/training/`), snapshot benchmark scorecards (`private/benchmarks/`),
  research and Forces reports (`private/research/`), private eval sets, and release notes. See `private/README.md`.
- **Secrets and large binaries** (never in git): keep signing keys and certificates (`.p8`, `.p12`) in the Keychain
  with an encrypted password-manager backup. Keep multi-GB weights and datasets in object or volume storage,
  and record their SHA-256 manifests under `private/`.
- **Local agent and scratch memory**: ephemeral working notes only. It is never the sole source of truth for a durable artifact.
