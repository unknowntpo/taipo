#!/usr/bin/env python3
"""The one place that reads the App Store Connect API key (standard library + openssl).

The key stays in the login Keychain: items taipo.asc.key_id, taipo.asc.issuer_id and taipo.asc.p8_b64.

  asc_key.py run --folder DIR --log FILE --limit SECONDS [--same FILE SHA256] -- COMMAND...

For a tool that takes the key only as a file. `run` writes the key into DIR/private_keys (mode 700), starts COMMAND
in DIR, and deletes the key as soon as COMMAND ends, fails, is stopped or needs more than SECONDS. In COMMAND,
@KEY_ID@, @ISSUER_ID@ and @KEY_FILE@ stand for the real values. FILE gets the output without the key and without
tokens; the full output is deleted. With --same, COMMAND starts only when FILE still has this SHA-256. That is checked
after the Keychain has answered, because a person can need minutes to allow it.
Exit status: 0 COMMAND was successful. 1 it failed. 75 it was never started. 124 the time was over. 128+N a signal.

check-testflight-build.py imports this file and signs in memory: it writes no key file at all.
"""
import argparse
import base64
import collections
import hashlib
import os
import re
import shutil
import signal
import subprocess
import sys
import time
from pathlib import Path

NOT_STARTED, TIME_OVER = 75, 124
REMOVED = "<removed>"
PIECE = 12  # this many characters in a row of the key are a part of the key
Key = collections.namedtuple("Key", "key_id issuer pem")


class NoKey(Exception):
    pass


class Stopped(Exception):
    """A signal, or the script that started this one is gone."""


def keychain(name: str) -> str:
    try:
        done = subprocess.run(["security", "find-generic-password", "-s", name, "-w"], stdin=subprocess.DEVNULL,
                              capture_output=True, text=True, timeout=120)
    except (OSError, subprocess.TimeoutExpired):
        raise NoKey(f"the Keychain gave no answer for {name}") from None
    if done.returncode != 0 or not done.stdout.strip():
        raise NoKey(f"no Keychain item {name}")
    return done.stdout.strip()


def read_key() -> Key:
    key_id, issuer = keychain("taipo.asc.key_id"), keychain("taipo.asc.issuer_id")
    if not re.fullmatch(r"[A-Za-z0-9]+", key_id) or not re.fullmatch(r"[A-Za-z0-9-]+", issuer):
        raise NoKey("taipo.asc.key_id or taipo.asc.issuer_id does not look like an ID")
    try:
        pem = base64.b64decode(keychain("taipo.asc.p8_b64"), validate=True)
    except ValueError:
        pem = b""
    if b"PRIVATE KEY-----" not in pem:
        raise NoKey("taipo.asc.p8_b64 does not hold a .p8 key in base64")
    return Key(key_id, issuer, pem)


def sign(key: Key, data: bytes) -> bytes:
    """ECDSA over SHA-256. openssl reads the key from a pipe, so the key never becomes a file or an argument."""
    reader, writer = os.pipe()
    try:
        os.write(writer, key.pem)  # some hundred bytes: a pipe holds them all
        os.close(writer)
        writer = None
        return subprocess.run(["openssl", "dgst", "-sha256", "-sign", f"/dev/fd/{reader}"], input=data,
                              capture_output=True, check=True, pass_fds=(reader,), timeout=60).stdout
    finally:
        os.close(reader)
        if writer is not None:
            os.close(writer)


def clean(text: str, key: Key) -> str:
    """`text` without the key, any piece of it (also from the middle, also wrapped at another width), or a token."""
    def plain(value):
        return value.translate(str.maketrans("-_", "+/"))
    lines = [line for line in key.pem.decode("ascii", "replace").split("\n") if line.strip() and "-----" not in line]
    lines = [plain(line.strip()) for line in lines]
    pieces = {whole[i:i + PIECE] for whole in ("".join(lines), base64.b64encode(key.pem).decode())
              for i in range(max(1, len(whole) - PIECE + 1))}

    def hide(match):
        run = plain(match[0])
        part = any(run[i:i + PIECE] in pieces for i in range(len(run) - PIECE + 1))
        return REMOVED if part or run in lines else match[0]

    text = re.sub(r"-----BEGIN [A-Z ]*PRIVATE KEY-----.*?(-----END [A-Z ]*PRIVATE KEY-----|\Z)", REMOVED, text, flags=re.S)
    text = re.sub(r"eyJ[\w-]+(\.[\w-]+)+", REMOVED, text)
    text = re.sub(r"[A-Za-z0-9+/=_-]{4,}", hide, text)
    text = re.sub("|".join(map(re.escape, (key.issuer, key.key_id))), REMOVED, text, flags=re.I)
    return "".join(line for line in text.splitlines(True) if not re.search(r"authorization|bearer|PRIVATE KEY", line, re.I))


def end_group(process):
    """Stops the tool and everything that it started."""
    for sign_off, wait in ((signal.SIGTERM, 10), (signal.SIGKILL, 5)):
        try:
            os.killpg(process.pid, sign_off)
        except (ProcessLookupError, PermissionError):
            pass  # nothing is left
        try:
            process.wait(wait)
        except subprocess.TimeoutExpired:
            pass


def run(folder: Path, log: Path, limit: float, command: list, same=None) -> int:
    def stop(number, _frame):
        raise Stopped(number)
    parent = os.getppid()
    for number in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(number, stop)
    place, output, process, key, status = folder / "private_keys", folder / "output", None, None, NOT_STARTED
    try:
        key = read_key()
        place.mkdir(mode=0o700)
        file = place / f"AuthKey_{key.key_id}.p8"
        with open(os.open(file, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "wb") as out:
            out.write(key.pem)
        values = {"@KEY_ID@": key.key_id, "@ISSUER_ID@": key.issuer, "@KEY_FILE@": str(file)}
        if same and hashlib.sha256(Path(same[0]).read_bytes()).hexdigest() != same[1]:
            print(f"ERROR: the file changed before the tool was started: {same[0]}", file=sys.stderr)
            return NOT_STARTED
        with open(output, "xb") as out:
            process = subprocess.Popen([values.get(word, word) for word in command], cwd=folder, stdin=subprocess.DEVNULL,
                                       stdout=out, stderr=subprocess.STDOUT, start_new_session=True,
                                       env={**os.environ, "TMPDIR": f"{folder}/", "API_PRIVATE_KEYS_DIR": str(place)})
            status = 1  # from here on, the tool may have sent something
        end = time.monotonic() + limit
        while process.poll() is None:
            if os.getppid() != parent:
                raise Stopped(signal.SIGHUP)
            if time.monotonic() > end:
                print(f"ERROR: stopped after {limit:g} seconds", file=sys.stderr)
                break
            time.sleep(0.1)
        status = TIME_OVER if process.returncode is None else int(process.returncode != 0)
    except Stopped as e:
        status = 128 + e.args[0]
    except NoKey as e:
        print(f"ERROR: {e} (docs/ios-testflight-setup.md, section 2)", file=sys.stderr)
    except Exception as e:
        print(f"ERROR: could not run the tool ({type(e).__name__})", file=sys.stderr)
    finally:
        for number in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
            signal.signal(number, signal.SIG_IGN)
        if process:
            end_group(process)
        shutil.rmtree(place, ignore_errors=True)
    if place.exists():
        print(f"ERROR: the key could not be deleted: {place}", file=sys.stderr)
        status = status or 1
    if process:
        text = clean(output.read_text(errors="replace"), key)
        output.unlink()
        log.write_text(text)
        print("".join(text.splitlines(True)[-5:]) + f"    Log: {log}")
    return status


def main() -> int:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("action", choices=["run"])
    p.add_argument("--folder", type=Path, required=True)
    p.add_argument("--log", type=Path, required=True)
    p.add_argument("--limit", type=float, required=True)
    p.add_argument("--same", nargs=2, metavar=("FILE", "SHA256"))
    p.add_argument("command", nargs="+")
    a = p.parse_args()
    return run(a.folder.resolve(), a.log.resolve(), a.limit, a.command, a.same)


if __name__ == "__main__":
    sys.exit(main())
