"""Opt-in voice model manager: download, verify, delete. Nothing is downloaded unless the user
asks (taipo-settings or `taipo-models voice download`). Same pinned Apache-2.0 bundle as Taipo iOS:
csukuangfj2/sherpa-onnx-qwen3-asr-0.6B-int8-2026-03-25 (6 files, ~941 MB).

Download rules: each file streams to <name>.part (HTTP Range resume), its SHA-256 is checked, then
it is renamed into place. `.verified` (the manifest fingerprint) is written only after all six
files pass, so a half-finished download is never loaded.
"""
from __future__ import annotations

import hashlib
import os
import shutil
import urllib.request
from dataclasses import dataclass
from pathlib import Path
from typing import Callable

from . import paths

MODEL_ID = "qwen3-asr-0.6b-int8"
UPSTREAM_REPO = "csukuangfj2/sherpa-onnx-qwen3-asr-0.6B-int8-2026-03-25"
LICENSE = "Apache-2.0"
BASE_URL = f"https://huggingface.co/{UPSTREAM_REPO}/resolve/main/"
VERIFIED = ".verified"
CHUNK = 1 << 20


@dataclass(frozen=True)
class ModelFile:
    rel: str
    sha256: str
    size: int


FILES = (
    ModelFile("conv_frontend.onnx", "d22dc4423e0940e49884e903d2ea2f7e5567c14fc1aed97e4e26d6b8f208ef9e", 44_148_281),
    ModelFile("encoder.int8.onnx", "60748d3e6744a57c9c91e1b17424a6c2990567e8adceb0783940c03ed98fa9d9", 182_491_662),
    ModelFile("decoder.int8.onnx", "4f6885be5959ae26af3089d38ee7972c5fafbeeb1cf8d5e76eab6d8b61ca5771", 755_914_231),
    ModelFile("tokenizer/merges.txt", "8831e4f1a044471340f7c0a83d7bd71306a5b867e95fd870f74d0c5308a904d5", 1_671_853),
    ModelFile("tokenizer/tokenizer_config.json", "4942d005604266809309cabc9f4e9cb89ce855d59b14681fdc0e1cc62ea26c4c", 12_487),
    ModelFile("tokenizer/vocab.json", "ca10d7e9fb3ed18575dd1e277a2579c16d108e32f27439684afa0e10b1440910", 2_776_833),
)
TOTAL_BYTES = sum(f.size for f in FILES)

Progress = Callable[[int, int, str], None]  # (done_bytes, total_bytes, current file)


class DownloadError(Exception):
    pass


class Cancelled(Exception):
    pass


def model_dir(root: Path | None = None) -> Path:
    return (root or paths.voice_models_dir()) / MODEL_ID


def fingerprint() -> str:
    return "\n".join(f"{f.rel}={f.sha256}" for f in FILES) + "\n"


def sha256_file(p: Path) -> str:
    h = hashlib.sha256()
    with p.open("rb") as f:
        for b in iter(lambda: f.read(CHUNK), b""):
            h.update(b)
    return h.hexdigest()


def is_ready(d: Path | None = None) -> bool:
    """Cheap check used before loading: marker matches this manifest and every file has its size."""
    d = d or model_dir()
    try:
        if (d / VERIFIED).read_text(encoding="utf-8") != fingerprint():
            return False
    except OSError:
        return False
    return all((d / f.rel).is_file() and (d / f.rel).stat().st_size == f.size for f in FILES)


def status(d: Path | None = None) -> dict:
    d = d or model_dir()
    present = sum((d / f.rel).stat().st_size for f in FILES if (d / f.rel).is_file())
    partial = sum((d / (f.rel + ".part")).stat().st_size for f in FILES if (d / (f.rel + ".part")).is_file())
    return {"dir": str(d), "ready": is_ready(d), "bytes_present": present, "bytes_partial": partial,
            "total_bytes": TOTAL_BYTES}


def verify(d: Path | None = None, progress: Progress | None = None) -> list[str]:
    """Full SHA-256 check. Returns the files that are missing or wrong; writes the marker when none."""
    d = d or model_dir()
    bad, done = [], 0
    for f in FILES:
        p = d / f.rel
        if not p.is_file() or p.stat().st_size != f.size or sha256_file(p) != f.sha256:
            bad.append(f.rel)
        done += f.size
        if progress:
            progress(done, TOTAL_BYTES, f.rel)
    if bad:
        (d / VERIFIED).unlink(missing_ok=True)
    else:
        (d / VERIFIED).write_text(fingerprint(), encoding="utf-8")
    return bad


def _open(url: str, start: int):
    req = urllib.request.Request(url, headers={"User-Agent": "taipo-linux"})
    if start:
        req.add_header("Range", f"bytes={start}-")
    return urllib.request.urlopen(req, timeout=60)


def download(d: Path | None = None, progress: Progress | None = None, cancel: Callable[[], bool] = lambda: False,
             base_url: str = BASE_URL, opener=_open, files=FILES) -> None:
    d = d or model_dir()
    total = sum(f.size for f in files)
    need = sum(f.size for f in files) - sum(f.size for f in files if (d / f.rel).is_file())
    free = shutil.disk_usage(d.parent if d.parent.exists() else Path.home()).free
    if need > free:
        raise DownloadError(f"need {need >> 20} MiB free, have {free >> 20} MiB")
    (d / VERIFIED).unlink(missing_ok=True)
    done = 0
    for f in files:
        dst = d / f.rel
        dst.parent.mkdir(parents=True, exist_ok=True)
        if dst.is_file() and dst.stat().st_size == f.size and sha256_file(dst) == f.sha256:
            done += f.size
            if progress:
                progress(done, total, f.rel)
            continue
        part = dst.with_name(dst.name + ".part")
        start = part.stat().st_size if part.is_file() else 0
        if start > f.size:
            part.unlink()
            start = 0
        if start < f.size:
            with opener(base_url + f.rel, start) as r:
                if start and getattr(r, "status", 206) != 206:  # server ignored Range: restart
                    start = 0
                with part.open("ab" if start else "wb") as out:
                    got = start
                    while True:
                        if cancel():
                            raise Cancelled()
                        b = r.read(CHUNK)
                        if not b:
                            break
                        out.write(b)
                        got += len(b)
                        if progress:
                            progress(done + got, total, f.rel)
        if part.stat().st_size != f.size or sha256_file(part) != f.sha256:
            part.unlink(missing_ok=True)
            raise DownloadError(f"{f.rel}: size or SHA-256 mismatch (file removed; retry)")
        os.replace(part, dst)
        done += f.size
    (d / VERIFIED).write_text(fingerprint(), encoding="utf-8")


def delete(d: Path | None = None) -> None:
    d = d or model_dir()
    if d.is_dir() and d.name == MODEL_ID:
        shutil.rmtree(d)
