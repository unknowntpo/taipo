# macOS release checklist

Use this list for every macOS release (for example `v0.1.2`). Do the three layers in order. Do not tag or publish a release until all three pass.

## Layer 1: automated gate

Run these commands from the repository root. Each one must pass.

```bash
python3 scripts/check-release-consistency.py
swift test --no-parallel
swift run taipo-dev check-traceability
swift run taipo-dev render-test-plan --check
node --check site/app.js
scripts/public-sync.sh --dry-run
```

`scripts/check-release-consistency.py` checks five things:

- The version in `Packaging/Info.plist`, `Packaging/Settings-Info.plist`, the default `VERSION` in `scripts/release-macos-dmg.sh`, and the first `## v<version>` heading of `CHANGELOG.md` are the same. A date may follow the heading, for example `## v0.1.2（2026-12-14）`. That `CHANGELOG.md` section has entries. Every `v<version>` in `README.md` is the same version.
- `site/index.html` and `site/app.js` have the same Chinese and English i18n keys, and no value is empty. An active (not commented-out) Cloudflare Web Analytics beacon `<script>` is present.
- `LICENSE`, `MODEL_LICENSE.md`, `NOTICE` and `THIRD_PARTY_NOTICES.md` carry the required notices.
- Sparkle (Spec 050 Behavior 14): `Packaging/Settings-Info.plist` has `SUFeedURL` `https://taipo.dev/appcast.xml`, a 32-byte `SUPublicEDKey`, and automatic checks on. Both plists have a numeric `CFBundleVersion`. Every item in `site/appcast.xml` has `sparkle:version`, `sparkle:shortVersionString`, `sparkle:edSignature` and `length`.
- `README.md`, `CHANGELOG.md`, the site, `NOTICE`, `THIRD_PARTY_NOTICES.md`, `MODEL_LICENSE.md` and this checklist contain no stale or confidential phrase. Confidential phrases are listed in `private/release-forbidden-phrases.txt`, which never reaches the public repository.

CI runs the gate on every pull request. `scripts/release-macos-dmg.sh` runs it before it builds.

The default run does not compare the site's download version, because `site/` keeps the previous DMG until the new one is notarized and uploaded. Step 3 of "After the DMG is notarized" runs that comparison.

### Sparkle key check

`scripts/release-macos-dmg.sh` runs `scripts/check-sparkle-key.sh` before it builds. The check fails unless `SUPublicEDKey` equals the public key of the Keychain account `taipo-sparkle` and verifies a `sign_update` signature. The private key exists only in the release Mac's login Keychain; never commit it.

### Signing key rotation and backup

**Sparkle EdDSA private key (Keychain account `taipo-sparkle`)**

- Do not rotate this key on a schedule. Every installed copy of Taipo checks updates against the `SUPublicEDKey` it shipped with, so a new key breaks automatic updates for those installs.
- Export the key with `generate_keys --account taipo-sparkle -x <file>` and store it in an encrypted password-manager entry. Delete the exported file afterwards.
- Before every release, confirm that the encrypted backup exists and that its public key equals `SUPublicEDKey`.

**App Store Connect API key (`.p8`)**

The same key is used for macOS notarization and iOS TestFlight uploads. It is stored in two places: the login Keychain items `taipo.asc.key_id`, `taipo.asc.issuer_id` and `taipo.asc.p8_b64`, and `~/.appstoreconnect/private_keys/AuthKey_<KEY_ID>.p8` for iOS.

- Rotate the key every 12 months. Create the new key in App Store Connect, replace both stored copies, run one notarization and one TestFlight upload, then revoke the old key.
- Revoke the key at once if you suspect it was exposed, then create a new one the same way.
- If the release Mac also runs a self-hosted CI runner as the same user, open `taipo.asc.p8_b64` in Keychain Access → Access Control. If "Always allow access by these applications" lists `security`, any CI job can read the key without a prompt. Remove `security` from that list so each read asks for confirmation.

### Key2Text model check

`scripts/release-macos-dmg.sh` and `scripts/install-ime.sh` run `scripts/check-key2text-model.sh` on the model folder they bundle. The check fails when a file is missing or when `coreml_config.json` does not have `"soft_key_input": true`. An older model without that key can never be bundled. The check prints the SHA-256 of `KeyEncoder.mlmodelc/weights/weight.bin`.

1. Run `scripts/check-key2text-model.sh "$KEY2TEXT_MODEL_DIR"` before the release build.
2. Compare the printed SHA-256 with the value recorded for the model that `CHANGELOG.md` describes.
3. Set `EXPECTED_KEY2TEXT_ENCODER_SHA256=<that value>` when you run `scripts/release-macos-dmg.sh`. The build then fails on any other model.
4. Record the SHA-256 in the release pull request.

## Layer 2: independent review of the UI against the documents

Ask a reviewer who did not make the change (a person or a separate agent) to do this review.

1. Open the built `Taipo.app` with Developer Mode off.
2. Compare every section of the default Settings view with `README.md`, `CHANGELOG.md` and `site/index.html`.
3. Record every difference: a feature the documents describe that the app does not show, a control the app shows that the documents do not describe, and old names or old paths.
4. Fix each difference in the app or in the documents. Then repeat the review.

## Layer 3: fresh-user end-to-end test

Run this test in a new, empty home folder. Never use the owner's own `~/Library/Application Support/Taipo`.

1. Set a fixed path, for example `FRESH_HOME=/tmp/taipo-fresh-e2e`. Create `"$FRESH_HOME/Library/Application Support/Taipo/models"`.
2. Typing without user models: run `taipo-key2text-smoke` with the built `Contents/Helpers/TaipoKey2TextHelper` and the bundled `Contents/Resources/models/key2text-int4`, with `HOME="$FRESH_HOME"`. The output must be the expected Chinese sentence.
3. Voice model download: run the opt-in test with the fresh models folder:
   `TAIPO_QWEN_E2E_MODELS_ROOT="$FRESH_HOME/Library/Application Support/Taipo/models" swift test --filter liveDownload`.
   All 6 SHA-256 values must match, and the readiness must be `ready`.
4. Offline transcription: make a 16 kHz mono WAV with `say` and `afconvert`. Transcribe it with the built `Contents/Helpers/TaipoQwenHelper` and the freshly downloaded model folder. The output must be non-empty Traditional Chinese.
5. Delete `$FRESH_HOME` and the audio files to free about 1.2 GB (1,253 MiB).

Record the results (durations, byte counts, SHA-256 values, and outputs) in the release pull request.

## After the DMG is notarized

Do these steps after `scripts/release-macos-dmg.sh --notarize` succeeds and the DMG is uploaded to the GitHub Release.

1. Record the DMG file size and SHA-256 (`shasum -a 256 Taipo-<version>-arm64.dmg`).
2. Update `site/index.html` and `site/app.js`: the download URL and file name `Taipo-<version>-arm64.dmg`, every `v<version>` pill, eyebrow and status line, the release tag link, the DMG size, and the DMG SHA-256.
3. Run `python3 scripts/check-release-consistency.py --check-site-version`. It must pass: every `v<version>` and `Taipo-<version>-arm64.dmg` in `site/` equals `CFBundleShortVersionString`, and the first `site/appcast.xml` item is that version. `scripts/release-macos-dmg.sh --notarize` writes that item after it staples the DMG. Upload the DMG to the GitHub Release before you publish the site, because Sparkle downloads from the release URL in the item.
4. Run `node --check site/app.js`. Then publish the site.
