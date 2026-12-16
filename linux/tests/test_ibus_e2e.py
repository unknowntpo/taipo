"""Private ibus-daemon E2E (opt-in: TAIPO_E2E=1). Never touches the desktop daemon."""
import os
import shutil
import subprocess

import pytest

from conftest import ROOT


@pytest.mark.skipif(os.environ.get("TAIPO_E2E") != "1" or not shutil.which("ibus-daemon"),
                    reason="set TAIPO_E2E=1 on a Linux machine with ibus-daemon")
def test_isolated_ibus_daemon_e2e():
    r = subprocess.run([str(ROOT / "tools" / "isolated_ibus_e2e.sh")], capture_output=True, text=True, timeout=300)
    print(r.stdout[-4000:])
    assert r.returncode == 0, r.stdout[-4000:] + r.stderr[-2000:]
    assert "FAIL " not in r.stdout
