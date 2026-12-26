"""Draws the 300 new sentences and builds the set. By RULES.md; nobody picks a sentence, and no score is read.

  python3 -I draw.py compare <Project Key @ de4bca8>/tests/fair    gemma/kept.jsonl -> candidates.jsonl, compare.json (counts)
  python3 -I draw.py draw           drawn.jsonl (no readings yet), drawn-report.json; passes over undecided.json
  python3 -I draw.py undecided <work>    sentences that Claude and GPT read differently go to undecided.json; exit 3 when there are new ones
  python3 -I draw.py replace        after brand/switched.json: every sentence with such a word goes, others of the same domain come. brand/first-drawn.jsonl -> drawn.jsonl
  python3 -I draw.py build          items.jsonl and numbers.jsonl: the kept ones and the 100 in lower case, readings unchanged, and the new ones
"""
import csv, difflib, hashlib, importlib.util, json, random, re, sys
from collections import Counter
from pathlib import Path

HERE = Path(__file__).resolve().parent
LAST, FIRST = HERE.parent / "mixed-eval-2-gemma", HERE.parent / "mixed-eval-2"
sys.dont_write_bytecode = True
sys.path.insert(0, str(HERE))
import fmt as F  # noqa: E402
from brand.words import parts  # noqa: E402

spec = importlib.util.spec_from_file_location("second_compare", FIRST / "candidates/compare.py")
C = importlib.util.module_from_spec(spec)
spec.loader.exec_module(C)
SEED, NEAR = "20261225:casual-draw", 0.6
BRAND_SEED, LATE = "20261225:brand-draw", ("-e", "-f")  # LATE: the rounds of Gemma for travel after the rule about names
BRAND, FIRST_ONE, FIRST_TWO, RUN, LAST_TWO = 4, 12, 6, 5, 6
PLACE = {"line": ("general", "chat"), "social": ("general", "social"), "service": ("general", "service"), "work": ("general", "work"), "engineer": ("engineer", "work"),
         **{d: ("domain", d) for d in ("media", "travel", "shopping", "ask")}}
PLACE_ORDER = ("line", "media", "travel", "shopping", "ask", "service", "social", "engineer", "work")  # as in dropped.json
PARTICLES = "欸啦齁蛤耶喔嘛吧呢嗎啊呀哦哈嘿唷囉咧欵了"
SLANG = re.compile(r"x+d+|q+")
sha = lambda t: hashlib.sha256(t.encode()).hexdigest()  # noqa: E731
norm = lambda t: C.BORDER.sub("", t).lower()  # noqa: E731


def alias():
    p = HERE / "same-brand.json"  # {spelling: name counted}, written before the draw
    return json.loads(p.read_text(encoding="utf-8")) if p.exists() else {}


def brands(r, same):
    """Every English part counts under the cap, not only brands: stricter than the rule, and nobody has to say what a brand is."""
    out = set()
    for s in r["segments"]:
        if "en" in s and not SLANG.fullmatch(s["en"]):
            out.add(same.get(s["en"], s["en"]))
    return out


def shapes(r):
    """The repeated-pattern keys of a sentence, each with its cap."""
    text = r["text"]
    head = re.match(r"[a-z0-9.+&'-]+|.", text)[0]
    two = re.match(r"[一-\u9fff]{2}", text)
    out = {("開頭", head): FIRST_ONE}
    if two:
        out["前兩字", two[0]] = FIRST_TWO
    for s in r["segments"]:
        for n in range(len(s.get("zh", "")) - 2):
            out["三字", s["zh"][n:n + 3]] = RUN
    end = re.sub(rf"(?:[{PARTICLES}]|x+d+|q+)+$", "", text)
    if m := re.search(r"[一-\u9fff]{2}$", end):
        out["結尾", m[0]] = LAST_TWO
    return out


def compare(fair):
    rows = F.lines(HERE / "gemma/kept.jsonl")
    was = json.loads((FIRST / "candidates/overlap.json").read_text(encoding="utf-8"))
    ref = F.K.reference
    others = {"舊 277 題": [ref(r) for r in F.lines(F.OLD / "items.jsonl")], "舊候選句": [r["text"] for r in F.lines(F.OLD / "candidates/candidates.jsonl")],
              "第二批全部候選": [r["text"] for r in F.lines(FIRST / "candidates/clauses.jsonl")],
              "前兩份考題": [ref(r) for d in (FIRST, LAST) for f in ("items", "numbers") for r in F.lines(d / f"{f}.jsonl")],
              "以前的 Gemma 試寫": [r["text"] for d in ("trial", "trial-31b") for r in F.lines(LAST / d / "clauses.jsonl")]}
    for name, files in C.FAIR.items():
        others[f"Project Key {name}"] = []
        for f in files:
            data = (Path(fair) / f).read_bytes()
            assert hashlib.sha256(data).hexdigest() == was["project_key_files"][f], f
            others[f"Project Key {name}"] += [r["sentence"] for r in csv.DictReader(data.decode().splitlines(), delimiter="\t", quoting=csv.QUOTE_NONE)]
    samples = [norm(r["text"]) for r in F.lines(HERE / "samples/samples.jsonl")]
    others["40 句樣題"] = samples
    hit = {}
    for name, texts in others.items():
        whole, parts = {norm(t) for t in texts}, set().union(*map(C.windows, texts))
        hit[name] = {r["text"] for r in rows if r["text"] in whole or C.windows(r["text"]) & parts}
    hit["像 40 句樣題"] = {r["text"] for r in rows if any(near(r["text"], s) for s in samples)}
    gone = set().union(*hit.values())
    left = [r for r in rows if r["text"] not in gone]
    F.write(HERE / "candidates.jsonl", left)
    out = {"留下的候選": len(rows), "比對對象": {k: len(v) for k, v in others.items()}, "重複或太像": {k: len(v) for k, v in hit.items()}, "刪掉": len(gone), "剩下": len(left),
           "各領域剩下": dict(Counter(r["domain"] for r in left))}
    (HERE / "compare.json").write_text(json.dumps(out, ensure_ascii=False, indent=1) + "\n", encoding="utf-8")
    print(json.dumps(out, ensure_ascii=False))


def near(a, b):
    m = difflib.SequenceMatcher(None, a, b, autojunk=False)
    return m.quick_ratio() >= NEAR and m.ratio() >= NEAR


def bad():
    p = HERE / "undecided.json"
    return set(json.loads(p.read_text())) if p.exists() else set()


def fill(order, want, out, count):
    """Takes sentences in the order of the seed into out, one for each domain in turn, those with the most places left first:
    no domain uses up a cap before the others. Returns what was passed over; stops when a domain has too few."""
    passed, windows, short, total = Counter(), set().union(*(C.windows(r["text"]) for r in out)), [], dict(want)
    want = dict(want)
    while any(want.values()):
        d = max(want, key=lambda d: (want[d] / (total[d] or 1), -list(want).index(d)))
        while order[d]:
            r = order[d].pop(0)
            caps = capped(r)
            full = [k[0] for k, cap in caps.items() if count[k] >= cap]
            if not full and (C.windows(r["text"]) & windows or any(near(r["text"], x["text"]) for x in out)):
                full = ["像另一句新題"]
            if full:
                passed.update(set(full))
                continue
            count.update(list(caps))
            windows |= C.windows(r["text"])
            out.append(r)
            want[d] -= 1
            break
        else:
            short.append((d, want[d]))
            want[d] = 0
    print("passed over", dict(passed), "| left", {d: len(x) for d, x in order.items()})
    if short:
        raise SystemExit(f"not enough candidates: {short}")
    return passed


def capped(r):
    return {**{("英文", b): BRAND for b in brands(r, alias())}, **shapes(r)}


def ordered(pool, seed):
    order = {d: sorted((r for r in pool if r["domain"] == d), key=lambda r: r["text"]) for d in PLACE_ORDER}
    for d, rows in order.items():
        random.Random(f"{seed}:{d}").shuffle(rows)
    return order


def pool():
    no = bad() | set(json.loads((HERE / "trained.json").read_text()))  # hashes of sentences found in the training text
    return [r for r in F.lines(HERE / "candidates.jsonl") if sha(r["text"]) not in no]


def with_ids(out, *used):
    """out as items, with numbers above every id that was ever used."""
    top, rows = Counter(), []
    for i in used:
        g, n = i.split("-")[1], int(i.rsplit("-", 1)[1])
        top[g] = max(top[g], n)
    for d in PLACE_ORDER:
        g, s = PLACE[d]
        for r in (x for x in out if x["domain"] == d):
            top[g] += 1
            rows.append({"id": f"m2-{g}-{top[g]:03}", "group": g, "subgroup": s, "source": r["source"], "segments": r["segments"]})
    return rows


def old_ids():
    return [r["id"] for d in (FIRST, LAST) for f in ("items", "numbers") for r in F.lines(d / f"{f}.jsonl")]


def written(rows, name, count, **more):
    F.write(HERE / name, rows)
    F.write(HERE / "candidates/sample.jsonl", rows)
    slang = sum(bool(re.search(rf"[{PARTICLES[:7]}]|哈哈|x+d+|q{{2,}}", F.K.reference(r))) for r in rows)
    report = {"新句": len(rows), **more, "因讀音跳過": len(bad()), "有語助詞或 xd、qq、哈哈": slang,
              "英文最多的": Counter({k[1]: n for k, n in count.items() if k[0] == "英文"}).most_common(12),
              "最多的句型": {t: Counter({k[1]: n for k, n in count.items() if k[0] == t}).most_common(4) for t in ("開頭", "前兩字", "三字", "結尾")}}
    (HERE / "drawn-report.json").write_text(json.dumps(report, ensure_ascii=False, indent=1) + "\n", encoding="utf-8")
    print(json.dumps(report, ensure_ascii=False))


def draw():
    """The first draw, of 300. Its result is kept as brand/first-drawn.jsonl."""
    dropped, out, count = json.loads((HERE / "dropped.json").read_text()), [], Counter()
    passed = fill(ordered(pool(), SEED), {d: len(dropped[d]) for d in PLACE_ORDER}, out, count)
    written(with_ids(out, *old_ids()), "drawn.jsonl", count, 因上限或太像跳過=dict(passed))


def spare_numbers():
    """What the last two rounds could have taken for the numbers set and did not: by Claude and GPT, reviewed, compared, not in the training text."""
    spec = importlib.util.spec_from_file_location("last_fill", LAST / "fill.py")
    L = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(L)
    no = set(json.loads((LAST / "undecided.json").read_text())["new"])
    used = {F.K.reference(r).lower() for d in (FIRST, LAST) for r in F.lines(d / "numbers.jsonl")}
    rows = [r for r in L.left_over(F.lines(FIRST / "items.jsonl") + F.lines(FIRST / "numbers.jsonl")) if r["group"] == "numbers"]
    rows = [{**r, "segments": [{"en": s["en"].lower()} if "en" in s else s for s in r["segments"]]} for r in rows if sha(r["text"]) not in no and r["text"].lower() not in used]
    return [r for r in rows if sha(norm(F.K.reference(r))) not in bad()]


def fill_numbers(gone, switched):
    """The same kind of number by the same author, in the order of the seed; an English word stays under the cap of the numbers set."""
    kept, out, taken = [r for r in F.lines(LAST / "numbers.jsonl") if r["id"] not in {x["id"] for x in gone}], [], set()
    words = lambda r: {w.lower() for w in F.english_words(r)}  # noqa: E731
    used, cap = Counter(w for r in kept for w in words(r)), F.SETTINGS["numbers"]["cap"]
    order = sorted((r for r in spare_numbers() if not switched & set(parts(r))), key=lambda r: sha(r["source"] + r["text"]))
    random.Random(f"{BRAND_SEED}:numbers").shuffle(order)
    for x in gone:
        place = lambda r: (r["subgroup"], r["source"].split(":")[1])  # noqa: E731
        for r in order:
            if place(r) == place(x) and r["source"] not in taken and all(used[w] < cap for w in words(r)):
                break
        else:
            raise SystemExit(f"nothing left for the numbers: {place(x)}")
        taken.add(r["source"])
        used.update(words(r))
        out.append(r)
    top = max(int(i.rsplit("-", 1)[1]) for i in old_ids() if "-numbers-" in i)
    return [{"id": f"m2-numbers-{top + n:03}", **{k: r[k] for k in ("group", "subgroup", "source", "segments")}} for n, r in enumerate(out, 1)]


def replace():
    """The rule about names (RULES.md): one rule for all 1,100 sentences. Reads words and domains, no score and no answer."""
    switched = set(json.loads((HERE / "brand/switched.json").read_text(encoding="utf-8")))
    has = lambda r: bool(switched & set(parts(r)))  # noqa: E731
    domain = {v: k for k, v in PLACE.items()}
    dropped = {i for x in json.loads((HERE / "dropped.json").read_text()).values() for i in x}
    kept = [r for r in F.lines(LAST / "items.jsonl") if r["id"] not in dropped]
    first = F.lines(HERE / "brand/first-drawn.jsonl")
    assert (len(kept), len(first)) == (700, 300)
    gone = {name: {d: sorted(r["id"] for r in rows if has(r) and domain[r["group"], r["subgroup"]] == d) for d in PLACE_ORDER} for name, rows in (("old", kept), ("new", first))}
    numbers = [r for r in F.lines(LAST / "numbers.jsonl") if has(r)]
    gone["numbers"] = {"numbers": sorted(r["id"] for r in numbers)}
    (HERE / "brand/replaced.json").write_text(json.dumps(gone, indent=1) + "\n")
    stay = [r for r in first if not has(r)]
    out = [{**r, "domain": domain[r["group"], r["subgroup"]], "text": F.K.reference(r)} for r in stay]
    count = Counter(k for r in out for k in capped(r))
    was = {F.K.reference(r) for r in first}
    left = [r for r in pool() if r["text"] not in was]
    free = [r for r in left if not has(r)]
    want = {d: len(gone["old"][d]) + len(gone["new"][d]) for d in PLACE_ORDER}
    print("to replace", want, "| free", dict(Counter(r["domain"] for r in free)))
    late = lambda r: r["source"].rsplit(":", 2)[1].endswith(LATE)  # noqa: E731  written after the first freeze, only where there were too few
    order, more = ordered([r for r in free if not late(r)], BRAND_SEED), ordered([r for r in free if late(r)], BRAND_SEED)
    passed = fill({d: order[d] + more[d] for d in PLACE_ORDER}, want, out, count)
    rows = stay + with_ids(out[len(stay):], *old_ids(), *(r["id"] for r in first)) + fill_numbers(numbers, switched)
    written(rows, "drawn.jsonl", count, 換掉的舊題=sum(map(len, gone["old"].values())), 換掉的新題=sum(map(len, gone["new"].values())), 換掉的號碼題=len(numbers), 用到後來補寫的=sum(map(late, out[len(stay):])),
            沒抽過的候選=len(left), 其中含要換的詞=len(left) - len(free), 補題時因上限或太像跳過=dict(passed))


def undecided(work):
    corrected = {(d["sentence"], int(d["i"])) for d in F.lines(HERE / "annotation/d.jsonl")}
    settled, several = [], set()
    for d in F.lines(Path(work) / "disagreements.jsonl"):
        for p in d["positions"]:
            if (d["sentence"], p["i"]) in corrected or d["sentence"][p["i"]] == "欸":
                settled.append({"sentence": d["sentence"], "i": p["i"], "reading": p["readings"][0], "note": "d.jsonl 另有更正"})
            else:
                several.add(d["sentence"])
    F.write(HERE / "annotation/c.jsonl", settled)
    new = {sha(norm(F.K.reference(r))) for r in F.lines(HERE / "drawn.jsonl") if any(s.get("zh") in several for s in r["segments"])}
    print({"settled": len(settled), "segments read differently": len(several), "sentences passed over": len(new)})
    if new:
        (HERE / "undecided.json").write_text(json.dumps(sorted(bad() | new)) + "\n")
        sys.exit(3)


def gone_ids():
    """The sentences of the last set that are not in this one: the 300 of drop.py and those with a name that goes."""
    return {i for x in (json.loads((HERE / "dropped.json").read_text()), *(json.loads((HERE / "brand/replaced.json").read_text())[k] for k in ("old", "numbers"))) for v in x.values() for i in v}


def build():
    dropped = gone_ids()
    small = lambda r: {**r, "segments": [{"en": s["en"].lower()} if "en" in s else s for s in r["segments"]]}  # noqa: E731
    kept = [small(r) for r in F.lines(LAST / "items.jsonl") if r["id"] not in dropped]
    every = F.lines(HERE / "annotated.jsonl")
    new, more = [r for r in every if r["group"] != "numbers"], [r for r in every if r["group"] == "numbers"]
    assert len(kept) + len(new) == 1000 and [r["id"] for r in every] == [r["id"] for r in F.lines(HERE / "drawn.jsonl")]
    groups = list(F.SETTINGS)
    items = sorted(kept + new, key=lambda r: (groups.index(r["group"]), r["id"]))
    numbers = [small(r) for r in F.lines(LAST / "numbers.jsonl") if r["id"] not in dropped] + more
    both = [F.K.reference(r) for r in items + numbers]
    assert len(set(both)) == 1100 and all(t == t.lower() for t in both) and len({r["id"] for r in items + numbers}) == 1100
    for r in items + numbers:
        F.check(r)
    F.write(HERE / "items.jsonl", items)
    F.write(HERE / "numbers.jsonl", numbers)
    print({"kept": len(kept), "new": len(new), "numbers": len(numbers), "new numbers": len(more)})


if __name__ == "__main__":
    {"compare": compare, "draw": draw, "replace": replace, "undecided": undecided, "build": build}[sys.argv[1]](*sys.argv[2:])
