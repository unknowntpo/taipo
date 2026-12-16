"""Parity vs CoreML golden + latency. Usage: parity_bench.py <model_root> <variant> tests/fixtures/k2t_golden_v42.json [rounds]"""
import json, resource, statistics, sys, time
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "src"))
from taipo_linux.k2t import Key2Text

root, variant, golden = sys.argv[1], sys.argv[2], json.load(open(sys.argv[3]))
rounds = int(sys.argv[4]) if len(sys.argv) > 4 else 1
t0 = time.perf_counter(); m = Key2Text(root, variant=variant, threads=2); load_ms = (time.perf_counter() - t0) * 1000
for k in list(golden)[:3]: m.convert(k)
b1_lat, b4_lat, b1_bad, b4_top1_bad, b4_set_bad = [], [], [], [], []
for r in range(rounds):
    for k, g in golden.items():
        t = time.perf_counter(); out = m.convert(k); b1_lat.append((time.perf_counter() - t) * 1000)
        t = time.perf_counter(); c4 = [c.text for c in m.convert_topk(k, 4)]; b4_lat.append((time.perf_counter() - t) * 1000)
        if r == 0:
            if out != g["b1"]: b1_bad.append((k, g["b1"], out))
            if (c4[:1] or [""])[0] != (g["b4"][:1] or [""])[0]: b4_top1_bad.append((k, g["b4"][:1], c4[:1]))
            if c4 != g["b4"]: b4_set_bad.append(k)
q = lambda xs, p: sorted(xs)[min(len(xs) - 1, int(round(p * (len(xs) - 1))))]
rss = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
rss_mb = rss / 1024 / 1024 if sys.platform == "darwin" else rss / 1024
print(json.dumps({"variant": variant, "n": len(golden), "rounds": rounds, "load_ms": round(load_ms, 1),
  "greedy_p50": round(q(b1_lat, .5), 1), "greedy_p95": round(q(b1_lat, .95), 1), "greedy_max": round(max(b1_lat), 1),
  "beam4_p50": round(q(b4_lat, .5), 1), "beam4_p95": round(q(b4_lat, .95), 1), "beam4_max": round(max(b4_lat), 1),
  "greedy_mismatch": len(b1_bad), "beam4_top1_mismatch": len(b4_top1_bad), "beam4_list_diff": len(b4_set_bad),
  "peak_rss_mb": round(rss_mb, 1)}, ensure_ascii=False))
for x in b1_bad: print("B1 DIFF", json.dumps(x, ensure_ascii=False))
for x in b4_top1_bad: print("B4 TOP1 DIFF", json.dumps(x, ensure_ascii=False))
