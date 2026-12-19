#!/usr/bin/env python3
"""Spec 053 MF15: validate flight-recorder reports against IOSKeyboardLifecycle.tla.

    python3 -I docs/formal/validate_trace.py REPORT.txt [--fixes '{}'] [--negative-control]

REPORT.txt holds one or more "Copy diagnostic report" texts (the host app's Developer Mode
memory flight recorder, Spec 053). Each report's "last 30 rows" block is one window; a window
whose first row repeats the previous window's last row is joined to it.

Python only parses rows and checks the counters (`totalVCInits` grows by one exactly at
`vcInit`, `liveVC` moves only at `vcInit`/`vcDeinit`, decodes never go back, and every 5th
decode has its `decode` row). Inside a block only the column header and blank lines may
precede the first row, and only a blank line ends the rows: any other non-row line (a broken
timestamp, also on the first row, or `ml 2`) is an error, not a shorter window, and so is a
report with no rows. TLC checks the
transitions: IOSKeyboardLifecycleTrace.tla must explain every window from some reachable
state, using only actions the recorder does not write between rows. On a rejected window the
script finds the first row no behavior can explain.

--negative-control corrupts rows on purpose and requires each corruption to be rejected at
the corrupted row, so "0 unmodeled transitions" is not vacuous.

Needs Java 11+ and tla2tools.jar (TLA2TOOLS, default ~/.cache/taipo-tla/tla2tools.jar).
"""
from __future__ import annotations

import argparse
import copy
import hashlib
import os
import re
import shutil
import subprocess
import sys
import tempfile
from dataclasses import dataclass
from pathlib import Path

HERE = Path(__file__).resolve().parent
JAR_SHA256 = "23fd7a13617b05a86f2ed3de0d86776968fa1f4096bbff2f5db98190728d091d"
ROW = re.compile(
    r"^(?P<time>\d\d:\d\d:\d\d)\s+(?P<pid>\d+)\s+(?P<e>\w+)\s+"
    r"(?P<phys>[\d.]+)\s+(?P<peak>[\d.]+)\s+(?P<int>[\d.]+)\s+(?P<ext>[\d.]+)\s+(?P<cmp>[\d.]+)\s+"
    r"(?P<vc>\d+)/(?P<tot>\d+)\s+(?P<mdl>\d+)\s+(?P<dec>\d+)\s+(?P<ml>[01])\s+(?P<b>\d+)\s*$"
)
# IOSMemoryFlightRecorder.columns, the header line under each "--- last N rows" marker.
HEADER = "time pid event phys peak int ext cmp vc/tot mdl dec ml b".split()
DECODE_STRIDE = 5  # IOSMemoryFlightRecorder.decodeStride
EVENTS = {"vcInit", "vcDeinit", "appear", "disappear", "modelLoad", "modelUnload",
          "memWarn", "decode", "segEdit", "shown"}


@dataclass
class Row:
    line: int
    time: str
    pid: int
    e: str
    vc: int
    tot: int
    mdl: int
    dec: int
    ml: bool
    phys: float
    int_: float
    ext: float
    cmp: float

    def key(self) -> tuple:
        return (self.time, self.pid, self.e, self.vc, self.tot, self.mdl, self.dec, self.ml)

    def label(self) -> str:
        return (f"line {self.line}: {self.time} {self.e} vc {self.vc}/{self.tot} "
                f"mdl {self.mdl} dec {self.dec} ml {int(self.ml)}")


class ReportError(Exception):
    pass


def parse(text: str) -> list[list[Row]]:
    """Each 'last 30 rows' block is a window; overlapping windows are joined."""
    blocks: list[list[Row]] = []
    current: list[Row] | None = None
    for n, raw in enumerate(text.splitlines(), start=1):
        if raw.startswith("--- last"):
            current = []
            blocks.append(current)
            continue
        line = raw.strip()
        m = ROW.match(line)
        if not m and current is not None:
            # Before the first row only blank lines and the column header may appear; after
            # it only a blank line ends the block. Any other non-row line is an error (e.g.
            # `ml 2`, a broken timestamp on the first row), not a skipped line or an end.
            if not current and (not line or line.split() == HEADER):
                continue
            if current and not line:
                current = None  # a block ends at the first blank line after rows
                continue
            raise ReportError(f"line {n}: malformed row {line!r}")
        if m and current is not None:
            if m["e"] not in EVENTS:
                raise ReportError(f"line {n}: unknown event {m['e']!r}")
            current.append(Row(n, m["time"], int(m["pid"]), m["e"], int(m["vc"]), int(m["tot"]),
                               int(m["mdl"]), int(m["dec"]), m["ml"] == "1", float(m["phys"]),
                               float(m["int"]), float(m["ext"]), float(m["cmp"])))
    windows: list[list[Row]] = []
    for block in (b for b in blocks if b):
        if windows and windows[-1][-1].key() == block[0].key():
            windows[-1].extend(block[1:])
        else:
            windows.append(list(block))
    if not windows:
        raise ReportError("no flight-recorder rows (expected '--- last N rows' blocks)")
    return windows


def counter_errors(window: list[Row]) -> list[str]:
    errors = []
    for prev, row in zip(window, window[1:]):
        if row.pid != prev.pid:
            errors.append(f"{row.label()}: pid changed (a new process; split the window)")
        d_tot = row.tot - prev.tot
        d_vc = row.vc - prev.vc
        want_tot = 1 if row.e == "vcInit" else 0
        want_vc = {"vcInit": 1, "vcDeinit": -1}.get(row.e, 0)
        if d_tot != want_tot:
            errors.append(f"{row.label()}: totalVCInits moved by {d_tot}, expected {want_tot} "
                          "(an unrecorded vcInit)")
        if d_vc != want_vc:
            errors.append(f"{row.label()}: liveVC moved by {d_vc}, expected {want_vc}")
        if row.dec < prev.dec:
            errors.append(f"{row.label()}: totalDecodes went back")
        own = {row.dec} if row.e == "decode" else set()
        missing = [n for n in range(prev.dec + 1, row.dec + 1)
                   if n % DECODE_STRIDE == 0 and n not in own]
        if missing:
            errors.append(f"{row.label()}: decode sample(s) {missing} missing since "
                          f"line {prev.line} (every {DECODE_STRIDE}th decode is recorded)")
    return errors


def tla_record(row: Row, dec0: int) -> str:
    return (f'[e |-> "{row.e}", vc |-> {row.vc}, mdl |-> {row.mdl}, '
            f'ml |-> {"TRUE" if row.ml else "FALSE"}, dec |-> {row.dec - dec0}]')


class TLC:
    def __init__(self, java: str, jar: Path, fixes: str):
        self.java, self.jar, self.fixes = java, jar, fixes

    def accepts(self, rows: list[Row]) -> tuple[bool, str]:
        work = Path(tempfile.mkdtemp(prefix="taipo-trace."))
        try:
            for name in ("IOSKeyboardLifecycle.tla", "IOSKeyboardLifecycleTrace.tla"):
                shutil.copy(HERE / name, work / name)
            dec0 = rows[0].dec
            body = ",\n    ".join(tla_record(r, dec0) for r in rows)
            (work / "TraceData.tla").write_text(
                "---- MODULE TraceData ----\nEXTENDS Sequences\n"
                f"TraceLog == <<\n    {body}\n>>\n====\n", encoding="utf-8")
            (work / "Trace.cfg").write_text(
                "CONSTANTS\n    VC = {v1, v2, v3}\n    NIL = NIL\n    MaxSlots = 2\n"
                f"    Fixes = {self.fixes}\nINIT TraceInit\nNEXT TraceNext\n"
                "INVARIANT TraceNotDone\nCHECK_DEADLOCK FALSE\n", encoding="utf-8")
            out = subprocess.run(
                [self.java, "-XX:+UseParallelGC", "-Xmx1g", "-cp", str(self.jar), "tlc2.TLC",
                 "-workers", "auto", "-metadir", str(work / "meta"), "-config", "Trace.cfg",
                 "IOSKeyboardLifecycleTrace.tla"],
                cwd=work, capture_output=True, text=True, check=False).stdout
            if "Invariant TraceNotDone is violated" in out:
                return True, out
            if "No error has been found" in out:
                return False, out
            raise SystemExit("TLC failed:\n" + out[-3000:])
        finally:
            shutil.rmtree(work, ignore_errors=True)

    def first_unexplained(self, rows: list[Row]) -> int:
        """Index of the first row that no prefix-explaining behavior can extend."""
        lo, hi = 1, len(rows)  # rows[:lo] accepted (one row always is), rows[:hi] rejected
        while hi - lo > 1:
            mid = (lo + hi) // 2
            if self.accepts(rows[:mid])[0]:
                lo = mid
            else:
                hi = mid
        return hi - 1


def validate(windows: list[list[Row]], tlc: TLC, quiet: bool = False) -> list[str]:
    problems = []
    for w, rows in enumerate(windows, start=1):
        errs = counter_errors(rows)
        if errs:
            problems += [f"window {w}: {e}" for e in errs]
            continue
        ok, out = tlc.accepts(rows)
        if ok:
            depth = re.search(r"(\d+) states generated, (\d+) distinct states found", out)
            steps = len(re.findall(r"^State \d+:", out, re.M))
            if not quiet:
                print(f"  window {w}: {len(rows)} rows {rows[0].time}–{rows[-1].time} "
                      f"(tot {rows[0].tot}→{rows[-1].tot}, dec {rows[0].dec}→{rows[-1].dec}): "
                      f"ACCEPTED, witness {steps} states"
                      + (f", {depth[1]} generated / {depth[2]} distinct" if depth else ""))
        else:
            bad = rows[tlc.first_unexplained(rows)]
            problems.append(f"window {w}: no model behavior explains {bad.label()}")
    return problems


def negative_controls(text: str, windows: list[list[Row]], tlc: TLC) -> bool:
    """Each corruption must be rejected, at the corrupted row."""
    def find(pred):
        for w, rows in enumerate(windows):
            for i, r in enumerate(rows):
                if i > 0 and pred(r):
                    return w, i
        raise SystemExit("negative control: no row to corrupt")

    cases = []
    w, i = find(lambda r: r.e == "decode" and r.ml)
    cases.append(("decode with CoreML not loaded", w, i, lambda r: setattr(r, "ml", False)))
    w, i = find(lambda r: r.e == "disappear")
    cases.append(("disappear with 3 KeyboardModels", w, i, lambda r: setattr(r, "mdl", 3)))
    w, i = find(lambda r: r.e == "modelUnload")
    cases.append(("modelUnload with no change (ml stays 1)", w, i, lambda r: setattr(r, "ml", True)))
    w, i = find(lambda r: r.e == "vcInit")
    cases.append(("vcInit row dropped (unrecorded controller)", w, i, None))
    w, i = find(lambda r: r.e == "decode" and r.dec % DECODE_STRIDE == 0)
    cases.append(("5th-decode sample row dropped", w, i, None))
    ok = True
    # Text-level corruption: `ml 2` is not a row, and must not silently end the window.
    w, i = find(lambda r: True)
    target = windows[w][i]
    lines = text.splitlines()
    fields = lines[target.line - 1].rsplit(None, 2)
    lines[target.line - 1] = f"{fields[0]}  2 {fields[2]}"
    try:
        parse("\n".join(lines))
        caught, why = False, "parsed"
    except ReportError as err:
        caught, why = f"line {target.line}:" in str(err), str(err)
    print(f"  negative control 'ml 2 on a row' at {target.label()}: "
          f"{'REJECTED' if caught else 'NOT REJECTED'} — {why}")
    ok &= caught
    # Text-level corruption on a window's FIRST row: a broken timestamp must not let the
    # parser skip the row and start the window one row later.
    target = windows[-1][0]
    lines = text.splitlines()
    lines[target.line - 1] = lines[target.line - 1].replace(target.time, "BROKEN", 1)
    try:
        parse("\n".join(lines))
        caught, why = False, "parsed"
    except ReportError as err:
        caught, why = f"line {target.line}:" in str(err), str(err)
    print(f"  negative control 'broken timestamp on a window's first row' at {target.label()}: "
          f"{'REJECTED' if caught else 'NOT REJECTED'} — {why}")
    ok &= caught
    for name, w, i, corrupt in cases:
        mutated = copy.deepcopy(windows)
        target = mutated[w][i]
        if corrupt is None:
            del mutated[w][i]
        else:
            corrupt(target)
        problems = validate(mutated, tlc, quiet=True)
        caught = any(target.label() in p or f"line {target.line}:" in p or
                     (corrupt is None and target.e == "vcInit" and "totalVCInits" in p) or
                     (corrupt is None and f"[{target.dec}] missing since" in p)
                     for p in problems)
        print(f"  negative control '{name}' at {target.label()}: "
              f"{'REJECTED' if caught else 'NOT REJECTED'}"
              + (f" — {problems[0]}" if problems else ""))
        ok &= caught
    return ok


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("report", type=Path)
    ap.add_argument("--fixes", default="{}",
                    help='TLA+ set of MF15 fixes in the build that wrote the report; {} = origin/main')
    ap.add_argument("--negative-control", action="store_true")
    ap.add_argument("--java", default=os.environ.get("JAVA", "java"))
    ap.add_argument("--jar", type=Path,
                    default=Path(os.environ.get("TLA2TOOLS", Path.home() / ".cache/taipo-tla/tla2tools.jar")))
    args = ap.parse_args()
    if hashlib.sha256(args.jar.read_bytes()).hexdigest() != JAR_SHA256:
        raise SystemExit(f"{args.jar}: SHA-256 mismatch (expected tla2tools v1.8.0)")
    text = args.report.read_text(encoding="utf-8")
    try:
        windows = parse(text)
    except ReportError as err:
        print(f"{args.report.name}: REJECTED: {err}")
        return 1
    total = sum(len(w) for w in windows)
    print(f"{args.report.name}: {len(windows)} window(s), {total} rows, model Fixes = {args.fixes}")
    tlc = TLC(args.java, args.jar, args.fixes)
    problems = validate(windows, tlc)
    for p in problems:
        print("  UNMODELED: " + p)
    print(f"unmodeled transitions: {len(problems)}")
    status = 1 if problems else 0
    if args.negative_control:
        status |= 0 if negative_controls(text, windows, tlc) else 2
    return status


if __name__ == "__main__":
    sys.exit(main())
