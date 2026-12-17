# Spec 056: Linux v0.2.1 — bundled typing model and desktop review mode

Status: Implemented (local branch, not released)
Date: 2026-12-17
Traceability: Linux tests (Rust `cargo test`, Python `pytest`); not scanned by `taipo-dev check-traceability`, which reads Swift tests only.
Builds on: linux/INSTALL-UX.md, Spec 019 (public sync), macOS `CompositionSession.swift` and `ReviewSettings.swift`

## Intent

A Linux user installs `taipo-ibus_*.deb` (double-click or `install.sh`) and types at once. They never
download or pick a `.tpk` file, the same as with the macOS DMG. After a sentence appears, the user
fixes one word or one character in place, with the macOS desktop keys, on IBus and on Fcitx5.

## Evidence

- v0.2.0 shipped a weight-free package. `install.sh` downloaded a separate `.tpk` from the release,
  and the settings app showed download and 「選擇 .tpk 檔」 controls.
- v0.2.0 Left/Right paged the candidate list. There was no way to change one character of a sentence
  except to delete it and type it again.

## Example

Keys `su3cl3`, Beam rows 你好, 妳好. Left focuses 好. Down lists 好, 郝 (all exact homophones of
`cl3`). Down highlights 郝. Left walks to 你 and keeps 郝. The digit 2 picks 妳. Enter commits 妳郝.
Contract case: `review_left_focus_down_homophones_drill_and_edit`.

## Behavior

1. `build-deb.sh` without `--bundle-model` builds a weight-free package (git and public CI). With
   `--bundle-model FILE.tpk` (TPK1 header checked), the package adds
   `/usr/share/taipo/models/taipo-typing.tpk` and `/usr/share/doc/taipo-ibus/MODEL_LICENSE.md`, and the
   `copyright` file adds a `Files: usr/share/taipo/models/*` stanza (proprietary, not Apache-2.0).
2. The Debian descriptions of `taipo-ibus` and `fcitx5-taipo` name no internal model, weight format or
   quantization. They say whether the offline typing model is included.
3. Model lookup, the same in `paths.rs::k2t_pack` and `setup_cli.find_pack`: `TAIPO_K2T_PACK`, then
   the user's pack (`<root>/models/k2t-v42-<variant>.tpk`, `~/.local/share/taipo/k2t/k2t-v42-<variant>.tpk`,
   int8 fallback), then the bundled `taipo-typing.tpk` (`TAIPO_SYSTEM_MODEL_DIR`, else
   `<root>/../../share/taipo/models`, else `/usr/share/taipo/models`). An empty variable counts as unset.
4. `taipo-setup doctor` reports 「離線模型：已內建就緒」 for the bundled model. The settings app then hides
   the download and `.tpk` buttons and the model-precision row.
5. `install.sh` installs only the SHA-256-checked packages. It installs a model only for an explicit
   developer `--model-path FILE` or `--model-url URL`.
6. Review mode, native core only (`composer.rs`; the Python fallback engine keeps Left/Right paging):
   - Left focuses the last segment; Left/Right move between segments; Right past the last one leaves
     review and keeps the edits. A segment is a run where a Beam row differs, else one character.
   - Down/Up/Tab open and step the focused list. On one character the list holds every exact
     single-syllable homophone. With a list open, Left/Right walk single characters.
   - `-`/`=` and PgUp/PgDn page any open list. 1–9, Space and a click replace only the focused range
     and lock it by its key range. Locks survive more typing where the new sentence aligns the same keys.
   - Backspace retypes the focused range in place; Space (after a tone key), Down or Left/Right
     re-embed it; Esc cancels. Esc otherwise closes the list, then leaves the focus.
   - `vim_mode` (config, default off; settings switch 「改字模式啟用 Vim 鍵位」) works only with a focus
     or an open list: h/l = Left/Right, j/k = Down/Up, Tab jumps to the next ambiguous segment,
     Space/Enter commit.
   - Locks also apply to a fast Enter (the greedy sentence, before the next Beam reply), to the cached
     preedit and to the reopened sentence list: what commits is what review showed. Rows that become
     equal once the locks apply are shown once.
   - Down/Tab or Left/Right pressed before the candidates arrive wait for them: the list opens, or the
     first Left focuses, on arrival. Until then the list is not shown, so Vim keys type, and Space,
     digits and clicks never pick from an older list. A click is accepted only on a shown list. A second reply for the same keys is ignored once
     a focus or a retype exists.
   - With `TAIPO_LOG_TEXT=1`, a commit that used the personal dictionary anywhere (a retyped piece, a
     picked range whose keys have an entry, or candidates for keys with an entry, kept until reset even
     when a retype changes the keys) logs neither keys nor text.
7. The focused range reaches the adapters through `taipo_core_preedit_focus` (char offsets). IBus draws
   it with a background attribute; Fcitx5 with `TextFormatFlag::HighLight`.

## Acceptance

### Behavior
- L1: weight-free package by default → `tests/test_build_deb.py::test_weight_free_package_by_default`.
- L2: bundled package contents, license and clean description → `test_bundled_model_package`,
  `test_fcitx5_package_description_is_clean_and_versions_match`; a file without a TPK1 header is
  refused → `test_bundle_model_rejects_a_file_that_is_not_a_pack`.
- L3: lookup order → Rust `tests/system_model.rs`; Python `test_bundled_model_is_found_and_reported_ready`,
  `test_bundled_model_next_to_the_install_root`.
- L4: settings app with the bundled model → `test_setup_card_bundled_model_hides_manual_import`;
  Vim switch default off and saved → `test_settings_window_headless_broadway`.
- L5: `install.sh` fetches no `.tpk` → `test_install_sh_installs_only_the_packages_by_default`,
  `test_install_sh_end_to_end_prefix` (bundled package: no user pack is written).
- L6: review mode → contract cases with `"impls": ["rust"]` (`review_*`, `vim_*`,
  `paging_equal_minus_page_relative_digit`, `debug_log_omits_*`) and `composer::tests` (asynchronous
  replies: `pending_list_*`, `space_never_commits_a_stale_list`, `early_left_*`, `duplicate_reply_*`).
- L7: focus through the C ABI → `fcitx5/tests/test_session.cpp` `reviewFocus`; IBus `tools/ibus_e2e.py`
  review checks (opt-in `TAIPO_E2E=1`).
- L8: [deploy] a real bundled package on a Linux machine: the engine log names the bundled model, and
  the private ibus-daemon E2E passes (`TAIPO_E2E_EXPECT_MODEL`).
