#!/bin/sh
# Item #232: run a corpus (case schema, expectations ignored) through BOTH engines and write
# per-step state traces. Usage: scripts/golden-contracts/trace.sh <corpus.json> <out-dir>
set -eu
corpus=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
out=$(mkdir -p "$2" && cd "$2" && pwd)
root=$(cd "$(dirname "$0")/../.." && pwd)
(cd "$root/linux/rust/taipo-core" && TAIPO_GOLDEN_MINE="$corpus" TAIPO_GOLDEN_TRACE="$out/rust.jsonl" \
  cargo test -q --test golden_contracts >/dev/null)
(cd "$root" && TAIPO_GOLDEN_MINE="$corpus" TAIPO_GOLDEN_TRACE="$out/swift.jsonl" \
  swift test -q --filter GoldenCompositionContractTests/mineCorpus >/dev/null 2>&1)
python3 "$root/scripts/golden-contracts/diff.py" "$corpus" "$out/swift.jsonl" "$out/rust.jsonl" > "$out/report.json"
python3 -c "import json,sys; r=json.load(open(sys.argv[1])); print(r['summary'])" "$out/report.json"
