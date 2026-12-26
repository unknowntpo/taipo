"""Draws the items, and then the 12 unscored samples, by RULES.md. Nobody picks a sentence.

  python3 -I draw.py count     how many usable candidates each subgroup and author has, against what the draw needs
  python3 -I draw.py hash      writes ../training-check/hashes.tsv (id, hash) and ids.jsonl (which candidate an id is)
  python3 -I draw.py draw      writes sample.jsonl (no readings yet), samples.json, candidates.jsonl, draw-report.json
                               and pool.jsonl (what was drawn from)
"""
import hashlib, importlib.util, itertools, json, random, sys
from collections import Counter
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
sys.dont_write_bytecode = True
import fmt as F  # noqa: E402

spec = importlib.util.spec_from_file_location("first_sample", F.OLD / "candidates/sample.py")
S = importlib.util.module_from_spec(spec)
spec.loader.exec_module(S)
S.SEED = F.SEED
SAMPLES = {"service": 3, "chat": 3, "work": 2, "social": 1, "engineer": 2, "numbers": 1}
SPARE = 1.5  # a subgroup is written again until each author has this many times its share
sha = lambda t: hashlib.sha256(t.encode()).hexdigest()  # noqa: E731


def slots(quotas, rows, rng):
    """As in the first evaluation, but a quota that three does not divide gives the rest to the authors in turn, in an
    order from the seed, so that their totals in a group differ by one at most."""
    out, turn = [], itertools.cycle(rng.sample(F.AUTHORS, 3))
    for s, quota in quotas.items():
        share = {a: quota // 3 for a in F.AUTHORS}
        for _ in range(quota % 3):
            share[next(turn)] += 1
        out += [(s, a) for a in F.AUTHORS for _ in range(share[a])]
    rng.shuffle(out)
    return out


S.slots = slots


CHECK = HERE.parent / "training-check"


def usable(trained=False):
    marked = {r["sha256"] for r in F.lines(HERE / "review/marks.jsonl")}
    seen = set(json.loads((HERE / "seen.json").read_text()))
    rows = [r for r in F.lines(HERE / "clauses.jsonl") if sha(r["text"]) not in marked | seen]
    if trained:  # without the ones that the training line found in its text
        result = json.loads((CHECK / "result.json").read_text())
        assert result["hashes_sha256"] == hashlib.sha256((CHECK / "hashes.tsv").read_bytes()).hexdigest(), "the check was made on other candidates"
        source = {d["id"]: d["sha256"] for d in F.lines(CHECK / "ids.jsonl")}
        assert {sha(r["text"]) for r in rows} == set(source.values()), "the check was made on other candidates"
        gone = {source[i] for s in result["sets"].values() for i in s["hits"]}
        rows = [r for r in rows if sha(r["text"]) not in gone]
    return rows


def write_hashes(rows):
    sys.path.insert(0, str(CHECK))
    import match
    rows = sorted(rows, key=lambda r: sha(r["text"]))
    F.write(CHECK / "ids.jsonl", [{"id": f"c{n:04}", "sha256": sha(r["text"])} for n, r in enumerate(rows, 1)])
    (CHECK / "hashes.tsv").write_text("id\tsha256\n" + "".join(f"c{n:04}\t{match.digest(r['text'])}\n" for n, r in enumerate(rows, 1)), encoding="utf-8")
    print(len(rows), "hashes")


def pick_samples(left, drawn):
    """From candidates of pieces that gave no item, in a seeded order: at most one from a piece, authors in turn."""
    rng, out = random.Random(f"{F.SEED}:samples"), []
    pool = sorted((r for r in left if r["document"] not in drawn), key=lambda r: (r["document"], r["text"]))
    rng.shuffle(pool)
    turn = [a for a in rng.sample(F.AUTHORS, 3) for _ in range(sum(SAMPLES.values()) // 3)]
    rng.shuffle(turn)
    for where, n in SAMPLES.items():
        for _ in range(n):
            a = turn.pop()
            r = next(r for r in pool if where in (r["group"], r["subgroup"]) and S.author(r) == a and all(r["document"] != x["document"] for x in out))
            out.append(r)
    return out


def main():
    rows = usable(sys.argv[1] == "draw")
    if sys.argv[1] == "hash":
        write_hashes(rows)
        return
    if sys.argv[1] == "count":
        short = []
        for g, group in F.SETTINGS.items():
            for s, sub in group["subgroups"].items():
                have = {a: len({r["document"] for r in rows if (r["group"], r["subgroup"], S.author(r)) == (g, s, a)}) for a in F.AUTHORS}
                need = -(-sub["quota"] // 3)
                print(g, s, "need", need, have)
                if min(have.values()) < SPARE * need:
                    short.append(s)
        print("write again:", *short or ["nothing"])
        return
    lower = set(json.loads((HERE / "case/lower.json").read_text(encoding="utf-8")))
    names = set(json.loads((HERE / "case/names.json").read_text()))
    for r in rows:  # ordinary English words in lower case (case.py)
        if sha(r["text"]) in names:
            continue
        r["segments"] = [{"en": x["en"].lower()} if x.get("en") in lower else x for x in r["segments"]]
        r["text"] = F.K.reference(r)
    out, report = [], {"seed": F.SEED, "groups": {}}
    F.write(HERE / "pool.jsonl", [{k: r[k] for k in ("group", "subgroup", "source", "text", "segments")} for r in rows])
    for g, group in F.SETTINGS.items():
        quotas = {s: x["quota"] for s, x in group["subgroups"].items()}
        seed, got, short, stopped, _ = S.sample(quotas, [r for r in rows if r["group"] == g], group["cap"])
        assert not short, (g, short)
        out += [{"id": f"m2-{g}-{n:03}", **{k: r[k] for k in ("group", "subgroup", "source", "segments")}} for n, r in enumerate(got, 1)]
        words = Counter(w.lower() for r in got for w in {w.lower() for w in F.english_words(r)})
        report["groups"][g] = {"drawn": len(got), "seed": seed, "cap": group["cap"], "by_subgroup": dict(Counter(r["subgroup"] for r in got)), "by_author": dict(Counter(map(S.author, got))),
                               "passed_over_for_cap": sum(stopped.values()), "distinct_words": len(words), "words_at_cap": sum(n >= group["cap"] for n in words.values()),
                               "types": {F.K.TYPES[t]: sum(t in F.K.types(r) for r in got) for t in F.K.TYPES}}
    drawn = {r["source"] for r in out}
    text = {F.K.reference(r) for r in out}
    left = [r for r in rows if r["text"] not in text]
    samples = pick_samples(left, drawn)
    gone = {r["document"] for r in samples}
    left = [r for r in left if r["document"] not in gone]
    report |= {"usable": len(rows), "samples_seed": f"{F.SEED}:samples", "samples": len(samples), "removed_with_samples": len(rows) - len(out) - len(left), "left": len(left)}
    F.write(HERE / "sample.jsonl", out)
    F.write(HERE / "candidates.jsonl", left)
    (HERE / "samples.json").write_text(json.dumps([{k: r[k] for k in ("group", "subgroup", "source", "text")} for r in samples], ensure_ascii=False, indent=1) + "\n", encoding="utf-8")
    (HERE / "draw-report.json").write_text(json.dumps(report, ensure_ascii=False, indent=1) + "\n", encoding="utf-8")
    print(json.dumps(report, ensure_ascii=False))


if __name__ == "__main__":
    main()
