"""packaging/build-deb.sh: the weight-free developer package (default; git and public CI never hold
weights) and the release package with --bundle-model (macOS DMG parity: the typing model is inside
taipo-ibus, at /usr/share/taipo/models/taipo-typing.tpk, with MODEL_LICENSE.md). The model here is a
synthetic TPK1 file, never real weights. Needs dpkg-deb and TAIPO_TEST_NATIVE_DIR (the output of
packaging/build-native.sh), so the native build is not redone per test."""
import os
import shutil
import subprocess
from pathlib import Path

import pytest

from conftest import ROOT
from setup_fakes import dummy_pack

NATIVE = os.environ.get("TAIPO_TEST_NATIVE_DIR")
pytestmark = pytest.mark.skipif(not (NATIVE and shutil.which("dpkg-deb")),
                                reason="set TAIPO_TEST_NATIVE_DIR (packaging/build-native.sh output); needs dpkg-deb")
MODEL = "./usr/share/taipo/models/taipo-typing.tpk"
LICENSE = "./usr/share/doc/taipo-ibus/MODEL_LICENSE.md"


def _build(script, out, *args):
    r = subprocess.run([str(ROOT / "packaging" / script), *args, str(out)], capture_output=True, text=True,
                       env=dict(os.environ, TAIPO_NATIVE_DIR=NATIVE), timeout=300)
    assert r.returncode == 0, r.stderr[-2000:]
    return Path(r.stdout.splitlines()[0])


def _info(deb, *member):
    return subprocess.run(["dpkg-deb", "-I", str(deb), *member], capture_output=True, text=True, check=True).stdout


def _contents(deb):
    return subprocess.run(["dpkg-deb", "-c", str(deb)], capture_output=True, text=True, check=True).stdout


def _clean_description(info):
    desc = info.split("Description:", 1)[1]
    for bad in ("Key2Text", "int8", "weights", "Qwen3"):
        assert bad not in desc, (bad, desc)
    assert "offline neural sentence conversion in pure rust (~50 mb ram)" in " ".join(desc.split()).lower()
    return desc


def test_weight_free_package_by_default(tmp_path):
    deb = _build("build-deb.sh", tmp_path)
    files = _contents(deb)
    assert MODEL not in files and LICENSE not in files and "/usr/share/taipo/" not in files
    desc = _clean_description(_info(deb))
    assert "Developer build: the offline typing model is not included." in desc
    assert "taipo-setup model install --model-path" in _info(deb, "postinst")
    assert "Taipo-Model" not in subprocess.run(["sh", "-c", f'dpkg-deb --fsys-tarfile "{deb}" | tar -xOf - '
                                                "./usr/share/doc/taipo-ibus/copyright"],
                                               capture_output=True, text=True, check=True).stdout


def test_bundled_model_package(tmp_path):
    pack = dummy_pack(tmp_path / "synthetic.tpk")
    deb = _build("build-deb.sh", tmp_path / "out", "--bundle-model", str(pack))
    files = _contents(deb)
    assert MODEL in files and LICENSE in files
    desc = _clean_description(_info(deb))
    assert "The offline typing model is included (see MODEL_LICENSE.md)." in desc
    post = _info(deb, "postinst")
    assert "model install" not in post and "Key2Text" not in post and ".tpk" not in post
    x = tmp_path / "x"
    subprocess.run(["dpkg-deb", "-x", str(deb), str(x)], check=True)
    assert (x / MODEL).read_bytes() == pack.read_bytes()
    assert (x / LICENSE).read_bytes() == (ROOT.parent / "MODEL_LICENSE.md").read_bytes()
    copyright_ = (x / "usr/share/doc/taipo-ibus/copyright").read_text()
    assert "Files: usr/share/taipo/models/*\nLicense: Taipo-Model" in copyright_
    # The settings app and doctor resolve the bundled copy from the unpacked install root.
    env = dict(os.environ, TAIPO_HOME=str(x / "usr/lib/taipo"))
    env.pop("TAIPO_SYSTEM_MODEL_DIR", None)
    r = subprocess.run(["python3", "-I", "-c", "import sys; sys.path.insert(0, sys.argv[1]); "
                        "from taipo_linux import setup_cli as S; p = S.find_pack(); print(p.resolve(), S.is_bundled(p))",
                        str(x / "usr/lib/taipo/src")], capture_output=True, text=True, env=env, check=True)
    assert r.stdout.split() == [str((x / MODEL).resolve()), "True"]


def test_bundle_model_rejects_a_file_that_is_not_a_pack(tmp_path):
    bad = tmp_path / "bad.tpk"
    bad.write_bytes(b"not a pack")
    r = subprocess.run([str(ROOT / "packaging" / "build-deb.sh"), "--bundle-model", str(bad), str(tmp_path)],
                       capture_output=True, text=True, env=dict(os.environ, TAIPO_NATIVE_DIR=NATIVE))
    assert r.returncode != 0 and "no TPK1 header" in r.stderr
    assert not list(tmp_path.glob("*.deb"))


def test_fcitx5_package_description_is_clean_and_versions_match(tmp_path):
    if not (Path(NATIVE) / "fcitx5-taipo.so").is_file():
        pytest.skip("native dir has no fcitx5-taipo.so")
    ibus = _build("build-deb.sh", tmp_path)
    fc = _build("build-fcitx5-deb.sh", tmp_path)
    info = _info(fc)
    desc = _clean_description(info)
    assert "The offline typing model comes with taipo-ibus." in " ".join(desc.split())
    ver = next(x.split(":", 1)[1].strip() for x in _info(ibus).splitlines() if x.strip().startswith("Version:"))
    assert f"taipo-ibus (= {ver})" in info
