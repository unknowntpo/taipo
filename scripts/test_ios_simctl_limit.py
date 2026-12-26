#!/usr/bin/env python3
"""Time limits of the simulator scripts (Spec 062 HX9-HX12). Run: python3 -I scripts/test_ios_simctl_limit.py

No Xcode or simulator: `xcrun`, `xcodebuild`, `xcodegen` and `xxd` are fake and first in PATH.
"""
import shutil
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
LIB = ROOT / "scripts/ios/simctl.sh"
DRIVE = str(ROOT / "scripts/ios/drive.sh")
SHOTS = str(ROOT / "scripts/ios/settings-shots.sh")
# Logs each call. HANG and FAIL are patterns on the arguments. LATE is the number of the call that gets the alarm at once,
# as if its limit had passed, so that most cases need no waiting.
XCRUN = r'''#!/bin/bash
[ "$1" = simctl ] || exit 64
shift
echo "$*" >> "$FAKE/calls"
n=0; while read -r _; do n=$((n + 1)); done < "$FAKE/calls"
[ "$n" != "${LATE:-}" ] || kill -ALRM $$
if [ -n "${HANG:-}" ] && [[ "$*" == $HANG ]]; then exec sleep 60; fi
if [ -n "${FAIL:-}" ] && [[ "$*" == $FAIL ]]; then echo out; echo "fake failure" >&2; exit 7; fi
case "$*" in
  "list devices -j")
    all="${DEVICES:-}"; [ ! -f "$FAKE/created" ] || all="$all NEW"
    list=""; for id in $all; do list="$list${list:+,}{\"name\":\"fake-sim\",\"udid\":\"$id\",\"isAvailable\":true}"; done
    echo "{\"devices\":{\"iOS\":[$list]}}" ;;
  "list runtimes -j") echo '{"runtimes":[{"identifier":"R","isAvailable":true,"platform":"iOS"}]}' ;;
  create*) touch "$FAKE/created"; echo NEW ;;
  *"pluginkit -m"*) echo "+    com.unknowntpo.taipo.ios.keyboard(1.1)" ;;
  *"defaults read -g AppleKeyboards"*) echo '("com.unknowntpo.taipo.ios.keyboard")' ;;
  *resetGeneration) echo 0 ;;
  get_app_container*) echo "/fake/container" ;;
esac
if [ -n "${BROKEN:-}" ] && [[ "$*" == $BROKEN ]]; then echo "broken" >&2; exit 7; fi  # after the normal output
'''
XCODEBUILD = '#!/bin/bash\n[ -z "${TEST_RUNNER_TAIPO_SHOTS_DIR:-}" ] || echo png > "$TEST_RUNNER_TAIPO_SHOTS_DIR/no-model-voice-1.png"\n'


class Fake:
    def __init__(self, case):
        self.tmp = Path(tempfile.mkdtemp())
        case.addCleanup(shutil.rmtree, self.tmp, True)
        (self.tmp / "bin").mkdir()
        for name, body in {"xcrun": XCRUN, "xcodebuild": XCODEBUILD, "xcodegen": "#!/bin/bash\n", "xxd": "#!/bin/bash\ncat\n"}.items():
            (self.tmp / "bin" / name).write_text(body)
            (self.tmp / "bin" / name).chmod(0o755)

    def run(self, *args, **env):
        """The exit code, stdout, stderr and simctl calls of one script."""
        (self.tmp / "calls").write_text("")
        full = {"PATH": f"{self.tmp}/bin:/usr/bin:/bin", "HOME": str(self.tmp), "FAKE": str(self.tmp),
                "TAIPO_DRIVE_SIM": "fake-sim", "TAIPO_DRIVE_WORK": f"{self.tmp}/work",
                "TAIPO_SHOTS_SIM": "fake-sim", "TAIPO_SHOTS_OUT": f"{self.tmp}/shots", **env}
        r = subprocess.run(args, env=full, text=True, stdin=subprocess.DEVNULL, capture_output=True, timeout=45)
        return r.returncode, r.stdout, r.stderr, (self.tmp / "calls").read_text().splitlines()

    def shell(self, body, **env):
        return self.run("/bin/bash", "-c", f'set -euo pipefail\n. "{LIB}"\n{body}', **env)


class SimctlLimitTests(unittest.TestCase):
    def test_HX9_a_hung_call_ends_with_124(self):
        started = time.monotonic()
        code, out, err, _ = Fake(self).shell("simctl launch X app; echo after", HANG="launch*", TAIPO_SIMCTL_LIMIT="1")
        self.assertEqual((code, out), (124, ""))
        self.assertIn("simctl launch X app did not finish in 1 s; ended it", err)
        self.assertLess(time.monotonic() - started, 30)

    def test_HX9_limits(self):
        for command, limit in (("boot X", 240), ("bootstatus X", 240), ("install X", 240), ("launch X", 90)):
            self.assertIn(f"simctl {command} did not finish in {limit} s", Fake(self).shell(f"simctl {command}", LATE="1")[2])
        for bad in ("0", "-1", "abc"):
            self.assertEqual(Fake(self).shell("simctl boot X || true", TAIPO_SIMCTL_LIMIT=bad)[::3], (2, []))

    def test_HX10_allowed_failures_and_retries_do_not_hide_a_timeout(self):
        for body in ("simctl_try hang || true", "for _ in 1 2 3; do simctl_try hang && break; done",
                     "if simctl_try hang >/dev/null; then echo yes; fi",
                     'x="$(simctl_try hang)" || { stop_if_late $?; x=0; }'):
            with self.subTest(body):
                code, out, err, calls = Fake(self).shell(f"{body}; echo after", LATE="1")
                self.assertEqual((code, out, calls), (124, "", ["hang"]))
                self.assertIn("simctl hang did not finish in 90 s", err)

    def every_call_stops(self, *args, own="", **env):
        """Runs the script once, then once for each different call that it made, with that call over its limit."""
        def fake():
            made = Fake(self)
            if own:
                (made.tmp / "Library/Caches/taipo-drive").mkdir(parents=True)
                (made.tmp / "Library/Caches/taipo-drive/fake-sim").write_text(own + "\n")
            return made
        code, _, err, calls = fake().run(*args, **env)
        self.assertEqual(code, 0, err)
        for call in dict.fromkeys(calls):
            number = calls.index(call) + 1
            with self.subTest(call):
                code, out, err, made = fake().run(*args, LATE=str(number), **env)
                self.assertEqual((code, len(made)), (124, number), err)
                self.assertRegex(err, "simctl .* did not finish")
                self.assertNotIn("ready:", out)

    def test_HX10_every_call_of_the_scripts_stops_them(self):
        self.every_call_stops(DRIVE, "setup")
        self.every_call_stops(DRIVE, "stop", own="A")
        self.every_call_stops(SHOTS, "light")

    def test_HX11_a_call_in_time_is_unchanged(self):
        fake = Fake(self)
        self.assertEqual(fake.shell("simctl get_app_container a 'b  c'"), (0, "/fake/container\n", "", ["get_app_container a b  c"]))
        self.assertEqual(fake.shell("simctl boot X", FAIL="boot*")[:3], (7, "out\n", "fake failure\n"))
        self.assertEqual(fake.shell("simctl boot X 2>&1", FAIL="boot*")[:3], (7, "out\nfake failure\n", ""))
        self.assertEqual(fake.shell("simctl_try boot X || echo $?", FAIL="boot*")[:3], (0, "out\n7\n", ""))
        # boot fails when the simulator is on already
        code, out, err, _ = fake.run(DRIVE, "setup", FAIL="boot NEW")
        self.assertEqual((code, out.splitlines()[-1], err), (0, "ready: fake-sim NEW", ""))
        # descriptors that the caller uses
        self.assertEqual(fake.shell("exec 3>/dev/null 4>&3 5>&3 6>&3 8>&3; simctl_try hang || true; echo after", LATE="1")[:2], (124, ""))

    def test_HX12_a_simulator_that_setup_created_gets_languages_and_keyboards(self):
        changes = lambda calls: [c for c in calls if "write -g" in c or "pluginkit -e" in c]
        fake = Fake(self)
        code, _, err, calls = fake.run(DRIVE, "setup")
        self.assertEqual(code, 0, err)
        before = calls[:calls.index("shutdown NEW")]  # iOS reads them at boot
        for what in ("pluginkit -e use", "AppleLanguages -array en-US", "AppleLocale en_US", "AppleKeyboardsExpanded", "AppleKeyboards -array"):
            self.assertTrue(any(what in c for c in before), what)
        self.assertTrue(changes(fake.run(DRIVE, "setup")[3]))
        self.assertEqual(changes(fake.run(DRIVE, "setup", TAIPO_DRIVE_CONFIGURE_KEYBOARD="1")[3]), [])

    def test_HX12_another_simulator_with_the_name_is_left_alone(self):
        for args, code, calls in ((("setup",), 1, ["list devices -j"]), (("start",), 1, []), (("stop",), 0, [])):
            result = Fake(self).run(DRIVE, *args, DEVICES="OTHER")
            self.assertEqual((result[0], result[3]), (code, calls), args)
            self.assertIn("setup ", result[1] + result[2])
        for args in ((DRIVE, "setup"), (SHOTS, "light")):
            code, _, err, calls = Fake(self).run(*args, DEVICES="A B")
            self.assertEqual((code, calls), (1, ["list devices -j"]), args)
            self.assertIn("more than one simulator is named fake-sim: A B", err)
        # After setup, the scripts keep to its simulator, whatever else gets the same name.
        fake = Fake(self)
        self.assertEqual(fake.run(DRIVE, "setup")[0], 0)
        self.assertEqual(fake.run(DRIVE, "stop", DEVICES="OTHER")[3], ["shutdown NEW"])

    def test_HX12_a_name_that_is_not_a_safe_file_name_stops(self):
        for name in ("Taipo", "taipo/drive"):
            for command in ("setup", "start", "stop"):
                code, _, err, calls = Fake(self).run(DRIVE, command, TAIPO_DRIVE_SIM=name, LC_ALL="en_US.UTF-8")
                self.assertEqual((code, calls), (2, []), (name, command))
                self.assertIn(f'not "{name}"', err)

    def test_HX12_a_failed_look_at_the_keyboards_is_not_a_yes(self):
        for call in ("*pluginkit -m*", "*defaults read -g AppleKeyboards*"):
            code, out, err, _ = Fake(self).run(DRIVE, "setup", BROKEN=call)
            self.assertEqual((code, out), (1, ""), call)
            self.assertIn("the Taipo keyboard is not on", err)
            self.assertEqual("broken" in err, "pluginkit" in call)

    def test_HX9_only_the_shared_function_calls_simctl(self):
        for path in (DRIVE, SHOTS):
            self.assertNotIn("xcrun", Path(path).read_text(), path)


if __name__ == "__main__":
    unittest.main()
