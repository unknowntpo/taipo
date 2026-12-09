#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Track A Headless JSONL Adapter for Taipo (`taipo-key2text`, `taipo`, and `--mock`).

Implements the TW-IME-Bench v0.1 Track A JSONL protocol (`init`, `decode`, `learn`,
`forget`, `stats`) over stdin/stdout with strict clean-isolation enforcement
(`--user-dict /tmp/nonexistent-taipo-dict.json`).
"""
from __future__ import annotations

import argparse
import json
import os
import resource
import subprocess
import sys
import time
import unicodedata
from pathlib import Path
from typing import Any, TextIO

DEFAULT_CLEAN_USER_DICT = "/tmp/nonexistent-taipo-dict.json"
FORBIDDEN_USER_DICT_FRAGMENTS = (
    "application support/taipo/user.json",
    "taipo/user.json",
    "voice-hotwords.txt",
)


def validate_clean_user_dict(user_dict: str, isolation: str = "clean_no_user_dict") -> str:
    """Enforce that clean evaluation runs never touch personal user dictionaries."""
    if not user_dict or not user_dict.strip():
        raise ValueError("user_dict path must be non-empty")
    normalized = user_dict.replace("\\", "/").lower()
    if isolation == "clean_no_user_dict":
        for forbidden in FORBIDDEN_USER_DICT_FRAGMENTS:
            if forbidden in normalized:
                raise ValueError(
                    f"Refusing personal dictionary path {user_dict!r} under isolation={isolation!r}; "
                    f"use {DEFAULT_CLEAN_USER_DICT!r}"
                )
    return user_dict


def _is_cjk(ch: str) -> bool:
    o = ord(ch)
    return 0x4E00 <= o <= 0x9FFF or 0x3400 <= o <= 0x4DBF


def _extract_cjk_context_suffix(left_context: str) -> str:
    """Return up to 2 trailing CJK chars if left_context ends cleanly in CJK (else '')."""
    if not left_context:
        return ""
    last = left_context[-1]
    if not _is_cjk(last):
        # Punctuation or ASCII resets context boundary.
        return ""
    chars: list[str] = []
    for ch in reversed(left_context):
        if _is_cjk(ch):
            chars.append(ch)
            if len(chars) == 2:
                break
        else:
            break
    return "".join(reversed(chars))


def _is_single_syllable(keys: str) -> bool:
    # Count Zhuyin tone terminators (space, 3, 4, 6, 7) to distinguish single- vs multi-syllable.
    terminators = sum(1 for ch in keys if ch in " 3467")
    return terminators <= 1


class BaseTrackAAdapter:
    """Base JSONL dispatcher for Track A adapters."""

    def handle_request(self, req: dict[str, Any]) -> dict[str, Any]:
        cmd = req.get("cmd")
        if cmd == "init":
            return self.cmd_init(req)
        if cmd == "decode":
            return self.cmd_decode(req)
        if cmd == "learn":
            return self.cmd_learn(req)
        if cmd == "forget":
            return self.cmd_forget(req)
        if cmd == "stats":
            return self.cmd_stats(req)
        return {"ok": False, "error": f"unknown cmd: {cmd!r}"}

    def cmd_init(self, req: dict[str, Any]) -> dict[str, Any]:
        raise NotImplementedError

    def cmd_decode(self, req: dict[str, Any]) -> dict[str, Any]:
        raise NotImplementedError

    def cmd_learn(self, req: dict[str, Any]) -> dict[str, Any]:
        return {"ok": False, "unsupported": True}

    def cmd_forget(self, req: dict[str, Any]) -> dict[str, Any]:
        return {"ok": False, "unsupported": True}

    def cmd_stats(self, req: dict[str, Any]) -> dict[str, Any]:
        ru = resource.getrusage(resource.RUSAGE_SELF)
        # macOS reports ru_maxrss in bytes; Linux reports KiB.
        rss_mib = ru.ru_maxrss / (1024.0 * 1024.0) if sys.platform == "darwin" else ru.ru_maxrss / 1024.0
        return {
            "ok": True,
            "peak_phys_footprint_mib": round(rss_mib, 2),
            "peak_rss_mib": round(rss_mib, 2),
        }

    def serve(self, stdin: TextIO = sys.stdin, stdout: TextIO = sys.stdout) -> int:
        for raw in stdin:
            line = raw.strip()
            if not line:
                continue
            try:
                req = json.loads(line)
            except json.JSONDecodeError as exc:
                resp = {"ok": False, "error": f"invalid json: {exc}"}
            else:
                if not isinstance(req, dict):
                    resp = {"ok": False, "error": "request must be a JSON object"}
                else:
                    try:
                        resp = self.handle_request(req)
                    except Exception as exc:
                        resp = {"ok": False, "error": str(exc)}
            stdout.write(json.dumps(resp, ensure_ascii=False) + "\n")
            stdout.flush()
        return 0


class TaipoKey2TextAdapter(BaseTrackAAdapter):
    """Track A adapter wrapping `taipo-key2text` with mandatory clean-isolation metadata."""

    def __init__(
        self,
        binary: str = "taipo-key2text",
        model_dir: str = "",
        compute_units: str = "cpuOnly",
        space_fix: bool = True,
        user_dict: str = DEFAULT_CLEAN_USER_DICT,
        pass_user_dict_arg: bool = False,
        version: str = "taipo-key2text",
    ) -> None:
        self.binary = binary
        self.model_dir = model_dir
        self.compute_units = compute_units
        self.space_fix = space_fix
        self.user_dict = validate_clean_user_dict(user_dict, isolation="clean_no_user_dict")
        self.pass_user_dict_arg = pass_user_dict_arg
        self.version = version
        self.top_k = 4
        self.isolation = "clean_no_user_dict"
        self.decoded_count = 0

    def build_command(self, keys: str, top_k: int) -> list[str]:
        beam = max(1, min(4, int(top_k)))
        cmd = [
            self.binary,
            "convert",
            self.model_dir,
            keys,
            "--beam",
            str(beam),
            "--compute-units",
            self.compute_units,
            "--space-fix" if self.space_fix else "--no-space-fix",
        ]
        if self.pass_user_dict_arg:
            cmd.extend(["--user-dict", self.user_dict])
        return cmd

    def build_env(self) -> dict[str, str]:
        env = dict(os.environ)
        env["TAIPO_USER_DICT"] = self.user_dict
        return env

    @staticmethod
    def parse_convert_output(stdout: str, top_k: int) -> list[str]:
        lines = [ln.rstrip("\r\n") for ln in stdout.splitlines() if ln.strip()]
        if not lines:
            return []
        candidates: list[str] = []
        for ln in lines:
            if ln.startswith("#") and "\t" in ln:
                parts = ln.split("\t", 2)
                if len(parts) == 3:
                    candidates.append(parts[2])
                    continue
            candidates.append(ln)
        return candidates[:top_k]

    def cmd_init(self, req: dict[str, Any]) -> dict[str, Any]:
        self.isolation = req.get("isolation", "clean_no_user_dict")
        self.user_dict = validate_clean_user_dict(self.user_dict, isolation=self.isolation)
        self.top_k = max(1, min(4, int(req.get("top_k", 4))))
        disk_mib = 0.0
        if self.model_dir and Path(self.model_dir).exists():
            p = Path(self.model_dir)
            total_b = p.stat().st_size if p.is_file() else sum(f.stat().st_size for f in p.rglob("*") if f.is_file())
            disk_mib = round(total_b / (1024.0 * 1024.0), 2)
        return {
            "ok": True,
            "ime": "taipo-key2text",
            "version": self.version,
            "disk_mib": disk_mib,
            "cold_load_ms": 0.0,
            "supports_context": False,
            "supports_learn": False,
            "isolation": self.isolation,
            "user_dict": self.user_dict,
        }

    def cmd_decode(self, req: dict[str, Any]) -> dict[str, Any]:
        item_id = req.get("id", "")
        keys = req.get("keys", "")
        top_k = max(1, min(4, int(req.get("top_k", self.top_k))))
        if not self.model_dir:
            return {"ok": False, "id": item_id, "error": "model_dir is required for key2text mode"}
        cmd = self.build_command(keys, top_k)
        t0 = time.perf_counter()
        proc = subprocess.run(
            cmd,
            env=self.build_env(),
            capture_output=True,
            text=True,
            check=False,
        )
        latency_ms = round((time.perf_counter() - t0) * 1000.0, 2)
        if proc.returncode != 0:
            return {
                "ok": False,
                "id": item_id,
                "error": proc.stderr.strip() or f"exit {proc.returncode}",
                "latency_ms": latency_ms,
            }
        self.decoded_count += 1
        return {
            "ok": True,
            "id": item_id,
            "candidates": self.parse_convert_output(proc.stdout, top_k),
            "latency_ms": latency_ms,
            "latency_model": "whole_sentence_once",
        }

    def cmd_stats(self, req: dict[str, Any]) -> dict[str, Any]:
        base = super().cmd_stats(req)
        base["decoded_count"] = self.decoded_count
        return base


class TaipoRuleCLIAdapter(BaseTrackAAdapter):
    """Track A adapter wrapping `taipo` rule CLI with mandatory `--user-dict /tmp/nonexistent-taipo-dict.json`."""

    def __init__(
        self,
        binary: str = "taipo",
        user_dict: str = DEFAULT_CLEAN_USER_DICT,
        version: str = "taipo-rule-cli",
    ) -> None:
        self.binary = binary
        self.user_dict = validate_clean_user_dict(user_dict, isolation="clean_no_user_dict")
        self.version = version
        self.top_k = 4
        self.isolation = "clean_no_user_dict"
        self.decoded_count = 0

    def build_command(self, keys: str) -> list[str]:
        return [self.binary, "query", keys, "--user-dict", self.user_dict]

    @staticmethod
    def parse_query_output(stdout: str, top_k: int) -> list[str]:
        out: list[str] = []
        for raw in stdout.splitlines():
            line = raw.strip()
            if not line:
                continue
            if ". " in line and line.split(". ", 1)[0].isdigit():
                out.append(line.split(". ", 1)[1])
            else:
                out.append(line)
        return out[:top_k]

    def cmd_init(self, req: dict[str, Any]) -> dict[str, Any]:
        self.isolation = req.get("isolation", "clean_no_user_dict")
        self.user_dict = validate_clean_user_dict(self.user_dict, isolation=self.isolation)
        self.top_k = max(1, int(req.get("top_k", 4)))
        return {
            "ok": True,
            "ime": "taipo-rule",
            "version": self.version,
            "disk_mib": 0.0,
            "cold_load_ms": 0.0,
            "supports_context": False,
            "supports_learn": False,
            "isolation": self.isolation,
            "user_dict": self.user_dict,
        }

    def cmd_decode(self, req: dict[str, Any]) -> dict[str, Any]:
        item_id = req.get("id", "")
        keys = req.get("keys", "")
        top_k = max(1, int(req.get("top_k", self.top_k)))
        t0 = time.perf_counter()
        proc = subprocess.run(self.build_command(keys), capture_output=True, text=True, check=False)
        latency_ms = round((time.perf_counter() - t0) * 1000.0, 2)
        if proc.returncode != 0:
            return {"ok": False, "id": item_id, "error": proc.stderr.strip() or f"exit {proc.returncode}"}
        self.decoded_count += 1
        return {
            "ok": True,
            "id": item_id,
            "candidates": self.parse_query_output(proc.stdout, top_k),
            "latency_ms": latency_ms,
            "latency_model": "whole_sentence_once",
        }

    def cmd_stats(self, req: dict[str, Any]) -> dict[str, Any]:
        base = super().cmd_stats(req)
        base["decoded_count"] = self.decoded_count
        return base


class MockTaipoAdapter(BaseTrackAAdapter):
    """Lightweight in-memory Track A mock adapter for deterministic unit testing (D1-D5)."""

    DEFAULT_LEXICON: dict[str, list[str]] = {
        "wj06": ["團", "糰", "摶"],
        "ru4": ["記", "季", "寄"],
        "g4cl3": ["示好", "嗜好"],
        "w8 y94": ["他在", "她在"],
        "xup6aj4t/6": ["林木成", "林沐辰"],
        "ul4ej; ": ["要光", "曜光"],
        "fu/ x06": ["青藍", "青嵐"],
    }

    def __init__(
        self,
        responses: dict[str, list[str]] | None = None,
        user_dict: str = DEFAULT_CLEAN_USER_DICT,
    ) -> None:
        self.responses = dict(self.DEFAULT_LEXICON)
        if responses:
            self.responses.update(responses)
        self.user_dict = validate_clean_user_dict(user_dict, isolation="clean_no_user_dict")
        # Personalization stores: (ctx_suffix, keys) -> target_text
        self._ctx2: dict[tuple[str, str], str] = {}
        self._ctx1: dict[tuple[str, str], str] = {}
        self._global: dict[str, str] = {}
        self.decoded_count = 0
        self.top_k = 4

    def cmd_init(self, req: dict[str, Any]) -> dict[str, Any]:
        isolation = req.get("isolation", "clean_no_user_dict")
        self.user_dict = validate_clean_user_dict(self.user_dict, isolation=isolation)
        self.top_k = max(1, int(req.get("top_k", 4)))
        if isolation == "clean_no_user_dict":
            self._ctx2.clear()
            self._ctx1.clear()
            self._global.clear()
        return {
            "ok": True,
            "ime": "taipo-mock",
            "version": "mock-0.1",
            "disk_mib": 0.0,
            "cold_load_ms": 0.1,
            "supports_context": True,
            "supports_learn": True,
            "isolation": isolation,
            "user_dict": self.user_dict,
        }

    def cmd_learn(self, req: dict[str, Any]) -> dict[str, Any]:
        keys = req.get("keys", "")
        target = unicodedata.normalize("NFC", req.get("target_text", ""))
        ctx = _extract_cjk_context_suffix(req.get("left_context", ""))
        if not keys or not target:
            return {"ok": False, "error": "keys and target_text required"}
        if len(ctx) >= 2:
            self._ctx2[(ctx[-2:], keys)] = target
            self._ctx1[(ctx[-1:], keys)] = target
        elif len(ctx) == 1:
            self._ctx1[(ctx, keys)] = target
        if not _is_single_syllable(keys) or (not ctx and not req.get("left_context", "").isascii()):
            # Multi-syllable words support global fallback; single-syllable after ASCII does not store global.
            if not _is_single_syllable(keys):
                if not ctx:
                    self._global[keys] = target
                else:
                    self._global.setdefault(keys, target)
        return {"ok": True}

    def cmd_forget(self, req: dict[str, Any]) -> dict[str, Any]:
        keys = req.get("keys", "")
        target = unicodedata.normalize("NFC", req.get("target_text", ""))
        ctx = _extract_cjk_context_suffix(req.get("left_context", ""))
        if len(ctx) >= 2 and self._ctx2.get((ctx[-2:], keys)) == target:
            del self._ctx2[(ctx[-2:], keys)]
        if len(ctx) >= 1 and self._ctx1.get((ctx[-1:], keys)) == target:
            del self._ctx1[(ctx[-1:], keys)]
        if self._global.get(keys) == target:
            del self._global[keys]
        return {"ok": True}

    def cmd_decode(self, req: dict[str, Any]) -> dict[str, Any]:
        item_id = req.get("id", "")
        keys = req.get("keys", "")
        left_context = req.get("left_context", "")
        top_k = max(1, int(req.get("top_k", self.top_k)))
        ctx = _extract_cjk_context_suffix(left_context)

        base_cands = list(self.responses.get(keys, [keys]))

        learned: str | None = None
        if len(ctx) >= 2 and (ctx[-2:], keys) in self._ctx2:
            learned = self._ctx2[(ctx[-2:], keys)]
        elif len(ctx) >= 1 and (ctx[-1:], keys) in self._ctx1:
            learned = self._ctx1[(ctx[-1:], keys)]
        elif not _is_single_syllable(keys) and keys in self._global:
            learned = self._global[keys]

        if learned is not None:
            cands = [learned] + [c for c in base_cands if c != learned]
        else:
            cands = base_cands

        self.decoded_count += 1
        return {
            "ok": True,
            "id": item_id,
            "candidates": cands[:top_k],
            "latency_ms": 0.05,
            "latency_model": "whole_sentence_once",
        }

    def cmd_stats(self, req: dict[str, Any]) -> dict[str, Any]:
        base = super().cmd_stats(req)
        base["decoded_count"] = self.decoded_count
        return base


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="TW-IME-Bench Track A Headless Adapter for Taipo.")
    ap.add_argument("--mock", action="store_true", help="Run lightweight in-memory mock adapter (for unit testing)")
    ap.add_argument("--mode", choices=("key2text", "rule"), default="key2text", help="Taipo CLI backend mode")
    ap.add_argument("--binary", default=None, help="Path to taipo-key2text or taipo binary")
    ap.add_argument("--model-dir", default="", help="Path to Key2Text CoreML model directory (for key2text mode)")
    ap.add_argument("--compute-units", default="cpuOnly", choices=("cpuOnly", "cpuAndNeuralEngine"))
    ap.add_argument("--no-space-fix", action="store_true", help="Disable ASCII space restoration")
    ap.add_argument(
        "--user-dict",
        default=DEFAULT_CLEAN_USER_DICT,
        help=f"Isolated user dictionary path (default: {DEFAULT_CLEAN_USER_DICT})",
    )
    ap.add_argument(
        "--pass-user-dict-arg",
        action="store_true",
        help="Pass --user-dict flag on key2text argv (for custom wrappers accepting --user-dict)",
    )
    args = ap.parse_args(argv)

    if args.mock:
        adapter: BaseTrackAAdapter = MockTaipoAdapter(user_dict=args.user_dict)
    elif args.mode == "rule":
        adapter = TaipoRuleCLIAdapter(
            binary=args.binary or "taipo",
            user_dict=args.user_dict,
        )
    else:
        adapter = TaipoKey2TextAdapter(
            binary=args.binary or "taipo-key2text",
            model_dir=args.model_dir,
            compute_units=args.compute_units,
            space_fix=not args.no_space_fix,
            user_dict=args.user_dict,
            pass_user_dict_arg=args.pass_user_dict_arg,
        )
    return adapter.serve()


if __name__ == "__main__":
    sys.exit(main())
