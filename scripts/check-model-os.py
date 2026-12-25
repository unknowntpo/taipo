#!/usr/bin/env python3
"""Stops a build whose app allows an older system than a bundled Core ML model needs (Spec 054 DM8).

  scripts/check-model-os.py iOS|macOS APP_MINIMUM FOLDER...

APP_MINIMUM is what the app says (MinimumOSVersion, LSMinimumSystemVersion or the deployment target). Every *.mlmodelc
in every FOLDER counts; Core ML wrote what it needs into its metadata.json. A folder without a model, or a version that
cannot be read, is an error too. Exit status 0: all fine. 1: at least one problem, each on its own line. Python 3.9+."""
import json
import re
import sys
from pathlib import Path


def version(text):
    """(18, 0, 0) for "18", "18.0" or "18.0.0". None when it is anything else."""
    if not isinstance(text, str) or not re.fullmatch(r"[0-9]+(\.[0-9]+){0,2}", text):
        return None
    return tuple(([int(n) for n in text.split(".")] + [0, 0])[:3])


def needs(model, platform):
    """The highest version in the model's metadata.json, as written there. None when any part does not say it."""
    try:
        found = [part["availability"][platform] for part in json.loads((model / "metadata.json").read_text("utf-8"))]
    except (OSError, ValueError, TypeError, KeyError):
        return None
    return max(found, key=version) if found and all(map(version, found)) else None


def problems(platform, minimum, folders):
    app = version(minimum)
    if app is None:
        yield f"the minimum {platform} of the app is not a version: '{minimum}'"
        return
    for folder in folders:
        models = sorted(Path(folder).rglob("*.mlmodelc"))
        if not models:
            yield f"no model in {folder}"
        for model in models:
            need = needs(model, platform)
            if need is None:
                yield f"{model} does not say which {platform} it needs (metadata.json)"
            elif version(need) > app:
                yield f"{model} needs {platform} {need}, but the app allows {platform} {minimum}"


if __name__ == "__main__":
    if len(sys.argv) < 4 or sys.argv[1] not in ("iOS", "macOS"):
        sys.exit(__doc__)
    found = list(problems(sys.argv[1], sys.argv[2], sys.argv[3:]))
    for line in found:
        print("error:", line, file=sys.stderr)
    sys.exit(1 if found else 0)
