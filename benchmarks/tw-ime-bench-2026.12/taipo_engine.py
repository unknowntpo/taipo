"""Puts one test set straight into Taipo's engine (`taipo sim`), the way the scores were made. No keyboard, no app.

  python3 -I taipo_engine.py <test set .tsv> <out .tsv> --taipo <taipo program> --model <model folder> --evaluator <Project-Key>/tools/corpus-evaluator

The keys come from to_keys() of the patched fair-eval, all in lower case. Nothing is remembered between rows, the personal dictionary is
empty, nothing is chosen by hand, and the sentence is sent after a pause. The program waits for the model on every row, however long it takes.
"""
import argparse, csv, json, subprocess, sys, tempfile
from pathlib import Path

p = argparse.ArgumentParser()
p.add_argument("testset", type=Path), p.add_argument("out", type=Path)
for name in ("--taipo", "--model", "--evaluator"):
    p.add_argument(name, type=lambda x: Path(x).resolve(), required=True)
a = p.parse_args()
sys.dont_write_bytecode = True
sys.path.insert(0, str(a.evaluator))
from evaluate import to_keys  # noqa: E402

with a.testset.open(encoding="utf-8", newline="") as f:
    rows = [(r["id"], to_keys(r["zhuyin"]).lower(), r["sentence"]) for r in csv.DictReader(f, delimiter="\t", quoting=csv.QUOTE_NONE)]
with tempfile.TemporaryDirectory() as d:
    cases, words = Path(d) / "cases.tsv", Path(d) / "user.json"
    cases.write_text("".join("\t".join(r) + "\n" for r in rows), encoding="utf-8")
    words.write_text("{}", encoding="utf-8")
    run = subprocess.run([a.taipo, "sim", cases, "--model", a.model, "--domain", "mac", "--profile", "mac", "--user-dict", words, "--learning", "off",
                          "--mode", "pause", "--beam", "4", "--format", "json"], capture_output=True, text=True)
if run.returncode not in (0, 1):  # 1: some sentence was wrong
    sys.exit(run.stderr[-500:])
got = json.loads(run.stdout[run.stdout.index("{"):])
if got["summary"]["errors"] or got["summary"]["modelErrors"] or {r["id"]: r["keys"] for r in got["results"]} != {i: k for i, k, _ in rows}:
    sys.exit("errors, or the keys are not the ones of the test set")
a.out.parent.mkdir(parents=True, exist_ok=True)
a.out.write_text("id\toutput\n" + "".join(f"{r['id']}\t{r['commit']}\n" for r in sorted(got["results"], key=lambda r: r["id"])), encoding="utf-8")
print(len(rows), "rows")
