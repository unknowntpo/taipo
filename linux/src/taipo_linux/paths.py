"""File locations. Program files live under TAIPO_HOME (the install root that holds bin/, src/,
models/ and data/). Per-user state follows the XDG base directories:

- config  $XDG_CONFIG_HOME/taipo/config.json          (settings; no typed text)
- data    $XDG_DATA_HOME/taipo/user.json              (personal dictionary, mode 0600)
          $XDG_DATA_HOME/taipo/k2t/k2t-v42-<variant>.tpk (your own typing model; wins over the bundled one)
          $XDG_DATA_HOME/taipo/models/<voice model>/  (opt-in voice weights)
- state   $XDG_STATE_HOME/taipo/commits.jsonl         (latency log; no text unless TAIPO_LOG_TEXT=1)
"""
from __future__ import annotations

import os
from pathlib import Path


def _xdg(var: str, default: str) -> Path:
    v = os.environ.get(var)
    return Path(v) if v and os.path.isabs(v) else Path.home() / default


def install_root() -> Path:
    """TAIPO_HOME, else the directory that contains src/taipo_linux (or the .deb's /usr/lib/taipo)."""
    env = os.environ.get("TAIPO_HOME")
    if env:
        return Path(env)
    return Path(__file__).resolve().parent.parent.parent


def config_dir() -> Path:
    return _xdg("XDG_CONFIG_HOME", ".config") / "taipo"


def data_dir() -> Path:
    return _xdg("XDG_DATA_HOME", ".local/share") / "taipo"


def state_dir() -> Path:
    return _xdg("XDG_STATE_HOME", ".local/state") / "taipo"


def config_file() -> Path:
    return config_dir() / "config.json"


def user_dict_file() -> Path:
    return data_dir() / "user.json"


def voice_models_dir() -> Path:
    return data_dir() / "models"


def k2t_model_dir() -> Path:
    """Key2Text ONNX weights: TAIPO_MODELS, else <install root>/models, else $XDG_DATA_HOME/taipo/k2t."""
    env = os.environ.get("TAIPO_MODELS")
    if env:
        return Path(env)
    local = install_root() / "models"
    return local if local.is_dir() else data_dir() / "k2t"


BUNDLED_PACK = "taipo-typing.tpk"
SYSTEM_MODEL_DIR = Path("/usr/share/taipo/models")


def system_pack() -> Path | None:
    """The typing model a package bundles. Same order as rust/taipo-core/src/paths.rs system_pack:
    TAIPO_SYSTEM_MODEL_DIR, else <install root>/../../share/taipo/models (so /usr/lib/taipo ->
    /usr/share/taipo/models), else /usr/share/taipo/models."""
    env = os.environ.get("TAIPO_SYSTEM_MODEL_DIR")
    if env:
        p = Path(env) / BUNDLED_PACK
        return p if p.is_file() else None
    for d in (install_root() / ".." / ".." / "share" / "taipo" / "models", SYSTEM_MODEL_DIR):
        if (d / BUNDLED_PACK).is_file():
            return d / BUNDLED_PACK
    return None


def lexicon_file() -> Path | None:
    """Public Zhuyin table (keys<TAB>text<TAB>freq). The repo copy is Sources/TaipoCore/Resources/zh.tsv;
    deploy scripts copy it to <install root>/data/zh.tsv."""
    env = os.environ.get("TAIPO_LEXICON")
    root = install_root()
    for p in ([Path(env)] if env else []) + [root / "data" / "zh.tsv",
                                             root.parent / "Sources" / "TaipoCore" / "Resources" / "zh.tsv"]:
        if p.is_file():
            return p
    return None


def log_file() -> Path:
    return state_dir() / "commits.jsonl"
