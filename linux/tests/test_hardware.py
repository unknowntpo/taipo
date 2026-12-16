"""Hardware detector and latency hint."""
from taipo_linux import hardware


def _run_none(*a, **k):
    raise AssertionError("nvidia-smi must not run when it is absent")


def test_n150_is_low_power_with_measured_hint():
    tier, prov, threads, hint = hardware.classify("Intel(R) N150", 4, None, False)
    assert (tier, prov, threads) == ("low-power", "cpu", 4)
    assert "measured" in hint and "6 s" in hint


def test_unknown_low_power_cpu_gets_estimate():
    tier, _, _, hint = hardware.classify("Intel(R) N100", 4, None, False)
    assert tier == "low-power" and "5-15 s" in hint


def test_desktop_cpu():
    tier, prov, threads, hint = hardware.classify("AMD Ryzen 9 7950X 16-Core Processor", 32, None, False)
    assert (tier, prov, threads) == ("desktop", "cpu", 4) and "estimate" in hint


def test_gpu_needs_cuda_build():
    assert hardware.classify("AMD Ryzen 7", 16, "NVIDIA GeForce RTX 4070", True)[:2] == ("gpu", "cuda")
    tier, prov, _, hint = hardware.classify("AMD Ryzen 7", 16, "NVIDIA GeForce RTX 4070", False)
    assert (tier, prov) == ("desktop", "cpu") and "CPU-only" in hint


def test_detect_from_files(tmp_path, monkeypatch):
    (tmp_path / "cpuinfo").write_text("processor\t: 0\nmodel name\t: Intel(R) N150\n", encoding="utf-8")
    (tmp_path / "meminfo").write_text("MemTotal:       32604160 kB\n", encoding="utf-8")
    monkeypatch.setattr(hardware.shutil, "which", lambda n: None)
    hw = hardware.detect(tmp_path / "cpuinfo", tmp_path / "meminfo", run=_run_none)
    assert hw.cpu_model == "Intel(R) N150" and hw.gpu is None and not hw.cuda_usable and hw.ram_gib == 31.1


def test_detect_nvidia(tmp_path, monkeypatch):
    class R:
        returncode, stdout = 0, "NVIDIA GeForce RTX 3060\n"
    monkeypatch.setattr(hardware.shutil, "which", lambda n: "/usr/bin/nvidia-smi")
    monkeypatch.setattr(hardware, "sherpa_has_cuda", lambda: False)
    hw = hardware.detect(tmp_path / "x", tmp_path / "y", run=lambda *a, **k: R())
    assert hw.gpu == "NVIDIA GeForce RTX 3060" and hw.provider == "cpu"
