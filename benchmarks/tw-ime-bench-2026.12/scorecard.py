"""One record for each input method: the figures of score.py's scores.json with what a reader needs to judge them.

  python3 -I scorecard.py <test set .tsv> <scores.json> <runs.json> <out.json>

runs.json is written by hand before the run: {"<system>": {"version": "...", "method": "app" or "engine",
"seen_when_choosing_version": true or false, "limits": ["...", ...]}}. "app" is the real installed app that gets key
events; "engine" is its engine called directly. A missing or empty field stops the program.
"""
import csv, hashlib, json, sys
from pathlib import Path


def main(testset, scores, runs, out):
    data = Path(testset).read_bytes()
    rows = list(csv.DictReader(data.decode("utf-8").splitlines(), delimiter="\t", quoting=csv.QUOTE_NONE))
    scores, runs = (json.loads(Path(p).read_text(encoding="utf-8")) for p in (scores, runs))
    registers = scores["registers"]
    assert registers["all"]["rows"] == len(rows), "scores.json is not of this test set"
    for g, block in registers.items():
        assert g == "all" or block["rows"] == sum(r["register"] == g for r in rows), f"{g}: rows differ from the test set"
    systems = registers["all"]["systems"]
    assert set(systems) == set(runs), f"scores.json has {sorted(systems)}, runs.json has {sorted(runs)}"
    result = []
    for s in sorted(systems):
        r = runs[s]
        assert isinstance(r.get("version"), str) and r["version"].strip(), f"{s}: no version"
        assert r.get("method") in ("app", "engine"), f"{s}: method is app or engine"
        assert isinstance(r.get("seen_when_choosing_version"), bool), f"{s}: say if the set was seen when the version was chosen"
        assert isinstance(r.get("limits"), list) and r["limits"] and all(isinstance(x, str) and x.strip() for x in r["limits"]), f"{s}: no limits"
        result.append({"system": s, "version": r["version"], "method": r["method"], "right": systems[s]["right"], "total": len(rows),
                       "strict_right": systems[s]["strict"],
                       "registers": {g: {"right": b["systems"][s]["right"], "total": b["rows"]} for g, b in registers.items() if g != "all"},
                       "testset": Path(testset).name, "testset_sha256": hashlib.sha256(data).hexdigest(),
                       "seen_when_choosing_version": r["seen_when_choosing_version"], "limits": r["limits"]})
    Path(out).write_text(json.dumps(result, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main(*sys.argv[1:])
