#!/usr/bin/env python3
"""Stops an upload whose build number App Store Connect already has (standard library + openssl).

  ASC_API_KEY_ID=… ASC_API_ISSUER_ID=… check-testflight-build.py --version 1.1 --build 2 --key AuthKey.p8

Exit 0 when --build is larger than every build of --version (uploads that Apple is still processing
included), 1 when it is not (the next free number is printed) or when the answer is unknown. iOS build
numbers may restart for a new version (Apple TN2420), so only --version is compared. Never prints credentials.
"""
import argparse
import base64
import json
import os
import re
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

API = "https://api.appstoreconnect.apple.com"
BUNDLE_ID = "com.unknowntpo.taipo.ios"


def conflict(build: int, existing: list):
    """None when `build` is free, else the message with the next free number."""
    if not existing or build > max(existing):
        return None
    return f"build {build} is not larger than the latest build {max(existing)}; use {max(existing) + 1}"


def b64url(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


def raw_signature(der: bytes) -> bytes:
    """ECDSA P-256 DER `SEQUENCE { r, s }` -> the 64-byte r || s a JWT carries."""
    out, at = b"", 2
    for _ in range(2):
        length = der[at + 1]
        out += der[at + 2:at + 2 + length].lstrip(b"\0").rjust(32, b"\0")
        at += 2 + length
    return out


def token(key_id: str, issuer: str, key_path: str) -> str:
    now = int(time.time())
    head = b64url(json.dumps({"alg": "ES256", "kid": key_id, "typ": "JWT"}).encode())
    body = b64url(json.dumps({"iss": issuer, "iat": now, "exp": now + 600, "aud": "appstoreconnect-v1"}).encode())
    signed = subprocess.run(["openssl", "dgst", "-sha256", "-sign", key_path], input=f"{head}.{body}".encode(),
                            capture_output=True, check=True).stdout
    return f"{head}.{body}.{b64url(raw_signature(signed))}"


def all_pages(path: str, get) -> list:
    """The `data` of `path` and of every page after it."""
    data = []
    while path:
        reply = get(path)
        data += reply["data"]
        path = (reply.get("links") or {}).get("next")
        if path and path.startswith("https://"):
            if not path.startswith(API + "/"):
                raise ValueError("the next page is on another host")
            path = path[len(API):]
    return data


def existing_builds(version: str, get) -> list:
    """Build numbers of `version`: the listed builds and the uploads still being processed. Raises
    ValueError for a number that is not a whole number, because it cannot be compared."""
    apps = get("/v1/apps?" + urllib.parse.urlencode({"filter[bundleId]": BUNDLE_ID}))["data"]
    if not apps:
        raise LookupError(f"no app {BUNDLE_ID}")
    app = apps[0]["id"]
    listed = all_pages("/v1/builds?" + urllib.parse.urlencode(
        {"filter[app]": app, "filter[preReleaseVersion.version]": version, "sort": "-uploadedDate", "limit": 200}), get)
    uploads = all_pages(f"/v1/apps/{app}/buildUploads?limit=200", get)
    numbers = [b["attributes"]["version"] for b in listed]
    numbers += [u["attributes"]["cfBundleVersion"] for u in uploads
                if u["attributes"]["cfBundleShortVersionString"] == version
                and (u["attributes"].get("state") or {}).get("state") != "FAILED"]
    for n in numbers:
        if not re.fullmatch(r"[0-9]+", str(n)):
            raise ValueError(f"build {n!r} is not a whole number")
    return sorted({int(n) for n in numbers})


def main() -> int:
    p = argparse.ArgumentParser()
    p.add_argument("--version", required=True)
    p.add_argument("--build", required=True, type=int)
    p.add_argument("--key", required=True)
    a = p.parse_args()
    try:
        bearer = token(os.environ["ASC_API_KEY_ID"], os.environ["ASC_API_ISSUER_ID"], a.key)

        def get(path: str) -> dict:
            request = urllib.request.Request(API + path, headers={"Authorization": f"Bearer {bearer}"})
            with urllib.request.urlopen(request, timeout=60) as reply:
                return json.load(reply)

        existing = existing_builds(a.version, get)
    except urllib.error.HTTPError as e:
        print(f"ERROR: App Store Connect answered HTTP {e.code}; the build number is not checked, so nothing is uploaded",
              file=sys.stderr)
        return 1
    except ValueError as e:  # not comparable, or an answer that cannot be read
        print(f"ERROR: cannot check the build number ({e}), so nothing is uploaded", file=sys.stderr)
        return 1
    except Exception as e:  # no answer is not "free"
        print(f"ERROR: cannot check the build number ({type(e).__name__}), so nothing is uploaded", file=sys.stderr)
        return 1
    message = conflict(a.build, existing)
    if message:
        print(f"ERROR: Taipo {a.version}: {message} (CURRENT_PROJECT_VERSION in iOS/project.yml)", file=sys.stderr)
        return 1
    print(f"    PASS: Taipo {a.version} ({a.build}) is free on App Store Connect")
    return 0


if __name__ == "__main__":
    sys.exit(main())
