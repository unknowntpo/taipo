# /// script
# requires-python = ">=3.11"
# dependencies = ["mlx==0.32.4"]
# ///
"""Spec 034 Stage 5 (Owner decision D3, 2026-11-25): make the audio-encoder 8-bit model directory.

usage: uv run --script scripts/qwen/make-audio8-model.py <src-4bit-dir> <out-dir>

<src-4bit-dir> is `mlx-community/Qwen3-ASR-0.6B-4bit` as installed (decoder and embedding 4-bit,
`audio_tower` bf16). The output keeps every decoder, embedding and norm tensor byte-for-byte and
quantizes the `audio_tower` Linear weights to 8-bit (group size 64, affine, scales and biases bf16,
the same rule as the memory study's E8). Conv and norm tensors stay bf16.

The source directory is only read. The output is written to `<out-dir>.partial` and renamed to
<out-dir> after `taipo-model.json` (the manifest the IME and the helper check) is written last, so a
half-written directory is never valid. <out-dir> must not exist.
"""
import hashlib
import json
import os
import shutil
import sys

import mlx.core as mx

VARIANT = "audio_tower-8bit"
GROUP = 64
BITS = 8
MANIFEST = "taipo-model.json"
WEIGHTS = "model.safetensors"
COPIED = ["vocab.json", "merges.txt", "tokenizer_config.json", "preprocessor_config.json",
          "generation_config.json", "chat_template.json"]
FLOATS = (mx.bfloat16, mx.float16, mx.float32)


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            h.update(block)
    return h.hexdigest()


def stale_tokenizer(path):
    """Spec 034 Behavior 15 rule: a `tokenizer.json` whose `added_tokens` is empty is broken."""
    with open(path, "rb") as f:
        head = f.read(4096).decode("utf-8", "replace")
    return '"added_tokens":[]' in "".join(head.split())


def main(src, out):
    if os.path.exists(out) or os.path.exists(out + ".partial"):
        sys.exit(f"refusing: {os.path.basename(out)} or its .partial already exists")
    names = sorted(n for n in os.listdir(src) if n.endswith(".safetensors"))
    if names != [WEIGHTS]:
        sys.exit(f"expected exactly one {WEIGHTS} in the source, found {names}")
    config = json.load(open(os.path.join(src, "config.json")))
    quant = dict(config.get("quantization") or {})
    if quant.get("bits") != 4 or quant.get("group_size") != GROUP:
        sys.exit("source is not the 4-bit (group size 64) model")
    # The helper's own loader needs `tokenizer.json`, and the IME's file check requires it (without
    # it the library's loader would run, which does not quantize `audio_tower`).
    tokenizer = os.path.join(src, "tokenizer.json")
    if not os.path.exists(tokenizer) or stale_tokenizer(tokenizer):
        sys.exit("refusing: the source has no good tokenizer.json; use the 4-bit model once in Taipo first")

    weights = mx.load(os.path.join(src, WEIGHTS))
    if any(k.startswith("audio_tower.") and k.endswith(".scales") for k in weights):
        sys.exit("source audio_tower is already quantized")
    result, layers = {}, []
    for key, value in weights.items():
        if (key.startswith("audio_tower.") and key.endswith(".weight") and value.ndim == 2
                and value.shape[-1] % GROUP == 0 and value.dtype in FLOATS):
            wq, scales, biases = mx.quantize(value.astype(mx.float32), group_size=GROUP, bits=BITS)
            base = key[: -len(".weight")]
            result[key] = wq
            result[base + ".scales"] = scales.astype(mx.bfloat16)
            result[base + ".biases"] = biases.astype(mx.bfloat16)
            layers.append(base)
        else:
            result[key] = value
    if not layers:
        sys.exit("no audio_tower Linear weight found")
    mx.eval(list(result.values()))

    partial = out + ".partial"
    os.makedirs(partial)
    mx.save_safetensors(os.path.join(partial, WEIGHTS), result, metadata={"format": "mlx"})
    for base in sorted(layers):
        quant[base] = {"group_size": GROUP, "bits": BITS}
    config["quantization"] = quant
    config["quantization_config"] = quant
    with open(os.path.join(partial, "config.json"), "w") as f:
        json.dump(config, f, indent=1)
    for name in COPIED:
        if os.path.exists(os.path.join(src, name)):
            shutil.copyfile(os.path.join(src, name), os.path.join(partial, name))
    shutil.copyfile(tokenizer, os.path.join(partial, "tokenizer.json"))

    model = os.path.join(partial, WEIGHTS)
    manifest = {
        "format": 1,
        "variant": VARIANT,
        "group_size": GROUP,
        "bits": BITS,
        "quantized_layers": len(layers),
        "source_bytes": os.path.getsize(os.path.join(src, WEIGHTS)),
        "source_sha256": sha256(os.path.join(src, WEIGHTS)),
        "model_bytes": os.path.getsize(model),
        "model_sha256": sha256(model),
    }
    with open(os.path.join(partial, MANIFEST), "w") as f:
        json.dump(manifest, f, indent=1)
    os.rename(partial, out)
    print(json.dumps({k: manifest[k] for k in ("quantized_layers", "model_bytes", "model_sha256")}))


if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    main(sys.argv[1], sys.argv[2])
