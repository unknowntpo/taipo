#!/usr/bin/env python3
"""Spec 050 Behavior 7 (MB38): which Key2Text model scripts/release-macos-dmg.sh ships, and whether it is that model.

  release_model.py [--root DIR] pin
      Print two lines: the model folder and the expected SHA-256 of the KeyEncoder weights.
      Private checkout (it has private/): both come from private/release/macos-model.env. Without that file, or when
      KEY2TEXT_MODEL_DIR or EXPECTED_KEY2TEXT_ENCODER_SHA256 is already set to something else, it fails.
      Any other checkout: the two variables, or key2text-int4 in your own Taipo folder and no expected SHA-256.
  release_model.py [--root DIR] verify MODEL_DIR [--bundled COPY]
      Compare every file of MODEL_DIR, both decoders included, with private/release/model-manifests/<name>.sha256.
      A changed, missing or extra file and a symlink fail. With --bundled, also check COPY, the model inside a built
      app: it must be the same model, except that coreml_config.json lost its display_name. Without private/ there
      is no list to compare with; verify says so and passes.
Standard library only.
"""
import argparse
import hashlib
import json
import os
import re
import subprocess
import sys
from pathlib import Path

NAMES = ("KEY2TEXT_MODEL_DIR", "EXPECTED_KEY2TEXT_ENCODER_SHA256")
CONFIG = "coreml_config.json"
LINE = re.compile(r"([0-9a-f]{64})  (\S.*)")


def pin(root):
    given = {name: os.environ.get(name, "") for name in NAMES}
    if not (root / "private").is_dir():
        default = os.path.join(os.path.expanduser("~"), "Library/Application Support/Taipo/models/key2text-int4")
        return given[NAMES[0]] or default, given[NAMES[1]]
    pinned_file = root / "private/release/macos-model.env"
    if not pinned_file.is_file():
        sys.exit(f"{pinned_file} is missing: this release has no pinned model")
    clean = {k: v for k, v in os.environ.items() if k not in NAMES}
    script = 'set -eu; source "$1"; printf "%s\\n%s\\n" "$KEY2TEXT_MODEL_DIR" "$EXPECTED_KEY2TEXT_ENCODER_SHA256"'
    result = subprocess.run(["bash", "-c", script, "bash", str(pinned_file)], env=clean, capture_output=True, text=True)
    values = result.stdout.splitlines()
    if result.returncode or len(values) != 2 or not all(values):
        sys.exit(f"{pinned_file} does not set both {' and '.join(NAMES)}: {result.stderr.strip()}")
    for name, value in zip(NAMES, values):
        if given[name] and given[name] != value:
            sys.exit(f"{name} is set to {given[name]}, but this release pins {value}.\n"
                     f"Unset it, or change {pinned_file} in a commit.")
    return tuple(values)


def files_in(folder):
    """Relative path -> SHA-256 of every file. A symlink fails: its target can change after the check."""
    if not folder.is_dir():
        sys.exit(f"model folder missing: {folder}")
    found = {}
    for path in sorted(folder.rglob("*")):
        if path.is_symlink():
            sys.exit(f"symlink in the model folder: {path}")
        if path.is_file():
            found[path.relative_to(folder).as_posix()] = hashlib.sha256(path.read_bytes()).hexdigest()
    return found


def read_manifest(path):
    if not path.is_file():
        sys.exit(f"no file list for this model: {path}")
    listed = {}
    for line in path.read_text(encoding="utf-8").splitlines():
        match = LINE.fullmatch(line)
        if not match or match[2] in listed:
            sys.exit(f"{path}: bad line: {line}")
        listed[match[2]] = match[1]
    if CONFIG not in listed:
        sys.exit(f"{path}: {CONFIG} is not in the list")
    return listed


def problems(folder, listed, found):
    bad = [f"missing: {p}" for p in sorted(listed.keys() - found.keys())]
    bad += [f"not in the list: {p}" for p in sorted(found.keys() - listed.keys())]
    bad += [f"changed: {p}" for p in sorted(listed.keys() & found.keys()) if listed[p] != found[p]]
    return [f"{folder}: {p}" for p in bad]


def read_config(folder):
    try:
        return json.loads((folder / CONFIG).read_text(encoding="utf-8"))
    except ValueError as error:
        sys.exit(f"{folder / CONFIG} is unreadable: {error}")


def verify(root, model, bundled):
    if not (root / "private").is_dir():
        print("no private/ in this checkout: the model files are not compared with a list")
        return
    listed = read_manifest(root / "private/release/model-manifests" / f"{model.name}.sha256")
    bad = problems(model, listed, files_in(model))
    if bundled and not bad:
        found = files_in(bundled)
        if CONFIG in found:
            source, shipped = read_config(model), read_config(bundled)
            if "display_name" in shipped:
                bad.append(f"{bundled}: {CONFIG} still has display_name")
            source.pop("display_name", None)
            if shipped == source:
                found[CONFIG] = listed[CONFIG]
        bad += problems(bundled, listed, found)
    if bad:
        sys.exit("the model is not the one in the list:\n" + "\n".join(bad))
    print(f"{model.name}: all {len(listed)} files match the list" + (", also in the app" if bundled else ""))


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parent.parent)
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("pin")
    check = commands.add_parser("verify")
    check.add_argument("model", type=Path)
    check.add_argument("--bundled", type=Path)
    args = parser.parse_args()
    if args.command == "pin":
        print("\n".join(pin(args.root)))
    else:
        verify(args.root, args.model, args.bundled)


if __name__ == "__main__":
    main()
