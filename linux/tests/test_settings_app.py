"""taipo-settings imports with the system GTK4/Libadwaita and its non-GUI logic is wired.
Windows are not opened in tests (no display on CI, and never on the owner's live session)."""
import pytest


def _require_gtk4_adw():
    gi = pytest.importorskip("gi")
    try:
        gi.require_version("Gtk", "4.0")
        gi.require_version("Adw", "1")
    except ValueError:
        pytest.skip("GTK4/Libadwaita typelibs not installed")


def test_settings_module_imports():
    _require_gtk4_adw()
    from taipo_linux import settings_app
    assert settings_app.APP_ID == "dev.taipo.Settings"
    assert set(settings_app.VARIANT_LABELS) == {"int8_lmfp32", "int8"}
    assert set(settings_app.ORIENT_LABELS) == {"vertical", "horizontal"}
    assert list(settings_app.HOTKEY_LABELS)[0] == "Shift_R"


SETUP_SMOKE = r'''
import sys
# The one-command install has no venv: the window must build without numpy / onnxruntime.
for m in ("numpy", "onnxruntime", "tokenizers"):
    sys.modules[m] = None
sys.path.insert(0, sys.argv[1])
import gi
gi.require_version("Gtk", "4.0"); gi.require_version("Adw", "1")
from gi.repository import Adw, GLib
from taipo_linux import settings_app
res = {}
def act(app):
    w = settings_app.SettingsWindow(app); w.present()
    def probe():
        if not hasattr(w, "setup_checks"):  # doctor checks still running in their thread
            return True
        rows = {k: (r.get_title(), r.get_subtitle()) for k, r in w.setup_rows.items()}
        res.update(rows=rows, enable_visible=w.enable_btn.get_visible(), hint=w.try_entry.get_placeholder_text(),
                   pick=w.model_pick_btn.get_label(), dl_visible=w.model_dl_btn.get_visible(),
                   pick_visible=w.model_pick_btn.get_visible())
        if len(sys.argv) > 3:  # bundled model: nothing else to drive
            app.quit(); return False
        w.try_entry.set_text("中 cli")
        res["typed"] = w.try_entry.get_text()
        w.enable_btn.emit("clicked")
        res["checks_before"] = w.setup_checks
        GLib.timeout_add(200, after_enable); return False
    def after_enable():
        if w.setup_checks is res["checks_before"]:  # wait for the re-check after 「啟用 Taipo」
            return True
        res.update(after_sub=w.setup_rows["input_source"].get_subtitle(), after_visible=w.enable_btn.get_visible())
        res["checks_mid"] = w.setup_checks
        w.install_local_pack(sys.argv[2])
        GLib.timeout_add(200, finish); return False
    def finish():
        if w.setup_checks is res["checks_mid"]:
            return True
        res["model_after"] = w.setup_rows["model"].get_subtitle()
        res.pop("checks_before", None); res.pop("checks_mid", None)
        app.quit(); return False
    GLib.timeout_add(200, probe)
    GLib.timeout_add(60000, lambda: app.quit() or False)  # never hang the test run
app = Adw.Application(application_id="dev.taipo.SettingsSetupSmoke")
app.connect("activate", act)
app.run([])
print(repr(res))
'''


def _setup_smoke(tmp_path, bundled: bool):
    import ast
    import os
    import shutil
    import subprocess
    import sys
    import time
    _require_gtk4_adw()
    if not shutil.which("gtk4-broadwayd"):
        pytest.skip("gtk4-broadwayd not installed")
    from conftest import ROOT
    from setup_fakes import dummy_pack, make_fake_bin
    fake = make_fake_bin(tmp_path)
    (tmp_path / "xdg_runtime_dir" / "bus").write_text("")
    disp = ":%d" % (40 + (os.getpid() + 7) % 50)
    env = dict(os.environ, GDK_BACKEND="broadway", BROADWAY_DISPLAY=disp, **fake)
    env.pop("DBUS_SESSION_BUS_ADDRESS", None)
    for v in ("TAIPO_K2T_PACK", "TAIPO_MODEL_URL", "TAIPO_HOME"):
        env.pop(v, None)
    # Hermetic: never see an IBus component or Fcitx5 addon installed on this machine.
    (tmp_path / "no-component").mkdir()
    env.update(IBUS_COMPONENT_PATH=str(tmp_path / "no-component"), XDG_DATA_DIRS=str(tmp_path / "no-component"))
    pack = dummy_pack(tmp_path / "picked.tpk")
    extra = []
    if bundled:
        sysdir = tmp_path / "system-models"
        sysdir.mkdir()
        dummy_pack(sysdir / "taipo-typing.tpk")
        env["TAIPO_SYSTEM_MODEL_DIR"] = str(sysdir)
        extra = ["bundled"]
    bw = subprocess.Popen(["gtk4-broadwayd", disp], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=env)
    try:
        time.sleep(1)
        script = tmp_path / "setup_smoke.py"
        script.write_text(SETUP_SMOKE, encoding="utf-8")
        r = subprocess.run([sys.executable, "-I", str(script), str(ROOT / "src"), str(pack), *extra],
                           capture_output=True, text=True, timeout=90, env=env)
        assert r.returncode == 0 and r.stdout.strip(), r.stderr[-2000:]
        return ast.literal_eval(r.stdout.strip().splitlines()[-1])
    finally:
        bw.kill()
        bw.wait()


def test_setup_card_and_try_box_headless_broadway(tmp_path, monkeypatch):
    """Setup & Status card on a private Broadway display: three status rows, the try-typing box, the
    「啟用 Taipo」 button (against fake gsettings / ibus on PATH) and picking a local .tpk file."""
    res = _setup_smoke(tmp_path, bundled=False)
    assert [t for t, _ in res["rows"].values()] == ["① 引擎狀態", "② 打字模型", "③ 系統輸入來源"]
    assert "taipo-setup model install" in res["rows"]["model"][1], res
    assert res["rows"]["engine"][1].startswith("IBus 元件未註冊"), res
    assert res["enable_visible"] is True and res["pick"] == "選擇 .tpk 檔" and res["dl_visible"] is False
    assert "Super+Space" in res["hint"] or "5j/ cli" in res["hint"]
    assert res["typed"] == "中 cli"
    assert "('ibus', 'taipo')" in (tmp_path / "gsettings-sources").read_text()
    assert "已在 GNOME 輸入來源" in res["after_sub"] and res["after_visible"] is False
    assert "k2t-v42-int8.tpk" in res["model_after"]
    assert (tmp_path / "xdg_data_home" / "taipo" / "k2t" / "k2t-v42-int8.tpk").is_file()
    assert res["pick_visible"] is True  # weight-free dev build keeps the manual .tpk import


def test_setup_card_bundled_model_hides_manual_import(tmp_path):
    """A package with the bundled typing model (macOS DMG parity): 「離線模型：已內建就緒」, and no
    download or .tpk buttons."""
    res = _setup_smoke(tmp_path, bundled=True)
    assert res["rows"]["model"][1] == "離線模型：已內建就緒", res
    assert res["pick_visible"] is False and res["dl_visible"] is False, res


SMOKE = r'''
import sys
sys.path.insert(0, sys.argv[1])
import gi
gi.require_version("Gtk", "4.0"); gi.require_version("Adw", "1")
from gi.repository import Adw, GLib
from taipo_linux import settings_app, config
res = {}
def act(app):
    w = settings_app.SettingsWindow(app); w.present()
    def probe():
        res.update(title=w.get_title(), voice=w.voice_switch.get_active(), model=w.model_row.get_subtitle(),
                   vim=w.vim_switch.get_active(), vim_title=w.vim_switch.get_title())
        w.voice_switch.set_active(True)  # no model yet: must bounce back OFF
        w.vim_switch.set_active(True)
        GLib.timeout_add(300, finish); return False
    def finish():
        res.update(after=w.voice_switch.get_active(), cfg_voice=config.load().voice_enabled,
                   cfg_vim=config.load().vim_mode)
        app.quit(); return False
    GLib.timeout_add(500, probe)
app = Adw.Application(application_id="dev.taipo.SettingsSmoke")
app.connect("activate", act)
app.run([])
print(repr(res))
'''


def test_settings_window_headless_broadway(tmp_path):
    """Builds the real window on a private GTK Broadway display (no desktop session involved)."""
    import os
    import shutil
    import subprocess
    import time
    import ast
    _require_gtk4_adw()
    if not shutil.which("gtk4-broadwayd"):
        pytest.skip("gtk4-broadwayd not installed")
    from conftest import ROOT
    from setup_fakes import make_fake_bin
    disp = ":%d" % (40 + os.getpid() % 50)
    # The window's setup card runs the doctor checks: keep them on fake gsettings / ibus.
    env = dict(os.environ, GDK_BACKEND="broadway", BROADWAY_DISPLAY=disp, **make_fake_bin(tmp_path))
    bw = subprocess.Popen(["gtk4-broadwayd", disp], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=env)
    try:
        time.sleep(1)
        script = tmp_path / "smoke.py"
        script.write_text(SMOKE, encoding="utf-8")
        import sys
        r = subprocess.run([sys.executable, "-I", str(script), str(ROOT / "src")], capture_output=True, text=True,
                           timeout=60, env=env)
        assert r.returncode == 0 and r.stdout.strip(), r.stderr[-2000:]
        res = ast.literal_eval(r.stdout.strip().splitlines()[-1])
    finally:
        bw.kill()
        bw.wait()
    assert res["title"] == "Taipo 設定"
    assert res["voice"] is False and res["after"] is False and res["cfg_voice"] is False
    assert res["vim"] is False and res["vim_title"] == "改字模式啟用 Vim 鍵位" and res["cfg_vim"] is True
    assert "941 MiB" in res["model"]
