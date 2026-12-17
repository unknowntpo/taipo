"""taipo-settings: GNOME settings app (GTK4 + Libadwaita, system PyGObject; no extra packages).

Pages:
- 設定 Setup & status: engine, typing model (the bundled one shows 「離線模型：已內建就緒」; a
  weight-free dev build offers download or a local .tpk), system input source (one-click
  「啟用 Taipo」 via setup_cli), and a try-typing box.
- 打字 Typing: candidate layout, Shift-tap English toggle, Vim keys in review, learning, reset
  dictionary (model precision only without a bundled model).
- 語音 Offline voice (opt-in, default OFF): enable switch, hardware hint, model download/verify/delete
  with progress, hold-to-talk key.

Every change is saved to config.json at once; the engine picks it up on the next focus-in.
The logic lives in config / hardware / voice_models / userdict, which have no GTK dependency.
"""
from __future__ import annotations

import sys
import threading
from pathlib import Path

import gi

gi.require_version("Gtk", "4.0")
gi.require_version("Adw", "1")
from gi.repository import Adw, Gio, GLib, Gtk  # noqa: E402

if __package__ in (None, ""):
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from taipo_linux import __version__, config, hardware, paths, setup_cli, userdict, voice, voice_models  # noqa: E402

APP_ID = "dev.taipo.Settings"
VARIANT_LABELS = {"int8_lmfp32": "int8 + fp32 輸出層（建議，較準）", "int8": "int8（較小，較快）"}
ORIENT_LABELS = {"vertical": "直排（預設）", "horizontal": "橫排"}
HOTKEY_LABELS = {"Shift_R": "右 Shift（預設）", "Control_R": "右 Ctrl", "Alt_R": "右 Alt"}
TRY_HINT = "按 Super+Space 切到 T，試打：5j/ cli"
REVIEW_HINT = ("←/→ 移到上一個或下一個詞，↓ 打開候選字；選單開著時 ←/→ 逐字移動並列出同音字。"
               "-/= 翻頁，1–9 只換掉選中的字，Backspace 就地重打，Esc 退出，Enter 送出整句。")
VIM_HINT = "只在改字或選字時生效：h/l 換字、j/k 選字、Tab 跳到下一個不確定的詞、Space/Enter 送出；打字時 h/j/k/l 仍是注音"
SETUP_ROWS = (("engine", "① 引擎狀態"), ("model", "② 打字模型"), ("input_source", "③ 系統輸入來源"))


def _combo(title, subtitle, labels: dict, current: str, on_change):
    row = Adw.ComboRow(title=title, subtitle=subtitle)
    keys = list(labels)
    row.set_model(Gtk.StringList.new([labels[k] for k in keys]))
    row.set_selected(keys.index(current) if current in keys else 0)
    row.connect("notify::selected", lambda r, _p: on_change(keys[r.get_selected()]))
    return row


def _switch(title, subtitle, active: bool, on_change):
    row = Adw.SwitchRow(title=title, subtitle=subtitle)
    row.set_active(active)
    row.connect("notify::active", lambda r, _p: on_change(r.get_active()))
    return row


class SettingsWindow(Adw.ApplicationWindow):
    def __init__(self, app):
        super().__init__(application=app, title="Taipo 設定")
        self.set_default_size(640, 720)
        self.cfg = config.load()
        self.hw = hardware.detect()
        self._cancel = threading.Event()
        self._busy = False

        view = Adw.ToolbarView()
        header = Adw.HeaderBar()
        stack = Adw.ViewStack()
        switcher = Adw.ViewSwitcher(stack=stack, policy=Adw.ViewSwitcherPolicy.WIDE)
        header.set_title_widget(switcher)
        view.add_top_bar(header)
        self.toasts = Adw.ToastOverlay(child=stack)
        view.set_content(self.toasts)
        self.set_content(view)
        stack.add_titled_with_icon(self._setup_page(), "setup", "設定", "emblem-ok-symbolic")
        stack.add_titled_with_icon(self._typing_page(), "typing", "打字", "input-keyboard-symbolic")
        stack.add_titled_with_icon(self._voice_page(), "voice", "語音", "audio-input-microphone-symbolic")

    # ---------------------------------------------------------------- helpers
    def _set(self, **kw):
        for k, v in kw.items():
            setattr(self.cfg, k, v)
        config.save(self.cfg)

    def toast(self, text):
        self.toasts.add_toast(Adw.Toast(title=text, timeout=3))

    # ---------------------------------------------------------------- setup & status
    def _setup_page(self):
        page = Adw.PreferencesPage()
        g = Adw.PreferencesGroup(title="快速設定與檢查", description="三項都打勾，就能在任何 App 打字。")
        again = Gtk.Button(icon_name="view-refresh-symbolic", valign=Gtk.Align.CENTER, tooltip_text="重新檢查",
                           css_classes=["flat"])
        again.connect("clicked", lambda *_: self.refresh_setup())
        g.set_header_suffix(again)
        self.setup_rows, self.setup_icons = {}, {}
        for cid, title in SETUP_ROWS:
            row = Adw.ActionRow(title=title, use_markup=False)  # fix hints contain <file> placeholders
            row.set_subtitle_lines(0)
            icon = Gtk.Image(icon_name="content-loading-symbolic")
            row.add_prefix(icon)
            self.setup_rows[cid], self.setup_icons[cid] = row, icon
            g.add(row)
        box = Gtk.Box(spacing=6, valign=Gtk.Align.CENTER)
        self.model_dl_btn = Gtk.Button(label="下載", css_classes=["suggested-action"])
        self.model_dl_btn.connect("clicked", lambda *_: self._model_download())
        self.model_pick_btn = Gtk.Button(label="選擇 .tpk 檔")
        self.model_pick_btn.connect("clicked", lambda *_: self._model_pick())
        box.append(self.model_dl_btn)
        box.append(self.model_pick_btn)
        self.setup_rows["model"].add_suffix(box)
        self.enable_btn = Gtk.Button(label="啟用 Taipo", valign=Gtk.Align.CENTER, css_classes=["suggested-action"])
        self.enable_btn.connect("clicked", lambda *_: self._enable())
        self.setup_rows["input_source"].add_suffix(self.enable_btn)
        page.add(g)

        t = Adw.PreferencesGroup(title="試打框", description=TRY_HINT)
        self.try_entry = Gtk.Entry(placeholder_text="在這裡試打：5j/ cli → 中 cli", hexpand=True)
        t.add(self.try_entry)
        page.add(t)
        self.refresh_setup()
        return page

    def refresh_setup(self):
        """Runs the doctor checks off the UI thread (gsettings and /proc reads), then updates the rows."""
        def work():
            try:
                checks = {c["id"]: c for c in setup_cli.doctor()}
            except Exception as e:  # never let a broken check take the window down
                checks = {cid: {"ok": False, "state": f"檢查失敗：{e}", "fix": None} for cid, _ in SETUP_ROWS}
            GLib.idle_add(lambda: self._show_setup(checks) and False)
        threading.Thread(target=work, daemon=True).start()

    def _show_setup(self, checks):
        self.setup_checks = checks
        for cid, _ in SETUP_ROWS:
            c = checks.get(cid, {"ok": False, "state": "未知", "fix": None})
            self.setup_rows[cid].set_subtitle(c["state"] + (f"\n修正：{c['fix']}" if c.get("fix") else ""))
            self.setup_icons[cid].set_from_icon_name("emblem-ok-symbolic" if c["ok"] else "dialog-warning-symbolic")
        self.enable_btn.set_visible(not checks.get("input_source", {}).get("ok"))
        model_ok = checks.get("model", {}).get("ok")
        # The package ships the model (macOS DMG parity): no manual .tpk steps unless this is a
        # weight-free dev build, where the download / pick buttons stay.
        bundled = model_ok and checks.get("model", {}).get("state") == setup_cli.BUNDLED_READY
        self.model_dl_btn.set_visible(not model_ok and setup_cli.model_url_known())
        self.model_pick_btn.set_visible(not bundled)
        self.model_pick_btn.set_label("更換 .tpk 檔" if model_ok else "選擇 .tpk 檔")
        return False

    def _setup_job(self, work, done_text):
        for b in (self.enable_btn, self.model_dl_btn, self.model_pick_btn):
            b.set_sensitive(False)

        def run():
            try:
                res, err = work(), None
            except Exception as e:
                res, err = None, e

            def ui():
                for b in (self.enable_btn, self.model_dl_btn, self.model_pick_btn):
                    b.set_sensitive(True)
                self.toast(f"失敗：{err}" if err else done_text(res))
                self.refresh_setup()
                return False
            GLib.idle_add(ui)
        threading.Thread(target=run, daemon=True).start()

    def _enable(self):
        self._setup_job(lambda: setup_cli.enable(), lambda msgs: msgs[0] if msgs else "已啟用")

    def _model_progress(self, done, total):
        if total:
            GLib.idle_add(lambda: self.setup_rows["model"].set_subtitle(
                f"下載中 {done * 100 // total}%（{done >> 20} / {total >> 20} MiB）") and False)

    def _model_download(self):
        self._setup_job(lambda: setup_cli.install_model(progress=self._model_progress),
                        lambda p: f"模型已就緒：{p.name}")

    def _model_pick(self):
        dialog = Gtk.FileDialog(title="選擇離線模型檔（.tpk）")
        filt = Gtk.FileFilter(name="Taipo 模型（*.tpk）")
        filt.add_pattern("*.tpk")
        store = Gio.ListStore.new(Gtk.FileFilter)
        store.append(filt)
        dialog.set_filters(store)

        def picked(d, res):
            try:
                f = d.open_finish(res)
            except GLib.Error:
                return  # cancelled
            self.install_local_pack(f.get_path())
        dialog.open(self, None, picked)

    def install_local_pack(self, path):
        self._setup_job(lambda: setup_cli.install_model(model_path=path), lambda p: f"模型已就緒：{p.name}")

    # ---------------------------------------------------------------- typing
    def _typing_page(self):
        page = Adw.PreferencesPage()
        g = Adw.PreferencesGroup(title="輸入", description="變更在下次切回輸入框時生效。")
        if paths.system_pack() is None:  # weight-free dev build: the user picks which pack to load
            g.add(_combo("模型精度", "模型檔 k2t-v42-<精度>.tpk；沒有這個檔時用 int8", VARIANT_LABELS, self.cfg.variant,
                         lambda v: self._set(variant=v)))
        g.add(_combo("候選字排列", "直排或橫排；-/= 或 PgUp/PgDn 換頁，←/→ 換字，1–9 選字", ORIENT_LABELS,
                     self.cfg.orientation, lambda v: self._set(orientation=v)))
        g.add(_switch("單按 Shift 切換英文", "放開 Shift 前沒有按其他鍵時才算", self.cfg.shift_toggles_english,
                      lambda v: self._set(shift_toggles_english=v)))
        page.add(g)

        r = Adw.PreferencesGroup(title="改字", description=REVIEW_HINT)
        self.vim_switch = _switch("改字模式啟用 Vim 鍵位", VIM_HINT, self.cfg.vim_mode, lambda v: self._set(vim_mode=v))
        r.add(self.vim_switch)
        page.add(r)

        g2 = Adw.PreferencesGroup(title="個人字典",
                                  description="只從你明確選取的候選字學習；密碼欄與單一英文字 Enter 送出不會學習。")
        g2.add(_switch("學習我的選字", None, self.cfg.learning, lambda v: self._set(learning=v)))
        reset = Adw.ActionRow(title="清除個人字典", subtitle=f"{len(userdict.UserDict())} 筆")
        btn = Gtk.Button(label="清除", valign=Gtk.Align.CENTER, css_classes=["destructive-action"])
        btn.connect("clicked", lambda *_: self._confirm_reset(reset))
        reset.add_suffix(btn)
        g2.add(reset)
        page.add(g2)

        about = Adw.PreferencesGroup(title="關於")
        about.add(Adw.ActionRow(title=f"Taipo for Linux {__version__}", subtitle="IBus / Fcitx5 · 原生核心（Rust）· 離線整句轉換"))
        page.add(about)
        return page

    def _confirm_reset(self, row):
        d = Adw.AlertDialog(heading="清除個人字典？", body="所有學過的選字都會刪除，無法復原。")
        d.add_response("cancel", "取消")
        d.add_response("reset", "清除")
        d.set_response_appearance("reset", Adw.ResponseAppearance.DESTRUCTIVE)

        def done(_d, resp):
            if resp == "reset":
                n = userdict.reset()
                row.set_subtitle("0 筆")
                self.toast(f"已清除 {n} 筆")
        d.connect("response", done)
        d.present(self)

    # ---------------------------------------------------------------- voice
    def _voice_page(self):
        page = Adw.PreferencesPage()
        g = Adw.PreferencesGroup(
            title="離線語音（選用）",
            description=(f"Qwen3-ASR 0.6B int8（{voice_models.LICENSE}，與 Taipo iOS 相同模型），完全在本機執行。"
                         f"預設關閉；開啟前需下載約 {voice_models.TOTAL_BYTES >> 20} MiB。"
                         "辨識在獨立的 taipo-voice-helper 程序（約 1.3–2.6 GB），閒置 5 分鐘自動結束。"))
        self.voice_switch = _switch("啟用離線語音", "按住熱鍵說話，放開後辨識並送出", self.cfg.voice_enabled,
                                    self._toggle_voice)
        g.add(self.voice_switch)
        g.add(_combo("按住說話的按鍵", "短按仍是原本功能（例如 Shift 切換英文）", HOTKEY_LABELS,
                     self.cfg.voice_hotkey, lambda v: self._set(voice_hotkey=v)))
        page.add(g)

        hw = Adw.PreferencesGroup(title="這台電腦")
        hw.add(Adw.ActionRow(title=self.hw.cpu_model, subtitle=f"{self.hw.cpu_cores} 核心 · {self.hw.ram_gib} GiB RAM"))
        hw.add(Adw.ActionRow(title="GPU", subtitle=self.hw.gpu or "未偵測到 NVIDIA CUDA GPU，使用 CPU"))
        hint = Adw.ActionRow(title="預估速度", subtitle=self.hw.hint)
        hint.set_subtitle_lines(0)
        hw.add(hint)
        if not voice.sherpa_available():
            miss = Adw.ActionRow(title="缺少 sherpa-onnx", subtitle="執行：pip install sherpa-onnx opencc（裝進 Taipo 的 venv）")
            miss.set_subtitle_lines(0)
            hw.add(miss)
        page.add(hw)

        mg = Adw.PreferencesGroup(title="模型")
        self.model_row = Adw.ActionRow(title=voice_models.UPSTREAM_REPO.split("/")[1])
        self.model_row.set_subtitle_lines(0)
        self.progress = Gtk.ProgressBar(valign=Gtk.Align.CENTER, hexpand=True, visible=False, show_text=True)
        box = Gtk.Box(spacing=6, valign=Gtk.Align.CENTER)
        self.dl_btn = Gtk.Button(label="下載", css_classes=["suggested-action"])
        self.verify_btn = Gtk.Button(label="驗證")
        self.del_btn = Gtk.Button(label="刪除", css_classes=["destructive-action"])
        self.dl_btn.connect("clicked", lambda *_: self._run_download())
        self.verify_btn.connect("clicked", lambda *_: self._run_verify())
        self.del_btn.connect("clicked", lambda *_: self._delete())
        for b in (self.dl_btn, self.verify_btn, self.del_btn):
            box.append(b)
        self.model_row.add_suffix(box)
        mg.add(self.model_row)
        prow = Adw.PreferencesRow()
        prow.set_child(self.progress)
        mg.add(prow)
        page.add(mg)
        self._refresh_model()
        return page

    def _toggle_voice(self, on):
        if on and not voice_models.is_ready():
            self.toast("請先下載並驗證模型")
            GLib.idle_add(lambda: self.voice_switch.set_active(False) and False)
            return
        self._set(voice_enabled=on)

    def _refresh_model(self):
        st = voice_models.status()
        if st["ready"]:
            sub = f"已就緒 · {st['bytes_present'] >> 20} MiB · {st['dir']}"
        elif st["bytes_present"] or st["bytes_partial"]:
            sub = f"未完成 · {(st['bytes_present'] + st['bytes_partial']) >> 20} / {st['total_bytes'] >> 20} MiB"
        else:
            sub = f"未下載 · {st['total_bytes'] >> 20} MiB"
        self.model_row.set_subtitle(sub)
        self.dl_btn.set_label("取消" if self._busy else ("重新下載" if st["ready"] else "下載"))
        self.verify_btn.set_sensitive(not self._busy and st["bytes_present"] > 0)
        self.del_btn.set_sensitive(not self._busy and (st["bytes_present"] or st["bytes_partial"]) > 0)
        if not st["ready"] and self.cfg.voice_enabled:
            self._set(voice_enabled=False)
            self.voice_switch.set_active(False)

    def _progress(self, done, total, name):
        def ui():
            self.progress.set_fraction(done / max(total, 1))
            self.progress.set_text(f"{done >> 20} / {total >> 20} MiB · {name}")
            return False
        GLib.idle_add(ui)

    def _background(self, work, finished):
        self._busy = True
        self._cancel.clear()
        self.progress.set_visible(True)
        self._refresh_model()

        def run():
            err = None
            try:
                work()
            except Exception as e:
                err = e

            def ui():
                self._busy = False
                self.progress.set_visible(False)
                finished(err)
                self._refresh_model()
                return False
            GLib.idle_add(ui)
        threading.Thread(target=run, daemon=True).start()

    def _run_download(self):
        if self._busy:
            self._cancel.set()
            return
        self._background(lambda: voice_models.download(progress=self._progress, cancel=self._cancel.is_set),
                         lambda e: self.toast("下載完成並已驗證" if e is None else
                                              ("已取消（下次會從中斷處繼續）" if isinstance(e, voice_models.Cancelled)
                                               else f"下載失敗：{e}")))

    def _run_verify(self):
        result = {}
        self._background(lambda: result.setdefault("bad", voice_models.verify(progress=self._progress)),
                         lambda e: self.toast(f"驗證失敗：{e}" if e else
                                              ("SHA-256 全部通過" if not result.get("bad") else
                                               "檔案損毀：" + ", ".join(result["bad"]))))

    def _delete(self):
        voice_models.delete()
        self.toast("已刪除語音模型")
        self._refresh_model()


def main(argv=None):
    app = Adw.Application(application_id=APP_ID)
    app.connect("activate", lambda a: SettingsWindow(a).present())
    return app.run(argv if argv is not None else sys.argv)


if __name__ == "__main__":
    sys.exit(main())
