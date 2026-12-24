#!/bin/sh
# Item #232 Phase 1 (Spec 062 UF8, UF9): phys_footprint per arm (fresh process per run, median of $RUNS) and FFI
# latency (10,000 calls per entry point, median of 3 runs' percentiles). Writes .build/taipo-core-xcframework/bench/.
#   scripts/build-taipo-core-xcframework.sh && scripts/taipo-core-ffi/bench.sh
set -eu
root="$(cd "$(dirname "$0")/../.." && pwd)"
runs="${RUNS:-9}"
out="$root/.build/taipo-core-xcframework/bench"
mkdir -p "$out"
swift build -c release --package-path "$root/Packages/TaipoCoreFFI" --product taipo-core-ffi-bench >/dev/null
bin="$root/Packages/TaipoCoreFFI/.build/release/taipo-core-ffi-bench"
: > "$out/memory.jsonl"
i=0
while [ "$i" -lt "$runs" ]; do
  for arm in baseline swift rust; do "$bin" memory "$arm" | tr -d '\n ' >> "$out/memory.jsonl"; echo >> "$out/memory.jsonl"; done
  i=$((i + 1))
done
: > "$out/latency.jsonl"
for _ in 1 2 3; do "$bin" latency | tr -d '\n ' >> "$out/latency.jsonl"; echo >> "$out/latency.jsonl"; done
python3 -I - "$out" <<'PY'
import json, statistics, sys, os
out = sys.argv[1]
mem = [json.loads(l) for l in open(os.path.join(out, "memory.jsonl")) if l.strip()]
print("phys_footprint (bytes, median of %d fresh processes per arm)" % (len(mem) // 3))
print("arm       before     after_init  after_work  init_delta  total_delta")
for arm in ("baseline", "swift", "rust"):
    rows = [m for m in mem if m["arm"] == arm]
    med = lambda k: int(statistics.median(r[k] for r in rows))
    tot = int(statistics.median(r["after_work"] - r["before"] for r in rows))
    ini = int(statistics.median(r["after_init"] - r["before"] for r in rows))
    print(f"{arm:9} {med('before'):10} {med('after_init'):11} {med('after_work'):11} {ini:11} {tot:12}")
lat = [json.loads(l) for l in open(os.path.join(out, "latency.jsonl")) if l.strip()]
print("\nlatency (microseconds per call, 10,000 calls, median of 3 runs; clock tick 41.7 ns)")
print("entry point                          p50      p95      p99")
for k in sorted(k for k, v in lat[0].items() if isinstance(v, dict)):
    m = {q: statistics.median(r[k][q] for r in lat) for q in ("p50_us", "p95_us", "p99_us")}
    print(f"{k:34} {m['p50_us']:7.3f}  {m['p95_us']:7.3f}  {m['p99_us']:7.3f}")
PY
