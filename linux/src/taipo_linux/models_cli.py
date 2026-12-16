"""taipo-models: manage the opt-in voice model without the GUI.

  taipo-models voice status | download | verify | delete
  taipo-models k2t pack [--quant int8|int8_lmfp32]
  taipo-models hardware
"""
from __future__ import annotations

import argparse
import json
import sys
import time

from . import hardware, paths, voice_models


def _bar():
    last = [0.0]

    def p(done, total, name):
        now = time.monotonic()
        if now - last[0] >= 1 or done == total:
            last[0] = now
            print(f"\r{done * 100 // max(total, 1):3d}%  {done >> 20}/{total >> 20} MiB  {name}   ",
                  end="", file=sys.stderr, flush=True)
    return p


def _k2t_pack(quant: str) -> int:
    """Native engines read a TPK1 pack; convert it once from the Key2Text fp32 ONNX files."""
    src = paths.k2t_model_dir()
    if not (src / "fp32" / "key_encoder.onnx").is_file():
        print(f"Key2Text fp32 ONNX not found in {src} (fp32/key_encoder.onnx)", file=sys.stderr)
        return 1
    try:
        from . import k2t_pack
        import onnx  # noqa: F401
    except ImportError:
        print("the converter needs numpy and onnx: run `taipo-bootstrap --pack`", file=sys.stderr)
        return 1
    out = k2t_pack.convert(src, src / f"k2t-v42-{quant}.tpk", quant)
    print(f"wrote {out} ({out.stat().st_size >> 20} MiB)", file=sys.stderr)
    return 0


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(prog="taipo-models")
    sub = ap.add_subparsers(dest="cmd", required=True)
    v = sub.add_parser("voice")
    v.add_argument("action", choices=("status", "download", "verify", "delete"))
    k = sub.add_parser("k2t")
    k.add_argument("action", choices=("pack",))
    k.add_argument("--quant", choices=("int8", "int8_lmfp32"), default="int8")
    sub.add_parser("hardware")
    a = ap.parse_args(argv)
    if a.cmd == "k2t":
        return _k2t_pack(a.quant)
    if a.cmd == "hardware":
        print(json.dumps(hardware.detect().as_dict(), ensure_ascii=False, indent=2))
        return 0
    if a.action == "status":
        print(json.dumps(voice_models.status(), indent=2))
    elif a.action == "download":
        print(f"Downloading {voice_models.UPSTREAM_REPO} ({voice_models.TOTAL_BYTES >> 20} MiB, "
              f"{voice_models.LICENSE}) to {voice_models.model_dir()}", file=sys.stderr)
        voice_models.download(progress=_bar())
        print("\nverified", file=sys.stderr)
    elif a.action == "verify":
        bad = voice_models.verify(progress=_bar())
        print("\n" + ("OK" if not bad else "BAD: " + ", ".join(bad)), file=sys.stderr)
        return 1 if bad else 0
    elif a.action == "delete":
        voice_models.delete()
        print("deleted", voice_models.model_dir(), file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
