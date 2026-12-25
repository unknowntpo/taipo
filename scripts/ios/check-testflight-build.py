#!/usr/bin/env python3
"""Asks App Store Connect before and after a TestFlight upload (standard library + openssl).

  check-testflight-build.py --version 1.1 --build 2 --group NAME --testers N
      [--report | --free-at FILE | --own-export FILE | --after --notes FILE [--audience KIND] [--wait SECONDS]]
  check-testflight-build.py --print-notes FILE      (no network, no key)

Before (default): exit 0 when --build is larger than every build of --version (uploads in any state included, also
FAILED ones and numbers that an export reserved) and no upload of another version has it, the internal group NAME has exactly N testers and gets
new builds by itself, and no other group does.
--free-at FILE: the same, and it writes the time of Apple's last answer into FILE.
--own-export FILE: the same, but exactly one upload must have the number: the empty one that `xcodebuild -exportArchive`
made after the time in FILE. Transporter then fills that one. None, a second one, or anything that cannot be read is a no.
--report: the same, but it first shows every group, and at the end it tries the --after questions on the newest
internal build that is already there. It changes nothing.
After (--after): wait until Apple has processed the build, then exit 0 only when it is for internal testing
only, exactly the N testers of NAME have it, and the test notes are saved. Only --after sends anything but GET.
Exit 1 when a check fails or the answer is unknown. Exit 3 when Apple says that the upload FAILED. iOS build numbers
may restart for a new version (Apple TN2420), so only --version is compared.
The API key comes from the Keychain and stays in memory (asc_key.py). Never prints credentials.
"""
import argparse
import base64
import datetime
import email.utils
import json
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

sys.dont_write_bytecode = True  # a clean worktree stays clean
sys.path.insert(0, str(Path(__file__).resolve().parent))
import asc_key  # noqa: E402

API = "https://api.appstoreconnect.apple.com"
BUNDLE_ID = "com.unknowntpo.taipo.ios"
NOTES_LIMIT = 4000  # characters, App Store Connect
NOTES_LOCALES = ("zh-Hant", "en-US")
POLL = 30  # seconds
UPLOAD_FAILED = 3  # exit status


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


def token(key) -> str:
    now = int(time.time())
    head = b64url(json.dumps({"alg": "ES256", "kid": key.key_id, "typ": "JWT"}).encode())
    body = b64url(json.dumps({"iss": key.issuer, "iat": now, "exp": now + 600, "aud": "appstoreconnect-v1"}).encode())
    return f"{head}.{body}.{b64url(raw_signature(asc_key.sign(key, f'{head}.{body}'.encode())))}"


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


def with_zone(time: datetime.datetime) -> datetime.datetime:
    if time.tzinfo is None:  # two times without a zone can be compared, but the answer means nothing
        raise ValueError("a time without a zone")
    return time


def reserved_by_export(version: str, build: int, free_at: str, get) -> str:
    """What App Store Connect says about the empty upload that our own export made. Refused for anything else, also
    when no upload has the number: then nobody knows what Transporter would do with it.
    `free_at`: Apple's time when no upload had it. Both times are Apple's, so the clock of this Mac does not matter."""
    uploads = [u for u in all_pages(f"/v1/apps/{app_id(get)}/buildUploads?limit=200&include=build", get)
               if u["attributes"]["cfBundleVersion"] == str(build)]
    if not uploads:
        raise Refused(f"no upload has build {build}, want the empty one that our export makes")
    if len(uploads) > 1:
        raise Refused(f"{len(uploads)} uploads have build {build}, want only the one of our export")
    try:
        a, state = uploads[0]["attributes"], uploads[0]["attributes"]["state"]["state"]
        wrong = [f"its {name} is {got!r}" for name, got, want in (
            ("version", a["cfBundleShortVersionString"], version), ("platform", a["platform"], "IOS"),
            ("state", state, "AWAITING_UPLOAD"), ("uploaded date", a["uploadedDate"], None)) if got != want]
        if uploads[0]["relationships"]["build"]["data"] is not None:
            wrong.append("it has a build")
        if with_zone(datetime.datetime.fromisoformat(a["createdDate"])) < with_zone(email.utils.parsedate_to_datetime(free_at)):
            wrong.append(f"it was made before our export ({a['createdDate']})")
    except (KeyError, TypeError, ValueError, IndexError) as e:
        raise Refused(f"cannot read the upload with build {build} ({type(e).__name__})")
    if wrong:
        raise Refused(f"the upload with build {build} is not the one of our export: {'; '.join(wrong)}")
    return f"1 upload, state {state}, created {a['createdDate']}; the number was free at {free_at}"


def existing_builds(version: str, get, wanted=None, own_export=False) -> list:
    """Build numbers of `version`: the listed builds and every upload, in any state. Apple allows the number of a
    FAILED upload again; this project does not, because then two uploads have one name. For the same reason `wanted`
    also counts when an upload of another version has it. Raises ValueError for a number that is not a whole number,
    because it cannot be compared. `own_export`: uploads with the number `wanted` do not count here, because
    reserved_by_export() looks at them. A listed build with that number still counts."""
    app = app_id(get)
    listed = all_pages("/v1/builds?" + urllib.parse.urlencode(
        {"filter[app]": app, "filter[preReleaseVersion.version]": version, "sort": "-uploadedDate", "limit": 200}), get)
    uploads = all_pages(f"/v1/apps/{app}/buildUploads?limit=200", get)
    numbers = [b["attributes"]["version"] for b in listed]
    numbers += [u["attributes"]["cfBundleVersion"] for u in uploads if not own_export or u["attributes"]["cfBundleVersion"] != str(wanted)
                if u["attributes"]["cfBundleShortVersionString"] == version or u["attributes"]["cfBundleVersion"] == str(wanted)]
    for n in numbers:
        if not re.fullmatch(r"[0-9]+", str(n)):
            raise ValueError(f"build {n!r} is not a whole number")
    return sorted({int(n) for n in numbers})


class Refused(Exception):
    """App Store Connect answered, and the answer is not the wanted one."""


class UploadFailed(Refused):
    """Apple says that this upload failed: nobody can get the build."""


def test_notes(path: str) -> str:
    """The text between the first two `---` lines of the notes file."""
    parts = re.split(r"(?m)^---[ \t]*$", Path(path).read_text(encoding="utf-8"))
    text = parts[1].strip() if len(parts) >= 3 else ""
    if not text:
        raise Refused(f"no test notes between two '---' lines in {path}")
    if len(text) > NOTES_LIMIT:
        raise Refused(f"the test notes have {len(text)} characters; the limit is {NOTES_LIMIT}")
    if re.search(r"TODO|TBD|待補|待填", text):
        raise Refused(f"the test notes in {path} are not finished")
    return text


def ids(path: str, get) -> set:
    return {thing["id"] for thing in all_pages(path, get)}


def all_groups(app: str, get) -> list:
    return all_pages(f"/v1/apps/{app}/betaGroups?limit=200", get)


def check_groups(app: str, name: str, testers: int, get) -> tuple:
    """(the internal group `name`, its tester IDs, every other group). Only `name` gets new builds by itself.
    An external group may exist, but nothing may reach it."""
    groups = all_groups(app, get)
    for g in groups:
        if g["attributes"].get("isInternalGroup") not in (True, False):
            raise Refused(f"not known if group {g['attributes']['name']!r} is internal")
    wanted = [g for g in groups if g["attributes"]["name"] == name and g["attributes"]["isInternalGroup"]]
    if len(wanted) != 1:
        raise Refused(f"found {len(wanted)} internal groups named {name!r}, want 1")
    if wanted[0]["attributes"].get("hasAccessToAllBuilds") is not True:
        raise Refused(f"automatic distribution is not on for group {name!r}")
    members = ids(f"/v1/betaGroups/{wanted[0]['id']}/betaTesters?limit=200", get)
    if len(members) != testers:
        raise Refused(f"group {name!r} has {len(members)} testers, want {testers}")
    others = [g for g in groups if g["id"] != wanted[0]["id"]]
    for g in others:
        automatic, internal = g["attributes"].get("hasAccessToAllBuilds"), g["attributes"]["isInternalGroup"]
        if automatic:
            raise Refused(f"group {g['attributes']['name']!r} also gets every new build")
        # Only internal groups have this setting: for an external group the answer on 2026-12-22 was null.
        if internal and automatic is not False:
            raise Refused(f"not known if internal group {g['attributes']['name']!r} gets every new build")
    return wanted[0], members, others


def app_id(get) -> str:
    apps = get("/v1/apps?" + urllib.parse.urlencode({"filter[bundleId]": BUNDLE_ID}))["data"]
    if len(apps) != 1:
        raise LookupError(f"found {len(apps)} apps {BUNDLE_ID}, want 1")
    return apps[0]["id"]


def processed_build(app: str, version: str, build: int, get):
    """The build when Apple has processed it, None while it is not there yet."""
    found = get("/v1/builds?" + urllib.parse.urlencode(
        {"filter[app]": app, "filter[preReleaseVersion.version]": version, "filter[version]": build}))["data"]
    if not found:
        states = [(u["attributes"].get("state") or {}).get("state")
                  for u in all_pages(f"/v1/apps/{app}/buildUploads?limit=200", get)
                  if (u["attributes"]["cfBundleShortVersionString"], u["attributes"]["cfBundleVersion"]) == (version, str(build))]
        if states and set(states) == {"FAILED"}:  # no older upload has this number: existing_builds() counts FAILED ones
            raise UploadFailed("Apple could not process the upload")
        return None
    state = found[0]["attributes"]["processingState"]
    if state == "PROCESSING":
        return None
    if state != "VALID" or found[0]["attributes"].get("expired"):
        raise Refused(f"the build cannot be tested (state {state})")
    return found[0]


# --audience: what Apple says about a build of this kind (seen on 2026-12-24), and the message when it says anything else.
# In both kinds nobody outside the group can test the build: READY_FOR_BETA_SUBMISSION is "never sent to external testing".
AUDIENCES = {
    "internal": ("INTERNAL_ONLY", "NOT_APPLICABLE", "is not for internal testing only"),
    "app-store": ("APP_STORE_ELIGIBLE", "READY_FOR_BETA_SUBMISSION", "cannot go to the App Store"),
}


def check_audience(build: dict, group: dict, members: set, others: list, get, kind="internal") -> bool:
    """True when exactly `members` can test the build, False while they cannot yet. Raises when anyone else can get it."""
    wanted, external, problem = AUDIENCES[kind]
    audience = build["attributes"].get("buildAudienceType")
    if audience != wanted:
        raise Refused(f"the build {problem} (audience {audience})")
    detail = get(f"/v1/builds/{build['id']}/buildBetaDetail")["data"]["attributes"]
    if detail["externalBuildState"] != external:
        raise Refused(f"the build has an external testing state ({detail['externalBuildState']})")

    def has_build(g):
        return any(b["id"] == build["id"] for b in all_pages(f"/v1/betaGroups/{g['id']}/builds?limit=200", get))
    for g in others:
        if has_build(g):
            raise Refused(f"group {g['attributes']['name']!r} has the build")
    alone = ids(f"/v1/builds/{build['id']}/individualTesters?limit=200", get)
    if alone:
        raise Refused(f"{len(alone)} testers have the build without a group")
    listed = build_testers(build, get)
    if listed - members:
        raise Refused(f"{len(listed - members)} testers of the build are not in group {group['attributes']['name']!r}")
    # Apple does not say if this list has the testers that come from a group. Empty is therefore not a problem: the
    # group has the build. A part of the group means that Apple is not ready.
    return has_build(group) and listed in (set(), members) and detail["internalBuildState"] == "IN_BETA_TESTING"


def build_testers(build: dict, get) -> set:
    return ids("/v1/betaTesters?" + urllib.parse.urlencode({"filter[builds]": build["id"], "limit": 200}), get)


def save_notes(build_id: str, notes: str, get, send):
    path = f"/v1/builds/{build_id}/betaBuildLocalizations"
    there = {n["attributes"]["locale"]: n for n in all_pages(path, get)}
    for locale in NOTES_LOCALES:
        data = {"type": "betaBuildLocalizations", "attributes": {"whatsNew": notes}}
        old = there.get(locale)
        if old and old["attributes"].get("whatsNew") == notes:
            continue
        if old:
            send("PATCH", f"/v1/betaBuildLocalizations/{old['id']}", {"data": dict(data, id=old["id"])})
        else:
            data["attributes"]["locale"] = locale
            data["relationships"] = {"build": {"data": {"type": "builds", "id": build_id}}}
            send("POST", "/v1/betaBuildLocalizations", {"data": data})
    saved = {n["attributes"]["locale"]: n["attributes"].get("whatsNew") for n in all_pages(path, get)}
    if any(saved.get(locale) != notes for locale in NOTES_LOCALES):
        raise Refused("App Store Connect did not keep the test notes")


def before(a, get):
    _, _, others = check_groups(app_id(get), a.group, a.testers, get)
    message = conflict(a.build, existing_builds(a.version, get, a.build, a.own_export is not None))
    if message:
        raise Refused(f"Taipo {a.version}: {message} (an upload or an export already took the number)")
    # The last question before the upload is about our entry, so that its state is as new as it can be.
    own = a.own_export is not None and reserved_by_export(a.version, a.build, a.own_export, get)
    print(f"    PASS: Taipo {a.version} ({a.build}) " + (f"has only the empty upload that our export made ({own})" if own else "is free on App Store Connect"))
    print(f"    PASS: only the internal group {a.group!r} ({a.testers} testers) gets new builds, by itself; other groups: {len(others)}")


def report(a, get):
    app = app_id(get)
    words = {True: "on", False: "off"}
    for g in all_groups(app, get):
        kind = {True: "internal", False: "external"}.get(g["attributes"].get("isInternalGroup"), "unknown kind")
        count = len(ids(f"/v1/betaGroups/{g['id']}/betaTesters?limit=200", get))
        automatic = words.get(g["attributes"].get("hasAccessToAllBuilds"), "no value")
        print(f"    group {g['attributes']['name']!r}: {kind}, {count} testers, automatic distribution {automatic}")
    before(a, get)
    newest = get("/v1/builds?" + urllib.parse.urlencode({
        "filter[app]": app, "filter[buildAudienceType]": "INTERNAL_ONLY", "filter[processingState]": "VALID",
        "filter[expired]": "false", "sort": "-uploadedDate", "limit": 1}))["data"]
    if not newest:
        print("    NOTE: no earlier internal build, so the questions for after an upload were not tried")
        return
    # Not a stop: an older build may have had other testers. It shows if Apple answers these questions as expected.
    try:
        result = "PASS" if check_audience(newest[0], *check_groups(app, a.group, a.testers, get), get) else "NOT READY"
    except Refused as e:
        result = f"NOT PASSED, {e}"
    print(f"    NOTE: the questions for after an upload, tried on build {newest[0]['attributes']['version']}: {result} "
          f"(the build lists {len(build_testers(newest[0], get))} testers)")


def after(a, get, send, sleep=time.sleep):
    notes = test_notes(a.notes)
    waited, saved = 0, False
    while True:
        app = app_id(get)
        build = processed_build(app, a.version, a.build, get)
        if build:
            ready = check_audience(build, *check_groups(app, a.group, a.testers, get), get, a.audience)
            if not saved:
                save_notes(build["id"], notes, get, send)
                saved = True
            if ready:
                break
        if waited >= a.wait:
            raise Refused(f"not ready after {waited} seconds (test notes saved: {'yes' if saved else 'no'})")
        sleep(POLL)
        waited += POLL
    kind = {"internal": "is for internal testing only", "app-store": "can be submitted to the App Store, and nothing was submitted"}[a.audience]
    print(f"    PASS: Taipo {a.version} ({a.build}) {kind}; only the {a.testers} testers of {a.group!r} have it")
    print(f"    PASS: test notes saved ({len(notes)} characters, {', '.join(NOTES_LOCALES)})")


def main() -> int:
    p = argparse.ArgumentParser()
    p.add_argument("--print-notes", metavar="FILE")
    p.add_argument("--version")
    p.add_argument("--build", type=int)
    p.add_argument("--group")
    p.add_argument("--testers", type=int)
    p.add_argument("--after", action="store_true")
    p.add_argument("--report", action="store_true")
    p.add_argument("--free-at", metavar="FILE")
    p.add_argument("--own-export", metavar="FILE")
    p.add_argument("--audience", choices=list(AUDIENCES), default="internal")
    p.add_argument("--notes")
    p.add_argument("--wait", type=int, default=0)
    a = p.parse_args()
    if not a.print_notes and (None in (a.version, a.build, a.group, a.testers) or (a.after and not a.notes) or (a.after and a.report)):
        p.error("--version, --build, --group and --testers are required; --after also needs --notes, and goes without --report")
    if sum(map(bool, (a.after, a.report, a.free_at, a.own_export))) > 1:
        p.error("only one of --after, --report, --free-at and --own-export")
    keys, dates = [], []

    def send(method: str, path: str, data=None) -> dict:
        # A new token for every request: Apple can need longer to process a build than one token lives.
        if method != "GET" and not a.after:
            raise PermissionError("only --after changes something")
        if not keys:
            keys.append(asc_key.read_key())
        bearer = token(keys[0])
        request = urllib.request.Request(API + path, method=method, data=json.dumps(data).encode() if data else None,
                                         headers={"Authorization": f"Bearer {bearer}", "Content-Type": "application/json"})
        with urllib.request.urlopen(request, timeout=60) as reply:
            dates.append(reply.headers["Date"])
            return json.load(reply)

    def get(path: str) -> dict:
        return send("GET", path)

    try:
        if a.print_notes:
            print(test_notes(a.print_notes))
        elif a.after:
            after(a, get, send)
        elif a.report:
            report(a, get)
        else:
            a.own_export = a.own_export and Path(a.own_export).read_text()
            before(a, get)
            if a.free_at:
                with_zone(email.utils.parsedate_to_datetime(dates[-1]))  # no time, no file
                Path(a.free_at).write_text(dates[-1])
    except (Refused, asc_key.NoKey) as e:
        print(f"ERROR: {e}", file=sys.stderr)
        return UPLOAD_FAILED if isinstance(e, UploadFailed) else 1
    except urllib.error.HTTPError as e:
        print(f"ERROR: App Store Connect answered HTTP {e.code}; the check is not complete", file=sys.stderr)
        return 1
    except ValueError as e:  # not comparable, or an answer that cannot be read
        print(f"ERROR: cannot read the answer of App Store Connect ({e})", file=sys.stderr)
        return 1
    except Exception as e:  # no answer is not "free"
        print(f"ERROR: the check is not complete ({type(e).__name__})", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
