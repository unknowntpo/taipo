# Taipo for Linux: install and onboarding spec

Status: v0.2.1, 2026-12-17. This file decides how users install and enable Taipo on Linux.
Code: `install.sh`, `src/taipo_linux/setup_cli.py` (`taipo-setup`), the Setup page in
`src/taipo_linux/settings_app.py`, and `packaging/`.

## 1. Problem

On Ubuntu 24.04 GNOME, the v0.1 install needed five manual steps after the `.deb`:

1. Create a venv (`taipo-bootstrap`).
2. Copy the model weights by hand.
3. Run `ibus restart`.
4. Find Taipo in Settings → Keyboard → Input Sources → ＋ → Chinese (Taiwan). GNOME caches this list,
   so a new engine often does not show until IBus restarts.
5. Find the settings app by its command name.

Goal: one command, or one double-click on a `.deb`, then one action as the user. After that, Super+Space
switches to Taipo.

## 2. How other Linux software installs

| Way | Examples | Root | Updates | Fit for an input method |
| --- | --- | --- | --- | --- |
| `curl … \| sh` into `~` | rustup, uv | no | the tool updates itself | Not enough by itself. IBus reads components only from `/usr/share/ibus/component` (or `IBUS_COMPONENT_PATH`, which the desktop session does not set). Checked on 2026-12-15: a private ibus-daemon 1.5.29 listed the system engines but not a component placed in `$XDG_DATA_HOME/ibus/component`. |
| `curl … \| sh` that installs system files | Ollama | yes (sudo inside) | rerun the script | Good: one command. The script must check what it downloads. |
| `.deb` / APT repository | Chrome, VS Code, Steam | yes | `apt upgrade` (with an APT repo) | Best native fit: the IBus component, the Fcitx5 addon and the app launcher go to system paths. Double-click opens App Center. |
| Distro packages | ibus-chewing, fcitx5-chewing, fcitx5-rime | yes | distro | The long-term goal. It needs a source package and a maintainer per distro. |
| Arch AUR `PKGBUILD` | most IMEs on Arch | yes | AUR helper | Cheap to offer: it builds from source. |
| Fedora `.rpm` / COPR | ibus-* packages | yes | dnf | Same as the `.deb`, with a `.spec` file. |
| Flatpak | desktop apps | no | Flathub | **Does not fit.** See below. |

**Why Flatpak cannot host Taipo:**
- An input method is not an app. IBus starts each engine as a host process from its component file.
- Fcitx5 loads addons as shared libraries into its own process.
- A Flatpak sandbox can only be an IBus *client*: it may call `CreateInputContext` and type through the
  host IBus. It cannot add an engine to the host IBus or an addon to the host Fcitx5.
- Fcitx5 does exist on Flathub (`org.fcitx.Fcitx5`), and its addons are Flatpak extensions
  (`org.fcitx.Fcitx5.Addon.*`). But that only helps users who replace their distro Fcitx5 with the Flatpak
  one, and it does nothing for GNOME, which uses the host IBus.
- Snap has the same limit.

## 3. Decision: install tiers

### Tier 1: Ubuntu 24.04 (x86_64; Debian is untested)

There are two equal entry points, and both end in the same per-user step, `taipo-setup enable`.

**A. One command**

`https://taipo.dev/install.sh` is not live yet. It goes live with the first published Linux release.
Until then, run `install.sh` from the repository with `--local-dir` or `--base-url`.

```sh
curl --proto '=https' --tlsv1.2 -fsSL https://taipo.dev/install.sh | sh                          # GNOME / IBus
curl --proto '=https' --tlsv1.2 -fsSL https://taipo.dev/install.sh | sh -s -- --framework fcitx5  # KDE / Fcitx5
```

`install.sh` does these steps:
1. Check the system: x86_64, a Debian-family distro (from `/etc/os-release`), and the framework.
   Framework order: the running daemon, then the IM module variables, then `XDG_CURRENT_DESKTOP` (KDE means
   fcitx5). The `--framework` option overrides this.
2. Download `SHA256SUMS` and the packages (`taipo-ibus`, plus `fcitx5-taipo` for Fcitx5).
   Check every SHA-256 and stop on a mismatch. The release `taipo-ibus` contains the offline typing model
   (`/usr/share/taipo/models/taipo-typing.tpk`), so there is no separate model download (macOS DMG parity).
3. Run `sudo apt-get install -y ./…deb`. This is the only root step:
   - IBus needs its component file in the system directory (see section 2).
   - The desktop Fcitx5 loads addon libraries from its system addon directory, unless `FCITX_ADDON_DIRS`
     is set. A desktop session does not set it; the in-process test `fcitx5/e2e.sh` does.
4. As the user, never as root:
   - `taipo-setup model install`, only when a developer passes `--model-path FILE` or `--model-url URL`
     (for a weight-free build; SHA-256 checked)
   - `taipo-setup enable`
   - `taipo-setup doctor`

Rules:
- The whole script is inside `main()`, so a download cut off halfway runs nothing.
- The script runs under `set -euf`. `-f` turns off pathname expansion, so no name from `SHA256SUMS` can
  act as a glob. Every loop variable is quoted.
- Only https is allowed. Plain http needs `--allow-http-localhost`, and then only to exactly
  `127.0.0.1`, `localhost` or `[::1]` (optional port). A URL with userinfo (`@`), a backslash, a space or a
  control character is refused, so the check and curl cannot read different hosts from one string.
- Downloads need curl. They use `--proto =https --proto-redir =https`. A redirect never goes to plain http,
  even from a local mirror.
- `SHA256SUMS` must be well formed. Each non-empty line is `<64 hex> <space or *><name>`. A name is
  letters, digits and `. _ + ~ -` only, with no `/`. No name and no hash may appear twice. The package
  must match `taipo-ibus_<version>_amd64.deb`. Anything else stops the install before a download.
  `taipo-setup` reads `SHA256SUMS` with the same rules, and `install.sh` hands it the hash it already
  checked (`--sha256`) instead of letting it read the manifest again.
- The bootstrap command itself is fetched with `curl --proto '=https' --tlsv1.2`, so the first download
  cannot be redirected to plain http either.
- Upgrading from a build before voice request ids (before 2026-12-16): restart the input method
  (`ibus restart`, or quit and start Fcitx5). The new voice helper refuses commands without a request id,
  so an engine still running the old core gets no transcript instead of one meant for another window.
- `SHA256SUMS` comes from the same host as the packages. It catches damaged or partial downloads, not a
  compromised host. For that, the script has a signature hook:
  - `SHA256SUMS.minisig` is checked with `minisign -Vm SHA256SUMS -P <key>` when the file and a public
    key exist. The key is `TAIPO_MINISIGN_PUBKEY`, or `@MINISIGN_PUBKEY@` filled in at publish time.
  - `SHA256SUMS.sig` is checked with `gpgv --keyring "$TAIPO_GPG_KEYRING"` when that keyring is set.
  - A signature that is present but does not verify always stops the install.
  - `--require-signature` also stops it when no signature can be checked.
  - The release does not publish a signature yet. Publishing one is a release step, not a code change.
- There is no hard-coded download host. `@BASE_URL@` is filled in when the script is published next to the
  packages. Until then, the script asks for `--local-dir` or `--base-url`.
- `--prefix DIR` unpacks without root, for tests and for trying the settings app. IBus cannot load Taipo
  from there.

**B. Clickable `.deb`**

1. Double-click `taipo-ibus_0.2.1_amd64.deb` (and `fcitx5-taipo_…deb` for Fcitx5). The typing model comes
   with it; the user never downloads or picks a `.tpk` file.
2. `postinst` runs as root, so it does not touch any user's settings. It prints one line:
   `taipo-setup enable`.
3. The package adds 「Taipo 設定」 to the app launcher. Its first page has a 「啟用 Taipo」 button.

### Tier 2: Arch and Fedora (templates)

- `packaging/arch/PKGBUILD` and `packaging/fedora/taipo.spec` build from the source tarball.
- They are labelled templates until CI builds them on those distros.
- After the package installs, the user step is the same: `taipo-setup enable`.

### Not offered

- Flatpak and Snap (see section 2).
- A rootless IBus install. IBus has no per-user component directory.

## 4. `taipo-setup`: the one place for per-user logic

`taipo-setup` is stdlib-only Python and runs on the system `python3 -I`, with no venv.
`install.sh`, the `.deb` hints and the Setup page all call it. None of them repeat its logic.

| Command | What it does |
| --- | --- |
| `detect` | JSON: distro, family, arch, framework, and the reason for the framework choice. |
| `model install [--url U [--sha256 H]] [--model-path F] [--local-dir D]` | Developers and weight-free builds only (a release package bundles the model, which this command never touches; a user pack wins over it). Writes `~/.local/share/taipo/k2t/k2t-v42-int8.tpk`. Data goes to a new temp file in that directory first: random name, created with `O_EXCL`, so a planted symlink is never written through. The SHA-256 is checked: `--sha256`, else the `SHA256SUMS` next to the URL or in the directory. A download without a known SHA-256 is refused. The whole pack is checked like the native core checks it at open: every tensor inside the file, aligned, sizes match, dims, vocabulary and special ids. Rename happens only after the checks, so a bad download never replaces a good pack. URLs follow the `install.sh` rules, and a redirect is followed only to a URL that passes them and never from https to http. The URL is saved in `~/.config/taipo/model-source.json`, so the settings app can download again. |
| `enable [--framework F] [--dry-run]` | **GNOME/IBus:** reads `gsettings get org.gnome.desktop.input-sources sources`. Saves the original once to `~/.config/taipo/pre-install-input-sources.txt` (0600). Appends `('ibus', 'taipo')` only if it is missing. On an empty list, it first adds the system layout from `/etc/default/keyboard` and records that layout in `~/.config/taipo/gnome-sources.synthesized` (this enable only; `disable` removes that one layout and the record, so an explicitly set layout survives later cycles). Then it runs `ibus restart` with `DBUS_SESSION_BUS_ADDRESS` (from `$XDG_RUNTIME_DIR/bus` when it is not set). **Fcitx5:** edits `~/.config/fcitx5/profile` with an order-preserving parser and adds `taipo` to the active group. It saves the original once to `pre-install-fcitx5-profile`, and creates a minimal profile when there is none. When fcitx5 is running, the change goes through its D-Bus controller (`SetInputMethodGroupInfo` + `Save`), because a running fcitx5 writes its in-memory groups back to the profile on exit. Without `gdbus` it falls back to `fcitx5-remote -r`. **Source installs** also get `~/.local/share/applications/dev.taipo.Settings.desktop`. Refuses to run as root. |
| `disable [--purge]` / `taipo-uninstall` | Removes only `('ibus', 'taipo')` or the `taipo` profile item; other input sources stay as they are. Removes the user launcher. Keeps `user.json` and the settings unless `--purge` is given. `taipo-uninstall` also prints how to remove the program (`sudo apt remove …` or `rm -rf <prefix>`). |
| `doctor [--json]` | Five checks: framework, engine (native core version and IBus component / Fcitx5 addon), model pack, system input source, voice (OFF by default). Each failed check has a one-line fix. Exit code 1 when something needs a fix. |

## 5. 「Taipo 設定」 first page: 設定（快速設定與檢查）

- **① 引擎狀態:** IBus or Fcitx5, native core `v0.2.1`, and the component or addon path.
- **② 打字模型:** with the bundled model: 「離線模型：已內建就緒」 and no `.tpk` controls. Otherwise
  (a weight-free dev build, or the user's own pack) the `.tpk` file and its size:
  - 「下載」 appears only when a download URL is known and no model is found.
  - 「選擇 .tpk 檔」 opens a file dialog and installs through `taipo-setup model install --model-path`.
- **③ 系統輸入來源:** 「啟用 Taipo」 runs `taipo-setup enable` in the background, then checks again.
- **試打框:** an entry with the hint 「按 Super+Space 切到 T，試打：5j/ cli」. `5j/ cli` converts to
  「中 cli」 (Chinese and English mixed).
- Every row shows ✓ or ⚠ and the fix text from `doctor`. The refresh button runs the checks again.

## 6. Test plan (automated)

`tests/test_setup_cli.py`, `tests/test_settings_app.py` and `tests/setup_fakes.py` cover the following.
Fake `gsettings`, `ibus`, `gdbus`, `fcitx5-remote`, `sudo` and `apt-get` go first on PATH, with temp XDG
directories and a fake `/proc`.

- GVariant parse and format, including `@a(ss) []` and escaped quotes.
- Framework detection order and distro family.
- Enable and disable round trips:
  - backup written once, with mode 0600
  - no duplicates
  - only Taipo removed
  - `--purge`
  - `--dry-run` changes nothing
  - root refused
- The real `gsettings` binary with the keyfile backend in the temp `XDG_CONFIG_HOME`, and a session bus
  address that does not exist.
- Fcitx5 profile:
  - add then remove gives back the exact text
  - items renumbered and `DefaultIM` fixed
  - minimal profile created when missing
  - D-Bus path when fcitx5 runs, with a read-back of the group (a Fcitx5 that drops `taipo` gives the restart
    steps, not a false success); `fcitx5-remote -r` fallback
- Model install from a local HTTP server:
  - SHA-256 ok
  - wrong SHA-256 rejected, with no `.part` left and the old pack kept
  - only https allowed; userinfo, backslash and control characters refused; a redirect to plain http refused
  - bad `TPK1` magic rejected
  - malformed packs (offset +1, offset 2^64-1, nbytes and shape overflow, vocab 1, EOS outside the vocab,
    bad dims, truncated) never replace the installed pack
  - a symlink at the old `.part` path is not written through
  - `--local-dir` needs a `SHA256SUMS` entry
- `doctor`: every fix text, all green after setup, Fcitx5 addon lookup, runs with numpy and gi blocked.
- `install.sh`:
  - `sh -n`, `bash -n`, `dash -n` and `shellcheck`
  - unset base URL refused
  - end to end with the real `.deb` files into `--prefix`, for ibus and for fcitx5, then `taipo-uninstall`
  - system mode calls `sudo apt-get install -y` with both packages
  - a changed `.deb` rejected before anything is unpacked
  - URL check cases, including `http://localhost:@evil.example/` (matched the old glob)
  - curl does not follow an http redirect
  - malformed `SHA256SUMS`: duplicate name, duplicate hash, `$(id)`, `../`, space, glob, CRLF, short hash
  - signature hook with a fake `minisign`: no signature, `--require-signature`, good, bad
- Broadway (private GTK display):
  - Setup page rows, try box, 「啟用 Taipo」 against fake gsettings
  - picking a local `.tpk` (weight-free build)
  - bundled model: 「離線模型：已內建就緒」, no download or `.tpk` buttons
- Packages (`tests/test_build_deb.py`, needs `TAIPO_TEST_NATIVE_DIR`): weight-free by default; with
  `--bundle-model` (a synthetic TPK1 file in CI) the model and `MODEL_LICENSE.md` are inside, and both
  descriptions are free of internal model names
  - the window builds without numpy

**Not covered by automation** (manual check on a real desktop):
- `apt install` of the `.deb` through App Center
- GNOME showing Taipo after `taipo-setup enable`
- a real Fcitx5 session (D-Bus controller path)
- the hosted `install.sh` URL, which is not published yet
