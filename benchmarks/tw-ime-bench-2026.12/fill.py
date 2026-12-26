"""Fills the places that Gemini's sentences and the undecided readings leave, by RULES.md. Nobody picks a sentence.

  python3 -I fill.py draw two|gemma     writes drawn.jsonl (no readings yet) and drawn-report.json (counts only)

two: the places of Gemini go to Claude and GPT, from what the old draw left. gemma: they go to Gemma (gemma/clauses.jsonl).
Reads undecided.json {"old": ids of kept items, "new": hashes of sentences that must not be drawn}, both from the readings.
"""
import hashlib, json, random, sys
from collections import Counter
from pathlib import Path

HERE = Path(__file__).resolve().parent
OLD = HERE.parent / "mixed-eval-2"
sys.dont_write_bytecode = True
sys.path.insert(0, str(OLD))
import fmt as F  # noqa: E402

TWO, GEMINI = ("claude-opus-5-5", "gpt-6.2-sol"), "gemini-4-neon"
sha = lambda t: hashlib.sha256(t.encode()).hexdigest()  # noqa: E731
author = lambda r: r["source"].split(":")[1]  # noqa: E731
words = lambda r: {w.lower() for w in F.english_words(r)}  # noqa: E731


def places(items, undecided, way):
    """(group, subgroup, author) of each place. Gemini's are shared by Claude and GPT in halves for each subgroup; the odd ones
    go to the two in turn, in an order from the seed."""
    out = [(r["group"], r["subgroup"], author(r)) for r in items if author(r) != GEMINI and r["id"] in undecided]
    turn = random.Random(f"{F.SEED}:turn").sample(TWO, 2)
    odd = 0
    for (g, s), n in sorted(Counter((r["group"], r["subgroup"]) for r in items if author(r) == GEMINI).items()):
        if way == "gemma":
            out += [(g, s, "gemma")] * n
            continue
        out += [(g, s, a) for a in TWO for _ in range(n // 2)]
        if n % 2:
            out.append((g, s, turn[odd % 2]))
            odd += 1
    return out


def left_over(items):
    """What the old draw could have taken from Claude and GPT and did not: reviewed, compared, not found in the training text, not
    from a piece that gave an item or one of the 12 samples."""
    old = OLD / "candidates"
    gone = {r["document"] if "document" in r else r["source"] for r in items} | {r["source"] for r in json.loads((old / "samples.json").read_text(encoding="utf-8"))}
    left = {r["source"] + "\t" + r["text"].lower() for r in F.lines(old / "candidates.jsonl")}
    return [r for r in F.lines(old / "clauses.jsonl") if author(r) in TWO and r["source"] not in gone and r["source"] + "\t" + r["text"].lower() in left]


def written(folder):
    """Gemma's: reviewed, compared with older sentences and with the training text."""
    marked = {r["sha256"] for r in F.lines(folder / "review/marks.jsonl")} | set(json.loads((folder / "seen.json").read_text())) | set(json.loads((folder / "trained.json").read_text()))
    return [r for r in F.lines(folder / "clauses.jsonl") if sha(r["text"]) not in marked]


def draw(way):
    items = F.lines(OLD / "items.jsonl") + F.lines(OLD / "numbers.jsonl")
    undecided = json.loads((HERE / "undecided.json").read_text())
    kept = [r for r in items if author(r) != GEMINI and r["id"] not in undecided["old"]]
    pool = [{**r, "who": author(r)} for r in left_over(items)] + ([{**r, "who": "gemma"} for r in written(HERE / "gemma")] if way == "gemma" else [])
    pool = [r for r in pool if sha(r["text"]) not in undecided["new"]]
    seats, out = places(items, undecided["old"], way), []
    report = {"way": way, "kept": len(kept), "places": len(seats), "groups": {}}
    for g, group in F.SETTINGS.items():
        rng = random.Random(f"{F.SEED}:gemma:{g}")
        used = Counter(w for r in kept if r["group"] == g for w in words(r))
        order, mine, taken, passed = sorted((r for r in pool if r["group"] == g), key=lambda r: sha(r["source"] + r["text"])), [x for x in seats if x[0] == g], set(), 0
        rng.shuffle(order)
        rng.shuffle(mine)
        for _, s, a in mine:
            for r in order:
                if (r["subgroup"], r["who"]) != (s, a) or r["source"] in taken:
                    continue
                if any(used[w] >= group["cap"] for w in words(r)):
                    passed += 1
                    continue
                taken.add(r["source"])
                used.update(words(r))
                out.append({k: r[k] for k in ("group", "subgroup", "source", "text", "segments")})
                break
            else:
                raise SystemExit(f"nothing left for {g} {s} {a}")
        report["groups"][g] = {"filled": len(mine), "by_author": dict(Counter(a for *_, a in mine)), "passed_over_for_cap": passed, "words_at_cap": sum(n >= group["cap"] for n in used.values())}
    # ids go on after the old ones: a number is never used for two sentences
    top = Counter({g: max(int(r["id"].rsplit("-", 1)[1]) for r in items if r["group"] == g) for g in F.SETTINGS})
    for r in out:
        top[r["group"]] += 1
        r["id"] = f"m2-{r['group']}-{top[r['group']]:03}"
    if len(sys.argv) < 4:
        F.write(HERE / "drawn.jsonl", out)
        (HERE / "drawn-report.json").write_text(json.dumps(report, ensure_ascii=False, indent=1) + "\n", encoding="utf-8")
    print(json.dumps(report, ensure_ascii=False))


if __name__ == "__main__":
    draw(sys.argv[2])
