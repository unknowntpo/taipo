"""taipo-setup (setup_cli): detection, SHA-256-checked model install, idempotent enable/disable for
GNOME input sources and Fcitx5 profiles, doctor, and install.sh. Every external tool is a fake on PATH."""
import hashlib
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

from conftest import ROOT
from setup_fakes import Server, dummy_pack, log, make_fake_bin, set_running
from taipo_linux import setup_cli as S

PROFILE = """[Groups/0]
# Group Name
Name=Default
# Layout
Default Layout=us
# Default Input Method
DefaultIM=pinyin

[Groups/0/Items/0]
# Name
Name=keyboard-us
# Layout
Layout=

[Groups/0/Items/1]
# Name
Name=pinyin
# Layout
Layout=

[GroupOrder]
0=Default
"""


@pytest.fixture
def fake(tmp_path, monkeypatch):
    env = make_fake_bin(tmp_path)
    for k, v in env.items():
        monkeypatch.setenv(k, v)
    monkeypatch.delenv("DBUS_SESSION_BUS_ADDRESS", raising=False)
    for v in ("GTK_IM_MODULE", "QT_IM_MODULE", "XMODIFIERS", "XDG_CURRENT_DESKTOP", "TAIPO_K2T_PACK",
              "TAIPO_MODEL_URL"):
        monkeypatch.delenv(v, raising=False)
    (Path(os.environ["XDG_RUNTIME_DIR"]) / "bus").write_text("")
    # Hermetic lookups: never see an IBus component or Fcitx5 addon installed on this machine.
    (tmp_path / "no-component").mkdir()
    monkeypatch.setenv("IBUS_COMPONENT_PATH", str(tmp_path / "no-component"))
    (tmp_path / "no-share").mkdir()
    monkeypatch.setenv("XDG_DATA_DIRS", str(tmp_path / "no-share"))
    kb = tmp_path / "keyboard"
    kb.write_text('XKBLAYOUT="us"\nXKBVARIANT=""\n')
    monkeypatch.setenv("TAIPO_KEYBOARD_DEFAULTS", str(kb))
    root = tmp_path / "root"
    (root / "data").mkdir(parents=True)
    shutil.copy(ROOT / "data" / "taipo-settings.desktop.in", root / "data")
    monkeypatch.setenv("TAIPO_HOME", str(root))
    env.update(root=str(root), tmp=str(tmp_path))
    return env


def sources(env):
    return S.parse_sources(Path(env["FAKE_GSETTINGS_STATE"]).read_text())


def set_sources(env, text):
    Path(env["FAKE_GSETTINGS_STATE"]).write_text(text + "\n")


# ---------------------------------------------------------------- parsing
def test_gvariant_sources_round_trip():
    assert S.parse_sources("@a(ss) []") == []
    items = [("xkb", "us"), ("ibus", "chewing"), ("xkb", "it's")]
    assert S.parse_sources(S.format_sources(items)) == items
    assert S.parse_sources("[('xkb', 'us+intl'), ('ibus', 'taipo')]") == [("xkb", "us+intl"), ("ibus", "taipo")]


def test_framework_detection_prefers_running_daemon(fake):
    set_running(fake, "fcitx5")
    assert S.detect_framework({"XDG_CURRENT_DESKTOP": "GNOME", "GTK_IM_MODULE": "ibus"})[0] == "fcitx5"


def test_framework_detection_env_then_desktop(fake):
    assert S.detect_framework({"QT_IM_MODULE": "fcitx"})[0] == "fcitx5"
    assert S.detect_framework({"XMODIFIERS": "@im=ibus"})[0] == "ibus"
    assert S.detect_framework({"XDG_CURRENT_DESKTOP": "KDE"})[0] == "fcitx5"
    assert S.detect_framework({"XDG_CURRENT_DESKTOP": "ubuntu:GNOME"})[0] == "ibus"
    assert S.detect_framework({})[0] == "ibus"


def test_distro_family(tmp_path):
    p = tmp_path / "os-release"
    p.write_text('ID=ubuntu\nID_LIKE=debian\nVERSION_ID="24.04"\n')
    assert S.distro_family(S.os_release(str(p))) == "debian"
    p.write_text("ID=endeavouros\nID_LIKE=arch\n")
    assert S.distro_family(S.os_release(str(p))) == "arch"
    p.write_text("ID=fedora\n")
    assert S.distro_family(S.os_release(str(p))) == "fedora"


# ---------------------------------------------------------------- GNOME / IBus
def test_enable_ibus_appends_backs_up_restarts_and_is_idempotent(fake):
    orig = "[('xkb', 'us'), ('ibus', 'chewing')]"
    set_sources(fake, orig)
    msgs = S.enable("ibus")
    assert sources(fake) == [("xkb", "us"), ("ibus", "chewing"), ("ibus", "taipo")]
    backup = Path(os.environ["XDG_CONFIG_HOME"]) / "taipo" / "pre-install-input-sources.txt"
    assert backup.read_text().strip() == orig
    assert oct(backup.stat().st_mode & 0o777) == "0o600"
    restarts = [c for c in log(fake) if c[:2] == ["ibus", "restart"]]
    assert restarts and restarts[0][-1] == f"DBUS=unix:path={os.environ['XDG_RUNTIME_DIR']}/bus"
    assert any("added Taipo" in m for m in msgs)
    # The source install gets a launcher in ~/.local/share/applications.
    desk = Path(os.environ["XDG_DATA_HOME"]) / "applications" / "dev.taipo.Settings.desktop"
    assert f"Exec={fake['root']}/bin/taipo-settings" in desk.read_text()

    S.enable("ibus")  # second run: no duplicate, first backup kept
    assert sources(fake).count(("ibus", "taipo")) == 1
    assert backup.read_text().strip() == orig


def test_enable_ibus_on_empty_list_keeps_the_keyboard_layout(fake, tmp_path):
    Path(os.environ["TAIPO_KEYBOARD_DEFAULTS"]).write_text('XKBLAYOUT="us,de"\nXKBVARIANT="intl,"\n')
    S.enable("ibus")
    assert sources(fake) == [("xkb", "us+intl"), ("ibus", "taipo")]


def test_disable_ibus_removes_only_taipo_and_keeps_user_data(fake):
    set_sources(fake, "[('xkb', 'us'), ('ibus', 'taipo'), ('ibus', 'chewing')]")
    ud = Path(os.environ["XDG_DATA_HOME"]) / "taipo" / "user.json"
    ud.parent.mkdir(parents=True)
    ud.write_text("{}")
    msgs = S.disable("ibus")
    assert sources(fake) == [("xkb", "us"), ("ibus", "chewing")]
    assert ud.exists() and any("--purge" in m for m in msgs)
    assert S.disable("ibus") == ["Taipo is not in the GNOME input sources",
                                 f"kept your personal dictionary and settings ({ud}); --purge deletes them"]
    S.disable("ibus", purge=True)
    assert not ud.parent.exists()
    assert sources(fake) == [("xkb", "us"), ("ibus", "chewing")]


def test_dry_run_changes_nothing(fake):
    set_sources(fake, "[('xkb', 'us')]")
    msgs = S.enable("ibus", dry_run=True)
    assert sources(fake) == [("xkb", "us")] and "would set" in msgs[0]
    assert not [c for c in log(fake) if c[0] == "ibus"]


def test_enable_refuses_root(fake, monkeypatch):
    monkeypatch.setattr(os, "geteuid", lambda: 0)
    with pytest.raises(S.SetupError, match="without sudo"):
        S.enable("ibus")


def test_real_gsettings_keyfile_round_trip(fake, tmp_path, monkeypatch):
    """The real gsettings binary with the keyfile backend in the temp XDG_CONFIG_HOME: checks our
    GVariant parsing against real output. Never touches dconf or the desktop session."""
    real = "/usr/bin/gsettings"
    if not os.path.exists(real):
        pytest.skip("gsettings not installed")
    # Two guards against reaching the real settings: the keyfile backend in the temp XDG_CONFIG_HOME,
    # and a session bus address that does not exist (dconf writes need the bus).
    monkeypatch.setenv("XDG_DATA_DIRS", "/usr/local/share:/usr/share")  # GSettings schemas live there
    env = dict(os.environ, GSETTINGS_BACKEND="keyfile", PATH="/usr/bin:/bin",
               DBUS_SESSION_BUS_ADDRESS="unix:path=/nonexistent/taipo-test-bus")
    if subprocess.run([real, "list-keys", S.GNOME_SCHEMA], env=env, capture_output=True).returncode:
        pytest.skip("GNOME input-sources schema not installed")
    monkeypatch.setenv("GSETTINGS_BACKEND", "keyfile")
    monkeypatch.setenv("PATH", f"{tmp_path / 'fakebin_ibus_only'}{os.pathsep}/usr/bin:/bin")
    only = tmp_path / "fakebin_ibus_only"
    only.mkdir()
    shutil.copy(tmp_path / "fakebin" / "ibus", only / "ibus")
    subprocess.run([real, "set", S.GNOME_SCHEMA, "sources", "[('xkb', 'us'), ('ibus', 'chewing')]"], env=env, check=True)
    keyfile = Path(os.environ["XDG_CONFIG_HOME"]) / "glib-2.0" / "settings" / "keyfile"
    assert keyfile.is_file(), "keyfile backend not active; stop before S.enable could reach other settings"
    monkeypatch.setenv("DBUS_SESSION_BUS_ADDRESS", env["DBUS_SESSION_BUS_ADDRESS"])
    S.enable("ibus")
    out = subprocess.run([real, "get", S.GNOME_SCHEMA, "sources"], env=env, capture_output=True, text=True).stdout
    assert S.parse_sources(out) == [("xkb", "us"), ("ibus", "chewing"), ("ibus", "taipo")]
    S.disable("ibus")
    out = subprocess.run([real, "get", S.GNOME_SCHEMA, "sources"], env=env, capture_output=True, text=True).stdout
    assert S.parse_sources(out) == [("xkb", "us"), ("ibus", "chewing")]
    assert "taipo" not in keyfile.read_text()


# ---------------------------------------------------------------- Fcitx5
def test_profile_add_remove_round_trip_preserves_text():
    added, changed = S.profile_add(PROFILE)
    assert changed and "[Groups/0/Items/2]\n# Name\nName=taipo\n# Layout\nLayout=\n" in added
    assert "Default Layout=us" in added and "DefaultIM=pinyin" in added  # key case, no spaces around =
    assert S.profile_add(added) == (added, False)
    removed, changed = S.profile_remove(added)
    assert changed and removed == PROFILE


def test_profile_remove_renumbers_and_fixes_default_im():
    txt = PROFILE.replace("Name=pinyin", "Name=taipo").replace("DefaultIM=pinyin", "DefaultIM=taipo")
    txt += "\n[Groups/0/Items/2]\n# Name\nName=mozc\n# Layout\nLayout=\n"
    out, _ = S.profile_remove(txt)
    assert "Name=taipo" not in out and "[Groups/0/Items/1]\n# Name\nName=mozc" in out
    assert "DefaultIM=keyboard-us" in out


def test_profile_created_when_missing():
    out, changed = S.profile_add(None)
    assert changed and "0=Default" in out and "Name=keyboard-us" in out and "Name=taipo" in out


def test_enable_fcitx5_offline_edits_profile_with_backup(fake):
    prof = Path(os.environ["XDG_CONFIG_HOME"]) / "fcitx5" / "profile"
    prof.parent.mkdir(parents=True)
    prof.write_text(PROFILE)
    S.enable("fcitx5")
    assert "Name=taipo" in prof.read_text()
    assert (Path(os.environ["XDG_CONFIG_HOME"]) / "taipo" / "pre-install-fcitx5-profile").read_text() == PROFILE
    assert S.fcitx5_enabled() is True
    assert not [c for c in log(fake) if c[0] in ("gdbus", "fcitx5-remote")]  # fcitx5 not running
    S.disable("fcitx5")
    assert prof.read_text() == PROFILE and S.fcitx5_enabled() is False


def _live_fcitx5(fake, monkeypatch, tmp_path, drop=None):
    set_running(fake, "fcitx5")
    st = tmp_path / "fcitx5-state.json"
    st.write_text(json.dumps({"group": "Default", "layout": "us", "items": [["keyboard-us", ""], ["pinyin", ""]]}))
    monkeypatch.setenv("FAKE_GDBUS_STATE", str(st))
    if drop:
        monkeypatch.setenv("FAKE_GDBUS_DROP", drop)
    return st


def test_enable_fcitx5_live_uses_dbus_controller(fake, monkeypatch, tmp_path):
    st = _live_fcitx5(fake, monkeypatch, tmp_path)
    msgs = S.enable("fcitx5")
    assert json.loads(st.read_text())["items"] == [["keyboard-us", ""], ["pinyin", ""], ["taipo", ""]]
    calls = [c for c in log(fake) if c[0] == "gdbus"]
    assert any("org.fcitx.Fcitx.Controller1.Save" in c for c in calls)
    assert any("running Fcitx5 group Default" in m for m in msgs)
    assert not [c for c in log(fake) if c[0] == "fcitx5-remote"]
    S.enable("fcitx5")  # idempotent on the live group too
    assert [n for n, _ in json.loads(st.read_text())["items"]].count("taipo") == 1
    S.disable("fcitx5")
    assert json.loads(st.read_text())["items"] == [["keyboard-us", ""], ["pinyin", ""]]


def test_enable_fcitx5_live_rejected_tells_how_to_restart(fake, monkeypatch, tmp_path):
    """A Fcitx5 that started before the addon was installed drops `taipo`: no false success."""
    _live_fcitx5(fake, monkeypatch, tmp_path, drop="taipo")
    msgs = S.enable("fcitx5")
    assert not any("running Fcitx5 group" in m for m in msgs)
    assert any("fcitx5-remote -e" in m and "taipo-setup enable" in m for m in msgs)
    assert not any("org.fcitx.Fcitx.Controller1.Save" in c for c in log(fake) if c[0] == "gdbus")
    assert ["fcitx5-remote", "-r"] == [c for c in log(fake) if c[0] == "fcitx5-remote"][0][:2]


def test_enable_fcitx5_no_controller_falls_back(fake):
    set_running(fake, "fcitx5")  # running, but no controller on the bus
    msgs = S.enable("fcitx5")
    assert any("fcitx5-remote -e" in m for m in msgs)
    assert "Name=taipo" in (Path(os.environ["XDG_CONFIG_HOME"]) / "fcitx5" / "profile").read_text()


def test_ibus_restart_only_when_needed(fake):
    set_sources(fake, "[('xkb', 'us'), ('ibus', 'taipo')]")
    S.enable("ibus")  # fake `ibus list-engine` prints nothing: IBus does not know Taipo yet
    assert [c for c in log(fake) if c[:2] == ["ibus", "restart"]]


# ---------------------------------------------------------------- model pack
def _serve_dir(tmp_path, sha=None):
    d = tmp_path / "srv"
    d.mkdir()
    pack = dummy_pack(d / "k2t-v42-int8.tpk")
    digest = sha or hashlib.sha256(pack.read_bytes()).hexdigest()
    (d / "SHA256SUMS").write_text(f"{digest}  k2t-v42-int8.tpk\n")
    return d, pack


def test_model_download_checks_sha256_and_remembers_source(fake, tmp_path):
    d, pack = _serve_dir(tmp_path)
    seen = []
    with Server(d) as srv:
        dest = S.install_model(url=f"{srv.url}/k2t-v42-int8.tpk", progress=lambda a, b: seen.append((a, b)))
    assert dest == Path(os.environ["XDG_DATA_HOME"]) / "taipo" / "k2t" / "k2t-v42-int8.tpk"
    assert dest.read_bytes() == pack.read_bytes() and seen[-1][0] == pack.stat().st_size
    assert S.saved_model_source()["url"].endswith("/k2t-v42-int8.tpk") and S.model_url_known()
    assert S.find_pack() == dest


def test_model_download_rejects_bad_sha256(fake, tmp_path):
    d, _ = _serve_dir(tmp_path, sha="0" * 64)
    with Server(d) as srv, pytest.raises(S.SetupError, match="SHA-256 mismatch"):
        S.install_model(url=f"{srv.url}/k2t-v42-int8.tpk")
    k2t = Path(os.environ["XDG_DATA_HOME"]) / "taipo" / "k2t"
    assert list(k2t.iterdir()) == []  # no pack, no .part left behind


def test_bad_download_keeps_the_existing_good_pack(fake, tmp_path):
    good = S.install_model(model_path=str(dummy_pack(tmp_path / "good.tpk")))
    before = good.read_bytes()
    d, _ = _serve_dir(tmp_path, sha="f" * 64)
    with Server(d) as srv, pytest.raises(S.SetupError):
        S.install_model(url=f"{srv.url}/k2t-v42-int8.tpk")
    assert good.read_bytes() == before


def test_model_url_must_be_https(fake):
    with pytest.raises(S.SetupError, match="use https"):
        S.install_model(url="http://example.com/k2t-v42-int8.tpk", sha256="0" * 64)


def test_local_file_must_be_a_tpk(fake, tmp_path):
    bad = tmp_path / "x.tpk"
    bad.write_bytes(b"GGUF" + b"\0" * 64)
    with pytest.raises(S.SetupError, match="TPK1"):
        S.install_model(model_path=str(bad))
    with pytest.raises(S.SetupError, match="SHA-256 mismatch"):
        S.install_model(model_path=str(dummy_pack(tmp_path / "y.tpk")), sha256="1" * 64)


def test_local_dir_needs_sums_entry(fake, tmp_path):
    d, _ = _serve_dir(tmp_path)
    assert S.install_model(local_dir=str(d)).is_file()
    (d / "SHA256SUMS").write_text("")
    with pytest.raises(S.SetupError, match="no entry"):
        S.install_model(local_dir=str(d))


def test_no_source_gives_a_clear_hint(fake):
    with pytest.raises(S.SetupError, match="--model-path"):
        S.install_model()


# ---------------------------------------------------------------- doctor
def test_doctor_reports_each_missing_piece_with_a_fix(fake):
    checks = {c["id"]: c for c in S.doctor("ibus")}
    assert set(checks) == {"framework", "engine", "model", "input_source", "voice"}
    assert not checks["engine"]["ok"] and checks["engine"]["state"] == "IBus 元件未註冊"
    assert "apt install" in checks["engine"]["fix"]
    assert not checks["model"]["ok"] and checks["model"]["fix"].startswith("taipo-setup model install")
    assert not checks["input_source"]["ok"] and checks["input_source"]["fix"] == "taipo-setup enable --framework ibus"
    assert checks["voice"]["ok"] and checks["voice"]["state"] == "關閉（預設）"


def test_bundled_model_is_found_and_reported_ready(fake, tmp_path, monkeypatch):
    """The package's /usr/share/taipo/models/taipo-typing.tpk (here TAIPO_SYSTEM_MODEL_DIR) loads with
    no user step; the doctor says 「離線模型：已內建就緒」; a user pack in ~/.local/share/taipo/k2t wins."""
    sysdir = tmp_path / "system-models"
    sysdir.mkdir()
    bundled = dummy_pack(sysdir / "taipo-typing.tpk")
    monkeypatch.setenv("TAIPO_SYSTEM_MODEL_DIR", str(sysdir))
    assert S.find_pack("int8_lmfp32") == bundled and S.is_bundled(bundled)
    checks = {c["id"]: c for c in S.doctor("ibus")}
    assert checks["model"]["ok"] and checks["model"]["state"] == "離線模型：已內建就緒", checks["model"]
    own = S.install_model(model_path=str(dummy_pack(tmp_path / "own.tpk")))
    assert S.find_pack("int8_lmfp32") == own and not S.is_bundled(own)
    checks = {c["id"]: c for c in S.doctor("ibus")}
    assert checks["model"]["ok"] and "k2t-v42-int8.tpk" in checks["model"]["state"]


def test_bundled_model_next_to_the_install_root(fake, tmp_path, monkeypatch):
    """Without TAIPO_SYSTEM_MODEL_DIR: <root>/../../share/taipo/models (/usr/lib/taipo -> /usr/share),
    so an `install.sh --prefix DIR` unpack finds its own bundled copy."""
    root = tmp_path / "pfx" / "usr" / "lib" / "taipo"
    root.mkdir(parents=True)
    share = tmp_path / "pfx" / "usr" / "share" / "taipo" / "models"
    share.mkdir(parents=True)
    dummy_pack(share / "taipo-typing.tpk")
    monkeypatch.setenv("TAIPO_HOME", str(root))
    monkeypatch.delenv("TAIPO_SYSTEM_MODEL_DIR")
    got = S.find_pack()
    assert got is not None and got.resolve() == (share / "taipo-typing.tpk").resolve()


def test_doctor_all_green_after_setup(fake, tmp_path, monkeypatch):
    root = Path(fake["root"])
    (root / "libexec").mkdir()
    (root / "lib").mkdir()
    (root / "libexec" / "taipo-ibus-engine").write_text("")
    (root / "lib" / "libtaipo_core.so").write_text("")
    comp = tmp_path / "component"
    comp.mkdir()
    (comp / "taipo.xml").write_text("<component><name>org.freedesktop.IBus.Taipo</name></component>")
    monkeypatch.setenv("IBUS_COMPONENT_PATH", str(comp))
    S.install_model(model_path=str(dummy_pack(tmp_path / "p.tpk")))
    S.enable("ibus")
    checks = S.doctor("ibus")
    assert all(c["ok"] for c in checks), checks
    assert S.main(["doctor", "--framework", "ibus"]) == 0


def test_doctor_fcitx5_addon_lookup(fake, tmp_path, monkeypatch):
    share = tmp_path / "share"
    (share / "fcitx5" / "addon").mkdir(parents=True)
    (share / "fcitx5" / "addon" / "taipo.conf").write_text("[Addon]\n")
    monkeypatch.setenv("XDG_DATA_DIRS", str(share))
    checks = {c["id"]: c for c in S.doctor("fcitx5")}
    assert checks["engine"]["ok"] and "Fcitx5" in checks["engine"]["state"]
    assert checks["input_source"]["fix"] == "taipo-setup enable --framework fcitx5"


def test_cli_runs_on_plain_python_without_numpy_or_gi(fake):
    """The one-command install has no venv: taipo-setup must work on the system python3 -I."""
    code = ("import sys; [sys.modules.__setitem__(m, None) for m in ('numpy', 'onnxruntime', 'gi', 'tokenizers')];"
            f"sys.argv=['taipo-setup','doctor','--json']; sys.path.insert(0, {str(ROOT / 'src')!r});"
            "import runpy; runpy.run_path(" + repr(str(ROOT / "src" / "taipo_linux" / "setup_cli.py")) +
            ", run_name='__main__')")
    r = subprocess.run([sys.executable, "-I", "-c", code], capture_output=True, text=True, env=dict(os.environ))
    assert r.returncode == 1, r.stderr  # 1 = something to fix (nothing is installed here)
    assert {c["id"] for c in json.loads(r.stdout)} == {"framework", "engine", "model", "input_source", "voice"}


def test_bin_wrapper_starts(fake):
    r = subprocess.run([str(ROOT / "bin" / "taipo-setup"), "--version"], capture_output=True, text=True,
                       env=dict(os.environ, TAIPO_PYTHON=sys.executable))
    assert r.returncode == 0 and r.stdout.startswith("taipo-setup 0.")


# ---------------------------------------------------------------- install.sh
INSTALL = ROOT / "install.sh"


def test_install_sh_syntax():
    for sh in ("sh", "bash", "dash"):
        if shutil.which(sh):
            r = subprocess.run([sh, "-n", str(INSTALL)], capture_output=True, text=True)
            assert r.returncode == 0, (sh, r.stderr)


def test_install_sh_shellcheck():
    sc = os.environ.get("SHELLCHECK") or shutil.which("shellcheck")
    if not sc:
        pytest.skip("shellcheck not installed (set SHELLCHECK)")
    r = subprocess.run([sc, "-s", "sh", str(INSTALL), str(ROOT / "bin" / "taipo-setup"),
                        str(ROOT / "bin" / "taipo-uninstall")], capture_output=True, text=True)
    assert r.returncode == 0, r.stdout


def test_install_sh_refuses_unset_base_url(fake, tmp_path):
    if os.uname().machine != "x86_64":
        pytest.skip("install.sh supports x86_64 only")
    osr = tmp_path / "os-release"
    osr.write_text("ID=ubuntu\nID_LIKE=debian\n")
    r = subprocess.run(["sh", str(INSTALL), "--framework", "ibus"], capture_output=True, text=True,
                       env=dict(os.environ, TAIPO_OS_RELEASE=str(osr)))
    assert r.returncode != 0 and "no download location yet" in r.stderr


def _bundles_model(deb: Path) -> bool:
    out = subprocess.run(["dpkg-deb", "-c", str(deb)], capture_output=True, text=True, check=True).stdout
    return "./usr/share/taipo/models/taipo-typing.tpk" in out


def _release_dir(tmp_path):
    debs = os.environ.get("TAIPO_TEST_DEB_DIR")
    if not debs or not shutil.which("dpkg-deb") or os.uname().machine != "x86_64":
        pytest.skip("set TAIPO_TEST_DEB_DIR to the built .deb files (Linux x86_64 with dpkg-deb)")
    rel = tmp_path / "release"
    rel.mkdir()
    for f in Path(debs).glob("*.deb"):
        shutil.copy(f, rel)
    lines = [f"{hashlib.sha256(f.read_bytes()).hexdigest()}  {f.name}" for f in sorted(rel.iterdir())]
    (rel / "SHA256SUMS").write_text("\n".join(lines) + "\n")
    osr = tmp_path / "os-release"
    osr.write_text('ID=ubuntu\nID_LIKE=debian\nVERSION_ID="24.04"\n')
    return rel, osr


@pytest.mark.parametrize("fw", ["ibus", "fcitx5"])
def test_install_sh_end_to_end_prefix(fake, tmp_path, fw):
    """install.sh from a local release dir into a prefix (no root): SHA-256 check, unpack, model install,
    enable, doctor. gsettings, ibus, gdbus and fcitx5-remote are the fakes."""
    rel, osr = _release_dir(tmp_path)
    prefix = tmp_path / "prefix"
    env = dict(os.environ, TAIPO_OS_RELEASE=str(osr))
    env.pop("TAIPO_HOME")
    env.pop("TAIPO_SYSTEM_MODEL_DIR")  # the prefix's own usr/share/taipo/models
    # doctor must find the IBus component and the Fcitx5 addon where the prefix install put them.
    env.update(IBUS_COMPONENT_PATH=str(prefix / "usr/share/ibus/component"), XDG_DATA_DIRS=str(prefix / "usr/share"))
    # A release package bundles the typing model: nothing else to fetch. A weight-free dev package
    # needs the developer's --model-path.
    bundled = _bundles_model(next(rel.glob("taipo-ibus_*.deb")))
    extra = [] if bundled else ["--model-path", str(dummy_pack(tmp_path / "dev.tpk"))]
    r = subprocess.run(["sh", str(INSTALL), "--local-dir", str(rel), "--prefix", str(prefix), "--framework", fw,
                        *extra], capture_output=True, text=True, env=env, timeout=120)
    assert r.returncode == 0, r.stdout + r.stderr
    assert "SHA-256 ok" in r.stdout and "doctor found problems" not in r.stderr
    root = prefix / "usr" / "lib" / "taipo"
    assert (root / "libexec" / "taipo-ibus-engine").is_file() and (root / "bin" / "taipo-setup").is_file()
    user_pack = Path(os.environ["XDG_DATA_HOME"]) / "taipo" / "k2t" / "k2t-v42-int8.tpk"
    if bundled:
        assert (prefix / "usr/share/taipo/models/taipo-typing.tpk").is_file() and not user_pack.exists()
        assert "離線模型：已內建就緒" in r.stdout
    else:
        assert user_pack.is_file()
    desk = Path(os.environ["XDG_DATA_HOME"]) / "applications" / "dev.taipo.Settings.desktop"
    assert f"Exec={root}/bin/taipo-settings" in desk.read_text()
    if fw == "ibus":
        assert ("ibus", "taipo") in sources(fake)
        assert any(c[:2] == ["ibus", "restart"] for c in log(fake))
    else:
        assert (prefix / "usr/lib/x86_64-linux-gnu/fcitx5/fcitx5-taipo.so").is_file()
        assert "Name=taipo" in (Path(os.environ["XDG_CONFIG_HOME"]) / "fcitx5" / "profile").read_text()
    assert "✓ 打字模型" in r.stdout
    assert not [c for c in log(fake) if c[0] in ("sudo", "apt-get")]  # prefix mode never asks for root

    # Removal: taipo-uninstall takes Taipo out of the input sources and keeps user data.
    u = subprocess.run([str(root / "bin" / "taipo-uninstall"), "--framework", fw], capture_output=True, text=True,
                       env=env)
    assert u.returncode == 0, u.stderr
    assert f"rm -rf {root}" in u.stdout and not desk.exists()
    if fw == "ibus":
        assert ("ibus", "taipo") not in sources(fake)


def test_install_sh_end_to_end_fails_when_doctor_fails(fake, tmp_path):
    """The same prefix install, but doctor cannot see the IBus component (the hermetic empty component
    path): the packages are unpacked, and install.sh exits 1 instead of printing done."""
    rel, osr = _release_dir(tmp_path)
    prefix = tmp_path / "prefix"
    env = dict(os.environ, TAIPO_OS_RELEASE=str(osr))
    env.pop("TAIPO_HOME")
    r = subprocess.run(["sh", str(INSTALL), "--local-dir", str(rel), "--prefix", str(prefix), "--framework", "ibus"],
                       capture_output=True, text=True, env=env, timeout=120)
    assert r.returncode == 1, r.stdout + r.stderr
    assert (prefix / "usr/lib/taipo/bin/taipo-setup").is_file()
    assert "✗ 引擎" in r.stdout and "taipo-setup doctor found problems (exit 1)" in r.stderr
    assert "taipo: done." not in r.stdout


def test_install_sh_system_mode_uses_apt_through_sudo(fake, tmp_path):
    rel, osr = _release_dir(tmp_path)
    env = dict(os.environ, TAIPO_OS_RELEASE=str(osr))
    r = subprocess.run(["sh", str(INSTALL), "--local-dir", str(rel), "--framework", "fcitx5", "--no-enable"],
                       capture_output=True, text=True, env=env, timeout=120)
    # The fake apt-get installs nothing, so /usr/lib/taipo/bin/taipo-setup is missing afterwards.
    calls = [c for c in log(fake) if c[0] == "sudo"]
    assert calls and calls[0][1:4] == ["apt-get", "install", "-y"]
    names = sorted(os.path.basename(a) for a in calls[0][4:-1])
    assert names[0].startswith("fcitx5-taipo_") and names[1].startswith("taipo-ibus_")
    assert r.returncode != 0 or Path("/usr/lib/taipo/bin/taipo-setup").exists()


def test_install_sh_rejects_tampered_package(fake, tmp_path):
    rel, osr = _release_dir(tmp_path)
    deb = next(rel.glob("taipo-ibus_*.deb"))
    deb.write_bytes(deb.read_bytes() + b"x")
    prefix = tmp_path / "prefix"
    r = subprocess.run(["sh", str(INSTALL), "--local-dir", str(rel), "--prefix", str(prefix), "--framework", "ibus"],
                       capture_output=True, text=True, env=dict(os.environ, TAIPO_OS_RELEASE=str(osr)))
    assert r.returncode != 0 and "SHA-256 mismatch" in r.stderr and not prefix.exists()


# ------------------------------------------------------------------ audit 7817da1 P1-2 / P1-6
def _tp_keytok(c2i):
    """tiny_pack_bytes with a different keytok.char_to_id (header rewritten, tensors unchanged)."""
    from setup_fakes import tiny_pack_bytes as tp
    raw = tp()
    n = int.from_bytes(raw[4:8], "little")
    meta = json.loads(raw[8:8 + n])
    meta["keytok"]["char_to_id"] = c2i
    head = json.dumps(meta, sort_keys=True).encode()
    start = (8 + n + 63) // 64 * 64
    out = bytearray(b"TPK1" + len(head).to_bytes(4, "little") + head)
    while len(out) % 64:
        out += b" "
    return bytes(out) + raw[start:]


def _bad_packs():
    from setup_fakes import tiny_pack_bytes as tp
    full = tp()

    def shift(name, k, v):
        def f(t):
            t[name][k] = v(t[name][k])
        return f
    yield "offset+1", tp(patch=shift("enc.final_norm", "offset", lambda o: o + 1))
    yield "offset max", tp(patch=shift("enc.pe", "offset", lambda o: (1 << 64) - 1))
    yield "nbytes max", tp(patch=shift("enc.pe", "nbytes", lambda o: (1 << 63) - 1))
    yield "shape overflow", tp(patch=shift("dec.token_emb", "shape", lambda s: [1 << 62, 2]))
    yield "vocab 1", tp(vocab=1)
    yield "eos outside", tp(special={"bos": 1, "eos": 4000})
    yield "dims", tp(dims={"heads": 3})
    yield "truncated 256", full[:256]
    yield "truncated half", full[: len(full) // 2]
    yield "header len max", b"TPK1" + (0xFFFFFFFF).to_bytes(4, "little") + b"\0" * 248
    # audit 2fb331d P1-2: tensors and contents Rust requires that the old Python check skipped.
    yield "missing enc.conv1.w", tp(patch=lambda t: t.pop("enc.conv1.w"))
    yield "missing enc.final_norm", tp(patch=lambda t: t.pop("enc.final_norm"))
    yield "conv2.b length", tp(patch=lambda t: t["enc.conv2.b"].update(shape=[8], nbytes=32))
    yield "nonmonotonic vocab.offsets", tp(offsets=[0, 1, 2, 5, 3, 6, 7, 8, 8])
    yield "vocab.offsets past vocab.bytes", tp(offsets=[0, 1, 2, 3, 4, 5, 6, 7, 99])
    # Final 3303530 edge checks: a multi-character char_to_id key; a non-string dtype.
    yield "char_to_id key ab", _tp_keytok({"a": 5, "ab": 6})
    yield "dtype list", tp(patch=lambda t: t["enc.pe"].update(dtype=[]))


@pytest.mark.parametrize("native", ["python-only", "native"])
@pytest.mark.parametrize("label,raw", list(_bad_packs()))
def test_malformed_pack_never_replaces_the_installed_one(fake, tmp_path, monkeypatch, label, raw, native):
    if native == "native":
        from contract import core_lib_path
        lib = core_lib_path()
        if lib is None:
            pytest.skip("libtaipo_core not built")
        monkeypatch.setenv("TAIPO_CORE_LIB", str(lib))
    else:
        monkeypatch.setattr(S, "_native_validate", lambda path: None)
    good = S.install_model(model_path=str(dummy_pack(tmp_path / "good.tpk")))
    before = good.read_bytes()
    bad = tmp_path / "bad.tpk"
    bad.write_bytes(raw)
    with pytest.raises(S.SetupError):
        S.install_model(model_path=str(bad))
    assert good.read_bytes() == before, label
    assert sorted(p.name for p in good.parent.iterdir()) == [good.name], "staging file left behind"


def test_staging_file_is_never_a_predictable_path(fake, tmp_path):
    # A symlink planted where the old code staged its ".part" file must not be written through.
    k2t = Path(os.environ["XDG_DATA_HOME"]) / "taipo" / "k2t"
    k2t.mkdir(parents=True, exist_ok=True)
    victim = tmp_path / "victim.txt"
    victim.write_text("keep me")
    name = S.pack_name("int8")
    (k2t / (name + ".part")).symlink_to(victim)
    dest = S.install_model(model_path=str(dummy_pack(tmp_path / "p.tpk")))
    assert victim.read_text() == "keep me"
    assert dest.is_file() and not dest.is_symlink()


# ------------------------------------------------------------------ audit 7817da1 P1-5
def test_redirect_to_plain_http_elsewhere_is_refused(fake, tmp_path):
    d, pack = _serve_dir(tmp_path)
    sha = hashlib.sha256(pack.read_bytes()).hexdigest()
    with Server(d, redirects={"/k2t-v42-int8.tpk": "http://evil.example/k2t-v42-int8.tpk"}) as srv:
        with pytest.raises(S.SetupError, match="redirect"):
            S.install_model(url=f"{srv.url}/k2t-v42-int8.tpk", sha256=sha)


def test_https_to_http_redirect_is_refused():
    class Req:
        full_url = "https://models.example/k2t-v42-int8.tpk"
    with pytest.raises(S.SetupError, match="redirect"):
        S._SafeRedirect().redirect_request(Req(), None, 302, "Found", {}, "http://127.0.0.1/k2t-v42-int8.tpk")


@pytest.mark.parametrize("url", [
    "http://localhost@evil.example/k2t-v42-int8.tpk",
    "https://user:pw@models.example/k2t-v42-int8.tpk",
    "http://localhost.evil.example/k2t-v42-int8.tpk",
    "http://127.0.0.1\\@evil.example/k2t-v42-int8.tpk",
    "https://models.example/k2t\n-v42-int8.tpk",
    "ftp://models.example/k2t-v42-int8.tpk",
])
def test_suspicious_urls_are_refused(fake, url):
    with pytest.raises(S.SetupError, match="refusing"):
        S.install_model(url=url, sha256="0" * 64)


def _lib(script: str, *args, env=None, cwd=None):
    """Run `script` after sourcing install.sh in library mode (its checks, no install)."""
    e = dict(os.environ, TAIPO_INSTALL_LIB="1", **(env or {}))
    return subprocess.run(["sh", "-c", f'. "{INSTALL}"; {script}', "sh", *args], capture_output=True, text=True,
                          env=e, cwd=cwd, timeout=60)


@pytest.mark.parametrize("url,local_ok", [
    ("https://taipo.dev/releases/0.2.0", True),
    ("http://127.0.0.1:8000/r", True),
    ("http://[::1]:8000/r", True),
    ("http://localhost:@evil.example/r", False),   # matched the old "http://localhost:*" glob
    ("http://127.0.0.1:80@evil.example/r", False),
    ("http://localhost@evil.example/r", False),
    ("http://localhost.evil.example/r", False),
    ("http://127.0.0.1\\@evil.example/r", False),
    ("https://user@taipo.dev/r", False),
    ("https://taipo.dev/r x", False),
    ("ftp://taipo.dev/r", False),
])
def test_install_sh_url_check(url, local_ok):
    r = _lib('ALLOW_HTTP_LOCAL=1; check_url "$1" && echo OK', url)
    assert (r.stdout.strip() == "OK") == local_ok, r.stderr
    if url.startswith("http://"):  # never without --allow-http-localhost
        r = _lib('check_url "$1" && echo OK', url)
        assert r.returncode != 0 and "refusing" in r.stderr


@pytest.mark.parametrize("code", [1, 3])
def test_install_sh_fails_when_doctor_fails(tmp_path, code):
    """install.sh never swallows a failing `taipo-setup doctor`: it says so and exits with doctor's code."""
    setup = tmp_path / "taipo-setup"
    setup.write_text(f"#!/bin/sh\necho \"doctor $*\"\nexit {code}\n")
    setup.chmod(0o755)
    r = _lib('SETUP="$1"; FW=ibus; run_doctor; echo "after $?"', str(setup))
    assert r.returncode == code, r.stdout + r.stderr
    assert "doctor doctor --framework ibus" in r.stdout and "after" not in r.stdout
    assert f"taipo-setup doctor found problems (exit {code})" in r.stderr
    assert "done." not in r.stdout


def test_install_sh_succeeds_when_doctor_passes(tmp_path):
    setup = tmp_path / "taipo-setup"
    setup.write_text("#!/bin/sh\necho \"doctor $*\"\n")
    setup.chmod(0o755)
    r = _lib('SETUP="$1"; FW=fcitx5; run_doctor; echo "after $?"', str(setup))
    assert r.returncode == 0 and "doctor doctor --framework fcitx5" in r.stdout and "after 0" in r.stdout, r.stderr
    assert "doctor found problems" not in r.stderr


def test_install_sh_main_does_not_swallow_doctor():
    """main() reaches doctor only through run_doctor, never with `|| true`."""
    text = INSTALL.read_text()
    assert "doctor --framework \"$FW\" || true" not in text
    assert "\n  run_doctor\n" in text


@pytest.mark.skipif(not shutil.which("curl"), reason="needs curl")
def test_install_sh_fetch_never_follows_a_redirect_to_http(tmp_path):
    d = tmp_path / "srv"
    d.mkdir()
    (d / "real").write_text("x")
    with Server(d) as srv:
        with Server(d, redirects={"/SHA256SUMS": f"{srv.url}/real"}) as front:
            r = _lib('ALLOW_HTTP_LOCAL=1; fetch "$1" "$2" && echo FETCHED', f"{front.url}/SHA256SUMS",
                     str(tmp_path / "out"))
            assert "FETCHED" not in r.stdout and not (tmp_path / "out").exists()
            ok = _lib('ALLOW_HTTP_LOCAL=1; fetch "$1" "$2" && echo FETCHED', f"{srv.url}/real", str(tmp_path / "o2"))
            assert "FETCHED" in ok.stdout, ok.stderr


H1, H2 = "a" * 64, "b" * 64


@pytest.mark.parametrize("text,err", [
    (f"{H1}  taipo-ibus_0.2.0_amd64.deb\n{H2}  taipo-ibus_0.2.0_amd64.deb\n", "listed twice"),
    (f"{H1}  taipo-ibus_0.2.0_amd64.deb\n{H1}  fcitx5-taipo_0.2.0_amd64.deb\n", "same SHA-256"),
    (f"{H1}  taipo-ibus_$(id)_amd64.deb\n", "malformed"),
    (f"{H1}  ../taipo-ibus_0.2.0_amd64.deb\n", "malformed"),
    (f"{H1}  taipo ibus_0.2.0_amd64.deb\n", "malformed"),
    (f"{H1}  taipo-ibus_*_amd64.deb\n", "malformed"),
    (f"{H1}  taipo-ibus_0.2.0_amd64.deb\r\n", "malformed"),
    (f"{H1[:63]}  taipo-ibus_0.2.0_amd64.deb\n", "malformed"),
])
def test_install_sh_rejects_bad_manifest(tmp_path, text, err):
    f = tmp_path / "SHA256SUMS"
    f.write_text(text, newline="")
    r = _lib('check_sums "$1" && echo OK', str(f))
    assert r.returncode != 0 and err in r.stderr, r.stdout + r.stderr


def test_install_sh_accepts_good_manifest(tmp_path):
    f = tmp_path / "SHA256SUMS"
    f.write_text(f"{H1}  taipo-ibus_0.2.0_amd64.deb\n{H2} *fcitx5-taipo_0.2.0_amd64.deb\n\n")
    r = _lib('check_sums "$1" && expected_sha "$1" fcitx5-taipo_0.2.0_amd64.deb', str(f))
    assert r.returncode == 0 and r.stdout.strip() == H2, r.stderr


def test_install_sh_signature_hook(tmp_path):
    bin_ = tmp_path / "bin"
    bin_.mkdir()
    ms = bin_ / "minisign"
    ms.write_text('#!/bin/sh\necho "$@" >> "$MS_LOG"\nexit "${MS_RC:-0}"\n')
    ms.chmod(0o755)
    d = tmp_path / "w"
    d.mkdir()
    (d / "SHA256SUMS").write_text(f"{H1}  taipo-ibus_0.2.0_amd64.deb\n")
    env = {"PATH": f"{bin_}:{os.environ['PATH']}", "MS_LOG": str(tmp_path / "ms.log"), "TAIPO_MINISIGN_PUBKEY": "RWQtest"}
    run = 'REQUIRE_SIG=${REQ:-0}; verify_sums "$1" && echo PASSED'
    # No signature published: fine, unless --require-signature.
    assert "PASSED" in _lib(run, str(d), env=env).stdout
    r = _lib(run, str(d), env=dict(env, REQ="1"))
    assert r.returncode != 0 and "no verifiable signature" in r.stderr
    (d / "SHA256SUMS.minisig").write_text("sig")
    r = _lib(run, str(d), env=env)
    assert "signature ok" in r.stdout and "-P RWQtest" in (tmp_path / "ms.log").read_text()
    r = _lib(run, str(d), env=dict(env, MS_RC="1"))
    assert r.returncode != 0 and "does not verify" in r.stderr


def test_install_sh_refuses_userinfo_base_url(fake, tmp_path):
    # The whole script (x86_64 only): the base URL check runs before anything is downloaded.
    if os.uname().machine != "x86_64":
        pytest.skip("install.sh supports x86_64 only")
    osr = tmp_path / "os-release"
    osr.write_text("ID=ubuntu\nID_LIKE=debian\n")
    r = subprocess.run(["sh", str(INSTALL), "--framework", "ibus", "--base-url", "http://localhost:@evil.invalid/r"],
                       capture_output=True, text=True, env=dict(os.environ, TAIPO_OS_RELEASE=str(osr)))
    assert r.returncode != 0 and "refusing" in r.stderr, r.stderr


# ------------------------------------------------------------------ audit 7817da1 P1-4
@pytest.fixture(params=["fallback", "glib"])
def parser(request, monkeypatch):
    if request.param == "fallback":
        monkeypatch.setattr(S, "_GLIB_OFF", True, raising=False)
    elif getattr(S, "_glib", lambda: None)() is None:
        pytest.skip("PyGObject not installed")
    return request.param


def test_failed_gsettings_read_changes_nothing(fake, monkeypatch, parser):
    set_sources(fake, "[('xkb', 'us'), ('ibus', 'chewing')]")
    monkeypatch.setenv("FAKE_GSETTINGS_FAIL_GET", "1")
    with pytest.raises(S.SetupError, match="gsettings get failed"):
        S.enable("ibus")
    with pytest.raises(S.SetupError, match="gsettings get failed"):
        S.disable("ibus")
    assert not (S.paths.config_dir() / S.BACKUP_GNOME).exists()
    assert not [c for c in log(fake) if c[:2] == ["gsettings", "set"]]
    monkeypatch.delenv("FAKE_GSETTINGS_FAIL_GET")
    assert sources(fake) == [("xkb", "us"), ("ibus", "chewing")]


@pytest.mark.parametrize("text,items", [
    ("@a(ss) []", []),
    ("[]", []),
    ("[('xkb', 'us'), ('xkb', \"O'Brien\")]", [("xkb", "us"), ("xkb", "O'Brien")]),
    ("[('xkb', 'tab\\there'), ('ibus', 'a\\\\b')]", [("xkb", "tab\there"), ("ibus", "a\\b")]),
    ("[('xkb', 'it\\'s'), ('ibus', '\\u4e2d')]", [("xkb", "it's"), ("ibus", "中")]),
])
def test_gvariant_sources_exact(parser, text, items):
    assert S.parse_sources(text) == items
    assert S.parse_sources(S.format_sources(items)) == items


@pytest.mark.parametrize("text", ["[('xkb', 'us'", "[('xkb')]", "[('xkb', 'us', 'x')]", "nonsense", "[('a', 'b')] x"])
def test_unreadable_sources_are_refused(parser, text):
    with pytest.raises(S.SetupError, match="cannot read"):
        S.parse_sources(text)


@pytest.mark.parametrize("raw,keep", [
    ("[('xkb', 'us'), ('xkb', \"O'Brien\")]", [("xkb", "us"), ("xkb", "O'Brien")]),
    ("[('xkb', 'tab\\there'), ('ibus', 'chewing')]", [("xkb", "tab\there"), ("ibus", "chewing")]),
    ("@a(ss) []", None),
])
def test_enable_disable_ibus_preserve_every_entry(fake, parser, raw, keep):
    set_sources(fake, raw)
    S.enable("ibus")
    got = sources(fake)
    if keep is None:  # empty list: GNOME shows the system layout, so it is written explicitly
        assert got[-1] == ("ibus", "taipo") and got[0][0] == "xkb"
        S.disable("ibus")
        assert sources(fake) == []  # and disable gives the empty list back
    else:
        assert got == keep + [("ibus", "taipo")]
        assert (S.paths.config_dir() / S.BACKUP_GNOME).read_text().strip() == raw
        S.disable("ibus")
        assert sources(fake) == keep


def test_fcitx5_removal_updates_every_live_group_and_the_profile(fake, monkeypatch, tmp_path, parser):
    set_running(fake, "fcitx5")
    prof = Path(os.environ["XDG_CONFIG_HOME"]) / "fcitx5" / "profile"
    prof.parent.mkdir(parents=True, exist_ok=True)
    prof.write_text("[Groups/0]\nName=Default\nDefault Layout=us\nDefaultIM=taipo\n\n"
                    "[Groups/0/Items/0]\nName=keyboard-us\nLayout=\n\n[Groups/0/Items/1]\nName=taipo\nLayout=\n\n"
                    "[Groups/1]\nName=Work\nDefault Layout=de\nDefaultIM=keyboard-de\n\n"
                    "[Groups/1/Items/0]\nName=taipo\nLayout=\n\n[Groups/1/Items/1]\nName=keyboard-de\nLayout=\n\n"
                    "[GroupOrder]\n0=Default\n1=Work\n")
    st = tmp_path / "fcitx5-state.json"
    st.write_text(json.dumps({"group": "Default", "groups": {
        "Default": {"layout": "us", "items": [["keyboard-us", ""], ["taipo", ""]]},
        "Work": {"layout": "de", "items": [["taipo", ""], ["keyboard-de", ""]]}}}))
    monkeypatch.setenv("FAKE_GDBUS_STATE", str(st))
    msgs = S.disable("fcitx5")
    g = json.loads(st.read_text())["groups"]
    assert g["Default"]["items"] == [["keyboard-us", ""]] and g["Work"]["items"] == [["keyboard-de", ""]]
    assert any("Default, Work" in m for m in msgs), msgs
    text = prof.read_text()
    assert "Name=taipo" not in text and "DefaultIM=keyboard-us" in text and "DefaultIM=keyboard-de" in text


def test_native_validator_rejects_what_the_python_check_misses(tmp_path):
    # audit 2fb331d P1-2: the engine's own validator (taipo_k2t_validate) agrees on every case.
    from contract import core_lib_path
    from setup_fakes import tiny_pack_bytes as tp
    lib = core_lib_path()
    if lib is None:
        pytest.skip("libtaipo_core not built")
    os.environ["TAIPO_CORE_LIB"] = str(lib)
    try:
        good = tmp_path / "good.tpk"
        good.write_bytes(tp())
        assert S._native_validate(good) == ""
        for label, raw in (("conv1", tp(patch=lambda t: t.pop("enc.conv1.w"))),
                           ("offsets", tp(offsets=[0, 1, 2, 5, 3, 6, 7, 8, 8]))):
            bad = tmp_path / f"{label}.tpk"
            bad.write_bytes(raw)
            assert S._native_validate(bad), label
    finally:
        del os.environ["TAIPO_CORE_LIB"]


def test_doctor_reports_a_pack_the_engine_would_refuse(fake, tmp_path, monkeypatch):
    from setup_fakes import tiny_pack_bytes as tp
    bad = tmp_path / "bad.tpk"
    bad.write_bytes(tp(offsets=[0, 1, 2, 5, 3, 6, 7, 8, 8]))
    monkeypatch.setenv("TAIPO_K2T_PACK", str(bad))
    model = next(c for c in S.doctor("ibus") if c["id"] == "model")
    assert not model["ok"] and "vocab table" in model["state"]


# ------------------------------------------------------------------ audit 2fb331d P1-4
def test_two_enable_disable_cycles_keep_an_explicit_layout(fake):
    # Start empty, enable, disable; then the user explicitly sets US and runs a second cycle. The
    # second disable must keep US: only the layout the current enable made up is removed.
    set_sources(fake, "@a(ss) []")
    S.enable("ibus")
    assert sources(fake) == [("xkb", S.system_xkb_layout()), ("ibus", "taipo")]
    S.disable("ibus")
    assert sources(fake) == []
    set_sources(fake, "[('xkb', 'us')]")
    S.enable("ibus")
    assert sources(fake) == [("xkb", "us"), ("ibus", "taipo")]
    S.disable("ibus")
    assert sources(fake) == [("xkb", "us")]


def test_failed_restore_is_reported_with_the_previous_list(fake, monkeypatch):
    raw = """[('xkb', 'us'), ('xkb', 'a"b $HOME')]"""  # a quote and a $ the shell must not touch
    set_sources(fake, raw)
    monkeypatch.setenv("FAKE_GSETTINGS_SET_PLAN", "mangle,fail")
    with pytest.raises(S.SetupError) as e:
        S.enable("ibus")
    msg = str(e.value)
    assert "restoring the previous list failed" in msg
    # The hand-restore command is shell-quoted (shlex.join), so it can be pasted as is.
    import shlex
    cmd = msg.split("set it back by hand: ", 1)[1]
    assert shlex.split(cmd) == ["gsettings", "set", S.GNOME_SCHEMA, "sources", raw]
    assert "was restored" not in msg


def test_failed_fcitx5_save_is_not_reported_as_applied(fake, monkeypatch, tmp_path):
    _live_fcitx5(fake, monkeypatch, tmp_path)
    monkeypatch.setenv("FAKE_GDBUS_SAVE_FAIL", "1")
    msgs = S.enable("fcitx5")
    assert not any("running Fcitx5 group" in m for m in msgs)
    assert any("fcitx5-remote -e" in m for m in msgs)


# ------------------------------------------------------------------ audit 2fb331d P1-5
def test_uppercase_https_origin_may_not_redirect_to_http():
    import urllib.request
    h = S._SafeRedirect()
    req = urllib.request.Request("HTTPS://example.invalid/k2t.tpk")
    with pytest.raises(S.SetupError):
        h.redirect_request(req, None, 302, "Found", {}, "http://127.0.0.1:9/k2t.tpk")
    with pytest.raises(S.SetupError):
        S._check_url("HTTP://example.invalid/x")
    S._check_url("HTTPS://example.invalid/x")  # still https


@pytest.mark.parametrize("text,why", [
    ("a" * 64 + "  test.tpk\n" + "b" * 64 + "  sub/test.tpk\n", "malformed"),
    ("a" * 64 + "  test.tpk\n" + "b" * 64 + "  test.tpk\n", "listed twice"),
    ("a" * 64 + "  test.tpk\n" + "a" * 64 + "  other.tpk\n", "same SHA-256"),
    ("not a sums line\n", "malformed"),
])
def test_sums_manifest_is_parsed_strictly(text, why):
    with pytest.raises(S.SetupError, match=why):
        S.parse_sums(text)


def test_install_sh_installs_only_the_packages_by_default():
    """The model is inside taipo-ibus (macOS DMG parity): install.sh never looks for a .tpk in the
    release or in SHA256SUMS; only an explicit --model-path / --model-url adds one."""
    text = INSTALL.read_text()
    assert '--local-dir "$SRC"' not in text
    assert ".tpk" not in text.split("main() {", 1)[1].replace("<file.tpk>", "")
    assert 'if [ -n "$MODEL" ]; then "$SETUP" model install --model-path "$MODEL"; fi' in text
    assert 'if [ -n "$MODEL_URL" ]; then "$SETUP" model install --url "$MODEL_URL"; fi' in text


def test_bootstrap_curl_examples_pin_https():
    for doc in (ROOT / "INSTALL-UX.md", ROOT / "README.md"):
        lines = [ln for ln in doc.read_text().splitlines() if "install.sh | sh" in ln and ln.startswith("curl")]
        assert lines and all("--proto '=https' --tlsv1.2" in ln for ln in lines), doc


def _native_only(monkeypatch):
    """The Python check off, the engine's validator on: proves setup acts on the native verdict."""
    from contract import core_lib_path
    lib = core_lib_path()
    if lib is None:
        pytest.skip("libtaipo_core not built")
    monkeypatch.setenv("TAIPO_CORE_LIB", str(lib))
    monkeypatch.setattr(S, "check_pack", lambda path: None)


def test_install_model_refuses_what_only_the_native_validator_rejects(fake, tmp_path, monkeypatch):
    from setup_fakes import tiny_pack_bytes as tp
    good = S.install_model(model_path=str(dummy_pack(tmp_path / "good.tpk")))
    before = good.read_bytes()
    _native_only(monkeypatch)
    bad = tmp_path / "bad.tpk"
    bad.write_bytes(tp(patch=lambda t: t.pop("enc.conv1.w")))
    with pytest.raises(S.SetupError, match="enc.conv1.w"):
        S.install_model(model_path=str(bad))
    assert good.read_bytes() == before
    assert sorted(p.name for p in good.parent.iterdir()) == [good.name]


def test_doctor_uses_the_native_verdict(fake, tmp_path, monkeypatch):
    from setup_fakes import tiny_pack_bytes as tp
    _native_only(monkeypatch)
    bad = tmp_path / "bad.tpk"
    bad.write_bytes(tp(patch=lambda t: t.pop("enc.conv1.w")))
    monkeypatch.setenv("TAIPO_K2T_PACK", str(bad))
    model = next(c for c in S.doctor("ibus") if c["id"] == "model")
    assert not model["ok"] and "enc.conv1.w" in model["state"]


def test_failed_enable_leaves_no_layout_record(fake, monkeypatch):
    set_sources(fake, "@a(ss) []")
    monkeypatch.setenv("FAKE_GSETTINGS_SET_PLAN", "fail")
    with pytest.raises(S.SetupError):
        S.enable("ibus")
    assert not (S.paths.config_dir() / S.SYNTH_GNOME).exists()


def test_doctor_reports_a_list_dtype_without_crashing(fake, tmp_path, monkeypatch):
    from setup_fakes import tiny_pack_bytes as tp
    bad = tmp_path / "bad.tpk"
    bad.write_bytes(tp(patch=lambda t: t["enc.pe"].update(dtype=[])))
    monkeypatch.setenv("TAIPO_K2T_PACK", str(bad))
    model = next(c for c in S.doctor("ibus") if c["id"] == "model")
    assert not model["ok"] and "dtype" in model["state"]
