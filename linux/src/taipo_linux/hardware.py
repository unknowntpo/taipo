"""Hardware detector for the voice settings page: CPU model/cores/RAM, NVIDIA CUDA GPU, and an
honest latency hint. RTF (real-time factor) = decode time / audio length; the N150 figure is
measured (see linux/README.md), the others are rough expectations, so the hint says so."""
from __future__ import annotations

import os
import re
import shutil
import subprocess
from dataclasses import asdict, dataclass
from pathlib import Path

LOW_POWER = re.compile(r"\b(N\d{2,3}|Celeron|Atom|Pentium Silver|Pentium Gold|Athlon Silver|"
                       r"Core\(TM\) i3-\d{4}U|Snapdragon|Cortex|Mediatek)\b", re.I)
# Measured on an Intel N150 (4 cores, CPU, int8, 2026-12-15): 5 s clip -> 5.7 s, 10 s clip -> 9.0 s.
MEASURED = {"Intel(R) N150": 1.1}


@dataclass
class Hardware:
    cpu_model: str
    cpu_cores: int
    ram_gib: float
    gpu: str | None
    cuda_usable: bool
    tier: str            # "gpu" | "desktop" | "low-power"
    provider: str        # what voice "auto" will use: "cuda" | "cpu"
    threads: int
    hint: str

    def as_dict(self) -> dict:
        return asdict(self)


def _cpu_model(cpuinfo: str) -> str:
    for line in cpuinfo.splitlines():
        if line.lower().startswith(("model name", "hardware", "processor\t: arm")):
            return line.split(":", 1)[1].strip()
    return "unknown CPU"


def _ram_gib(meminfo: str) -> float:
    m = re.search(r"MemTotal:\s+(\d+) kB", meminfo)
    return round(int(m.group(1)) / 1024 / 1024, 1) if m else 0.0


def _nvidia_gpu(run=subprocess.run) -> str | None:
    if not shutil.which("nvidia-smi"):
        return None
    try:
        r = run(["nvidia-smi", "--query-gpu=name", "--format=csv,noheader"], capture_output=True, text=True, timeout=5)
    except (OSError, subprocess.SubprocessError):
        return None
    name = r.stdout.strip().splitlines()[0] if r.returncode == 0 and r.stdout.strip() else None
    return name


def sherpa_has_cuda() -> bool:
    """True only for a CUDA build of sherpa-onnx (the PyPI wheel is CPU-only)."""
    try:
        import importlib.util
        spec = importlib.util.find_spec("sherpa_onnx")
    except (ImportError, ValueError):
        return False
    if not spec or not spec.submodule_search_locations:
        return False
    for loc in spec.submodule_search_locations:
        for p in Path(loc).rglob("*"):
            if "onnxruntime_providers_cuda" in p.name:
                return True
    return False


def classify(cpu_model: str, cores: int, gpu: str | None, cuda_build: bool) -> tuple[str, str, int, str]:
    if gpu and cuda_build:
        return ("gpu", "cuda", 2,
                f"{gpu}: expect a 5 s sentence in well under 1 s (estimate, not measured on this machine).")
    threads = max(1, min(4, cores))
    gpu_note = (f" GPU {gpu} found, but the installed sherpa-onnx is CPU-only; a CUDA build would be much faster."
                if gpu else "")
    if LOW_POWER.search(cpu_model) or cores <= 4:
        rtf = MEASURED.get(cpu_model)
        if rtf:
            est = f"measured RTF {rtf:.1f} on this CPU: a 5 s sentence takes about {5 * rtf:.0f} s, plus ~6 s to load the model once"
        else:
            est = "a 5 s sentence may take 5-15 s"
        return ("low-power", "cpu", threads,
                f"Low-power CPU ({cpu_model}, {cores} cores): {est}. Usable for short phrases; "
                f"typing stays faster for long text.{gpu_note}")
    return ("desktop", "cpu", threads,
            f"Desktop CPU ({cpu_model}, {cores} cores): expect a 5 s sentence in about 1-3 s "
            f"(estimate).{gpu_note}")


def detect(cpuinfo_path="/proc/cpuinfo", meminfo_path="/proc/meminfo", run=subprocess.run) -> Hardware:
    try:
        cpuinfo = Path(cpuinfo_path).read_text(encoding="utf-8", errors="replace")
    except OSError:
        cpuinfo = ""
    try:
        meminfo = Path(meminfo_path).read_text(encoding="utf-8", errors="replace")
    except OSError:
        meminfo = ""
    model, cores = _cpu_model(cpuinfo), os.cpu_count() or 1
    gpu = _nvidia_gpu(run)
    cuda = sherpa_has_cuda() if gpu else False
    tier, provider, threads, hint = classify(model, cores, gpu, cuda)
    return Hardware(model, cores, _ram_gib(meminfo), gpu, bool(gpu and cuda), tier, provider, threads, hint)
