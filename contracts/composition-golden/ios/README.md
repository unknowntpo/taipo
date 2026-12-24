# iPhone and shared-core golden cases (Spec 078)

`cases.json` uses the case schema of the parent README with these additions.

The golden `Driver` uses the `ReplaceAfterDecode` memory applier (Spec 078 第 6 節), the current Swift behavior.

Config keys: `profile` (`ios` or `mac`), `segment_prefix` (the 「分段上字」 setting, default `false`), `learning` (default: on for `mac`, off for `ios`).

| Step | Meaning |
|---|---|
| `{"confirm": true}` | Send the whole draft (Mac Enter, iPhone 確認 or the first cell). |
| `{"lock": "我"}` | Tap the segment chip with this text (lock the prefix, send nothing). |
| `{"homophone": "握"}` | Tap the homophone chip of the first unlocked character. The object form `{"homophone": {"text": "髮", "end_check": "reject_first"}}` adds `end_check` (see below). |
| `{"pick": {"at": 1, "text": "沒"}}` | In the character picker, replace grain `at` (1-based) with `text`. A pick of the last grain with 「分段上字」 on, and a homophone tap when only the last grain is unlocked, are an end-of-draft send (Spec 078 第 3 節 末格自動送出): see below. `end_check` on such a pick or homophone tap plays a refused field check (see below). |
| `{"choose": "LINE"}` | Tap the candidate row with this text. |
| `{"flick": "left"}` | Spacebar swipe (`left`, `right`, `up`, `down`): jump to a suspicious character (`Flick`). |
| `{"step": "left"}` | One-character move (`left`, `right`): iPhone hold-and-slide, Mac ←/→ (`Step`). |
| `{"segment_prefix": false}` | The 「分段上字」 setting changes while composing (Spec 062 TG5). |
| `{"secure": true}` | The field enters (`true`) or leaves (`false`) Secure Input. |
| `{"seed": {"keys": "cl3", "text": "樂"}}` | The runner writes this entry into the store directly, once, not through the core (Rust `PersonalMemory::record`). |
| `{"forget": {"keys": "cl3", "text": "樂"}}` | The settings screen deletes the one entry with these keys and text (NFC comparison) by its `entry_id` and leaves a tombstone (Rust `PersonalMemory::forget(entry_id, true, None)`). The case fails unless exactly one entry matches. |
| `{"reload": true}` | A restart between drafts: the store is read again from the same user.json (Rust `PersonalMemory::reload`; Swift opens a new `Decoder` on the same file). Tombstones and entries on disk stay. |
| `{"pause": true}` | The pause timer fires (`Pause`), but the runner holds back the answer of the `Decode` it causes. |
| `{"deliver": true}` | The held answer arrives now, as a `DecodeReply` with the `id` of the request it was made for (a late answer, also after `fail` or a cancel). The case fails if nothing is held. |
| `{"pick": {"at": 2, "text": "每", "hold": true}}` | As `pick`, but the runner holds back the answer of the `Recompute` it causes until `deliver`. The case fails if the pick sends no `Recompute`. |
| `{"confirm_hold": true}` | As `confirm`, but the runner holds back the answer of the `CommitWait` it causes until `deliver`. The case fails if Confirm sends no `CommitWait`. |
| `{"fail": true}` | The adapter sends `DecodeFailed` with the `id` of the held request (its timeout, a model error, or a late answer it dropped, Spec 078 A8). The request stays held, so a later `deliver` sends its answer with the same `id`. The case fails if nothing is held. |
| `{"field_lost": true}` | The adapter's field check finds another field: `FieldLost` (Spec 078 A8). |
| `{"send_picked": "last"}` | The adapter sends `SendPicked` again with the token of the last `SendReady` (a repeated or late answer). The core must change nothing and send no effect. |
| `{"snapshot": "name"}` | Saves the observed state under this name, for `same_as`. |

| Expectation | Meaning |
|---|---|
| `locked_text` | Text of the locked (confirmed) prefix, `""` when none. |
| `keys` | The raw keys of the draft. |
| `segments_contain` | Segment chips shown now (`[]` = none). |
| `framed_text` / `caret` | The framed grain (`null` = no frame); caret position in grains. |
| `entries` | The exact store content as `[keys, text]` pairs, in any order: the observable effect of every `Learn`. |
| `held` | The request the runner holds now as `{"purpose": "Pause" \| "Recompute" \| "CommitWait", "forced_prefix": text or null}`; `null` = nothing held. |
| `held_stale` | `true`: the core no longer waits for the held request's `id` (an answer for it changes nothing). |
| `held_cancelled` | `true`: the core sent `CancelDecode` with the held request's `id`, and no longer waits for it. The Swift runner has no `CancelDecode` and checks that the request is no longer current (the session refuses an answer for it). |
| `same_as` | `"name"`: `preedit`, `committed`, `candidates`, `segments`, `locked_text` and `keys` equal the `snapshot` of that name. |
| `preedit_starts_with` | The inline text starts with this text (the settled prefix). Use it after a Backspace that leaves undecoded keys, whose display may be raw keys or a conversion (Spec 078 CC3; IOS-40 to IOS-44). |
| `preedit_not_contain` | None of these texts appears in the inline text (for example 辦 must not come back, IOS-40, IOS-41). |
| `learned` | `{keys: text}`: the store's best match for these keys (`PersonalMemory::best_match(keys, "")`; `null` = none). A stored entry is not always a match: see Spec 078 第 6 節 學習生效條件 (single-character entries need 3 uses on 2 days). |

End-of-draft send. The core answers the last-grain `pick` or `homophone` with exactly one `SendReady{token, kind: EndOfDraft}`, plus the `CancelDecode{id}` it must send for each request still waiting, and keeps the draft (Spec 078 第 3 節 末格自動送出). The golden runner plays the adapter (Spec 078 A8 point 4) in the same step:
1. It fails the case unless that answer has exactly one `SendReady` with `kind == EndOfDraft`, `send_wait` shows the same `token` and `kind`, the draft is still there, and the answer has no `Decode`, no `Commit` and no other effect except the needed `CancelDecode`. A direct `Commit` without `SendReady` fails the case, so a core cannot skip the second check; a `SendReady` with `kind: Confirm` fails it too, so a core cannot hand the adapter the wider Confirm check.
2. Without `end_check` the strict check passes: the runner sends `SendPicked{token}` at once, and the core must answer with one `Commit` of the draft as shown, no `CommitWait`, and an empty draft. Then the runner sends `SendPicked{token}` once more, and the core must change nothing and send no effect (the token is spent) (IOS-11, IOS-24).
3. `"end_check": "reject_first"`: the first check, before the tap enters the core, fails. The runner does not send `PickCharacter` or `TapHomophone`; nothing changes (IOS-36, IOS-37).
4. `"end_check": "reject_second"`: the runner sends the tap, checks point 1, then answers `SendRejected{token}`. The core keeps the draft with the picked character and sends nothing. A later `send_picked` with that token changes nothing (IOS-36, IOS-37).

Confirm send. A `CommitWait` ends with its answer (`deliver`, or the runner's own answer in a plain `confirm`), a timeout (`fail`), or `segment_prefix: false` during it. The core then answers with exactly one `SendReady{token, kind: Confirm}` and no `Commit`. The runner plays the send check (Spec 078 A8 point 2) as passed: it sends `SendPicked{token}` in the same step, expects one `Commit`, and then checks that the same token again changes nothing (IOS-31, IOS-38, CASE-01). A `confirm` with no undecoded keys commits at once, with no `SendReady` (IOS-08: its keys are decoded and no key follows).

A check that finds another field (`FieldLost`) or a password field (`SetSecure(true)`) is played by `field_lost` and `secure`, not by `end_check`. The Swift runner has no `SendReady`: the Swift send lives in `iOS/Keyboard/KeyboardViewController.swift` (`maySendPickedSentence`, `sendPickedSentence`) and `InlineDraftCoordinator.swift` (`maySendPick`), which `swift test` cannot build, so IOS-11 and IOS-24 are recorded as `test-scope` (IPD-01, IPD-15), and `end_check` and `send_picked` are unreachable (IPD-23, IPD-24).

The mock model may give `scores`: the confidence margin of each grain for one answer, keyed `<keys>|<text>`. An answer without an entry has no scores, so it has no suspicious characters.

`pending_divergences.json` lists every case the shipped Swift session does not pass, with its exact Swift output and every failure message by step (`step_failures`), or `"unreachable"` with the first step Swift cannot run (`unreachable_at`; the step lives in `iOS/Keyboard/`, which `swift test` cannot build). A failure before that step is never recorded away: CC20 refuses it. Each entry has a `kind`: `test-scope`, `swift-defect`, `new-behavior` or `dependent-gap` (with `depends_on`). No entry is a Rust exemption: every entry has `rust_v2: "must-pass"`, and the Rust runner does not read the file. Swift behavior is never changed to match.
