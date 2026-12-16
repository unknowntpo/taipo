"""Dynamic int8 quantization. Only MatMul is quantized: Conv (conv1/conv2), Gather (key_emb,
token_emb) and positional tables stay fp32. Two variants: lm_head int8 ('int8') and lm_head fp32 ('int8_lmfp32')."""
import shutil, sys
from pathlib import Path
import onnx
from onnxruntime.quantization import quantize_dynamic, QuantType

root = Path(sys.argv[1])
fp32 = root / "fp32"
dec = onnx.load(str(fp32 / "decoder_step.onnx"))
inits = {i.name: tuple(i.dims) for i in dec.graph.initializer}
lm = [n.name for n in dec.graph.node if n.op_type == "MatMul" and any(inits.get(x) == (384, 12288) for x in n.input)]
print("lm_head MatMul nodes:", lm)
for variant, excl in (("int8", []), ("int8_lmfp32", lm)):
    out = root / variant
    out.mkdir(parents=True, exist_ok=True)
    quantize_dynamic(str(fp32 / "key_encoder.onnx"), str(out / "key_encoder.onnx"),
                     op_types_to_quantize=["MatMul"], weight_type=QuantType.QInt8)
    quantize_dynamic(str(fp32 / "decoder_step.onnx"), str(out / "decoder_step.onnx"),
                     op_types_to_quantize=["MatMul"], weight_type=QuantType.QInt8, nodes_to_exclude=excl)
    for f in sorted(out.iterdir()):
        print(variant, f.name, f.stat().st_size)
