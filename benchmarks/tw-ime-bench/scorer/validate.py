#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Schema, manifest SHA-256, variant table, and leakage-firewall validator for TW-IME-Bench v0.1."""
from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path
from typing import Any

if __package__ in (None, ""):
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
    from scorer.normalize import (
        DEFAULT_BENCH_DIR,
        count_en_intact,
        leakage_hashes_for_text,
        load_variant_tables,
        sha256_file,
    )
else:
    from .normalize import (
        DEFAULT_BENCH_DIR,
        count_en_intact,
        leakage_hashes_for_text,
        load_variant_tables,
        sha256_file,
    )

HEX64_RE = re.compile(r"^[0-9a-f]{64}$")
SENT_ID_RE = re.compile(r"^twime-v0\.1-d[1-4]-[0-9]{4}$")
D5_ID_RE = re.compile(r"^twime-v0\.1-d5-[0-9]{4}$")

SENTENCE_REQUIRED = frozenset({
    "schema_version",
    "id",
    "split",
    "dimension",
    "subcat",
    "register",
    "left_context",
    "keys_dachen",
    "keys_dachen_trailing_space",
    "bopomofo_syllables",
    "expected",
    "acceptable_variants",
    "en_tokens",
    "tags",
    "provenance",
    "license",
    "notes",
})
D5_REQUIRED = frozenset({
    "schema_version",
    "id",
    "split",
    "dimension",
    "subcat",
    "license",
    "provenance",
    "notes",
    "steps",
})
VALID_SPLITS = frozenset({"public_dev", "sealed_holdout_a", "sealed_holdout_b"})
VALID_REGISTERS = frozenset({"chat", "formal", "technical", "diagnostic"})
VALID_D5_SUBCATS = frozenset({"ctx_bound_char", "new_entity_cross_sent", "boundary_reset", "single_forget"})
VALID_D5_OPS = frozenset({"baseline_probe", "teach", "eval_probe", "forget"})
VALID_D5_ROLES = frozenset({
    "anti_contamination_control",
    "one_shot_hit",
    "anti_contamination_check",
    "boundary_reset_check",
    "forget_restore",
    "precedence_check",
})


def validate_sentence_item(item: dict[str, Any], where: str) -> list[str]:
    errors: list[str] = []
    if not isinstance(item, dict):
        return [f"{where}: item must be a JSON object"]

    keys = set(item.keys())
    missing = SENTENCE_REQUIRED - keys
    extra = keys - SENTENCE_REQUIRED
    if missing:
        errors.append(f"{where}: missing required fields {sorted(missing)}")
    if extra:
        errors.append(f"{where}: unexpected extra fields {sorted(extra)}")
    if missing:
        return errors

    if item["schema_version"] != "0.1":
        errors.append(f"{where}: schema_version must be '0.1'")
    if not isinstance(item["id"], str) or not SENT_ID_RE.match(item["id"]):
        errors.append(f"{where}: invalid sentence id {item['id']!r}")
    if item["split"] not in VALID_SPLITS:
        errors.append(f"{where}: invalid split {item['split']!r}")
    if item["dimension"] not in ("D1", "D2", "D3", "D4"):
        errors.append(f"{where}: invalid dimension {item['dimension']!r}")
    if not isinstance(item["subcat"], str) or not item["subcat"]:
        errors.append(f"{where}: subcat must be a non-empty string")
    if item["register"] not in VALID_REGISTERS:
        errors.append(f"{where}: invalid register {item['register']!r}")
    if not isinstance(item["left_context"], str) or len(item["left_context"]) > 128:
        errors.append(f"{where}: left_context must be a string with len <= 128")
    if not isinstance(item["keys_dachen"], str) or not item["keys_dachen"]:
        errors.append(f"{where}: keys_dachen must be a non-empty string")
    if not isinstance(item["keys_dachen_trailing_space"], str) or not item["keys_dachen_trailing_space"]:
        errors.append(f"{where}: keys_dachen_trailing_space must be a non-empty string")
    if item["bopomofo_syllables"] is not None and not isinstance(item["bopomofo_syllables"], str):
        errors.append(f"{where}: bopomofo_syllables must be string or null")
    if not isinstance(item["expected"], str) or not item["expected"]:
        errors.append(f"{where}: expected must be a non-empty string")
    if item["license"] != "CC0-1.0":
        errors.append(f"{where}: license must be 'CC0-1.0'")
    if not isinstance(item["provenance"], str) or not item["provenance"]:
        errors.append(f"{where}: provenance must be a non-empty string")
    if not isinstance(item["notes"], str):
        errors.append(f"{where}: notes must be a string")

    for arr_field in ("acceptable_variants", "en_tokens", "tags"):
        val = item[arr_field]
        if not isinstance(val, list) or any(not isinstance(x, str) or not x for x in val):
            errors.append(f"{where}: {arr_field} must be a list of non-empty strings")

    # Verify every listed en_token actually appears in expected (multiset-accurate).
    if isinstance(item["en_tokens"], list) and isinstance(item["expected"], str):
        hit, tot = count_en_intact(item["en_tokens"], item["expected"], case_sensitive=True)
        if hit != tot:
            errors.append(f"{where}: en_tokens {item['en_tokens']!r} not fully present in expected {item['expected']!r}")

    return errors


def validate_d5_scenario(item: dict[str, Any], where: str) -> list[str]:
    errors: list[str] = []
    if not isinstance(item, dict):
        return [f"{where}: item must be a JSON object"]

    keys = set(item.keys())
    missing = D5_REQUIRED - keys
    extra = keys - D5_REQUIRED
    if missing:
        errors.append(f"{where}: missing required fields {sorted(missing)}")
    if extra:
        errors.append(f"{where}: unexpected extra fields {sorted(extra)}")
    if missing:
        return errors

    if item["schema_version"] != "0.1":
        errors.append(f"{where}: schema_version must be '0.1'")
    if not isinstance(item["id"], str) or not D5_ID_RE.match(item["id"]):
        errors.append(f"{where}: invalid D5 id {item['id']!r}")
    if item["split"] not in VALID_SPLITS:
        errors.append(f"{where}: invalid split {item['split']!r}")
    if item["dimension"] != "D5":
        errors.append(f"{where}: dimension must be 'D5'")
    if item["subcat"] not in VALID_D5_SUBCATS:
        errors.append(f"{where}: invalid D5 subcat {item['subcat']!r}")
    if item["license"] != "CC0-1.0":
        errors.append(f"{where}: license must be 'CC0-1.0'")
    if not isinstance(item["provenance"], str) or not item["provenance"]:
        errors.append(f"{where}: provenance must be a non-empty string")
    if not isinstance(item["notes"], str):
        errors.append(f"{where}: notes must be a string")

    steps = item["steps"]
    if not isinstance(steps, list) or len(steps) < 2:
        errors.append(f"{where}: steps must be a list of at least 2 steps")
        return errors

    allowed_step_keys = {"op", "left_context", "keys_dachen", "expected", "target_text", "role"}
    for s_idx, step in enumerate(steps):
        sw = f"{where}.steps[{s_idx}]"
        if not isinstance(step, dict):
            errors.append(f"{sw}: step must be an object")
            continue
        extra_s = set(step.keys()) - allowed_step_keys
        if extra_s:
            errors.append(f"{sw}: unexpected keys {sorted(extra_s)}")
        op = step.get("op")
        if op not in VALID_D5_OPS:
            errors.append(f"{sw}: invalid op {op!r}")
        if not isinstance(step.get("left_context"), str) or len(step["left_context"]) > 128:
            errors.append(f"{sw}: left_context must be string len <= 128")
        if not isinstance(step.get("keys_dachen"), str) or not step["keys_dachen"]:
            errors.append(f"{sw}: keys_dachen must be non-empty string")
        if op in ("baseline_probe", "eval_probe"):
            if not isinstance(step.get("expected"), str) or not step["expected"]:
                errors.append(f"{sw}: probe step requires non-empty expected")
            if step.get("role") not in VALID_D5_ROLES:
                errors.append(f"{sw}: probe step requires valid role, got {step.get('role')!r}")
        elif op in ("teach", "forget"):
            if not isinstance(step.get("target_text"), str) or not step["target_text"]:
                errors.append(f"{sw}: {op} step requires non-empty target_text")

    return errors


def validate_leakage_hashes_file(hashes_path: Path, expected_hashes: tuple[set[str], set[str], set[str]] | None = None) -> list[str]:
    errors: list[str] = []
    if not hashes_path.is_file():
        return [f"Missing leakage hashes file: {hashes_path}"]
    raw_text = hashes_path.read_text(encoding="utf-8")
    # Strict zero-raw-text check: file must be pure ASCII (no CJK or leaked raw sentences).
    if any(ord(ch) > 0x7F for ch in raw_text):
        errors.append(f"{hashes_path}: contains non-ASCII characters (potential raw text leak)")

    try:
        doc = json.loads(raw_text)
    except json.JSONDecodeError as exc:
        return [f"{hashes_path}: invalid JSON: {exc}"]

    if doc.get("contains_raw_text") is not False:
        errors.append(f"{hashes_path}: contains_raw_text MUST be boolean false")
    if doc.get("hash_algorithm") != "sha256":
        errors.append(f"{hashes_path}: hash_algorithm must be 'sha256'")
    if doc.get("license") != "CC0-1.0":
        errors.append(f"{hashes_path}: license must be 'CC0-1.0'")

    forbidden_keys = {"raw_text", "sentences", "texts", "expected", "items", "examples"}
    leaked_keys = forbidden_keys & set(doc.keys())
    if leaked_keys:
        errors.append(f"{hashes_path}: forbidden raw-text keys present: {sorted(leaked_keys)}")

    counts = doc.get("counts", {})
    for layer in ("exact_nfc_sha256", "zh_skeleton_sha256", "window10_sha256"):
        arr = doc.get(layer)
        if not isinstance(arr, list) or not arr:
            errors.append(f"{hashes_path}: {layer} must be a non-empty list")
            continue
        if counts.get(layer) != len(arr):
            errors.append(f"{hashes_path}: counts.{layer} ({counts.get(layer)}) != len ({len(arr)})")
        bad = [h for h in arr if not isinstance(h, str) or not HEX64_RE.match(h)]
        if bad:
            errors.append(f"{hashes_path}: {layer} contains {len(bad)} non-SHA256 entries")

    if expected_hashes is not None and not errors:
        exp_exact, exp_skel, exp_win10 = expected_hashes
        if set(doc["exact_nfc_sha256"]) != exp_exact:
            errors.append(f"{hashes_path}: exact_nfc_sha256 does not match current datasets")
        if set(doc["zh_skeleton_sha256"]) != exp_skel:
            errors.append(f"{hashes_path}: zh_skeleton_sha256 does not match current datasets")
        if set(doc["window10_sha256"]) != exp_win10:
            errors.append(f"{hashes_path}: window10_sha256 does not match current datasets")

    return errors


def validate_benchmark(bench_dir: Path = DEFAULT_BENCH_DIR) -> tuple[bool, list[str], dict[str, Any]]:
    errors: list[str] = []
    schema_path = bench_dir / "spec" / "schema-v0.1.json"
    manifest_path = bench_dir / "datasets" / "v0.1" / "manifest.json"
    hashes_path = bench_dir / "datasets" / "hashes" / "leakage_hashes_v0.1.json"
    pub_dev_dir = bench_dir / "datasets" / "v0.1" / "public_dev"

    if not schema_path.is_file():
        errors.append(f"Missing schema file: {schema_path}")
    else:
        try:
            schema = json.loads(schema_path.read_text(encoding="utf-8"))
            if "$defs" not in schema or "sentence_item" not in schema["$defs"] or "personalization_scenario" not in schema["$defs"]:
                errors.append(f"{schema_path}: missing required $defs")
        except json.JSONDecodeError as exc:
            errors.append(f"{schema_path}: invalid JSON: {exc}")

    # Validate variant tables
    tables = None
    try:
        tables = load_variant_tables(
            bench_dir / "tables" / "tw_moe_variants_char.tsv",
            bench_dir / "tables" / "tw_moe_variants_word.tsv",
        )
    except Exception as exc:
        errors.append(f"Variant tables validation failed: {exc}")

    if not manifest_path.is_file():
        errors.append(f"Missing manifest: {manifest_path}")
        return False, errors, {}

    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    manifest_files: dict[str, Any] = manifest.get("files", {})

    # Ensure every JSONL in public_dev is registered in manifest
    disk_files = sorted(f"public_dev/{p.name}" for p in pub_dev_dir.glob("*.jsonl"))
    if sorted(manifest_files.keys()) != disk_files:
        errors.append(f"Manifest file list {sorted(manifest_files.keys())} != disk {disk_files}")

    seen_ids: set[str] = set()
    total_items = 0
    exact_set: set[str] = set()
    skel_set: set[str] = set()
    win10_set: set[str] = set()
    file_counts: dict[str, int] = {}

    for rel_path, meta in sorted(manifest_files.items()):
        fpath = bench_dir / "datasets" / "v0.1" / rel_path
        if not fpath.is_file():
            errors.append(f"Missing dataset file listed in manifest: {fpath}")
            continue
        actual_sha = sha256_file(fpath)
        if actual_sha != meta.get("sha256"):
            errors.append(f"{rel_path}: sha256 mismatch (manifest={meta.get('sha256')}, actual={actual_sha})")
        if fpath.stat().st_size != meta.get("bytes"):
            errors.append(f"{rel_path}: byte size mismatch (manifest={meta.get('bytes')}, actual={fpath.stat().st_size})")

        count = 0
        with fpath.open("r", encoding="utf-8") as f:
            for line_no, raw in enumerate(f, 1):
                line = raw.strip()
                if not line:
                    errors.append(f"{rel_path}:{line_no}: empty line in JSONL")
                    continue
                where = f"{rel_path}:{line_no}"
                try:
                    obj = json.loads(line)
                except json.JSONDecodeError as exc:
                    errors.append(f"{where}: invalid JSON: {exc}")
                    continue
                count += 1
                total_items += 1
                item_id = obj.get("id")
                if item_id in seen_ids:
                    errors.append(f"{where}: duplicate item id {item_id!r}")
                elif isinstance(item_id, str):
                    seen_ids.add(item_id)

                dim = obj.get("dimension")
                if dim == "D5":
                    errors.extend(validate_d5_scenario(obj, where))
                    for st in obj.get("steps", []):
                        for field in ("expected", "target_text"):
                            val = st.get(field)
                            if isinstance(val, str) and len(val) >= 2:
                                ex, sk, ws = leakage_hashes_for_text(val)
                                exact_set.add(ex)
                                skel_set.add(sk)
                                win10_set.update(ws)
                        ctx = st.get("left_context", "")
                        tgt = st.get("target_text", "")
                        if isinstance(ctx, str) and ctx and isinstance(tgt, str) and tgt:
                            ex, sk, ws = leakage_hashes_for_text(ctx + tgt)
                            exact_set.add(ex)
                            skel_set.add(sk)
                            win10_set.update(ws)
                else:
                    errors.extend(validate_sentence_item(obj, where))
                    for t in [obj.get("expected", ""), *obj.get("acceptable_variants", []), obj.get("left_context", "")]:
                        if isinstance(t, str) and t:
                            ex, sk, ws = leakage_hashes_for_text(t)
                            exact_set.add(ex)
                            skel_set.add(sk)
                            win10_set.update(ws)

        file_counts[rel_path] = count
        if count != meta.get("count"):
            errors.append(f"{rel_path}: count mismatch (manifest={meta.get('count')}, actual={count})")

    if total_items != manifest.get("total_items"):
        errors.append(f"manifest total_items ({manifest.get('total_items')}) != actual ({total_items})")

    # Verify table SHA-256 in manifest
    for rel_t, tmeta in manifest.get("tables", {}).items():
        tpath = bench_dir / rel_t
        if not tpath.is_file():
            errors.append(f"Missing table listed in manifest: {tpath}")
            continue
        actual_sha = sha256_file(tpath)
        if actual_sha != tmeta.get("sha256"):
            errors.append(f"{rel_t}: sha256 mismatch (manifest={tmeta.get('sha256')}, actual={actual_sha})")

    # Verify leakage hashes firewall file
    errors.extend(validate_leakage_hashes_file(hashes_path, expected_hashes=(exact_set, skel_set, win10_set)))

    summary = {
        "ok": len(errors) == 0,
        "total_items": total_items,
        "files": file_counts,
        "scorer_sig": tables.scorer_sig() if tables else None,
        "hashes": {
            "exact_nfc_sha256": len(exact_set),
            "zh_skeleton_sha256": len(skel_set),
            "window10_sha256": len(win10_set),
        },
        "error_count": len(errors),
    }
    return len(errors) == 0, errors, summary


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="Validate TW-IME-Bench v0.1 datasets, manifest, tables, and leakage hashes.")
    ap.add_argument("--bench-dir", type=Path, default=DEFAULT_BENCH_DIR, help="Path to tw-ime-bench root directory")
    args = ap.parse_args(argv)

    ok, errors, summary = validate_benchmark(args.bench_dir)
    print(json.dumps(summary, ensure_ascii=False, indent=2))
    if not ok:
        for err in errors:
            print(f"ERROR: {err}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
