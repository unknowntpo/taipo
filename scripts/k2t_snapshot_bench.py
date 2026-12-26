#!/usr/bin/env python3
"""Behavior fingerprint for every local Key2Text Core ML snapshot.

    scripts/k2t_snapshot_bench.py [--models-dir DIR] [--cases FILE] [--taipo-bin PATH]
                                  [--baseline NAME] [--models A,B,...] [--json-out FILE] [--md-out FILE]

1. Discovery: every `key2text*` folder under --models-dir. A folder without `.mlmodelc` (training
   weights only, e.g. `*-pt`) is skipped as non-CoreML. The digest is SHA-256 over the sorted relative
   paths of `coreml_config.json`, `key_tokenizer.json`, `output_tokenizer.json` and every file inside
   each `.mlmodelc` (path UTF-8 bytes, then file bytes); `.mlpackage` and export reports are excluded.
   Folders with the same digest form one snapshot; the other folder names are recorded as aliases.
2. Capabilities: `key_tokenizer.json` `special_ids` with both `mac` and `ios` means dual-domain;
   anything else runs only `none` and its `mac`/`ios` columns are N/A (never a copy of `none`).
   `soft_key_input` comes from `coreml_config.json`; `batch_b4` means `SharedDecoderStepB4.mlmodelc`.
3. Runs: `taipo sim` per track (domain, profile, mode), `--compute-units cpuOnly`, no `--user-dict`
   (an empty isolated personal dictionary). Domain `none` uses profile `mac`; `mac`/`ios` use the
   profile of the same name. `pause` commits the Beam=4 answer, `fast-enter` the Greedy (B1) answer;
   the two are scored separately.
4. Scoring: a case is correct when the commit equals `expect` exactly. `positive` and `negative_fcr`
   cases are gated; `diagnostic` cases are recorded but never counted. Each track is compared with the
   same track of --baseline case by case: `new_wrong_ids` and `fixed_ids` are separate lists and never
   offset each other.
5. Fail closed: a missing baseline, a timeout, an exit code other than 0/1, unparseable output, a case
   set that differs from the one sent, model errors, or a response for another track stop the run with
   exit code 2 (the report written so far lists the errors). The response header must name the same
   model, `domain` (`none`, or `<domain> (token N)` with N from `key_tokenizer.json`), `profile`, `mode`,
   `pause beam` 4 and exactly `empty (isolated)` as personal dictionary; every row must echo the sent
   `keys`, `mode` and `profile` and carry a finite, non-negative `elapsedMs`.
"""
from __future__ import annotations

import argparse
import datetime as _dt
import hashlib
import json
import math
import os
import re
import subprocess
import sys
import tempfile
import time
from pathlib import Path

SCHEMA = 1
CONFIG_FILES = ("coreml_config.json", "key_tokenizer.json", "output_tokenizer.json")
DOMAINS = ("none", "mac", "ios")
MODES = ("pause", "fast-enter")
KINDS = ("positive", "negative_fcr", "diagnostic")
DIMENSIONS = {
    1: "標準繁中",
    2: "口語、輕聲、注音文",
    3: "簡拼與省調",
    4: "中英混打",
    5: "程式碼及縮寫",
    6: "中文鄰鍵",
    7: "英文鄰鍵",
    8: "英文空白",
    9: "英文顛倒",
    10: "標點、數字與格式",
}
PROFILE_FOR_DOMAIN = {"none": "mac", "mac": "mac", "ios": "ios"}
PAUSE_BEAM = 4  # `pause` commits this beam; `fast-enter` always commits Greedy (B1)
ISOLATED_DICTIONARY = "empty (isolated)"
ROOT = Path(__file__).resolve().parent.parent


class BenchError(Exception):
    """A fail-closed condition: the run cannot produce a trustworthy score."""


# ---------------------------------------------------------------- discovery

def snapshot_files(model_dir: Path) -> list[str]:
    """Relative paths that define the executable snapshot (sorted). Empty when there is no `.mlmodelc`."""
    compiled = sorted(p for p in model_dir.iterdir() if p.is_dir() and p.name.endswith(".mlmodelc"))
    if not compiled:
        return []
    files = [name for name in CONFIG_FILES if (model_dir / name).is_file()]
    for bundle in compiled:
        for path in bundle.rglob("*"):
            if path.is_file():
                files.append(path.relative_to(model_dir).as_posix())
    return sorted(files)


def snapshot_digest(model_dir: Path) -> str | None:
    files = snapshot_files(model_dir)
    if not files:
        return None
    h = hashlib.sha256()
    for rel in files:
        h.update(rel.encode("utf-8"))
        h.update((model_dir / rel).read_bytes())
    return h.hexdigest()


def detect_capabilities(model_dir: Path) -> dict:
    def load(name: str) -> dict:
        try:
            return json.loads((model_dir / name).read_text(encoding="utf-8"))
        except (OSError, ValueError):
            return {}

    special = load("key_tokenizer.json").get("special_ids") or {}
    config = load("coreml_config.json")
    tokens = sorted(k for k in ("en", "mac", "ios") if k in special)
    dual = "mac" in special and "ios" in special
    return {
        "domains": list(DOMAINS) if dual else ["none"],
        "domain_tokens": tokens,
        "soft_key_input": bool(config.get("soft_key_input", False)),
        "batch_b4": (model_dir / "SharedDecoderStepB4.mlmodelc").is_dir(),
    }


_VERSION_RE = re.compile(r"(?:^|[-.])v(\d+)(?:[.p](\d+))?")


def version_key(names: list[str]) -> tuple[float, str]:
    """Generation order: `stage1` < v1 < v2.0 < v3 < v3p1 < v3p2 < v4 < v4p1 < v4.2 < v5."""
    best = None
    for name in names:
        if "stage1" in name:
            value = 0.0
        else:
            m = _VERSION_RE.search(name.removeprefix("key2text"))
            if not m:
                continue
            value = int(m.group(1)) + (int(m.group(2)) / 10 if m.group(2) else 0)
        best = value if best is None else min(best, value)
    return (best if best is not None else 99.0, min(names))


def canonical_name(names: list[str]) -> str:
    """Prefer a non-backup versioned name (`key2text-v5` over `key2text-int4`), then alphabetical."""
    def rank(n: str) -> tuple[int, int, str]:
        return ("backup" in n, not re.match(r"key2text-v\d", n), n)
    return sorted(names, key=rank)[0]


def discover(models_dir: Path) -> tuple[list[dict], list[dict]]:
    if not models_dir.is_dir():
        raise BenchError(f"models dir not found: {models_dir}")
    groups: dict[str, list[Path]] = {}
    skipped = []
    for d in sorted(models_dir.iterdir()):
        if not (d.is_dir() and d.name.startswith("key2text")):
            continue
        digest = snapshot_digest(d)
        if digest is None:
            skipped.append({"name": d.name, "reason": "non-CoreML (no .mlmodelc; training weights only)"})
            continue
        groups.setdefault(digest, []).append(d)
    snapshots = []
    for digest, dirs in groups.items():
        names = [d.name for d in dirs]
        name = canonical_name(names)
        path = next(d for d in dirs if d.name == name)
        snapshots.append({
            "name": name,
            "sha256": digest,
            "aliases": sorted(n for n in names if n != name),
            "path": str(path),
            "capabilities": detect_capabilities(path),
        })
    snapshots.sort(key=lambda s: version_key([s["name"], *s["aliases"]]))
    return snapshots, skipped


def find_snapshot(snapshots: list[dict], name: str) -> dict | None:
    return next((s for s in snapshots if name == s["name"] or name in s["aliases"]), None)


# ---------------------------------------------------------------- cases

def load_cases(path: Path) -> list[dict]:
    data = json.loads(path.read_text(encoding="utf-8"))
    cases = data["cases"] if isinstance(data, dict) else data
    validate_cases(cases)
    return cases


def validate_cases(cases: list[dict]) -> None:
    seen = set()
    for c in cases:
        for key in ("id", "family_id", "dimension", "slice", "keys", "expect", "kind", "domains"):
            if key not in c:
                raise BenchError(f"case {c.get('id', '?')}: missing {key}")
        if c["id"] in seen:
            raise BenchError(f"duplicate case id {c['id']}")
        seen.add(c["id"])
        if c["dimension"] not in DIMENSIONS:
            raise BenchError(f"case {c['id']}: dimension must be 1..10")
        if c["kind"] not in KINDS:
            raise BenchError(f"case {c['id']}: kind must be one of {KINDS}")
        if not c["domains"] or any(d not in DOMAINS for d in c["domains"]):
            raise BenchError(f"case {c['id']}: domains must be a non-empty subset of {DOMAINS}")
        if not isinstance(c["keys"], str) or not c["keys"] or not isinstance(c["expect"], str):
            raise BenchError(f"case {c['id']}: keys and expect must be strings")


# ---------------------------------------------------------------- running

def run_sim(taipo: Path, model_dir: str, cases: list[dict], domain: str, mode: str, *,
            compute_units: str, timeout: float, workdir: Path) -> dict:
    """One `taipo sim` batch. Returns the parsed JSON; raises BenchError on any untrustworthy output."""
    profile = PROFILE_FOR_DOMAIN[domain]
    sent = [{"id": c["id"], "keys": c["keys"], "expectCommit": c["expect"]} for c in cases]
    case_file = workdir / f"cases-{domain}-{mode}.json"
    case_file.write_text(json.dumps(sent, ensure_ascii=False), encoding="utf-8")
    argv = [str(taipo), "sim", str(case_file), "--model", model_dir, "--domain", domain, "--profile", profile,
            "--mode", mode, "--beam", str(PAUSE_BEAM), "--compute-units", compute_units, "--format", "json"]
    if profile == "ios":
        argv += ["--confirmed-draft-rail", "off"]  # scores the model's whole sentence; the shipped keyboard has it on
    where = f"{Path(model_dir).name} {domain}/{profile}/{mode}"
    start = time.monotonic()
    try:
        proc = subprocess.run(argv, capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        raise BenchError(f"{where}: timeout after {timeout:g}s")
    wall_ms = (time.monotonic() - start) * 1000
    # `taipo sim` exits 1 when any expectation fails; that is a score, not an error.
    if proc.returncode not in (0, 1):
        raise BenchError(f"{where}: taipo exited {proc.returncode}: {proc.stderr.strip()[-300:]}")
    try:
        out = json.loads(proc.stdout)
        summary, results = out["summary"], out["results"]
    except (ValueError, KeyError, TypeError):
        raise BenchError(f"{where}: unparseable sim output")
    if summary.get("errors"):
        raise BenchError(f"{where}: case errors {summary['errors'][:3]}")
    if summary.get("modelErrors"):
        raise BenchError(f"{where}: model errors {summary['modelErrors'][:3]}")
    got = [r.get("id") for r in results]
    if sorted(got) != sorted(c["id"] for c in cases) or len(set(got)) != len(got):
        raise BenchError(f"{where}: result ids differ from the cases sent")
    check_track(where, model_dir, domain, profile, mode, summary.get("header"), results, cases)
    return {"summary": summary, "results": results, "wall_ms": wall_ms, "profile": profile}


def expected_domain(model_dir: str, domain: str) -> str:
    """The exact `domain` header `taipo sim` prints for this track."""
    if domain == "none":
        return "none"
    try:
        special = json.loads((Path(model_dir) / "key_tokenizer.json").read_text(encoding="utf-8")).get("special_ids")
    except (OSError, ValueError):
        special = None
    token = special.get(domain) if isinstance(special, dict) else None
    if not isinstance(token, int) or isinstance(token, bool):
        raise BenchError(f"{Path(model_dir).name}: key_tokenizer.json has no <{domain}> token")
    return f"{domain} (token {token})"


def check_track(where: str, model_dir: str, domain: str, profile: str, mode: str, header, results: list,
                cases: list[dict]) -> None:
    """Fail closed unless the response is exactly the track that was asked for."""
    if not isinstance(header, dict):
        raise BenchError(f"{where}: sim output has no header")
    if header.get("personal dictionary") != ISOLATED_DICTIONARY:
        raise BenchError(f"{where}: personal dictionary is not empty and isolated: {header.get('personal dictionary')!r}")
    want_domain = expected_domain(model_dir, domain)
    if header.get("domain") != want_domain:
        if str(header.get("domain")).endswith("(not in model: ignored)"):
            raise BenchError(f"{where}: model has no <{domain}> token (response domain {header.get('domain')!r})")
        raise BenchError(f"{where}: response domain {header.get('domain')!r}, expected {want_domain!r}")
    model = header.get("model")
    if not isinstance(model, str) or os.path.realpath(model) != os.path.realpath(model_dir):
        raise BenchError(f"{where}: response model {model!r} is not {model_dir}")
    for key, want in (("profile", profile), ("mode", mode), ("pause beam", str(PAUSE_BEAM))):
        if header.get(key) != want:
            raise BenchError(f"{where}: response {key} {header.get(key)!r}, expected {want!r}")
    sent = {c["id"]: c["keys"] for c in cases}
    for r in results:
        rid = r.get("id")
        for key, want in (("keys", sent[rid]), ("mode", mode), ("profile", profile)):
            if r.get(key) != want:
                raise BenchError(f"{where}: case {rid} {key} {r.get(key)!r}, expected {want!r}")
        if not isinstance(r.get("commit"), str):
            raise BenchError(f"{where}: case {rid} has no commit")
        elapsed = r.get("elapsedMs")
        if (not isinstance(elapsed, (int, float)) or isinstance(elapsed, bool) or not math.isfinite(elapsed)
                or elapsed < 0):
            raise BenchError(f"{where}: case {rid} elapsedMs {elapsed!r} is not a finite non-negative number")


# ---------------------------------------------------------------- scoring

def percentile(values: list[float], q: float) -> float | None:
    if not values:
        return None
    s = sorted(values)
    k = (len(s) - 1) * q
    lo = int(k)
    hi = min(lo + 1, len(s) - 1)
    return s[lo] + (s[hi] - s[lo]) * (k - lo)


def rate(num: int, den: int) -> float | None:
    return num / den if den else None


def score_track(cases: list[dict], run: dict, domain: str, mode: str) -> dict:
    by_id = {r["id"]: r for r in run["results"]}
    dims: dict[str, dict] = {}
    wrong_ids, diagnostic = [], {}
    correct = gated = top4 = 0
    for c in cases:
        r = by_id[c["id"]]
        ok = r["commit"] == c["expect"]
        if c["kind"] == "diagnostic":
            diagnostic[c["id"]] = {"commit": r["commit"], "expect": c["expect"], "match": ok}
            continue
        d = dims.setdefault(str(c["dimension"]), {"n": 0, "correct": 0, "n_positive": 0, "correct_positive": 0,
                                                  "n_negative": 0, "wrong_negative": 0, "wrong_ids": []})
        d["n"] += 1
        gated += 1
        hit4 = c["expect"] in [x.get("text") for x in (r.get("downCandidates") or [])[:4]]
        top4 += hit4  # the `↓` list only; a right commit outside it is not a top-4 hit
        if c["kind"] == "positive":
            d["n_positive"] += 1
            d["correct_positive"] += ok
        else:
            d["n_negative"] += 1
            d["wrong_negative"] += not ok
        if ok:
            d["correct"] += 1
            correct += 1
        else:
            d["wrong_ids"].append(c["id"])
            wrong_ids.append(c["id"])
    for d in dims.values():
        d["score"] = rate(d["correct"], d["n"])
        d["accuracy"] = rate(d["correct_positive"], d["n_positive"])
        d["fcr"] = rate(d["wrong_negative"], d["n_negative"])
    neg = [c for c in cases if c["kind"] == "negative_fcr"]
    neg_wrong = [c["id"] for c in neg if c["id"] in set(wrong_ids)]
    elapsed = [r["elapsedMs"] for r in run["results"]]  # validated finite and non-negative in check_track
    summary = run["summary"]
    return {
        "domain": domain,
        "profile": run["profile"],
        "mode": mode,
        "beam_commit": 4 if mode == "pause" else 1,
        "n_gated": gated,
        "correct": correct,
        "commit_rate": rate(correct, gated),
        "top4_rate": rate(top4, gated),
        "n_negative": len(neg),
        "wrong_negative": len(neg_wrong),
        "fcr": rate(len(neg_wrong), len(neg)),
        "wrong_ids": wrong_ids,
        "dimensions": dict(sorted(dims.items(), key=lambda kv: int(kv[0]))),
        "diagnostic": diagnostic,
        "latency": {
            "cold_load_ms": summary.get("loadMs"),
            "sim_run_ms": summary.get("runMs"),
            "case_ms_p50": percentile(elapsed, 0.50),
            "case_ms_p95": percentile(elapsed, 0.95),
            "wall_ms": run["wall_ms"],
        },
    }


def compare(track: dict, base: dict, cases: list[dict], baseline: dict) -> dict:
    """Case-by-case diff against the same track of the baseline. Fixes never offset new failures."""
    if base["n_gated"] != track["n_gated"]:
        raise BenchError(f"baseline track {base['domain']}/{base['mode']} lacks cases")
    kind = {c["id"]: c["kind"] for c in cases}
    w, bw = set(track["wrong_ids"]), set(base["wrong_ids"])
    new_wrong, fixed = sorted(w - bw), sorted(bw - w)
    dims = {}
    for key, d in track["dimensions"].items():
        bd = base["dimensions"].get(key)
        if bd is None or bd["n"] != d["n"]:
            raise BenchError(f"baseline track {base['domain']}/{base['mode']} lacks dimension {key} cases")
        dw, bdw = set(d["wrong_ids"]), set(bd["wrong_ids"])
        dims[key] = {"delta_pp": round((d["score"] - bd["score"]) * 100, 6),
                     "new_wrong_ids": sorted(dw - bdw), "fixed_ids": sorted(bdw - dw)}
    new_wrong_negative = [i for i in new_wrong if kind[i] == "negative_fcr"]
    gate = "fail" if new_wrong_negative else ("review" if new_wrong else "pass")
    return {
        "baseline": baseline["name"],
        "baseline_sha256": baseline["sha256"],
        "delta_pp": round((track["commit_rate"] - base["commit_rate"]) * 100, 6),
        "baseline_wrong_ids": base["wrong_ids"],
        "new_wrong_ids": new_wrong,
        "new_wrong_negative_ids": new_wrong_negative,
        "fixed_ids": fixed,
        "dimensions": dims,
        "proposed_gate": gate,
    }


# ---------------------------------------------------------------- report

def git_head() -> str | None:
    try:
        return subprocess.run(["git", "-C", str(ROOT), "rev-parse", "HEAD"], capture_output=True, text=True,
                              check=True).stdout.strip()
    except (OSError, subprocess.CalledProcessError):
        return None


def git_dirty() -> bool | None:
    """True when the working tree differs from `runtime_git`, so the run is not reproducible from that commit."""
    try:
        return bool(subprocess.run(["git", "-C", str(ROOT), "status", "--porcelain"], capture_output=True, text=True,
                                   check=True).stdout.strip())
    except (OSError, subprocess.CalledProcessError):
        return None


def build_report(snapshots: list[dict], skipped: list[dict], cases: list[dict], *, baseline_name: str,
                 run_fn, modes=MODES, meta: dict | None = None) -> dict:
    """Runs every track and returns the schema-1 report. `run_fn(snapshot, cases, domain, mode)` -> sim run."""
    baseline = find_snapshot(snapshots, baseline_name)
    if baseline is None:
        raise BenchError(f"baseline {baseline_name} not found among the Core ML snapshots")
    order = [baseline] + [s for s in snapshots if s is not baseline]
    for s in order:
        s["tracks"] = {}
        for domain in DOMAINS:
            if domain not in s["capabilities"]["domains"]:
                s["tracks"][domain] = "N/A"
                continue
            applicable = [c for c in cases if domain in c["domains"]]
            s["tracks"][domain] = {}
            for mode in modes:
                run = run_fn(s, applicable, domain, mode)
                s["tracks"][domain][mode] = score_track(applicable, run, domain, mode)
    for s in snapshots:
        s["is_baseline"] = s is baseline
        for domain, by_mode in s["tracks"].items():
            if by_mode == "N/A":
                continue
            for mode, track in by_mode.items():
                base_domain = baseline["tracks"].get(domain)
                if s is baseline:
                    track["comparison"] = None
                elif base_domain == "N/A" or base_domain is None:
                    track["comparison"] = {"baseline": baseline["name"], "proposed_gate": "n/a",
                                           "note": f"baseline has no {domain} track"}
                else:
                    applicable = [c for c in cases if domain in c["domains"]]
                    track["comparison"] = compare(track, base_domain[mode], applicable, baseline)
    return {
        "schema": SCHEMA,
        **(meta or {}),
        "baseline": baseline["name"],
        "modes": list(modes),
        "profile_for_domain": PROFILE_FOR_DOMAIN,
        "dimension_names": {str(k): v for k, v in DIMENSIONS.items()},
        "n_cases": len(cases),
        "case_kinds": {k: sum(c["kind"] == k for c in cases) for k in KINDS},
        "snapshots": snapshots,
        "skipped": skipped,
        "errors": [],
    }


def pct(x: float | None, digits: int = 1) -> str:
    return "—" if x is None else f"{x * 100:.{digits}f}%"


def ms(x: float | None) -> str:
    return "—" if x is None else f"{x:.0f}"


def _track(s: dict, domain: str, mode: str):
    t = s.get("tracks", {}).get(domain)
    if t == "N/A" or t is None:
        return None
    return t.get(mode)


def render_md(report: dict) -> str:
    snaps = report["snapshots"]
    modes = report["modes"]
    L = [f"# Key2Text 快照行為指紋 {report.get('date', '')}", ""]
    L.append(f"- 題庫：`{report.get('cases_file', '')}`，{report['n_cases']} 題（{', '.join(f'{k} {v}' for k, v in report['case_kinds'].items())}），"
             f"SHA-256 `{(report.get('cases_sha256') or '')[:12]}`")
    L.append(f"- 基準：`{report['baseline']}`；runtime `{(report.get('runtime_git') or '')[:12]}`"
             f"{'（工作樹有未提交變更）' if report.get('runtime_dirty') else ''}；"
             f"compute `{report.get('compute_units', '')}`；空白隔離個人詞庫")
    L.append("- domain `none` 用 profile `mac`；`mac`／`ios` 用同名 profile。無雙域能力的快照，mac／ios 欄記 N/A。")
    L.append("- `top4_rate` 只看探測點 ↓ 列表前四名是否含期望文字，與送出率互相獨立；fast-enter 軌的列表是模型回答前的規則引擎候選，不是 B4 前四名。")
    L.append("- `pause` 送出 Beam=4 結果；`fast-enter` 送出 Greedy（B1）結果，兩者分開計分。送出率＝送出與期望逐字相同的計分題數／計分題數（diagnostic 不計）。")
    L.append("")
    L.append("## 快照盤點")
    L.append("")
    L.append("|快照|SHA-256|別名目錄|domains|soft_key_input|batch_b4|")
    L.append("|---|---|---|---|---|---|")
    for s in snaps:
        c = s["capabilities"]
        name = s["name"] + ("（基準）" if s.get("is_baseline") else "")
        L.append(f"|{name}|`{s['sha256'][:12]}`|{', '.join(s['aliases']) or '—'}|{'/'.join(c['domains'])}|"
                 f"{'是' if c['soft_key_input'] else '否'}|{'有' if c['batch_b4'] else '無'}|")
    if report["skipped"]:
        L.append("")
        L.append("略過：" + "；".join(f"`{x['name']}`（{x['reason']}）" for x in report["skipped"]))
    L.append("")
    L.append("## 送出率總覽（pause＝B4，fast-enter＝B1）")
    L.append("")
    cols = [(d, m) for d in DOMAINS for m in modes]
    L.append("|快照|" + "|".join(f"{d} {m}" for d, m in cols) + "|")
    L.append("|---|" + "---:|" * len(cols))
    for s in snaps:
        cells = []
        for d, m in cols:
            t = _track(s, d, m)
            cells.append("N/A" if t is None else pct(t["commit_rate"]))
        L.append(f"|{s['name']}|" + "|".join(cells) + "|")
    L.append("")
    L.append("## 誤改率 FCR（所有 negative_fcr 題，越低越好）")
    L.append("")
    L.append("|快照|" + "|".join(f"{d} {m}" for d, m in cols) + "|")
    L.append("|---|" + "---:|" * len(cols))
    for s in snaps:
        cells = []
        for d, m in cols:
            t = _track(s, d, m)
            cells.append("N/A" if t is None else f"{pct(t['fcr'])}（{t['wrong_negative']}/{t['n_negative']}）")
        L.append(f"|{s['name']}|" + "|".join(cells) + "|")
    for d in DOMAINS:
        for m in modes:
            rows = [(s, _track(s, d, m)) for s in snaps]
            rows = [(s, t) for s, t in rows if t is not None]
            if not rows:
                continue
            L.append("")
            L.append(f"## 十維得分：{d} / {m}")
            L.append("")
            L.append("每格為該維度計分題的逐字相符率；括號為相對基準同軌的百分點差。")
            L.append("")
            L.append("|快照|" + "|".join(f"{k} {v}" for k, v in report["dimension_names"].items()) + "|閘門|")
            L.append("|---|" + "---:|" * len(report["dimension_names"]) + "---|")
            for s, t in rows:
                cmp_ = t.get("comparison") or {}
                cells = []
                for k in report["dimension_names"]:
                    dim = t["dimensions"].get(k)
                    if dim is None:
                        cells.append("—")
                        continue
                    delta = (cmp_.get("dimensions") or {}).get(k, {}).get("delta_pp")
                    cells.append(pct(dim["score"], 0) + ("" if delta is None else f"（{delta:+.1f}）"))
                gate = "基準" if s.get("is_baseline") else cmp_.get("proposed_gate", "—")
                L.append(f"|{s['name']}|" + "|".join(cells) + f"|{gate}|")
    L.append("")
    L.append("## 相對基準的逐案差異")
    L.append("")
    L.append("新錯與修好分開列，不互相抵銷。`fail`＝有固定負例新錯；`review`＝只有正例新錯。")
    L.append("")
    L.append("|快照|軌|delta_pp|閘門|new_wrong_ids|fixed_ids|")
    L.append("|---|---|---:|---|---|---|")
    for s in snaps:
        if s.get("is_baseline"):
            continue
        for d, m in cols:
            t = _track(s, d, m)
            if t is None:
                continue
            c = t.get("comparison") or {}
            if c.get("proposed_gate") == "n/a":
                L.append(f"|{s['name']}|{d}/{m}|—|n/a|—|—|")
                continue
            L.append(f"|{s['name']}|{d}/{m}|{c['delta_pp']:+.1f}|{c['proposed_gate']}|"
                     f"{', '.join(c['new_wrong_ids']) or '—'}|{', '.join(c['fixed_ids']) or '—'}|")
    L.append("")
    L.append("## 耗時（毫秒）")
    L.append("")
    L.append("冷啟動＝`taipo sim` 載入模型；每題耗時含探測與主流程兩個 session，不等於單次推論延遲。各快照循序執行。")
    L.append("")
    L.append("|快照|軌|冷啟動|每題 p50|每題 p95|整批|")
    L.append("|---|---|---:|---:|---:|---:|")
    for s in snaps:
        for d, m in cols:
            t = _track(s, d, m)
            if t is None:
                continue
            lat = t["latency"]
            L.append(f"|{s['name']}|{d}/{m}|{ms(lat['cold_load_ms'])}|{ms(lat['case_ms_p50'])}|{ms(lat['case_ms_p95'])}|{ms(lat['sim_run_ms'])}|")
    if report.get("errors"):
        L.append("")
        L.append("## 錯誤（fail closed）")
        L.append("")
        L.extend(f"- {e}" for e in report["errors"])
    L.append("")
    return "\n".join(L)


# ---------------------------------------------------------------- CLI

def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    p.add_argument("--models-dir", default=os.path.expanduser("~/Library/Application Support/Taipo/models"))
    p.add_argument("--cases", default=str(ROOT / "benchmarks/k2t-behavior-profile/cases.json"))
    p.add_argument("--taipo-bin", default=str(ROOT / ".build/release/taipo"))
    p.add_argument("--baseline", default="key2text-v4.2")
    p.add_argument("--models", default="", help="comma-separated folder names (aliases match); the baseline always runs")
    p.add_argument("--modes", default=",".join(MODES))
    p.add_argument("--compute-units", default="cpuOnly")
    p.add_argument("--timeout", type=float, default=900, help="seconds per taipo sim batch")
    p.add_argument("--json-out")
    p.add_argument("--md-out")
    p.add_argument("--date", default=_dt.date.today().isoformat())
    a = p.parse_args(argv)

    report: dict = {"schema": SCHEMA, "date": a.date, "errors": []}

    def write(rep: dict) -> None:
        if a.json_out:
            Path(a.json_out).write_text(json.dumps(rep, ensure_ascii=False, indent=1) + "\n", encoding="utf-8")
        if a.md_out and "snapshots" in rep:
            Path(a.md_out).write_text(render_md(rep), encoding="utf-8")

    try:
        modes = tuple(m for m in a.modes.split(",") if m)
        if not modes or any(m not in MODES for m in modes):
            raise BenchError(f"--modes expects a subset of {MODES}")
        taipo = Path(a.taipo_bin)
        if not (taipo.is_file() and os.access(taipo, os.X_OK)):
            raise BenchError(f"taipo binary not executable: {taipo} (run swift build -c release --product taipo)")
        cases_path = Path(a.cases)
        cases = load_cases(cases_path)
        snapshots, skipped = discover(Path(os.path.expanduser(a.models_dir)))
        if a.models:
            wanted = [w.strip() for w in a.models.split(",") if w.strip()]
            missing = [w for w in wanted if find_snapshot(snapshots, w) is None]
            if missing:
                raise BenchError(f"--models not found: {', '.join(missing)}")
            keep = {find_snapshot(snapshots, w)["sha256"] for w in wanted + [a.baseline] if find_snapshot(snapshots, w)}
            snapshots = [s for s in snapshots if s["sha256"] in keep]
        meta = {
            "date": a.date,
            "runtime_git": git_head(),
            "runtime_dirty": git_dirty(),
            "taipo_bin": str(taipo),
            "models_dir": a.models_dir,
            "cases_file": os.path.relpath(cases_path, ROOT) if cases_path.is_relative_to(ROOT) else str(cases_path),
            "cases_sha256": hashlib.sha256(cases_path.read_bytes()).hexdigest(),
            "compute_units": a.compute_units,
        }
        with tempfile.TemporaryDirectory(prefix="k2t-bench-") as tmp:
            def run_fn(s, cs, domain, mode):
                print(f"[k2t-bench] {s['name']} {domain}/{mode} ({len(cs)} cases)", file=sys.stderr, flush=True)
                return run_sim(taipo, s["path"], cs, domain, mode, compute_units=a.compute_units,
                               timeout=a.timeout, workdir=Path(tmp))
            report = build_report(snapshots, skipped, cases, baseline_name=a.baseline, run_fn=run_fn,
                                  modes=modes, meta=meta)
    except BenchError as e:
        report.setdefault("errors", []).append(str(e))
        write(report)
        print(f"k2t-snapshot-bench: {e}; fail closed", file=sys.stderr)
        return 2
    write(report)
    if not (a.json_out or a.md_out):
        print(render_md(report))
    return 0


if __name__ == "__main__":
    sys.exit(main())
