"""Every test runs with XDG dirs in a temp dir, so no test can read or write the real
personal dictionary, config or voice models."""
import os
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "src"))


@pytest.fixture(autouse=True)
def isolated_xdg(tmp_path, monkeypatch):
    for v in ("XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME", "XDG_RUNTIME_DIR"):
        d = tmp_path / v.lower()
        d.mkdir()
        monkeypatch.setenv(v, str(d))
    monkeypatch.delenv("TAIPO_LOG_TEXT", raising=False)
    yield tmp_path


def model_dir() -> Path:
    env = os.environ.get("TAIPO_MODELS")
    return Path(env) if env else ROOT / "models"


def lexicon_path() -> Path | None:
    for p in (ROOT / "data" / "zh.tsv", ROOT.parent / "Sources" / "TaipoCore" / "Resources" / "zh.tsv"):
        if p.is_file():
            return p
    return None


@pytest.fixture(scope="session")
def k2t_model():
    d = model_dir()
    if not (d / "key_tokenizer.json").is_file():
        pytest.skip(f"Key2Text weights not found in {d} (set TAIPO_MODELS)")
    from taipo_linux import k2t
    return k2t.Key2Text(d, os.environ.get("TAIPO_VARIANT", "int8_lmfp32"))


@pytest.fixture(scope="session")
def homophones():
    from taipo_linux.lexicon import Homophones
    p = lexicon_path()
    if p is None:
        pytest.skip("zh.tsv not found")
    return Homophones(p)
