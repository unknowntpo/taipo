#!/usr/bin/env python3
"""Spec 019 G36–G40, G42: checks for the public cross-device CI matrix (.github/workflows/ci.yml).

Usage:
  ci_matrix.py has-linux [--root DIR]                    prints has_linux=true|false (G36)
  ci_matrix.py pack --out DIR --name NAME PATH...        NAME.tar of the listed files and folders + SHA256SUMS (G37)
  ci_matrix.py sums --out DIR --from SRC NAME=GLOB...    SRC holds exactly one file per GLOB; each is copied to
                                                         DIR/NAME + SHA256SUMS (G37)
  ci_matrix.py verify DIR [--expect NAME]...             SHA256SUMS lists exactly the files of DIR (and exactly
                                                         the --expect names), hashes match
  ci_matrix.py unpack TAR DEST                           extracts only regular files and folders inside DEST
  ci_matrix.py macos-compat --min 14.0 FILE...           vtool minos <= --min, otool -L only system or @-paths (G38)
  ci_matrix.py elf --max-glibc 2.35 --machine M [--package-file PKG:NAME]... FILE...
                                                         ELF header of M, readelf -V needs <= the limits, ldd -r
                                                         clean (G39); PKG:NAME is the one file NAME of dpkg -L PKG
  ci_matrix.py simd --mode auto|no-vnni|scalar -- CMD... runs CMD (cargo test) with exactly that mode's SIMD
                                                         variables; the kernel tests must run and the expected
                                                         kernel branch must be hit (branch_hits:) (G40)
  ci_matrix.py doctor JSON                               taipo-setup doctor --json of a fresh, model-less install (G39)
  ci_matrix.py ios-simulator DEVICES_JSON [--min-ios 18.0]
                                                         prints DEVICE_TYPE RUNTIME of one available iPhone
                                                         simulator from simctl list devices available -j (G42)
  ci_matrix.py ios-results SUMMARY_JSON TESTS_JSON --xcodebuild-exit N
                                                         xcresulttool summary and tests of the model-less run:
                                                         passed > 0, 0 failed, only model tests skipped (G42)

Artifacts carry only what is listed: no symlinks, no model weights or other private assets (by name), and a
SHA-256 list that must match the folder exactly. Every check prints one line per problem and exits 1. A tool
(readelf, ldd, vtool, otool, dpkg) that exits non-zero, or prints nothing where output is required, is a problem.
Standard library only; Python 3.9+ (macOS runners and the Debian/Ubuntu containers).
"""
import argparse
import fnmatch
import hashlib
import json
import os
import platform
import re
import shutil
import subprocess
import sys
import tarfile

SUMS = "SHA256SUMS"
# Never in an artifact: model weights, compiled models, packs, tokenizers, keys (Spec 019 G31 names).
FORBIDDEN_EXT = {"safetensors", "gguf", "mlmodelc", "mlpackage", "mlmodel", "tpk", "tpk1", "onnx", "npz", "npy",
                 "pt", "pth", "ckpt", "bin", "p8", "p12", "pem", "key"}
FORBIDDEN_NAME = re.compile(r"(?i)(.*tokenizer.*\.json|.*model_config.*\.json|coreml_config\.json|user\.json|\.env)")
MAX_ARTIFACT_BYTES = 256 << 20
SYSTEM_DYLIB = ("/usr/lib/", "/System/Library/")
RELATIVE_DYLIB = ("@rpath/", "@executable_path/", "@loader_path/")
KERNEL_TESTS = ("matmul_i8_matches_reference", "simd_matches_scalar")
BRANCHES = ("scalar", "avx2", "vnni")
# The kernel tests print `branch_hits: scalar=N avx2=N vnni=N` (one line per test; the lines are summed).
BRANCH_HITS = re.compile(r"branch_hits: scalar=(\d+) avx2=(\d+) vnni=(\d+)")
# ELF `Machine:` of readelf -h for --machine.
ELF_MACHINE = {"x86_64": "Advanced Micro Devices X86-64", "aarch64": "AArch64"}
# Highest symbol versions the oldest target provides: Ubuntu 22.04 (glibc 2.35; libstdc++ GLIBCXX_3.4.30 and
# CXXABI_1.3.13, measured in the pinned ubuntu:22.04 and debian:12 images).
MAX_GLIBCXX = "3.4.30"
MAX_CXXABI = "1.3.13"
FILE_NAME = r"[A-Za-z0-9][A-Za-z0-9._+~-]*"
DOCTOR_IDS = ["framework", "engine", "model", "input_source", "voice"]
DOCTOR_KEYS = {"id", "title", "ok", "state", "fix"}


class CheckError(Exception):
    pass


def version(text):
    return tuple(int(p) for p in text.split("."))


# ---------------------------------------------------------------------------------------------------------
# G36: Linux jobs run only once linux/ is on main.

def has_linux(root):
    """True when linux/rust/Cargo.toml is a regular file and no part of that path is a symlink."""
    path = root
    for part in ("linux", "rust", "Cargo.toml"):
        path = os.path.join(path, part)
        if os.path.islink(path):
            return False
    return os.path.isfile(path)


# ---------------------------------------------------------------------------------------------------------
# G37: allow-listed artifacts.

def forbidden(rel):
    """True when a path in an artifact names a private asset."""
    for part in rel.split("/"):
        if "." in part and part.rsplit(".", 1)[1].lower() in FORBIDDEN_EXT:
            return True
        if FORBIDDEN_NAME.fullmatch(part):
            return True
    return False


def _entries(path):
    """(archive name, absolute path) of a file or of every file and folder under a folder, sorted."""
    base = os.path.basename(os.path.normpath(path))
    if os.path.islink(path):
        raise CheckError(f"{base}: symlink")
    if os.path.isfile(path):
        return [(base, path)]
    if not os.path.isdir(path):
        raise CheckError(f"{base}: not a file or folder")
    out = [(base, path)]
    for dirpath, dirnames, filenames in os.walk(path):
        dirnames.sort()
        for name in sorted(dirnames) + sorted(filenames):
            full = os.path.join(dirpath, name)
            rel = base + "/" + os.path.relpath(full, path).replace(os.sep, "/")
            if os.path.islink(full):
                raise CheckError(f"{rel}: symlink")
            if not (os.path.isfile(full) or os.path.isdir(full)):
                raise CheckError(f"{rel}: not a file or folder")
            out.append((rel, full))
    return out


def write_sums(out_dir, names):
    lines = []
    for name in sorted(names):
        with open(os.path.join(out_dir, name), "rb") as f:
            lines.append(f"{hashlib.sha256(f.read()).hexdigest()}  {name}\n")
    with open(os.path.join(out_dir, SUMS), "w", encoding="utf-8") as f:
        f.writelines(lines)


def pack(out_dir, name, paths):
    """NAME.tar (modes kept, owner and time fixed) of the listed paths, plus SHA256SUMS. Returns member names."""
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", name):
        raise CheckError("bad artifact name")
    entries = [e for p in paths for e in _entries(p)]
    names = [rel for rel, _ in entries]
    if len(set(names)) != len(names):
        raise CheckError("duplicate artifact member")
    bad = [rel for rel in names if forbidden(rel)]
    if bad:
        raise CheckError(f"private asset in artifact: {bad[0]}")
    total = sum(os.path.getsize(full) for _, full in entries if os.path.isfile(full))
    if total > MAX_ARTIFACT_BYTES:
        raise CheckError("artifact too large")
    os.makedirs(out_dir, exist_ok=True)
    if os.listdir(out_dir):
        raise CheckError("output folder not empty")
    with tarfile.open(os.path.join(out_dir, name + ".tar"), "w", format=tarfile.PAX_FORMAT) as tar:
        for rel, full in entries:
            info = tar.gettarinfo(full, arcname=rel)
            info.uid = info.gid = 0
            info.uname = info.gname = ""
            info.mtime = 0
            if info.isfile():
                with open(full, "rb") as f:
                    tar.addfile(info, f)
            else:
                tar.addfile(info)
    write_sums(out_dir, [name + ".tar"])
    return names


def sums(out_dir, src, names):
    """src holds exactly one regular file per pattern of names ({fixed name: glob}) and nothing else; each is
    copied into the empty out_dir under its fixed name, then SHA256SUMS is written."""
    if os.path.islink(src) or not os.path.isdir(src):
        raise CheckError("source is not a folder")
    present = sorted(os.listdir(src))
    if len(present) != len(names):
        raise CheckError(f"expected {len(names)} files, found {len(present)}")
    chosen = {}
    for fixed, pattern in names.items():
        if not re.fullmatch(FILE_NAME, fixed) or fixed == SUMS or forbidden(fixed):
            raise CheckError("bad file name")
        hits = [n for n in present if fnmatch.fnmatchcase(n, pattern)]
        if len(hits) != 1:
            raise CheckError(f"{fixed}: {len(hits)} files match")
        chosen[fixed] = hits[0]
    if len(set(chosen.values())) != len(chosen):
        raise CheckError("one file matches two names")
    for fixed, name in chosen.items():
        f = os.path.join(src, name)
        if os.path.islink(f) or not os.path.isfile(f) or forbidden(name):
            raise CheckError(f"{fixed}: not a regular file")
    os.makedirs(out_dir, exist_ok=True)
    if os.listdir(out_dir):
        raise CheckError("output folder not empty")
    for fixed, name in chosen.items():
        shutil.copyfile(os.path.join(src, name), os.path.join(out_dir, fixed))
    write_sums(out_dir, list(chosen))


def verify(folder, expect=None):
    """Problems: SHA256SUMS must list every other file of the folder exactly once, with matching hashes; with
    expect, the listed names must be exactly those."""
    problems = []
    try:
        with open(os.path.join(folder, SUMS), encoding="utf-8") as f:
            lines = f.read().splitlines()
    except OSError:
        return [f"{SUMS} missing"]
    listed = {}
    for line in lines:
        m = re.fullmatch(r"([0-9a-f]{64})  ([A-Za-z0-9][A-Za-z0-9._+~-]*)", line)
        if not m or m.group(2) in listed or m.group(2) == SUMS:
            problems.append("bad SHA256SUMS line")
            continue
        listed[m.group(2)] = m.group(1)
    present = set(os.listdir(folder)) - {SUMS}
    for name in sorted(present - set(listed)):
        problems.append(f"{name}: not listed")
    for name in sorted(set(listed) - present):
        problems.append(f"{name}: missing")
    for name in sorted(present & set(listed)):
        path = os.path.join(folder, name)
        if os.path.islink(path) or not os.path.isfile(path):
            problems.append(f"{name}: not a regular file")
            continue
        with open(path, "rb") as f:
            if hashlib.sha256(f.read()).hexdigest() != listed[name]:
                problems.append(f"{name}: hash mismatch")
    if not listed:
        problems.append("nothing listed")
    if expect is not None and set(listed) != set(expect):
        problems.append("listed files are not the expected ones")
    return problems


def unpack(tar_path, dest):
    """Extracts regular files and folders whose names stay inside dest; anything else fails before writing."""
    with tarfile.open(tar_path, "r:") as tar:
        members = tar.getmembers()
        for m in members:
            parts = m.name.split("/")
            if (m.name.startswith("/") or ".." in parts or not (m.isfile() or m.isdir()) or forbidden(m.name)):
                raise CheckError(f"bad member: {m.name}")
        os.makedirs(dest, exist_ok=True)
        for m in members:
            target = os.path.join(dest, *m.name.split("/"))
            if m.isdir():
                os.makedirs(target, exist_ok=True)
                continue
            os.makedirs(os.path.dirname(target), exist_ok=True)
            with tar.extractfile(m) as src, open(target, "wb") as out:
                shutil.copyfileobj(src, out)
            os.chmod(target, m.mode & 0o755)
    return [m.name for m in members]


# ---------------------------------------------------------------------------------------------------------
# G38: an arm64 CLI built on macOS 26 loads on macOS 15 and targets macOS 14.

def parse_minos(vtool_text):
    """Every `minos` of `vtool -show-build` output, with its platform."""
    out, plat = [], None
    for line in vtool_text.splitlines():
        words = line.split()
        if len(words) >= 2 and words[0] == "platform":
            plat = words[1]
        elif len(words) >= 2 and words[0] == "minos":
            out.append((plat, words[1]))
    return out


def parse_otool(otool_text):
    """Install names of `otool -L` output (the first line names the file)."""
    out = []
    for line in otool_text.splitlines()[1:]:
        line = line.strip()
        if line:
            out.append(line.split(" (compatibility", 1)[0].strip())
    return out


def macos_problems(vtool_text, otool_text, minimum):
    problems = []
    builds = parse_minos(vtool_text)
    if not builds:
        problems.append("no LC_BUILD_VERSION")
    for plat, minos in builds:
        if plat not in ("MACOS", "1"):
            problems.append(f"platform {plat}")
        elif version(minos) > version(minimum):
            problems.append(f"minos {minos} > {minimum}")
    libs = parse_otool(otool_text)
    if not libs:
        problems.append("no load commands")
    for lib in libs:
        if not lib.startswith(SYSTEM_DYLIB + RELATIVE_DYLIB):
            problems.append("non-system dylib")
        elif "//" in lib or any(p in (".", "..") for p in lib.split("/")):
            problems.append("dylib path with . or ..")  # /usr/lib/../../tmp/x leaves the system folders
    return problems


# ---------------------------------------------------------------------------------------------------------
# G39: Linux packages built on 22.04 need nothing newer than glibc 2.35 and load cleanly.

def _version_needs(readelf_text):
    """({library: {version names}}, problems) of the `Version needs section` of `readelf -V` (definitions
    ignored). Every File line needs exactly its Cnt Name lines."""
    needs, problems, section, lib, counts = {}, [], None, None, {}
    for line in readelf_text.splitlines():
        s = line.strip()
        if s.startswith("Version needs section"):
            section, lib = "needs", None
        elif s.startswith(("Version definition section", "Version symbols section")):
            section = None
        elif section == "needs":
            m = re.search(r"File: (\S+)(?:\s+Cnt: (\d+))?", s)
            if m:
                lib = m.group(1)
                if lib in needs or m.group(2) is None:
                    problems.append(f"{lib}: bad version needs entry")
                needs.setdefault(lib, set())
                counts[lib] = [int(m.group(2) or 0), 0]
                continue
            m = re.search(r"Name: (\S+)", s)
            if m and lib:
                needs[lib].add(m.group(1))
                counts[lib][1] += 1
            elif m:
                problems.append("version name outside a File entry")
    for lib, (want, got) in counts.items():
        if got == 0 or want != got:
            problems.append(f"{lib}: {got} version names, Cnt {want}")
    return needs, problems


def parse_version_needs(readelf_text):
    """{library: {version names}} from the `Version needs section` of `readelf -V` (definitions ignored)."""
    return _version_needs(readelf_text)[0]


def max_version(needs, prefix):
    found = [version(v[len(prefix):]) for vs in needs.values() for v in vs
             if v.startswith(prefix) and re.fullmatch(r"[0-9.]+", v[len(prefix):])]
    return max(found) if found else None


def elf_problems(readelf_text, max_glibc, max_glibcxx=MAX_GLIBCXX, max_cxxabi=MAX_CXXABI):
    needs, problems = _version_needs(readelf_text)
    if not needs:
        problems.append("no version needs")
    limits = (("GLIBC_", max_glibc), ("GLIBCXX_", max_glibcxx), ("CXXABI_", max_cxxabi))
    for name in sorted({v for vs in needs.values() for v in vs}):
        for prefix, _ in limits:
            if name.startswith(prefix) and not re.fullmatch(r"\d+(?:\.\d+)*", name[len(prefix):]):
                problems.append(f"needs {name}")  # GLIBC_PRIVATE and other unversioned names
    for prefix, limit in limits:
        top = max_version(needs, prefix)
        if top is not None and top > version(limit):
            problems.append(f"needs {prefix}{'.'.join(map(str, top))} > {limit}")
    return problems


def elf_header_problems(header_text, machine):
    """readelf -h: a 64-bit ELF file for machine (x86_64 or aarch64)."""
    problems = []
    if not re.search(r"^\s*Class:\s+ELF64\s*$", header_text, re.M):
        problems.append("not ELF64")
    m = re.search(r"^\s*Machine:\s+(.+?)\s*$", header_text, re.M)
    if not m or m.group(1) != ELF_MACHINE.get(machine):
        problems.append(f"not {machine}")
    return problems


def package_file(spec):
    """The one regular file named NAME that `dpkg -L PKG` lists, for spec PKG:NAME."""
    pkg, _, name = spec.partition(":")
    if not pkg or not re.fullmatch(FILE_NAME, name):
        raise CheckError("bad --package-file")
    code, out, _ = _run(["dpkg", "-L", pkg])
    if code != 0:
        raise CheckError(f"dpkg exit {code}")
    hits = [line.strip() for line in out.splitlines() if line.strip().rsplit("/", 1)[-1] == name]
    if len(hits) != 1:
        raise CheckError(f"{name}: {len(hits)} files in {pkg}")
    if os.path.islink(hits[0]) or not os.path.isfile(hits[0]):
        raise CheckError(f"{name}: not a regular file")
    return hits[0]


def ldd_problems(ldd_text):
    problems = [] if ldd_text.strip() else ["no ldd output"]
    for line in ldd_text.splitlines():
        if "not found" in line or "undefined symbol" in line or "not a dynamic executable" in line:
            problems.append(line.strip())
    return problems


# ---------------------------------------------------------------------------------------------------------
# G40: the three SIMD processes really ran the kernel tests; the branch each one took is recorded.

SIMD_ENV = {"auto": {}, "no-vnni": {"TAIPO_K2T_NO_VNNI": "1"}, "scalar": {"TAIPO_K2T_SCALAR": "1"}}


def expected_branch(mode, machine, flags):
    """The kernel branch kernels.rs picks for this mode on this CPU (has_avx2 / has_vnni)."""
    if machine not in ("x86_64", "AMD64"):
        return "scalar"
    avx2 = mode != "scalar" and {"avx2", "fma"} <= flags
    vnni = avx2 and mode == "auto" and "avx_vnni" in flags
    return "vnni" if vnni else "avx2" if avx2 else "scalar"


def uncovered(machine, flags):
    """Kernel branches this CPU cannot take in any mode; another machine must cover them (Astra rule 5)."""
    if machine not in ("x86_64", "AMD64"):
        return ["avx2", "vnni"]
    have_avx2 = {"avx2", "fma"} <= flags
    return [b for b, ok in (("avx2", have_avx2), ("vnni", have_avx2 and "avx_vnni" in flags)) if not ok]


def cpu_flags(cpuinfo_text):
    for line in cpuinfo_text.splitlines():
        if line.startswith("flags"):
            return set(line.split(":", 1)[1].split())
    return set()


def cargo_counts(log):
    """(passed, failed, ignored, kernel tests that passed) of `cargo test` output."""
    passed = failed = ignored = 0
    for m in re.finditer(r"test result: \w+\. (\d+) passed; (\d+) failed; (\d+) ignored", log):
        passed, failed, ignored = passed + int(m.group(1)), failed + int(m.group(2)), ignored + int(m.group(3))
    ran = {t for t in KERNEL_TESTS if re.search(rf"^test \S*\b{t} \.\.\. ok$", log, re.M)}
    return passed, failed, ignored, ran


def simd_env(mode, base):
    """base without either SIMD variable (kernels.rs only checks that they exist), plus the mode's one."""
    env = {k: v for k, v in base.items() if k not in ("TAIPO_K2T_NO_VNNI", "TAIPO_K2T_SCALAR")}
    env.update(SIMD_ENV[mode])
    return env


def reachable(mode, machine, flags):
    """Kernel branches this mode can take on this CPU."""
    out = {"scalar"}
    if machine in ("x86_64", "AMD64") and mode != "scalar" and {"avx2", "fma"} <= flags:
        out.add("avx2")
        if mode == "auto" and "avx_vnni" in flags:
            out.add("vnni")
    return out


def branch_hits(log):
    """({branch: hits} summed over every branch_hits: line, or None without one; problems)."""
    hits, problems = None, []
    for line in log.splitlines():
        if not line.strip().startswith("branch_hits:"):
            continue
        m = BRANCH_HITS.fullmatch(line.strip())
        if not m:
            problems.append("bad branch_hits line")
            continue
        hits = hits or dict.fromkeys(BRANCHES, 0)
        for b, n in zip(BRANCHES, m.groups()):
            hits[b] += int(n)
    return hits, problems


def branch_problems(log, mode, machine, flags):
    """The expected branch must be hit at least once; a branch the mode cannot take must not be hit."""
    hits, problems = branch_hits(log)
    if hits is None:
        return problems + ["no branch_hits"]
    want = expected_branch(mode, machine, flags)
    if hits[want] == 0:
        problems.append(f"branch {want} hit 0 times")
    for b in BRANCHES:
        if hits[b] and b not in reachable(mode, machine, flags):
            problems.append(f"branch {b} hit {hits[b]} times in mode {mode}")
    return problems


def simd_problems(log):
    problems = []
    passed, failed, _, ran = cargo_counts(log)
    if failed or not passed:
        problems.append("cargo test did not pass")
    for t in KERNEL_TESTS:
        if t not in ran:
            problems.append(f"{t} did not run")
    return problems


# ---------------------------------------------------------------------------------------------------------
# G39: taipo-setup doctor --json of a fresh install without a model.

def doctor_problems(text):
    try:
        checks = json.loads(text)
    except ValueError:
        return ["not JSON"]
    if not isinstance(checks, list) or not all(isinstance(c, dict) for c in checks):
        return ["not a list of checks"]
    problems = []
    ids = [c.get("id") for c in checks]
    if ids != DOCTOR_IDS:
        problems.append(f"ids {ids}")
    by_id = {c.get("id"): c for c in checks}
    for c in checks:
        if set(c) != DOCTOR_KEYS or not isinstance(c.get("ok"), bool) or not isinstance(c.get("state"), str):
            problems.append(f"{c.get('id')}: fields")
        elif c["ok"] != (c["fix"] is None):
            problems.append(f"{c.get('id')}: fix must be set exactly when not ok")
    expect = {"framework": True, "engine": True, "model": False, "input_source": False, "voice": True}
    for cid, ok in expect.items():
        if cid in by_id and by_id[cid].get("ok") is not ok:
            problems.append(f"{cid}: ok should be {ok}")
    return problems


# ---------------------------------------------------------------------------------------------------------

# Spec 019 G42: the public ios-sim job (scripts/ci-ios-sim.sh). It builds without iOS/Vendor/ and points the
# Qwen3-ASR smoke test at a missing folder, so the tests that need the real Key2Text or Qwen3-ASR model skip;
# exactly these and IOS_ON_DEMAND_TESTS may skip, every other test must pass.
IOS_MIN = "18.0"  # the deployment target of iOS/project.yml
IOS_RUNTIME = re.compile(r"com\.apple\.CoreSimulator\.SimRuntime\.iOS-(\d+)-(\d+)(?:-(\d+))?")
IPHONE_TYPE = "com.apple.CoreSimulator.SimDeviceType.iPhone"
IOS_MODEL_TESTS = {
    "IOSKey2TextABTests/testAB8_singleV4ResidentModelLoadsUnloadsAndReloadsCleanly()",
    "IOSKey2TextABTests/testAB10_realCoreMLv4FixesEnglishSlips()",
    "IOSKey2TextABTests/testAB10_realCoreMLv2p9aFixesEnglishSlips()",
    "IOSKey2TextABTests/testAB11_variantSwitchReleasesOldModelBeforeLoadingNew()",
    "IOSKey2TextABTests/testSwitchBackWhilePrewarmingDiscardsTheEarlierLoad()",
    "IOSKey2TextSmokeTests/testBundledModelSubsetExcludesDesktopB4()",
    "IOSKey2TextSmokeTests/testCoreMLSmokeBenchmarkBeam1AndBeam2()",
    "IOSKey2TextSmokeTests/test0SustainedTypingMemoryStability()",
    "IOSKey2TextPrefixRedecodeTests/testForcedPrefixRegenerationLatencyAndMemory()",
    "IOSKeyboardEnglishRoutingTests/testAB9_englishLettersRouteThroughKey2TextOnlyWhenAllowed()",
    "IOSMemoryHardeningTests/testIdleCoreMLUnloadTimerCancelsOnAttachAndFiresWhenEmpty()",
    "IOSMemoryHardeningTests/testIdleUnloadHasZeroRaceWithConcurrentDecode()",
    "IOSMemoryHardeningTests/testDecodeTelemetryThrottledInNormalModeAndLiveInDeveloperMode()",
    "IOSQwen3ASRSmokeTests/testQwen3ASRRealLoadAndDecodeSmoke()",
    "IOSPickerConfirmTests/testSH21ConfirmCompletesTheUnconvertedTail()",
    "IOSKeyboardHitTestTests/testIV74PickerToolReadingAndGrainHitAreasHaveNonZeroTransparentFill()",
    "IOSKeyboardHitTestTests/testR3PickerToolRealFramesPageTurnReadingSwitchAndCandidateCornerFill()",
    "IOSPickerConfirmTests/testDF16ThePickerKeepsTheSentenceUntilTheIdentifierIsBack()",
    "IOSPickerConfirmTests/testDF17ASentenceIsSentOnlyIntoTheFieldOfTheTap()",
    "IOSPickerConfirmTests/testSH21ConfirmDoesNothingWhileAFingerIsOnACell()",
    "IOSPickerConfirmTests/testSH21ConfirmRejectsPasswordFieldAndFieldSwitchWithoutReplay()",
    "IOSPickerConfirmTests/testSH21ConfirmWorksWithoutFirstKeyDocumentIdentifier()",
    "IOSPickerConfirmTests/testSH21RenderedConfirmButtonCommitsOnceAndTopCollapsePreservesEdits()",
    "IOSSegmentPrefixKeyboardTests/testTG3LockOnTheRealKeyboard()",
    "IOSSegmentPrefixKeyboardTests/testTG4HeldPrefixWordOfAnOlderDraftDoesNothing()",
    "IOSSegmentPrefixKeyboardTests/testTG4HeldChipAcrossALockOrUnlockDoesNothing()",
    "IOSSegmentPrefixKeyboardTests/testTG7HeldSentenceAfterAFailedForcedDecodeSendsNothing()",
    "IOSSegmentPrefixKeyboardTests/testTG7HeldCandidateAfterAnySendIsIgnored()",
    "IOSSegmentPrefixKeyboardTests/testTG7HeldSentenceAfterTheKeyboardClosedSendsNothing()",
    "IOSSegmentPrefixKeyboardTests/testTG5SwitchingTheTrialOffEndsPrefixWordsAndForcedDecodes()",
    "IOSSegmentPrefixKeyboardTests/testLK6MemoryWarningNeverSendsALockedDraftEarly()",
    "IOSSegmentPrefixKeyboardTests/testLK6TheModelComesBackForALockedDraft()",
    "IOSSegmentPrefixKeyboardTests/testLK6WithoutALockTheTrialChangesNothingAfterAMemoryWarning()",
    "IOSSegmentPrefixKeyboardTests/testSP5NothingOfAnOldDraftReachesASecureField()",
    "IOSSegmentPrefixKeyboardTests/testTG5UndoAfterSwitchingOffBringsNoLockBack()",
    "IOSSegmentPrefixKeyboardTests/testSP11FailedForcedDecodeFallsBackToTheOrdinaryDecode()",
    "IOSSegmentPrefixKeyboardTests/testSP11KeyLimitMatchesTheShippedModel()",
    "IOSSegmentPrefixKeyboardTests/testCX1CollapseKeyStaysWhereTheExpandKeyWas()",
    "IOSSegmentPrefixKeyboardTests/testCX2CollapseKeyStaysAfterAPick()",
    "IOSSegmentPrefixKeyboardTests/testCX1ExpandOpensTheFirstCharacter()",
    "IOSSegmentPrefixKeyboardTests/testCX3PickingTheLastCharacterSendsOnce()",
    "IOSSegmentPrefixKeyboardTests/testCX3NothingIsSentIntoAnotherField()",
    "IOSSegmentPrefixKeyboardTests/testCX3NothingIsSentWhenTheMoveWasNotReported()",
    "IOSSegmentPrefixKeyboardTests/testCX3NothingIsSentWhenTheDraftBeganWithoutAnIdentifier()",
    "IOSSegmentPrefixKeyboardTests/testCX3AnIdentifierThatComesLaterDoesNotCount()",
    "IOSSegmentPrefixKeyboardTests/testCX3NothingIsSentWhenAKeyWaitsAndTheMoveWasNotReported()",
    "IOSSegmentPrefixKeyboardTests/testCX3TheDraftAfterAnEmptiedOneIsSentInItsOwnField()",
    "IOSSegmentPrefixKeyboardTests/testCX3TheDraftAfterAnEmptiedOneIsNotSentIntoTheOldField()",
    "IOSSegmentPrefixKeyboardTests/testCX3TheFieldIsTheOneBeforeTheFirstWrite()",
    "IOSSegmentPrefixKeyboardTests/testCX3TheDraftAfterAFullOneHasItsOwnField()",
    "IOSSegmentPrefixKeyboardTests/testCX3TrialOffSendsNothing()",
    "IOSSegmentPrefixKeyboardTests/testLK7PickRecomputesTheRight()",
    "IOSSegmentPrefixKeyboardTests/testLK7TrialOffChangesOneCharacter()",
    "IOSSegmentPrefixKeyboardTests/testLK7ALateResultIsDropped()",
    "IOSSegmentPrefixKeyboardTests/testLK7NothingIsWrittenAfterTheFieldOrTheCaretChanged()",
    "IOSSegmentPrefixKeyboardTests/testLK7TheOwnEchoKeepsTheRecompute()",
    "IOSSegmentPrefixKeyboardTests/testLK7NothingOfTheRecomputeStays()",
    "IOSSegmentPrefixKeyboardTests/testLK7ARecomputeWithoutAReplyIsForgotten()",
    "IOSSegmentPrefixKeyboardTests/testLK7TwoQuickPicks()",
    "IOSSegmentPrefixKeyboardTests/testLK7PicksTheModelCorrectionAfterItArrives()",
    "IOSSegmentPrefixKeyboardTests/testLK7TheGridWaitsForTheFinger()",
    "IOSSegmentPrefixKeyboardTests/testLK7WithoutAResultOnlyThePickStays()",
    "IOSSegmentPrefixKeyboardTests/testTG8OwnersSentence()",
    "IOSSegmentPrefixKeyboardTests/testTG6TrialOffIsTheOrdinaryKeyboard()",
    "IOSSegmentPrefixKeyboardTests/testKX64TypedLettersStayInTheFirstFourChipsAndCanBeSent()",
    "IOSKeyboardDraftFieldTests/testDF1NothingOfTheOldDraftIsWrittenInAnotherField()",
    "IOSKeyboardDraftFieldTests/testDF1TheEnglishDraftStaysToo()",
    "IOSKeyboardDraftFieldTests/testDF2TheDraftStaysWhileTypingInItsField()",
    "IOSKeyboardDraftFieldTests/testDF2TheAnswerIsWrittenInAHostThatTellsNothing()",
    "IOSKeyboardDraftFieldTests/testDF5KeysDuringTheMoveGoToTheNewField()",
    "IOSKeyboardDraftFieldTests/testDF5TheNextKeyFindsTheNewField()",
    "IOSKeyboardDraftFieldTests/testDF8AHeldCandidateDoesNotReplaceTheNewKey()",
    "IOSKeyboardDraftFieldTests/testDF8LateTextThatIsCutKeepsTheDraft()",
    "IOSKeyboardDraftFieldTests/testDF8TheNextMoveHasItsOwnWait()",
    "IOSKeyboardDraftFieldTests/testDF8AKeyWaitsBeforeTheReport()",
    "IOSKeyboardDraftFieldTests/testDF5SwitchingTheTrialOffDuringTheMoveEndsTheLock()",
    "IOSKeyboardDraftFieldTests/testDF5BackInTheSameField()",
    "IOSKeyboardDraftFieldTests/testDF5TheWaitEnds()",
    "IOSKeyboardDraftFieldTests/testDF5NoLateResultAfterTheWaitEnded()",
    "IOSKeyboardDraftFieldTests/testDF5TheAnswerComesWhenTheFieldIsBackLate()",
    "IOSKeyboardDraftFieldTests/testDF5ClosingDuringTheMoveWritesNothing()",
    "IOSKeyboardDraftFieldTests/testDF1BackInTheFirstField()",
    "IOSKeyboardDraftFieldTests/testDF21TheOldDraftDoesNotComeBack()",
    "IOSKeyboardDraftFieldTests/testDF21ALateAnswerDoesNotBringTheOldDraftBack()",
    "IOSKeyboardDraftFieldTests/testDF21ATimerInTheMiddleOfAShortBlankKeepsTheDraft()",
    "IOSKeyboardDraftFieldTests/testDF21TheOldEnglishDraftDoesNotComeBack()",
    "IOSKeyboardDraftFieldTests/testDF21AFieldThatOnlyLooksEmptyKeepsTheDraft()",
    "IOSEnglishKeySendTests/testEK13APasswordFieldDuringTheModelWaitNeverGetsTheZhuyinPage()",
    "IOSEnglishKeySendTests/testEK13APasswordFieldFoundAtTheTapEnglish()",
    "IOSEnglishKeySendTests/testEK14AFieldThatChangedBeforeTheTapStillGetsThePageEnglish()",
    "IOSEnglishKeySendTests/testEK14ALockedPrefixGoesWithTheRest()",
    "IOSEnglishKeySendTests/testEK14ALostIdentifierKeepsThePageAndTheDraftEnglish()",
    "IOSEnglishKeySendTests/testEK14AStableFieldGetsTheDraftOnceEnglish()",
    "IOSEnglishKeySendTests/testEK14AnotherFieldBeforeTheWriteGetsNothingEnglish()",
    "IOSEnglishKeySendTests/testEK20AFieldThatChangedBeforeTheTapStillGetsThePage()",
    "IOSEnglishKeySendTests/testEK20TheSettingWaitsForTheEndOfTheDraft()",
    "IOSEnglishKeySendTests/testEK20TurningTheSentencesOffOpensNoOtherWayOut()",
    "IOSEnglishKeyTests/testEK18TheLettersReadTouchesAsBefore()",
    "IOSHeldKeyTests/testEK19AnotherFieldAtEveryQuestionGetsNothingEnglish()",
    "IOSKeyboardLifecycleMF15Tests/testMF15_deinitWithoutDisappearCleansPoolAndUnloadsModel()",
    "IOSKeyboardLifecycleMF15Tests/testMF15_deinitWithoutDisappearKeepsModelWhileAnotherKeyboardIsAttached()",
    "IOSKeyboardLifecycleMF15Tests/testMF15_hostActivityOnUnattachedControllerKeepsIdleUnload()",
    "IOSKeyboardLifecycleMF15Tests/testMF15_hostActivityOnAttachedControllerKeepsModelLoaded()",
    "IOSKeyboardLifecycleMF15Tests/testMF15_hundredTwentyMixedLifecyclesStayBounded()",
    "IOSKeyboardLifecycleMF15Tests/testMF15_backgroundDeinitDuringEvictionKeepsNewKeyboardLoaded()",
    "IOSSegmentPrefixRailTests/testLT1ForcedDecodeFootprintDelta()",
    "IOSTouchProfilingTests/testTP5BundledTokenizerDeclaresIOSToken()",
    "IOSTrialEnglishWordChipsTests/testEW2_afterAMemoryWarningTheFirstLetterIsComposed()",
    "IOSTrialEnglishWordChipsTests/testEW2_v4CompositionOffersLastWordFixes_tapCommitsReplacedSentence()",
    "IOSKey2TextDomainPrefixTests/testDefaultLoaderSendsIOSDomainTokenWithBundledModel()",
    "IOSSecureFieldTests/testDF13NoKeyPutsTheDraftIntoAPasswordField()",
    "IOSSecureFieldTests/testDF13NoTapPutsTheDraftIntoAPasswordField()",
    "IOSSecureFieldTests/testDF13NoOtherEventPutsTheDraftIntoAPasswordField()",
    "IOSSecureFieldTests/testDF9SecureDeleteOnlyGrain()",
    "IOSSecureFieldTests/testDF9SecureEnglishCleanupDoesNotWrite()",
    "IOSSecureFieldTests/testDF11SecureReadingWithoutIdentifier()",
    "IOSSecureFieldTests/testDF11SecureBeforeDecodeFinishes()",
    "IOSSecureFieldTests/testDF12SecureWaitingKeyNeverReplaysInOrdinaryField()",
    "IOSSecureFieldTests/testDF12KeysOnTheWayGoIntoThePasswordField()",
    "IOSSecureFieldTests/testDF10SecureDropsEngineAndEchoCaches()",
    "IOSSecureFieldTests/testDF9SecureFlipDuringCommit()",
    "IOSSecureFieldTests/testDF14LastCharacterDeletedWhileTheFocusMoves()",
    "IOSSecureFieldTests/testDF15TheFieldChangesDuringTheModelWait()",
    "IOSSecureFieldTests/testIV69SecureVoiceResultIsNotConsumed()",
    "IOSSecureFieldTests/testIV70PasswordFieldForgetsThePreview()",
    "IOSSecureFieldTests/testIV71RefusedVoiceResultComesBack()",
    "IOSSecureFieldTests/testSB27PasswordFieldNeverReadsDocumentContextBeforeInputOnInsert()",
    "IOSSecureFieldTests/testDF18NoKeyEndsTheDraftWithoutAField()",
    "IOSSecureFieldTests/testDF18NoOtherEventEndsTheDraftWithoutAField()",
    "IOSSecureFieldTests/testDF18NoTapEndsTheDraftWithoutAField()",
    "IOSKeyboardBlankRecoveryTests/testMF22_quickReturnThatLeavesAgainKeepsNoKeys()",
    "IOSKeyboardBlankRecoveryTests/testMF22_olderKeyboardWithAnEnglishDraftKeepsTheDecodeOfTheNewerOne()",
    "IOSSecureFieldTests/testMF22_behindACutLinkNoKeyAndNoTapChangesTheDraft()",
    "IOSSecureFieldTests/testMF22_behindACutLinkAPasswordFieldTakesNoPageAndNoVoiceTap()",
    "IOSSecureFieldTests/testMF22_noConversionWritesWhileTheKeyboardIsOffScreen()",
    "IOSSecureFieldTests/testMF22_aKeyThatWaitsIsNotWrittenOffScreenAndIsNotLost()",
    "IOSSecureFieldTests/testMF22_aKeyThatWaitsKeepsWaitingWhenItsFieldIsKnownAgainOffScreen()",
    "IOSSecureFieldTests/testMF22_aKeyThatWaitedGoesOnlyIntoItsFieldAndIsNotLostByAClose()",
    "IOSSecureFieldTests/testMF22_aKeyBehindACutLinkGoesIntoNoOtherField()",
    "IOSSecureFieldTests/testMF22_aKeyBehindACutLinkKeepsTheFieldThatWasSeenFirst()",
    "IOSSecureFieldTests/testMF22_aKeyBehindACutLinkIsNotLostWhenTheLinkIsBackAtOnce()",
    "IOSNearReadingKeyboardTests/testNR14AReadingNeverSendsAndACharacterSendsOnce()",
    "IOSNearReadingKeyboardTests/testNR14CX3NothingIsSentIntoAnotherFieldAfterAReading()",
    "IOSNearReadingKeyboardTests/testNR14NoReadingIsWrittenAfterTheFieldChanged()",
    "IOSNearReadingKeyboardTests/testNR14AReadingNeedsTheIdentifierOfTheFirstKey()",
    "IOSNearReadingKeyboardTests/testNR14NoReadingIsWrittenIntoASecureFieldNotYetReported()",
    "IOSNearReadingKeyboardTests/testNR14NothingOfTheDraftGoesIntoAFieldThatBecameSecure()",
    "IOSNearReadingKeyboardTests/testNR14AFieldWithoutAnIdentifierWorksByHand()",
    "IOSNearReadingKeyboardTests/testNR14NoReadingIsWrittenWhenTheHostTellsNothing()",
    "IOSNearReadingKeyboardTests/testNR14TrialOffTypingOnSendsOnce()",
    "IOSNearReadingKeyboardTests/testNR7TheTouchesFollowTheReadingAndTheUndo()",
    "IOSNearReadingKeyboardTests/testNR7TheTouchesOutliveAMemoryWarning()",
    "IOSNearReadingKeyboardTests/testNR14TheModelPicksTheCharacterOfAReading()",
    "IOSNearReadingKeyboardTests/testNR13TheModelOffersTheCharacter()",
    "IOSNearReadingKeyboardTests/testNR16AMemoryWarningFreesTheTable()",
    "IOSNearReadingKeyboardTests/testNR16AnOldWaitDoesNotBuildTheTable()",
    "IOSSegmentPrefixKeyboardTests/testLK7TheRecomputeNeedsTheIdentifierOfTheFirstKey()",
    "IOSSegmentPrefixKeyboardTests/testLK7NothingIsWrittenIntoASecureFieldNotYetReported()",
    "IOSNearReadingKeyboardTests/testSH17SteppingBackBringsTheTouchesBack()",
    "IOSSegmentPrefixKeyboardTests/testCR6TheLockedRailAndExpand()",
    "IOSSegmentPrefixKeyboardTests/testSC18CurrentDraftChipConfirmsOnce()",
    "IOSSegmentPrefixKeyboardTests/testSC21FastAndSlowTypingHaveTheSameSettledCandidates()",
    "IOSSegmentPrefixKeyboardTests/testSC25FinalSegmentHomophoneSendsWithoutMarking()",
    "IOSSegmentPrefixKeyboardTests/testSC25ReturnWaitsForTheUnconvertedTailWithoutMarking()",
    "IOSSegmentPrefixKeyboardTests/testSH11APhraseAJumpAndTheEnd()",
    "IOSSegmentPrefixKeyboardTests/testSH17BothDeleteKeysStepBack()",
    "IOSSegmentPrefixKeyboardTests/testSH18EveryChangeEndsTheOldRail()",
    "IOSSegmentPrefixKeyboardTests/testSH18WithTheMarkSwitchOn()",
    "IOSSegmentPrefixKeyboardTests/testSH20TurningThePhoneKeepsThePicker()",
    "IOSSegmentPrefixKeyboardTests/testTG7HeldCandidateAfterANewOrderIsSent()",
    "IOSSegmentPrefixKeyboardTests/testTG7HeldCandidateAfterAnotherKeyIsIgnored()",
    "IOSSegmentPrefixKeyboardTests/testTG7HeldEnglishCandidateAfterALetterIsIgnored()",
    "IOSSegmentPrefixKeyboardTests/testSC21SwitchingSegmentsOffClearsCachedPrefixesBeforeTheNextTap()",
    "IOSSegmentPrefixKeyboardTests/testSC18HeldCurrentResultDoesNotReplayReturnInTheNewField()",
    "IOSSegmentPrefixKeyboardTests/testLastHomophoneCommitsTheWholeDraftOnce()",
    "IOSSegmentPrefixKeyboardTests/testLockedPrefixKeepsUnconfirmedRailAndBackspaceReopens()",
    "IOSSegmentPrefixKeyboardTests/testPauseShowsTheLongModelSentenceAndConfirmationSendsItOnce()",
    "IOSSegmentPrefixKeyboardTests/testPauseUpdatesTheHostAndRejectsFieldChanges()",
    "IOSSegmentPrefixKeyboardTests/testPunctuationAndEnglishSwitchOnlyInsert()",
    "IOSMemoryFlightRecorderTests/testR2Item1_insertDoesNotReadBeforeContextOrReenterHostOrExtendGuardWindow()",
    "IOSMemoryFlightRecorderTests/testR2Item2_singleDiagnosticEligibilityBlocksUnknownSecurityUnconfirmedFocusAndLiveDevModeOff()",
    "IOSMemoryFlightRecorderTests/testR3Item1_diagnosticsMakeZeroHostCallsAndVoiceRetainsResultOnMidWriteSwitch()",
    "IOSMemoryFlightRecorderTests/testR3Item3_normalDisappearRecordsCloseRowAndDevModeToggleReRegistersMount()",
    "IOSMemoryFlightRecorderTests/testR3Item4_timelineDoesNotIdentifyKeysAndCrossProcessMountsKeepAtMostFive()",
    "IOSMemoryFlightRecorderTests/testR4Item1_voiceDocumentReentrancyAndEngineDiagnosticsZeroHostCalls()",
    "IOSMemoryFlightRecorderTests/testR4Item2B_sameMountClearReRegistersActiveMountForHeartbeatAndBackspaceFreeze()",
    "IOSKeyboardNoTextTests/testDF16_theEnglishDraftStaysToo()",
    "IOSKeyboardNoTextTests/testDF18_anEnglishDraftDoesNotTurnIntoALineBreak()",
    "IOSVoiceFieldTests/testIV79EnglishDraftGoesFirst()",
    "IOSKeyboardKeptDraftTests/testDF24TheSentenceIsBackOnceAndNotConfirmed()",
    "IOSKeyboardKeptDraftTests/testDF24TheEnglishSentenceToo()",
    "IOSKeyboardKeptDraftTests/testDF24NeverTwice()",
    "IOSKeyboardKeptDraftTests/testDF24NotAfterTheAppTookTheDraft()",
    "IOSKeyboardKeptDraftTests/testDF24NotWhenAnythingElseHappened()",
    "IOSKeyboardKeptDraftTests/testDF24PasswordFieldAndNewDraft()",
    "IOSKeyboardKeptDraftTests/testDF24NothingAfterTheDraftWasDeleted()",
    "IOSKeyboardKeptDraftTests/testDF24AfterTheControllerIsGone()",
    "IOSKeyboardKeptDraftTests/testDF24NotWhenTheHostDoesNotSayWhatFieldItIs()",
    "IOSKeyboardKeptDraftTests/testDF24NeverIntoAFieldThatCameInBetween()",
    "IOSKeyboardKeptDraftTests/testDF24TheLastWriteGoesIntoNoFieldThatCameInBetween()",
    "IOSKeyboardKeptDraftTests/testDF24TheMarkedTextOfAnotherFieldStays()",
    "IOSKeyboardKeptDraftTests/testMF21RestoreCalledDoesNotSayThatTheTextIsThere()",
    "IOSKeyboardKeptDraftTests/testDF24AnOlderKeyboardThatIsFreedChangesNothing()",
    "IOSKeyboardKeptDraftTests/testDF24AfterAnEviction()",
    "IOSKeyboardKeptDraftTests/testMF21ClosingAndComingBackAreRecorded()",
    "IOSKeyboardKeptDraftTests/testMF21TheRowIsWrittenWhenTheControllerIsGone()",
    "IOSKeyboardKeptDraftTests/testMF21NothingAboutPasswordAndUnknownFields()",
}
# These skip on every ordinary run, with or without a model: measurements that run only with TAIPO_MEASURE, and the
# mail sheet, which needs a mail account on the device.
IOS_ON_DEMAND_TESTS = {
    "IOSMemoryChurnMeasureTests/testMF16a_measureControllerAndHostingChurn()",
    "IOSMemoryChurnMeasureTests/testMF16b_measureCoreMLLoadUnloadChurn()",
    "IOSMemoryChurnMeasureTests/testMF16c_measureDecodeChurn()",
    "IOSMemoryChurnMeasureTests/testMF16d_measureFullLifecycleWithTypingAndIdleUnload()",
    "IOSMemoryChurnMeasureTests/testMF16e_diagnoseControllerChurnSurvivors()",
    "IOSMemoryChurnMeasureTests/testMF16f1_controlPlainViewControllerChurn()",
    "IOSMemoryChurnMeasureTests/testMF16f2_controlBareInputViewControllerChurn()",
    "IOSMemoryChurnMeasureTests/testMF16f3_keyboardViewControllerChurn()",
    "IOSMemoryChurnMeasureTests/testMF16g_heapCensusOfControllerChurn()",
    "IOSMemoryChurnMeasureTests/testMF16h_heapCensusOfBareInputViewControllerChurn()",
    "IOSMemoryChurnMeasureTests/testMF16i_heapCensusOfDarwinNotifierChurn()",
    "IOSMemoryChurnMeasureTests/testMF16j_heapCensusOfPreparedHapticGeneratorChurn()",
    "IOSMemoryChurnMeasureTests/testMF16l_heapCensusOfCoreMLLoadUnloadChurn()",
    "IOSMemoryChurnMeasureTests/testMF16k_heapCensusOfKeyboardControllerWithoutAppear()",
    "IOSKeyboardUsageTests/testUS5MeasureCost()",
    "IOSTouchProfilingMailTests/testCoordinatorForwardsDelegateResult()",
}
XCRESULT_COUNTS = ("passedTests", "failedTests", "skippedTests", "expectedFailures", "totalTestCount")


def ios_simulator(text, minimum=IOS_MIN):
    """(device type id, runtime id, name) of one available iPhone simulator on an iOS runtime >= minimum, from
    `xcrun simctl list devices available -j`: the newest runtime, then the first name. No model is hard-coded."""
    try:
        devices = json.loads(text).get("devices")
    except (ValueError, AttributeError):
        raise CheckError("simctl: not JSON") from None
    if not isinstance(devices, dict):
        raise CheckError("simctl: no devices")
    found = []
    for runtime, entries in devices.items():
        m = IOS_RUNTIME.fullmatch(runtime) if isinstance(runtime, str) else None
        if not m or not isinstance(entries, list):
            continue
        ver = tuple(int(x or 0) for x in m.groups())
        if ver < version(minimum):
            continue
        for d in entries:
            if (isinstance(d, dict) and d.get("isAvailable") is True and isinstance(d.get("name"), str)
                    and d["name"].startswith("iPhone") and isinstance(d.get("deviceTypeIdentifier"), str)
                    and d["deviceTypeIdentifier"].startswith(IPHONE_TYPE)):
                found.append((tuple(-v for v in ver), d["name"], d["deviceTypeIdentifier"], runtime))
    if not found:
        raise CheckError(f"no available iPhone simulator on iOS >= {minimum}")
    _, name, device_type, runtime = min(found)
    return device_type, runtime, name


def _test_cases(node):
    if not isinstance(node, dict):
        return
    if node.get("nodeType") == "Test Case":
        yield node
    for child in node.get("children") or []:
        yield from _test_cases(child)


def ios_results(summary_text, tests_text, exit_code):
    """(problems, counts, skipped ids) of an xcodebuild test run: `xcresulttool get test-results summary` and
    `... tests`. It passes only when xcodebuild exited 0, the run result is Passed, at least one test passed,
    none failed, the counts add up and match the test tree, and only IOS_MODEL_TESTS and IOS_ON_DEMAND_TESTS skipped."""
    problems = [f"xcodebuild exit {exit_code}"] if exit_code else []
    try:
        summary, tests = json.loads(summary_text), json.loads(tests_text)
    except ValueError:
        return problems + ["xcresult: not JSON"], {}, []
    if not isinstance(summary, dict) or not isinstance(tests, dict) or not isinstance(tests.get("testNodes"), list):
        return problems + ["xcresult: unexpected shape"], {}, []
    counts = {k: summary.get(k) for k in XCRESULT_COUNTS}
    if not all(isinstance(v, int) and not isinstance(v, bool) and v >= 0 for v in counts.values()):
        return problems + ["xcresult: counts missing"], counts, []
    if summary.get("result") != "Passed":
        problems.append(f"result {summary.get('result')}")
    if counts["passedTests"] == 0:
        problems.append("no test passed")
    if counts["failedTests"]:
        problems.append(f"{counts['failedTests']} failed")
    if summary.get("testFailures"):
        problems.append(f"{len(summary['testFailures'])} test failures listed")
    if counts["totalTestCount"] != sum(counts[k] for k in XCRESULT_COUNTS[:4]):
        problems.append("counts do not add up")
    cases = [c for n in tests["testNodes"] for c in _test_cases(n)]
    by_result = {}
    for c in cases:
        by_result.setdefault(c.get("result"), []).append(str(c.get("nodeIdentifier") or c.get("name")))
    if set(by_result) - {"Passed", "Skipped", "Failed", "Expected Failure"}:
        problems.append(f"unknown results {sorted(set(by_result) - {'Passed', 'Skipped', 'Failed', 'Expected Failure'})}")
    tree_counts = tuple(len(by_result.get(r, [])) for r in ("Passed", "Skipped", "Failed", "Expected Failure"))
    if tree_counts != (counts["passedTests"], counts["skippedTests"], counts["failedTests"],
                       counts["expectedFailures"]):
        problems.append("test tree does not match the summary")
    skipped = sorted(by_result.get("Skipped", []))
    for s in skipped:
        if s not in IOS_MODEL_TESTS | IOS_ON_DEMAND_TESTS:
            problems.append(f"skipped without a model reason: {s}")
    return problems, counts, skipped


def _run(args):
    """(exit code, stdout, stderr) of a tool."""
    r = subprocess.run(args, capture_output=True, text=True, errors="replace")
    return r.returncode, r.stdout, r.stderr


def elf_file_problems(path, a):
    if os.path.islink(path) or not os.path.isfile(path):
        return ["not a regular file"], None
    problems = []
    code, header, _ = _run(["readelf", "-h", "--wide", path])
    problems += [f"readelf -h exit {code}"] if code else []
    problems += elf_header_problems(header, a.machine)
    code, text, _ = _run(["readelf", "-V", "--wide", path])
    problems += [f"readelf -V exit {code}"] if code else []
    problems += elf_problems(text, a.max_glibc, a.max_glibcxx, a.max_cxxabi)
    code, out, err = _run(["ldd", "-r", path])
    problems += [f"ldd exit {code}"] if code else []
    problems += ldd_problems(out + err)
    return problems, max_version(parse_version_needs(text), "GLIBC_")


def report(problems, label):
    for p in problems:
        print(f"{label}: {p}")
    return 1 if problems else 0


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("has-linux")
    p.add_argument("--root", default=".")
    p = sub.add_parser("pack")
    p.add_argument("--out", required=True)
    p.add_argument("--name", required=True)
    p.add_argument("paths", nargs="+")
    p = sub.add_parser("sums")
    p.add_argument("--out", required=True)
    p.add_argument("--from", dest="src", required=True)
    p.add_argument("names", nargs="+", help="NAME=GLOB")
    p = sub.add_parser("verify")
    p.add_argument("folder")
    p.add_argument("--expect", action="append")
    p = sub.add_parser("unpack")
    p.add_argument("tar")
    p.add_argument("dest")
    p = sub.add_parser("macos-compat")
    p.add_argument("--min", required=True)
    p.add_argument("files", nargs="+")
    p = sub.add_parser("elf")
    p.add_argument("--max-glibc", required=True)
    p.add_argument("--max-glibcxx", default=MAX_GLIBCXX)
    p.add_argument("--max-cxxabi", default=MAX_CXXABI)
    p.add_argument("--machine", choices=sorted(ELF_MACHINE), required=True)
    p.add_argument("--package-file", action="append", default=[])
    p.add_argument("files", nargs="*")
    p = sub.add_parser("simd")
    p.add_argument("--mode", choices=sorted(SIMD_ENV), required=True)
    p.add_argument("--cpuinfo", default="/proc/cpuinfo")
    p.add_argument("--machine", default=platform.machine())
    p.add_argument("command", nargs="+")
    p = sub.add_parser("doctor")
    p.add_argument("json")
    p = sub.add_parser("ios-simulator")
    p.add_argument("devices_json")
    p.add_argument("--min-ios", default=IOS_MIN)
    p = sub.add_parser("ios-results")
    p.add_argument("summary_json")
    p.add_argument("tests_json")
    p.add_argument("--xcodebuild-exit", type=int, required=True)
    a = ap.parse_args(argv)

    try:
        if a.cmd == "has-linux":
            print(f"has_linux={'true' if has_linux(a.root) else 'false'}")
            return 0
        if a.cmd == "pack":
            names = pack(a.out, a.name, a.paths)
            print(f"packed {len(names)} entries into {a.name}.tar")
            return 0
        if a.cmd == "sums":
            pairs = [n.split("=", 1) for n in a.names]
            if any(len(p) != 2 for p in pairs) or len({p[0] for p in pairs}) != len(pairs):
                raise CheckError("bad NAME=GLOB list")
            sums(a.out, a.src, dict(pairs))
            print(f"listed {len(pairs)} files")
            return 0
        if a.cmd == "verify":
            return report(verify(a.folder, a.expect), "verify")
        if a.cmd == "unpack":
            print(f"unpacked {len(unpack(a.tar, a.dest))} entries")
            return 0
        if a.cmd == "macos-compat":
            status = 0
            for f in a.files:
                (vc, vt, _), (oc, ot, _) = _run(["vtool", "-show-build", f]), _run(["otool", "-L", f])
                print(f"{os.path.basename(f)}: minos {[m for _, m in parse_minos(vt)]}, {len(parse_otool(ot))} dylibs")
                tools = ([f"vtool exit {vc}"] if vc else []) + ([f"otool exit {oc}"] if oc else [])
                status |= report(tools + macos_problems(vt, ot, a.min), os.path.basename(f))
            return status
        if a.cmd == "elf":
            files = list(a.files) + [package_file(spec) for spec in a.package_file]
            if not files:
                raise CheckError("no files")
            status = 0
            for f in files:
                problems, top = elf_file_problems(f, a)
                print(f"{os.path.basename(f)}: max GLIBC_{'.'.join(map(str, top)) if top else '-'}")
                status |= report(problems, os.path.basename(f))
            return status
        if a.cmd == "simd":
            r = subprocess.run(a.command, env=simd_env(a.mode, os.environ), stdout=subprocess.PIPE,
                               stderr=subprocess.STDOUT, text=True, errors="replace")
            log = r.stdout
            print(log, end="")
            flags = set()
            if os.path.exists(a.cpuinfo):
                with open(a.cpuinfo, encoding="utf-8", errors="replace") as f:
                    flags = cpu_flags(f.read())
            passed, failed, ignored, ran = cargo_counts(log)
            hits = branch_hits(log)[0]
            print(f"simd mode={a.mode} machine={a.machine} "
                  f"expected={expected_branch(a.mode, a.machine, flags)} "
                  f"hits={','.join(f'{b}:{hits[b]}' for b in BRANCHES) if hits else '-'} passed={passed} "
                  f"failed={failed} ignored={ignored} kernel_tests={len(ran)}/{len(KERNEL_TESTS)} "
                  f"uncovered={','.join(uncovered(a.machine, flags)) or '-'}")
            problems = simd_problems(log) + branch_problems(log, a.mode, a.machine, flags)
            return report(problems + ([f"exit {r.returncode}"] if r.returncode else []), "simd")
        if a.cmd == "doctor":
            with open(a.json, encoding="utf-8") as f:
                return report(doctor_problems(f.read()), "doctor")
        if a.cmd == "ios-simulator":
            with open(a.devices_json, encoding="utf-8") as f:
                device_type, runtime, name = ios_simulator(f.read(), a.min_ios)
            print(f"ios-simulator: {name} on {runtime}", file=sys.stderr)
            print(f"{device_type} {runtime}")
            return 0
        if a.cmd == "ios-results":
            with open(a.summary_json, encoding="utf-8") as f, open(a.tests_json, encoding="utf-8") as g:
                problems, counts, skipped = ios_results(f.read(), g.read(), a.xcodebuild_exit)
            print("ios-sim " + " ".join(f"{k}={counts.get(k)}" for k in XCRESULT_COUNTS))
            for s in skipped:
                print(f"ios-sim skipped: {s}")
            return report(problems, "ios-results")
    except (CheckError, OSError, tarfile.TarError) as e:
        print(f"{a.cmd}: {e}")
        return 1
    return 2


if __name__ == "__main__":
    sys.exit(main())
