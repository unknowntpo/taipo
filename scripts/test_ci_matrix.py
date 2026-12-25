#!/usr/bin/env python3
"""Spec 019 G36–G40, G42: unit tests for scripts/ci_matrix.py, and ci.yml against the policy tables
(standard library only; synthetic inputs only, no model files).

Run: python3 -I scripts/test_ci_matrix.py   (or python3 -m pytest scripts/test_ci_matrix.py)
"""
import contextlib
import hashlib
import io
import importlib.util
import json
import os
import re
import subprocess
import sys
import tarfile
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
TOOL = os.path.join(HERE, "ci_matrix.py")


def load(name):
    spec = importlib.util.spec_from_file_location(name, os.path.join(HERE, name + ".py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


M = load("ci_matrix")
WP = load("workflow_policy")
PL = load("public_list")


def run(*args, env=None):
    return subprocess.run([sys.executable, "-I", TOOL, *args], capture_output=True, text=True, env=env)


def tree(files):
    """A temporary folder with {relative path: bytes}."""
    d = tempfile.mkdtemp(prefix="taipo-ci-")
    for rel, data in files.items():
        path = os.path.join(d, rel)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "wb") as f:
            f.write(data)
    return d


def spec_019(root, kind=None):
    """Spec 019, or None in the public repository, which has no docs/ (it prints why). A private checkout must have it."""
    rel = "docs/specs/019-public-sync/spec.md"
    if not os.path.exists(os.path.join(root, rel)) and PL.is_public_copy(root, kind):
        print(f"skipped: {rel} is not in the public repository; the private repository runs this check", file=sys.stderr)
        return None
    with open(os.path.join(root, rel), encoding="utf-8") as f:
        return f.read()


def fake_tools(tools):
    """A PATH whose first folder holds fake commands: {name: (exit code, stdout)}; stdout may use $1 (the file)."""
    d = tempfile.mkdtemp(prefix="taipo-bin-")
    for name, (code, out) in tools.items():
        path = os.path.join(d, name)
        with open(path, "w") as f:
            f.write("#!/bin/sh\ncat <<EOF\n" + out + "EOF\nexit " + str(code) + "\n")
        os.chmod(path, 0o755)
    return dict(os.environ, PATH=d + os.pathsep + os.environ.get("PATH", ""))


class HasLinuxTests(unittest.TestCase):
    def test_G36_has_linux_follows_the_cargo_manifest(self):
        self.assertFalse(M.has_linux(tree({"linux/README.md": b"x"})))
        self.assertTrue(M.has_linux(tree({"linux/rust/Cargo.toml": b"[workspace]\n"})))
        d = tree({"elsewhere/Cargo.toml": b"x"})
        os.makedirs(os.path.join(d, "linux", "rust"))
        os.symlink(os.path.join(d, "elsewhere", "Cargo.toml"), os.path.join(d, "linux", "rust", "Cargo.toml"))
        self.assertFalse(M.has_linux(d))
        r = run("has-linux", "--root", tree({"linux/rust/Cargo.toml": b"x"}))
        self.assertEqual(r.stdout, "has_linux=true\n")
        self.assertEqual(run("has-linux", "--root", tree({})).stdout, "has_linux=false\n")


    def test_G36_has_linux_refuses_a_linked_parent_folder(self):
        for link in ("linux", "linux/rust"):
            with self.subTest(link=link):
                d = tree({"elsewhere/rust/Cargo.toml": b"x", "elsewhere/Cargo.toml": b"x"})
                target = os.path.join(d, "elsewhere")
                if link == "linux/rust":
                    os.makedirs(os.path.join(d, "linux"))
                os.symlink(target, os.path.join(d, *link.split("/")))
                self.assertTrue(os.path.isfile(os.path.join(d, "linux", "rust", "Cargo.toml")))
                self.assertFalse(M.has_linux(d))
        self.assertFalse(M.has_linux(tree({"linux/rust/Cargo.toml/x": b"x"})))  # a folder, not a file


class ArtifactTests(unittest.TestCase):
    """G37: an artifact holds only the listed files, never a private asset, and its SHA-256 list is exact."""

    def cli(self):
        return tree({"bin/taipo": b"\xcf\xfa\xed\xfe binary", "bin/Taipo_TaipoCore.bundle/zh.tsv": b"a\t1\n",
                     "bin/Taipo_TaipoCore.bundle/en.tsv": b"b\t2\n", "bin/other.bundle/x": b"x"})

    def test_G37_pack_verify_unpack_round_trip(self):
        src = self.cli()
        os.chmod(os.path.join(src, "bin", "taipo"), 0o755)
        out = os.path.join(tempfile.mkdtemp(), "a")
        names = M.pack(out, "taipo-cli", [os.path.join(src, "bin", "taipo"),
                                          os.path.join(src, "bin", "Taipo_TaipoCore.bundle")])
        self.assertEqual(sorted(os.listdir(out)), ["SHA256SUMS", "taipo-cli.tar"])
        self.assertNotIn("other.bundle/x", names)
        self.assertEqual(M.verify(out), [])
        dest = tempfile.mkdtemp()
        M.unpack(os.path.join(out, "taipo-cli.tar"), dest)
        self.assertEqual(sorted(os.listdir(dest)), ["Taipo_TaipoCore.bundle", "taipo"])
        self.assertTrue(os.access(os.path.join(dest, "taipo"), os.X_OK))
        with tarfile.open(os.path.join(out, "taipo-cli.tar")) as t:
            self.assertEqual({(m.uid, m.mtime) for m in t.getmembers()}, {(0, 0)})

    def test_G37_pack_refuses_private_assets_and_links(self):
        cases = {
            "weights": {"b/model.safetensors": b"x"}, "pack": {"b/k2t.tpk": b"x"}, "tpk1": {"b/a.TPK1": b"x"},
            "compiled": {"b/Key2Text.mlmodelc/coremldata.bin": b"x"}, "tokenizer": {"b/key_tokenizer.json": b"{}"},
            "config": {"b/model_config.json": b"{}"}, "user-dict": {"b/user.json": b"{}"}, "key": {"b/a.p8": b"x"},
        }
        for name, files in cases.items():
            with self.subTest(name=name):
                src = tree(files)
                with self.assertRaises(M.CheckError):
                    M.pack(os.path.join(tempfile.mkdtemp(), "a"), "x", [os.path.join(src, "b")])
        src = tree({"b/a.txt": b"x"})
        os.symlink("/etc/hosts", os.path.join(src, "b", "link"))
        with self.assertRaises(M.CheckError):
            M.pack(os.path.join(tempfile.mkdtemp(), "a"), "x", [os.path.join(src, "b")])
        with self.assertRaises(M.CheckError):
            M.pack(os.path.join(tempfile.mkdtemp(), "a"), "../x", [os.path.join(src, "b", "a.txt")])
        busy = tree({"old": b"x"})
        with self.assertRaises(M.CheckError):
            M.pack(busy, "x", [os.path.join(src, "b", "a.txt")])

    def test_G37_verify_needs_an_exact_list(self):
        def folder(files, sums):
            d = tree(files)
            with open(os.path.join(d, "SHA256SUMS"), "w") as f:
                f.write(sums)
            return d
        ok = hashlib.sha256(b"deb").hexdigest()
        self.assertEqual(M.verify(folder({"a_1_amd64.deb": b"deb"}, f"{ok}  a_1_amd64.deb\n")), [])
        bad = {
            "extra-file": folder({"a.deb": b"deb", "notes.txt": b"x"}, f"{ok}  a.deb\n"),
            "missing-file": folder({}, f"{ok}  a.deb\n"),
            "hash": folder({"a.deb": b"other"}, f"{ok}  a.deb\n"),
            "path": folder({"a.deb": b"deb"}, f"{ok}  ../a.deb\n"),
            "duplicate": folder({"a.deb": b"deb"}, f"{ok}  a.deb\n{ok}  a.deb\n"),
            "empty": folder({}, ""),
        }
        for name, d in bad.items():
            with self.subTest(name=name):
                self.assertTrue(M.verify(d))
        self.assertTrue(M.verify(tree({"a.deb": b"deb"})))
        r = run("verify", bad["hash"])
        self.assertEqual((r.returncode, r.stdout), (1, "verify: a.deb: hash mismatch\n"))

    def test_G37_sums_gives_each_package_one_fixed_name(self):
        src = tree({"taipo-ibus_1_amd64.deb": b"1", "fcitx5-taipo_1_amd64.deb": b"2"})
        names = {"taipo-ibus.deb": "taipo-ibus_*.deb", "fcitx5-taipo.deb": "fcitx5-taipo_*.deb"}
        out = os.path.join(tempfile.mkdtemp(), "debs")
        M.sums(out, src, names)
        self.assertEqual(sorted(os.listdir(out)), ["SHA256SUMS", "fcitx5-taipo.deb", "taipo-ibus.deb"])
        self.assertEqual(M.verify(out, ["taipo-ibus.deb", "fcitx5-taipo.deb"]), [])
        cases = {
            "third-file": {"taipo-ibus_1_amd64.deb": b"1", "fcitx5-taipo_1_amd64.deb": b"2", "all.tar": b"3"},
            "missing": {"taipo-ibus_1_amd64.deb": b"1"},
            "two-matches": {"taipo-ibus_1_amd64.deb": b"1", "taipo-ibus_2_amd64.deb": b"2"},
        }
        for name, files in cases.items():
            with self.subTest(name=name):
                with self.assertRaises(M.CheckError):
                    M.sums(os.path.join(tempfile.mkdtemp(), "d"), tree(files), names)
        # verify with the expected names: an extra listed file (a smuggled all.tar) fails.
        smuggled = tree({"taipo-cli.tar": b"1", "all.tar": b"2"})
        M.write_sums(smuggled, ["taipo-cli.tar", "all.tar"])
        self.assertEqual(M.verify(smuggled), [])
        self.assertTrue(M.verify(smuggled, ["taipo-cli.tar"]))
        r = run("verify", smuggled, "--expect", "taipo-cli.tar")
        self.assertEqual(r.returncode, 1, r.stdout)

    def test_G37_unpack_refuses_escapes_and_links(self):
        for name, kind in (("../evil", tarfile.REGTYPE), ("/abs", tarfile.REGTYPE), ("ok/link", tarfile.SYMTYPE),
                           ("a/model.gguf", tarfile.REGTYPE)):
            with self.subTest(name=name):
                path = os.path.join(tempfile.mkdtemp(), "t.tar")
                with tarfile.open(path, "w") as t:
                    info = tarfile.TarInfo(name)
                    info.type = kind
                    info.linkname = "/etc/passwd" if kind == tarfile.SYMTYPE else ""
                    t.addfile(info, None if kind == tarfile.SYMTYPE else io.BytesIO(b""))
                dest = tempfile.mkdtemp()
                with self.assertRaises(M.CheckError):
                    M.unpack(path, dest)
                self.assertEqual(os.listdir(dest), [])


VTOOL = """\
/tmp/taipo:
Load command 11
      cmd LC_BUILD_VERSION
  cmdsize 32
 platform MACOS
    minos 14.0
      sdk 26.4
"""
OTOOL = """\
/tmp/taipo:
\t/System/Library/Frameworks/Foundation.framework/Versions/C/Foundation (compatibility version 300.0.0, current version 4424.1.255)
\t/usr/lib/swift/libswiftCore.dylib (compatibility version 0.0.0, current version 0.0.0)
\t@rpath/libswiftCompatibilitySpan.dylib (compatibility version 1.0.0, current version 1.0.0)
"""


class MacosCompatTests(unittest.TestCase):
    """G38: the CLI built on macOS 26 targets macOS 14 and links only system or relative dylibs."""

    def test_G38_minimum_and_dylibs_pass(self):
        self.assertEqual(M.parse_minos(VTOOL), [("MACOS", "14.0")])
        self.assertEqual(len(M.parse_otool(OTOOL)), 3)
        self.assertEqual(M.macos_problems(VTOOL, OTOOL, "14.0"), [])
        self.assertEqual(M.macos_problems(VTOOL.replace("14.0", "13.5"), OTOOL, "14.0"), [])

    def test_G38_newer_minimum_other_platform_or_foreign_dylib_fail(self):
        cases = {
            "minos-15": (VTOOL.replace("minos 14.0", "minos 15.0"), OTOOL),
            "minos-14.1": (VTOOL.replace("minos 14.0", "minos 14.1"), OTOOL),
            "ios": (VTOOL.replace("platform MACOS", "platform IOS"), OTOOL),
            "no-build-version": ("/tmp/taipo:\n", OTOOL),
            "homebrew": (VTOOL, OTOOL + "\t/opt/homebrew/lib/libonnxruntime.dylib (compatibility version 1.0.0)\n"),
            "home": (VTOOL, OTOOL + "\t/Us" + "ers/someone/lib/x.dylib (compatibility version 1.0.0)\n"),
            "no-dylibs": (VTOOL, "/tmp/taipo:\n"),
        }
        for name, (vt, ot) in cases.items():
            with self.subTest(name=name):
                self.assertTrue(M.macos_problems(vt, ot, "14.0"))


    def test_G38_path_escapes_fail(self):
        for lib in ("/usr/lib/../../tmp/bad.dylib", "/System/Library/../../tmp/x.dylib", "/usr/lib/./x.dylib",
                    "@rpath/../x.dylib", "/usr/lib//x.dylib"):
            with self.subTest(lib=lib):
                self.assertTrue(M.macos_problems(VTOOL, OTOOL + f"\t{lib} (compatibility version 1.0.0)\n", "14.0"))

    def test_G38_tool_failures_fail_on_the_command_line(self):
        binary = os.path.join(tempfile.mkdtemp(), "taipo")
        with open(binary, "wb") as f:
            f.write(b"x")
        ok = fake_tools({"vtool": (0, VTOOL), "otool": (0, OTOOL)})
        self.assertEqual(run("macos-compat", "--min", "14.0", binary, env=ok).returncode, 0)
        for tool in ("vtool", "otool"):
            with self.subTest(tool=tool):
                env = fake_tools({"vtool": (1 if tool == "vtool" else 0, VTOOL), "otool": (1 if tool == "otool" else 0, OTOOL)})
                r = run("macos-compat", "--min", "14.0", binary, env=env)
                self.assertEqual(r.returncode, 1, r.stdout)
                self.assertIn(f"{tool} exit 1", r.stdout)


READELF = """\
Version symbols section '.gnu.version' contains 40 entries:
 Addr: 0x0000000000000a3c  Offset: 0x000a3c  Link: 6 (.dynsym)
  000:   0 (*local*)       2 (GLIBC_2.2.5)   3 (GLIBC_2.34)

Version definition section '.gnu.version_d' contains 1 entry:
  000000: Rev: 1  Flags: BASE  Index: 1  Cnt: 1  Name: libtaipo_core.so
  0x001c: Rev: 1  Flags: none  Index: 2  Cnt: 1  Name: GLIBC_9.99

Version needs section '.gnu.version_r' contains 2 entries:
 Addr: 0x0000000000000a90  Offset: 0x000a90  Link: 7 (.dynstr)
  000000: Version: 1  File: libgcc_s.so.1  Cnt: 1
  0x0010:   Name: GCC_3.0  Flags: none  Version: 5
  0x0020: Version: 1  File: libc.so.6  Cnt: 3
  0x0030:   Name: GLIBC_2.34  Flags: none  Version: 3
  0x0040:   Name: GLIBC_2.2.5  Flags: none  Version: 2
  0x0050:   Name: GLIBC_2.33  Flags: none  Version: 4
  0x0060: Version: 1  File: libstdc++.so.6  Cnt: 1
  0x0070:   Name: GLIBCXX_3.4.30  Flags: none  Version: 6
"""


ELF_HEADER = """\
ELF Header:
  Class:                             ELF64
  Machine:                           Advanced Micro Devices X86-64
"""
LDD_CLEAN = "\tlinux-vdso.so.1 (0x00007ffd)\n\tlibc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x00007f)\n"


class ElfTests(unittest.TestCase):
    """G39: packages built on Ubuntu 22.04 need at most GLIBC_2.35 and load without missing libraries."""

    def test_G39_version_needs_within_limits(self):
        needs = M.parse_version_needs(READELF)
        self.assertEqual(needs["libc.so.6"], {"GLIBC_2.34", "GLIBC_2.2.5", "GLIBC_2.33"})
        self.assertEqual(M.max_version(needs, "GLIBC_"), (2, 34))  # the GLIBC_9.99 definition is ignored
        self.assertEqual(M.elf_problems(READELF, "2.35", "3.4.30"), [])

    def test_G39_newer_glibc_or_glibcxx_fails(self):
        too_new = READELF.replace("Name: GLIBC_2.33", "Name: GLIBC_2.38")
        self.assertEqual(M.elf_problems(too_new, "2.35", "3.4.30"), ["needs GLIBC_2.38 > 2.35"])
        self.assertTrue(M.elf_problems(READELF.replace("GLIBC_2.34", "GLIBC_2.36"), "2.35", "3.4.30"))
        self.assertTrue(M.elf_problems(READELF.replace("GLIBCXX_3.4.30", "GLIBCXX_3.4.32"), "2.35", "3.4.30"))
        self.assertEqual(M.elf_problems("", "2.35", "3.4.30"), ["no version needs"])

    def test_G39_ldd_missing_library_or_symbol_fails(self):
        clean = "\tlinux-vdso.so.1 (0x00007ffd)\n\tlibc.so.6 => /lib/x86_64-linux-gnu/libc.so.6 (0x00007f)\n"
        self.assertEqual(M.ldd_problems(clean), [])
        self.assertTrue(M.ldd_problems(clean + "\tlibFcitx5Core.so.7 => not found\n"))
        self.assertTrue(M.ldd_problems(clean + "undefined symbol: _ZN5fcitx9AddonInfoC1E\t(/usr/lib/x.so)\n"))

    def test_G39_incomplete_or_private_version_needs_fail(self):
        cases = {
            "file-without-name": READELF.replace("  0x0010:   Name: GCC_3.0  Flags: none  Version: 5\n", ""),
            "count-mismatch": READELF.replace("File: libc.so.6  Cnt: 3", "File: libc.so.6  Cnt: 4"),
            "glibc-private": READELF.replace("Name: GLIBC_2.33", "Name: GLIBC_PRIVATE"),
            "cxxabi-too-new": READELF.replace("Name: GLIBCXX_3.4.30", "Name: CXXABI_1.3.99"),
            "glibcxx-text": READELF.replace("Name: GLIBCXX_3.4.30", "Name: GLIBCXX_3.4.x"),
        }
        for name, text in cases.items():
            with self.subTest(name=name):
                self.assertTrue(M.elf_problems(text, "2.35", "3.4.30", "1.3.13"))
        self.assertEqual(M.elf_problems(READELF.replace("Name: GLIBCXX_3.4.30", "Name: CXXABI_1.3.13"),
                                        "2.35", "3.4.30", "1.3.13"), [])
        self.assertTrue(M.ldd_problems(""))  # no output is not a clean load

    def elf_env(self, readelf=0, ldd=0, header=None, ldd_out=None, dpkg=None):
        header = header if header is not None else ELF_HEADER
        ldd_out = ldd_out if ldd_out is not None else LDD_CLEAN
        tools = {"readelf": (readelf, READELF + header), "ldd": (ldd, ldd_out)}
        if dpkg is not None:
            tools["dpkg"] = dpkg
        return fake_tools(tools)

    def files(self, *names):
        d = tempfile.mkdtemp(prefix="taipo-elf-")
        for n in names:
            with open(os.path.join(d, n), "wb") as f:
                f.write(b"\x7fELF")
        return d

    def test_G39_tool_failures_fail_on_the_command_line(self):
        d = self.files("taipo-ibus-engine")
        f = os.path.join(d, "taipo-ibus-engine")
        args = ("elf", "--max-glibc", "2.35", "--machine", "x86_64", f)
        self.assertEqual(run(*args, env=self.elf_env()).returncode, 0, run(*args, env=self.elf_env()).stdout)
        cases = {
            "readelf-exit-1": self.elf_env(readelf=1),
            "ldd-exit-1": self.elf_env(ldd=1),
            "ldd-empty": self.elf_env(ldd_out=""),
            "wrong-machine": self.elf_env(header=ELF_HEADER.replace("Advanced Micro Devices X86-64", "AArch64")),
            "no-header": self.elf_env(header=""),
        }
        for name, env in cases.items():
            with self.subTest(name=name):
                r = run(*args, env=env)
                self.assertEqual(r.returncode, 1, r.stdout)
        self.assertEqual(run("elf", "--max-glibc", "2.35", "--machine", "x86_64", os.path.join(d, "missing"),
                             env=self.elf_env()).returncode, 1)

    def test_G39_fcitx5_plugin_is_found_exactly_once(self):
        d = self.files("taipo-ibus-engine", "libtaipo_core.so", "fcitx5-taipo.so")
        plugin = os.path.join(d, "fcitx5-taipo.so")
        base = ("elf", "--max-glibc", "2.35", "--machine", "x86_64", "--package-file", "fcitx5-taipo:fcitx5-taipo.so",
                os.path.join(d, "taipo-ibus-engine"), os.path.join(d, "libtaipo_core.so"))
        good = self.elf_env(dpkg=(0, f"/usr/share/doc/fcitx5-taipo\n{plugin}\n"))
        r = run(*base, env=good)
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertEqual(r.stdout.count("max GLIBC_"), 3)  # engine, core and the plugin
        other = os.path.join(tempfile.mkdtemp(), "fcitx5-taipo.so")
        os.makedirs(other)
        cases = {
            "no-plugin": (0, "/usr/share/doc/fcitx5-taipo\n"),
            "two-plugins": (0, f"{plugin}\n{os.path.join(tempfile.mkdtemp(), 'fcitx5-taipo.so')}\n"),
            "folder": (0, f"{other}\n"),
            "dpkg-fails": (1, f"{plugin}\n"),
        }
        os.makedirs(os.path.join(d, "l"))
        os.symlink(plugin, os.path.join(d, "l", "fcitx5-taipo.so"))
        cases["symlink"] = (0, f"{os.path.join(d, 'l', 'fcitx5-taipo.so')}\n")
        for name, dpkg in cases.items():
            with self.subTest(name=name):
                r = run(*base, env=self.elf_env(dpkg=dpkg))
                self.assertEqual(r.returncode, 1, r.stdout)
        wrong = self.elf_env(header=ELF_HEADER.replace("Advanced Micro Devices X86-64", "AArch64"),
                             dpkg=(0, f"{plugin}\n"))
        self.assertEqual(run(*base, env=wrong).returncode, 1)



CARGO_OK = """\
running 3 tests
test k2t::kernels::tests::matmul_i8_matches_reference ... ok
test k2t::kernels::tests::simd_matches_scalar ... ok
test k2t::kernels::tests::tanh_fast_is_accurate ... ok

test result: ok. 3 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out; finished in 0.01s

running 2 tests
test contract::fixtures ... ok
test live::driver ... ignored

test result: ok. 1 passed; 0 failed; 1 ignored; 0 measured; 0 filtered out; finished in 0.20s
"""


class SimdTests(unittest.TestCase):
    """G40: each SIMD process gets exactly its variables, runs both kernel tests, and records its branch."""

    def test_G40_mode_environment_is_exact(self):
        base = {"PATH": "/bin", "TAIPO_K2T_NO_VNNI": "0", "TAIPO_K2T_SCALAR": ""}
        self.assertEqual(M.simd_env("auto", base), {"PATH": "/bin"})  # set to 0 would still disable (kernels.rs)
        self.assertEqual(M.simd_env("no-vnni", base), {"PATH": "/bin", "TAIPO_K2T_NO_VNNI": "1"})
        self.assertEqual(M.simd_env("scalar", base), {"PATH": "/bin", "TAIPO_K2T_SCALAR": "1"})

    def test_G40_expected_branch(self):
        full = {"avx2", "fma", "avx_vnni"}
        self.assertEqual(M.expected_branch("auto", "x86_64", full), "vnni")
        self.assertEqual(M.expected_branch("no-vnni", "x86_64", full), "avx2")
        self.assertEqual(M.expected_branch("scalar", "x86_64", full), "scalar")
        self.assertEqual(M.expected_branch("auto", "x86_64", {"avx2", "fma"}), "avx2")
        self.assertEqual(M.expected_branch("auto", "x86_64", {"avx2"}), "scalar")
        self.assertEqual(M.expected_branch("auto", "aarch64", full), "scalar")
        self.assertEqual(M.cpu_flags("processor\t: 0\nflags\t\t: fpu avx2 fma\n"), {"fpu", "avx2", "fma"})
        self.assertEqual(M.uncovered("x86_64", full), [])
        self.assertEqual(M.uncovered("x86_64", {"avx2", "fma"}), ["vnni"])  # auto and no-vnni share a branch
        self.assertEqual(M.uncovered("x86_64", set()), ["avx2", "vnni"])
        self.assertEqual(M.uncovered("aarch64", full), ["avx2", "vnni"])

    def test_G40_kernel_tests_must_run(self):
        self.assertEqual(M.cargo_counts(CARGO_OK)[:3], (4, 0, 1))
        self.assertEqual(M.simd_problems(CARGO_OK), [])
        cases = {
            "filtered": CARGO_OK.replace("test k2t::kernels::tests::simd_matches_scalar ... ok\n", ""),
            "ignored": CARGO_OK.replace("simd_matches_scalar ... ok", "simd_matches_scalar ... ignored"),
            "failed": CARGO_OK.replace("test result: ok. 1 passed; 0 failed;", "test result: FAILED. 1 passed; 1 failed;"),
            "nothing": "",
            "similar-name": CARGO_OK.replace("tests::matmul_i8_matches_reference", "tests::old_matmul_i8_matches_reference_x"),
        }
        for name, log in cases.items():
            with self.subTest(name=name):
                self.assertTrue(M.simd_problems(log))

    def test_G40_measured_branch_hits_are_required(self):
        vnni_cpu = {"avx2", "fma", "avx_vnni"}
        hits = "branch_hits: scalar=8 avx2=0 vnni=12\n"
        self.assertEqual(M.branch_problems(CARGO_OK + hits, "auto", "x86_64", vnni_cpu), [])
        self.assertEqual(M.branch_problems(CARGO_OK + "branch_hits: scalar=8 avx2=5 vnni=0\n", "no-vnni", "x86_64",
                                           vnni_cpu), [])
        self.assertEqual(M.branch_problems(CARGO_OK + "branch_hits: scalar=3 avx2=0 vnni=0\n", "auto", "aarch64",
                                           vnni_cpu), [])
        cases = {
            # Astra: AVX-VNNI CPU, both tests ok, every branch hit 0 times.
            "zero-hits": (CARGO_OK + "branch_hits: scalar=0 avx2=0 vnni=0\n", "auto", vnni_cpu),
            "vnni-missed": (CARGO_OK + "branch_hits: scalar=8 avx2=4 vnni=0\n", "auto", vnni_cpu),
            "no-marker": (CARGO_OK, "auto", vnni_cpu),
            "scalar-took-avx2": (CARGO_OK + "branch_hits: scalar=8 avx2=1 vnni=0\n", "scalar", vnni_cpu),
            "no-vnni-took-vnni": (CARGO_OK + "branch_hits: scalar=8 avx2=4 vnni=1\n", "no-vnni", vnni_cpu),
            "bad-marker": (CARGO_OK + "branch_hits: scalar=8 avx2=x vnni=1\n", "auto", vnni_cpu),
        }
        for name, (log, mode, flags) in cases.items():
            with self.subTest(name=name):
                self.assertTrue(M.branch_problems(log, mode, "x86_64", flags))

    def test_G40_zero_vector_hits_fail_on_the_command_line(self):
        cpuinfo = os.path.join(tempfile.mkdtemp(), "cpuinfo")
        with open(cpuinfo, "w") as f:
            f.write("processor\t: 0\nflags\t\t: fpu avx2 fma avx_vnni\n")
        fake = os.path.join(tempfile.mkdtemp(), "fake_cargo.py")
        with open(fake, "w") as f:
            f.write("import os, sys\n"
                    f"sys.stdout.write({CARGO_OK!r})\n"
                    "print(os.environ['FAKE_HITS'])\n")
        args = ("simd", "--mode", "auto", "--machine", "x86_64", "--cpuinfo", cpuinfo, "--", sys.executable, fake)
        r = run(*args, env=dict(os.environ, FAKE_HITS="branch_hits: scalar=9 avx2=0 vnni=0"))
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertIn("expected=vnni", r.stdout)
        r = run(*args, env=dict(os.environ, FAKE_HITS="branch_hits: scalar=9 avx2=0 vnni=7"))
        self.assertEqual(r.returncode, 0, r.stdout)
        self.assertIn("hits=scalar:9,avx2:0,vnni:7", r.stdout)

    def test_G40_command_line_runs_the_command_with_the_mode(self):
        fake = os.path.join(tempfile.mkdtemp(), "fake_cargo.py")
        with open(fake, "w") as f:
            f.write("import os, sys\n"
                    "print('env', os.environ.get('TAIPO_K2T_NO_VNNI'), os.environ.get('TAIPO_K2T_SCALAR'))\n"
                    "print('argv', sys.argv[1:])\n"
                    f"sys.stdout.write({CARGO_OK!r})\n"
                    "print('branch_hits: scalar=4 avx2=0 vnni=0')\n"
                    "sys.exit(int(os.environ.get('FAKE_EXIT', '0')))\n")
        env = dict(os.environ, TAIPO_K2T_SCALAR="1")
        host = ("--machine", "aarch64", "--cpuinfo", os.path.join(tempfile.mkdtemp(), "none"))  # same on every host
        r = run("simd", "--mode", "no-vnni", *host, "--", sys.executable, fake, "test", "--locked", env=env)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("env 1 None", r.stdout)
        self.assertIn("argv ['test', '--locked']", r.stdout)  # options after -- reach the command
        r = run("simd", "--mode", "no-vnni", *host, "--", sys.executable, fake, "test", "--locked", "--", "--show-output",
                env=env)
        self.assertIn("argv ['test', '--locked', '--', '--show-output']", r.stdout)  # the ci.yml form
        self.assertIn("uncovered=", r.stdout)
        self.assertIn("simd mode=no-vnni", r.stdout)
        self.assertIn("passed=4 failed=0 ignored=1 kernel_tests=2/2", r.stdout)
        r = run("simd", "--mode", "auto", *host, "--", sys.executable, fake, env=dict(env, FAKE_EXIT="101"))
        self.assertEqual(r.returncode, 1)
        self.assertIn("simd: exit 101", r.stdout)


def doctor_json(**changes):
    checks = [
        {"id": "framework", "title": "輸入法框架", "ok": True, "state": "IBus（--framework），未執行", "fix": None},
        {"id": "engine", "title": "引擎", "ok": True, "state": "IBus 原生核心 v0.1.0", "fix": None},
        {"id": "model", "title": "打字模型", "ok": False, "state": "找不到 Key2Text 模型檔", "fix": "taipo-setup model install"},
        {"id": "input_source", "title": "系統輸入來源", "ok": False, "state": "尚未加入", "fix": "taipo-setup enable"},
        {"id": "voice", "title": "離線語音", "ok": True, "state": "關閉（預設）", "fix": None},
    ]
    for cid, values in changes.items():
        for c in checks:
            if c["id"] == cid:
                c.update(values)
    return json.dumps(checks, ensure_ascii=False)


class DoctorTests(unittest.TestCase):
    """G39: a fresh install without a model reports the expected five checks."""

    def test_G39_fresh_install_report_passes(self):
        self.assertEqual(M.doctor_problems(doctor_json()), [])

    def test_G39_unexpected_report_fails(self):
        cases = {
            "engine-missing": doctor_json(engine={"ok": False, "fix": "reinstall"}),
            "model-present": doctor_json(model={"ok": True, "fix": None}),
            "fix-when-ok": doctor_json(voice={"fix": "x"}),
            "no-fix-when-not-ok": doctor_json(input_source={"fix": None}),
            "extra-field": doctor_json(engine={"path": "/usr/lib/taipo"}),
            "ok-as-string": doctor_json(engine={"ok": "true"}),
            "missing-check": json.dumps(json.loads(doctor_json())[:4]),
            "not-json": "taipo-setup: error",
            "empty": "",
            "object": "{}",
        }
        for name, text in cases.items():
            with self.subTest(name=name):
                self.assertTrue(M.doctor_problems(text))


RUNTIME_26 = "com.apple.CoreSimulator.SimRuntime.iOS-26-4"
RUNTIME_18 = "com.apple.CoreSimulator.SimRuntime.iOS-18-6"
RUNTIME_16 = "com.apple.CoreSimulator.SimRuntime.iOS-16-4"


def sim(name, kind=None, available=True, udid="U"):
    return {"name": name, "udid": udid, "isAvailable": available, "state": "Shutdown",
            "deviceTypeIdentifier": "com.apple.CoreSimulator.SimDeviceType." + (kind or name.replace(" ", "-"))}


def devices(table):
    return json.dumps({"devices": table})


class IosSimulatorTests(unittest.TestCase):
    """G42: the ios-sim job picks an available iPhone simulator from simctl JSON; no device name is hard-coded."""

    def test_G42_picks_the_newest_available_iphone(self):
        text = devices({
            RUNTIME_18: [sim("iPhone 16"), sim("iPhone 15")],
            RUNTIME_26: [sim("iPad Pro 13-inch (M5)"), sim("iPhone 17 Pro Max"), sim("iPhone 17"),
                         sim("iPhone Air", available=False)],
            "com.apple.CoreSimulator.SimRuntime.watchOS-26-0": [sim("Apple Watch Series 11 (46mm)")],
        })
        self.assertEqual(M.ios_simulator(text), ("com.apple.CoreSimulator.SimDeviceType.iPhone-17", RUNTIME_26,
                                                 "iPhone 17"))
        only_18 = devices({RUNTIME_18: [sim("iPhone 16")], RUNTIME_16: [sim("iPhone 14")]})
        self.assertEqual(M.ios_simulator(only_18)[1], RUNTIME_18)
        patch = devices({"com.apple.CoreSimulator.SimRuntime.iOS-18-0-1": [sim("iPhone 15")]})
        self.assertEqual(M.ios_simulator(patch)[0], "com.apple.CoreSimulator.SimDeviceType.iPhone-15")

    def test_G42_no_usable_iphone_fails(self):
        cases = {
            "empty": devices({}),
            "no-devices": devices({RUNTIME_26: []}),
            "ipad-only": devices({RUNTIME_26: [sim("iPad mini (A17 Pro)"), sim("iPad Air 11-inch (M3)")]}),
            "unavailable": devices({RUNTIME_26: [sim("iPhone 17", available=False)]}),
            "available-string": devices({RUNTIME_26: [dict(sim("iPhone 17"), isAvailable="true")]}),
            "old-runtime": devices({RUNTIME_16: [sim("iPhone 14")]}),
            "below-the-app": devices({"com.apple.CoreSimulator.SimRuntime.iOS-17-5": [sim("iPhone 15")]}),
            "tvos": devices({"com.apple.CoreSimulator.SimRuntime.tvOS-26-0": [sim("iPhone 17")]}),
            "not-an-iphone-type": devices({RUNTIME_26: [sim("iPhone 17", kind="iPad-Pro-13-inch-M5")]}),
            "no-device-type": devices({RUNTIME_26: [{"name": "iPhone 17", "isAvailable": True}]}),
            "not-json": "xcrun: error",
            "no-devices-key": json.dumps({"runtimes": []}),
            "list": json.dumps([]),
        }
        for name, text in cases.items():
            with self.subTest(name=name):
                with self.assertRaises(M.CheckError):
                    M.ios_simulator(text)

    def test_G42_command_line_prints_type_and_runtime(self):
        d = tree({"ok.json": devices({RUNTIME_26: [sim("iPhone 17")]}).encode(),
                  "ipad.json": devices({RUNTIME_26: [sim("iPad mini (A17 Pro)")]}).encode()})
        r = run("ios-simulator", os.path.join(d, "ok.json"))
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual(r.stdout.split(), ["com.apple.CoreSimulator.SimDeviceType.iPhone-17", RUNTIME_26])
        r = run("ios-simulator", os.path.join(d, "ipad.json"))
        self.assertEqual(r.returncode, 1)
        self.assertIn("no available iPhone simulator", r.stdout)
        r = run("ios-simulator", os.path.join(d, "ok.json"), "--min-ios", "27.0")
        self.assertEqual(r.returncode, 1)


def xc_case(identifier, result):
    suite = identifier.split("/", 1)[0]
    return suite, {"name": identifier.split("/", 1)[1], "nodeIdentifier": identifier, "nodeType": "Test Case",
                   "result": result}


def xcresult(passed=120, failed=(), skipped=None, result=None, expected=(), **summary_overrides):
    """(summary JSON, tests JSON) of a synthetic run: `passed` passing tests, the named failed, skipped and
    expected-failure tests (default skipped: every IOS_MODEL_TESTS entry)."""
    skipped = sorted(M.IOS_MODEL_TESTS) if skipped is None else list(skipped)
    cases = ([xc_case(f"IOSSegmentEditTests/test{i}()", "Passed") for i in range(passed)]
             + [xc_case(t, "Failed") for t in failed] + [xc_case(t, "Skipped") for t in skipped]
             + [xc_case(t, "Expected Failure") for t in expected])
    suites = {}
    for suite, case in cases:
        suites.setdefault(suite, []).append(case)
    tests = {"devices": [], "testPlanConfigurations": [], "testNodes": [{
        "name": "Taipo", "nodeType": "Test Plan", "children": [{
            "name": "TaipoIOSUnitTests", "nodeType": "Unit test bundle",
            "children": [{"name": n, "nodeType": "Test Suite", "children": c} for n, c in suites.items()]}]}]}
    summary = {"result": result or ("Failed" if failed else "Passed"), "passedTests": passed,
               "failedTests": len(failed), "skippedTests": len(skipped), "expectedFailures": len(expected),
               "totalTestCount": passed + len(failed) + len(skipped) + len(expected), "testFailures": [{"testName": t} for t in failed]}
    summary.update(summary_overrides)
    return json.dumps(summary), json.dumps(tests)


# These skip only when the checkout is not on the machine that runs the simulator, so never in the ios-sim job.
IOS_SOURCE_SKIPS = {
    "IOSExperimentTogglesTests/testEX3_composingReturnKeyReadsConfirm()",
    "IOSTouchProfilingTests/testTP6PrivacyGuardKeyboardWritesOnlyThroughGatedBridge()",
}
SWIFT_SKIP = re.compile(r"\bXCTSkip(?:Unless|If)?\b")
SWIFT_FUNC = re.compile(r"\bfunc\s+(\w+)\s*(?:<[^>]*>)?\(")
SWIFT_TEST_CLASS = re.compile(r"^(?:@MainActor )?final class (\w+): XCTestCase \{", re.M)
SWIFT_STRING = r'(?P<raw>#+)".*?"(?P=raw)|""".*?"""|"(?:\\.|[^"\\\n])*"'
SWIFT_COMMENT = r"(?P<comment>//[^\n]*|/\*.*?\*/)"


def swift_views(source):
    """(code, shape) of the same length as the source: code without comments, shape without comments and the
    contents of strings, so a `//` or a brace inside a string is neither a comment nor a block."""
    token = re.compile(SWIFT_COMMENT + "|" + SWIFT_STRING, re.S)

    def blank(text):
        return re.sub(r"[^\n]", " ", text)
    return (token.sub(lambda m: blank(m.group(0)) if m.group("comment") else m.group(0), source),
            token.sub(lambda m: blank(m.group(0)), source))


def swift_functions(shape):
    """([(name, start, end, start of the enclosing block or None, indentation)], blocks) by matching braces.
    blocks is None when the braces do not match."""
    blocks, stack = {}, []
    for m in re.finditer(r"[{}]", shape):
        if m.group(0) == "{":
            stack.append(m.start())
        elif stack:
            blocks[stack.pop()] = m.start()
        else:
            return [], None
    if stack:
        return [], None
    functions = []
    for m in SWIFT_FUNC.finditer(shape):
        depth, i = 1, m.end()
        while depth and i < len(shape):
            depth += {"(": 1, ")": -1}.get(shape[i], 0)
            i += 1
        start = shape.find("{", i)
        if start < 0:
            continue  # a declaration without a body
        outer = max((o for o, c in blocks.items() if o < m.start() < c), default=None)
        line = shape.rfind("\n", 0, m.start()) + 1
        indentation = len(shape[line:]) - len(shape[line:].lstrip(" \t"))
        functions.append((m.group(1), start, blocks[start], outer, indentation))
    return functions, blocks


def tests_that_may_skip(sources):
    """(tests, problems) of the Swift files. tests: every `Suite/test()` whose body, a helper it calls by its bare
    name (in its class or at file level) or its class setUp can throw XCTSkip. problems: ways to skip that this
    reading does not follow; each one fails the check instead of passing unseen."""
    def reach(bodies, skips):
        skips = skips | {n for n, (_, b) in bodies.items() if SWIFT_SKIP.search(b)}
        while True:
            more = {n for n, (b, _) in bodies.items() if n not in skips
                    and any(re.search(rf"(?<![\w.]){s}\(", b) for s in skips)}
            if not more:
                return skips
            skips |= more

    def merge(bodies, functions, code, shape):
        """Adds the functions to `bodies`; overloads share one name, also when they are in different files."""
        for name, start, end, _, _ in functions:
            old = bodies.get(name, ("", ""))
            bodies[name] = (old[0] + code[start:end], old[1] + shape[start:end])
        return bodies
    files, problems = [], []
    for source in sources:
        code, shape = swift_views(source)
        functions, blocks = swift_functions(shape)
        if blocks is None:
            problems.append("braces that do not match, so no function can be told from another")
        files.append((code, shape, functions, blocks or {}))
    free = {}
    for code, shape, functions, _ in files:
        merge(free, [f for f in functions if f[3] is None], code, shape)
    shared = reach(free, set())
    found = set()
    for code, shape, functions, blocks in files:
        known = [(f[1], f[2]) for f in functions if f[3] is None]
        for head in SWIFT_TEST_CLASS.finditer(shape):
            suite, opening = head.group(1), head.end() - 1
            if opening not in blocks:
                continue
            members = [f for f in functions if f[3] == opening]
            known += [(f[1], f[2]) for f in members]
            bodies = merge({}, members, code, shape)
            skips = reach(bodies, shared)
            if "setUpWithError" in skips:
                problems.append(f"{suite}: setUpWithError may skip (use setUp)")
            for name, _, _, _, indentation in members:
                if name in skips and indentation != 4:
                    problems.append(f"{suite}: {name}() may skip and is not indented as a member")
            for name in skips:
                if re.search(rf"\b(?:self|Self|super|[A-Z]\w*)\.{name}\(", code[opening:blocks[opening]]):
                    problems.append(f"{suite}: {name}() may skip and is called with a dot")
            found |= {f"{suite}/{n}()" for n in bodies if n.startswith("test") and (n in skips or "setUp" in skips)}
        if any(not any(a < m.start() < b for a, b in known) for m in SWIFT_SKIP.finditer(shape)):
            problems.append("XCTSkip outside a function of a final XCTestCase class or a file-level function")
        if re.search(r"^import Testing\b", shape, re.M) and re.search(r"\.(?:enabled|disabled)\b", shape):
            problems.append("a Swift Testing .enabled or .disabled condition")
    return found, problems


class IosResultsTests(unittest.TestCase):
    """G42: the model-less simulator run passes only with real passing tests, no failure and only model skips."""

    def test_G42_real_passes_and_only_model_tests_skipped_pass(self):
        problems, counts, skipped = M.ios_results(*xcresult(), 0)
        self.assertEqual(problems, [])
        self.assertEqual(counts["passedTests"], 120)
        self.assertEqual(skipped, sorted(M.IOS_MODEL_TESTS))
        self.assertEqual(M.ios_results(*xcresult(passed=1, skipped=[]), 0)[0], [])

    def test_G42_zero_passed_or_all_skipped_fails(self):
        cases = {
            "all-skipped": xcresult(passed=0),
            "no-tests": xcresult(passed=0, skipped=[]),
        }
        for name, (summary, tests) in cases.items():
            with self.subTest(name=name):
                self.assertIn("no test passed", M.ios_results(summary, tests, 0)[0])

    def test_G42_failures_exit_codes_and_mismatches_fail(self):
        good_summary, good_tests = xcresult()
        cases = {
            "one-failed": xcresult(failed=["IOSSegmentEditTests/testBroken()"]),
            "result-failed": xcresult(result="Failed"),
            "listed-failure": xcresult(testFailures=[{"testName": "Taipo (45844) encountered an error"}]),
            "counts-do-not-add-up": xcresult(totalTestCount=200),
            "summary-more-passed-than-tree": xcresult(passedTests=121, totalTestCount=127),
            "non-model-skip": xcresult(skipped=sorted(M.IOS_MODEL_TESTS) + ["IOSSegmentEditTests/testSkipped()"]),
            "count-missing": (json.dumps({k: v for k, v in json.loads(good_summary).items() if k != "failedTests"}),
                              good_tests),
            "count-bool": xcresult(failedTests=False),
            "count-negative": xcresult(skippedTests=-1),
            "summary-not-json": ("", good_tests),
            "tests-not-json": (good_summary, "{"),
            "tests-shape": (good_summary, json.dumps({"testNodes": {}})),
        }
        for name, (summary, tests) in cases.items():
            with self.subTest(name=name):
                self.assertTrue(M.ios_results(summary, tests, 0)[0])
        for code in (1, 65, -9):
            with self.subTest(exit=code):
                self.assertIn(f"xcodebuild exit {code}", M.ios_results(good_summary, good_tests, code)[0])
        unknown = json.loads(good_tests)
        unknown["testNodes"][0]["children"][0]["children"][0]["children"][0]["result"] = "Mixed"
        self.assertTrue(M.ios_results(good_summary, json.dumps(unknown), 0)[0])

    def test_G42_expected_failures_match_the_test_tree(self):
        # The summary total counts expectedFailures, so the tree must hold exactly that many Expected Failure cases.
        ef = "IOSSegmentEditTests/testKnownIssue()"
        cases = {
            "summary-only": xcresult(passed=1, skipped=[], expectedFailures=1, totalTestCount=2),
            "tree-only": xcresult(passed=1, skipped=[], expected=[ef], expectedFailures=0, totalTestCount=1),
        }
        for name, (summary, tests) in cases.items():
            with self.subTest(name=name):
                self.assertIn("test tree does not match the summary", M.ios_results(summary, tests, 0)[0])
        summary, tests = xcresult(passed=1, skipped=[], expected=[ef])
        self.assertEqual(json.loads(summary)["totalTestCount"], 2)
        self.assertEqual(M.ios_results(summary, tests, 0)[0], [])
        d = tree({"s.json": cases["summary-only"][0].encode(), "t.json": cases["summary-only"][1].encode(),
                  "ts.json": cases["tree-only"][0].encode(), "tt.json": cases["tree-only"][1].encode(),
                  "ok.json": summary.encode(), "okt.json": tests.encode()})
        for s, t, code in (("s", "t", 1), ("ts", "tt", 1), ("ok", "okt", 0)):
            with self.subTest(cli=s):
                r = run("ios-results", os.path.join(d, s + ".json"), os.path.join(d, t + ".json"),
                        "--xcodebuild-exit", "0")
                self.assertEqual(r.returncode, code, r.stdout)

    def test_G42_command_line_reports_counts_and_skips(self):
        summary, tests = xcresult(passed=3)
        bad_summary, bad_tests = xcresult(passed=0)
        d = tree({"s.json": summary.encode(), "t.json": tests.encode(), "bs.json": bad_summary.encode(),
                  "bt.json": bad_tests.encode()})
        ok = run("ios-results", os.path.join(d, "s.json"), os.path.join(d, "t.json"), "--xcodebuild-exit", "0")
        self.assertEqual(ok.returncode, 0, ok.stdout)
        self.assertIn("passedTests=3 failedTests=0", ok.stdout)
        for t in M.IOS_MODEL_TESTS:
            self.assertIn(f"ios-sim skipped: {t}", ok.stdout)
        crashed = run("ios-results", os.path.join(d, "s.json"), os.path.join(d, "t.json"), "--xcodebuild-exit", "65")
        self.assertEqual(crashed.returncode, 1)
        self.assertIn("xcodebuild exit 65", crashed.stdout)
        none = run("ios-results", os.path.join(d, "bs.json"), os.path.join(d, "bt.json"), "--xcodebuild-exit", "0")
        self.assertEqual(none.returncode, 1)
        self.assertIn("no test passed", none.stdout)

    def test_G42_model_tests_exist_and_skip_only_without_the_model(self):
        # Each allowed skip names a real test that calls a model guard; a renamed test fails here, not silently.
        sources = ""
        folder = os.path.join(ROOT, "iOS", "UnitTests")
        for name in sorted(os.listdir(folder)):
            with open(os.path.join(folder, name), encoding="utf-8") as f:
                sources += f.read()
        guards = ("try requireBundledKey2TextV4()", "try requireV4Model()",
                  "guard let modelDir = Self.resolveLocalHostModelDirectory() else {")
        for test in M.IOS_MODEL_TESTS:
            suite, func = test.split("/")
            with self.subTest(test=test):
                cls = sources.split(f"final class {suite}: XCTestCase {{", 1)
                self.assertEqual(len(cls), 2)
                cls = cls[1].split("\nfinal class ", 1)[0]
                body = cls.split(f"    func {func[:-2]}() throws {{\n", 1)
                self.assertEqual(len(body), 2)
                first = body[1].lstrip().split("\n", 1)[0]
                # The guard is the first statement of the test, or the class setUp skips without the model.
                set_up = cls.split("    override func setUp() async throws {\n", 1)
                set_up = set_up[1].split("\n    }\n", 1)[0] if len(set_up) == 2 else ""
                set_up_guard = ("guard IOSKey2TextEngine.bundledVariants.isSuperset(of: [.v2p9a, .v4]) else {" in set_up
                                and 'throw XCTSkip("Spec 054 AB9 needs iOS/Vendor/key2text-v2p9a-30k and key2text-v4 bundled")' in set_up)
                self.assertTrue(any(first.endswith(g) for g in guards) or set_up_guard, first)
        with open(os.path.join(HERE, "ci-ios-sim.sh"), encoding="utf-8") as f:
            sim = f.read()
        self.assertIn('TEST_RUNNER_TAIPO_QWEN3_ASR_MODEL_DIR="$work/no-model" xcodebuild test', sim)

    def test_G42_every_test_that_may_skip_is_listed(self):
        # The other direction: a test that skips without the model but is missing from the lists fails here.
        folder = os.path.join(ROOT, "iOS", "UnitTests")
        sources = []
        for name in sorted(os.listdir(folder)):
            with open(os.path.join(folder, name), encoding="utf-8") as f:
                sources.append(f.read())
        listed = M.IOS_MODEL_TESTS | M.IOS_ON_DEMAND_TESTS | IOS_SOURCE_SKIPS
        found, problems = tests_that_may_skip(sources)
        self.assertEqual((found ^ listed, problems), (set(), []))

    SHARED = ("func needModel() throws {\n    throw XCTSkip(\"no model\")\n}\n"
              "private func needBoth() throws {\n    try needModel()\n}\n")
    SUITE = ("final class NewTests: XCTestCase {\n    private func open() throws {\n        try needBoth()\n    }\n"
             "    func testDirect() throws {\n        throw XCTSkip(\"no model\")\n    }\n"
             "    func testThroughHelpers() throws {\n        try open()\n    }\n"
             "    func testPlain() {\n        // open() is only named here\n        model.open()\n    }\n}\n")

    def test_G42_the_skip_reading_follows_helpers_and_setUp(self):
        found, problems = tests_that_may_skip([self.SHARED, self.SUITE])
        self.assertEqual((found, problems), ({"NewTests/testDirect()", "NewTests/testThroughHelpers()"}, []))
        set_up = self.SUITE.replace("    private func open()", "    override func setUp() async throws {\n"
                                    "        try needModel()\n    }\n    private func open()")
        self.assertIn("NewTests/testPlain()", tests_that_may_skip([self.SHARED, set_up])[0])

    def test_G42_a_skip_belongs_to_its_own_function(self):
        listed = "    func testListed() throws {\n        throw XCTSkip(\"x\")\n    }\n"
        for spaces in (0, 2, 6, 8):
            with self.subTest(indentation=spaces):
                found, problems = tests_that_may_skip(["final class A: XCTestCase {\n" + listed + " " * spaces
                                                       + "func testOther() throws { throw XCTSkip(\"x\") }\n}\n"])
                self.assertEqual(found, {"A/testListed()", "A/testOther()"})
                self.assertNotEqual(problems, [])
        same_line = ("    func testOther() throws {\n        let url = \"https://example.org\"; throw XCTSkip(url)\n    }\n"
                     "    func testBraces() {\n        let a = \"}\", b = #\"}\"}\"#  // }\n    }\n"
                     "    func testBlock() throws { /* } */ try XCTSkipIf(true) }\n"
                     "    func testLocal() throws {\n        func helper() throws { throw XCTSkip(\"x\") }\n        try helper()\n    }\n"
                     "    func testOnlyText() {\n        let a = \"throw XCTSkip()\"  // throw XCTSkip()\n    }\n")
        found, problems = tests_that_may_skip(["final class A: XCTestCase {\n" + listed + same_line + "}\n"])
        self.assertEqual((found, problems), ({"A/testListed()", "A/testOther()", "A/testBlock()", "A/testLocal()"}, []))
        self.assertNotEqual(tests_that_may_skip(["final class A: XCTestCase {\n" + listed])[1], [], "a missing brace")

    def test_G42_helpers_of_one_name_in_several_files_are_read_together(self):
        files = ["import XCTest\nfunc needModel() throws {\n    throw XCTSkip(\"no model\")\n}\n",
                 "import XCTest\nfunc needModel(_ value: Int) {\n    print(value)\n}\n",
                 "import XCTest\nfinal class X: XCTestCase {\n    func testOther() throws { try needModel() }\n}\n"]
        for order in (files, files[::-1]):
            self.assertEqual(tests_that_may_skip(order), ({"X/testOther()"}, []))

    def test_G42_a_skip_the_reading_cannot_follow_fails(self):
        cases = {
            "self-call": self.SUITE.replace("        try open()", "        try self.open()"),
            "type-call": self.SUITE.replace("        try open()", "        try Self.open()"),
            "setUpWithError": self.SUITE.replace("    private func open()", "    override func setUpWithError() throws {\n"
                                                 "        try needModel()\n    }\n    private func open()"),
            "enabled": "import Testing\n@Test(.enabled(if: hasModel)) func a() {}\n",
            "disabled": "import Testing\n@Suite(.disabled(\"no model\")) struct S {}\n",
            "disabled-on-its-own-line": "import Testing\n@Test(\n    .disabled()\n) func a() {}\n",
            "extension": self.SUITE + "extension NewTests {\n    func testMore() throws {\n"
                         "        throw XCTSkip(\"no model\")\n    }\n}\n",
            "indentation": self.SUITE.replace("    func testDirect()", "  func testDirect()").replace("    private func open()",
                                                                                                   "  private func open()"),
        }
        for name, source in cases.items():
            with self.subTest(form=name):
                self.assertNotEqual(tests_that_may_skip([self.SHARED, source])[1], [])

    def test_G42_on_demand_tests_exist_and_skip_for_their_own_reason(self):
        self.assertFalse(M.IOS_ON_DEMAND_TESTS & M.IOS_MODEL_TESTS)
        self.assertEqual(M.ios_results(*xcresult(skipped=sorted(M.IOS_ON_DEMAND_TESTS)), 0)[0], [])
        for test in M.IOS_ON_DEMAND_TESTS:
            suite, func = test.split("/")
            with self.subTest(test=test):
                with open(os.path.join(ROOT, "iOS", "UnitTests", suite + ".swift"), encoding="utf-8") as f:
                    source = f.read()
                self.assertIn(f"    func {func} throws {{", source)
                self.assertTrue('environment["TAIPO_MEASURE"]' in source or "canSendMail()" in source)


class SpecListSizeTests(unittest.TestCase):
    """G42: Spec 019 gives the size of both skip lists. G54: docs/ is private, so a public checkout skips this and says why."""

    def test_G42_the_spec_gives_the_size_of_both_lists(self):
        spec = spec_019(ROOT)
        if spec is None:
            self.skipTest("Spec 019 is not in the public repository")
        self.assertIn(f"`IOS_MODEL_TESTS` 共 {len(M.IOS_MODEL_TESTS)} 項", spec)
        self.assertIn(f"`IOS_ON_DEMAND_TESTS` 共 {len(M.IOS_ON_DEMAND_TESTS)} 項", spec)

    def test_G54_a_missing_spec_is_skipped_only_in_a_public_checkout(self):
        root = {"Package.swift": b"", "Sources/taipo-dev/main.swift": b""}
        printed = io.StringIO()
        with contextlib.redirect_stderr(printed):
            self.assertIsNone(spec_019(tree(root), "public"))
        self.assertIn("skipped: docs/specs/019-public-sync/spec.md is not in the public repository", printed.getvalue())
        with self.assertRaises(FileNotFoundError):
            spec_019(tree({**root, "private/x": b"", ".public-exclude": b""}), "private")
        for files, kind in ((root, ""), (root, "private"), ({**root, "private/x": b""}, "public"), ({"README.md": b""}, "public")):
            with self.subTest(files=sorted(files), kind=kind), self.assertRaises(PL.NotACheckout):
                spec_019(tree(files), kind)


class IosOverlayTests(unittest.TestCase):
    """G42: the CI-only overlay changes only what needs iOS/Vendor/, and the link stub covers LiveVoice.swift."""

    @classmethod
    def setUpClass(cls):
        parsers = WP.standard_parsers()
        assert parsers, "a standard YAML parser (ruby or PyYAML) is required"

        def load_yaml(*parts):
            with open(os.path.join(ROOT, *parts), encoding="utf-8") as f:
                return WP.standard_tree(f.read(), parsers[0])
        cls.ship = load_yaml("iOS", "project.yml")
        cls.overlay = load_yaml("scripts", "ci-ios-sim", "project.yml")
        cls.rust_overlay = load_yaml("scripts", "taipo-core-ffi", "ios-project.yml")

    def test_G42_overlay_includes_the_shipping_spec(self):
        self.assertEqual(self.overlay["include"], [{"path": "../../iOS/project.yml", "relativePaths": "true"}])
        self.assertEqual(set(self.overlay), {"include", "targetTemplates", "targets"})
        self.assertEqual(
            set(self.overlay["targets"]),
            {"SherpaOnnxC", "TaipoKey2TextCoreML", "TaipoRustCore", "TaipoUITestApp", "TaipoIOSUnitTests"},
        )
        self.assertEqual(
            self.overlay["targets"]["TaipoIOSUnitTests"],
            {"sources": [{"path": "NoRustCompositionSurfaceTests.swift"}]},
        )
        self.assertEqual(set(self.overlay["targetTemplates"]), {"VoiceApp"})

    def test_G42_rust_overlay_excludes_no_rust_surface_tests_and_preserves_shipping_unit_test_sources(self):
        def normalize(base, entries):
            out = []
            for e in entries:
                if isinstance(e, dict):
                    item = dict(e)
                    item["path"] = os.path.normpath(os.path.join(base, item["path"]))
                    out.append(item)
                else:
                    out.append({"path": os.path.normpath(os.path.join(base, e))})
            return out

        rust_unit = self.rust_overlay["targets"]["TaipoIOSUnitTests"]
        self.assertIn("sources:REPLACE", rust_unit)
        rust_sources = normalize("scripts/taipo-core-ffi", rust_unit["sources:REPLACE"])
        ship_sources = normalize("iOS", self.ship["targets"]["TaipoIOSUnitTests"]["sources"])
        self.assertEqual(rust_sources, ship_sources)
        self.assertFalse(any("NoRustCompositionSurfaceTests.swift" in s["path"] for s in rust_sources))

    def test_G42_overlay_only_swaps_the_vendor_framework(self):
        ship = self.ship["targetTemplates"]["VoiceApp"]["dependencies"]
        ci = self.overlay["targetTemplates"]["VoiceApp"]["dependencies:REPLACE"]
        vendor = [d for d in ship if "framework" in d]
        self.assertEqual(vendor, [{"framework": "Vendor/SherpaOnnxC.xcframework", "embed": "true"}])
        self.assertEqual([d for d in ship if "framework" not in d], ci[:-1])
        self.assertEqual(ci[-1], {"target": "SherpaOnnxC", "embed": "true"})

    def test_UF28_overlay_builds_the_rust_core_target_without_rust(self):
        ship, ci = self.ship["targets"]["TaipoRustCore"], self.overlay["targets"]["TaipoRustCore"]
        self.assertEqual(ship["sources"], [{"path": "../Packages/TaipoCoreFFI/Sources/TaipoRustCore"}])
        self.assertEqual(ci["sources:REPLACE"], [{"path": "../../Packages/TaipoCoreFFI/Sources/TaipoRustCore", "excludes": ["Generated"]}])
        rust = [d for d in ship["dependencies"] if "framework" in d]
        self.assertEqual(rust, [{"framework": "../Packages/TaipoCoreFFI/Artifacts/TaipoCoreFFI.xcframework", "embed": "false"}])
        self.assertEqual([d for d in ship["dependencies"] if "framework" not in d], ci["dependencies:REPLACE"])

    def test_G42_overlay_drops_only_vendor_sources(self):
        def rebased(entry):
            path = entry["path"] if isinstance(entry, dict) else entry
            return os.path.normpath(os.path.join("iOS", path))

        for target, key in (("TaipoKey2TextCoreML", "sources"), ("TaipoUITestApp", "sources")):
            with self.subTest(target=target):
                ship = [rebased(e) for e in self.ship["targets"][target][key]]
                ci = [os.path.normpath(os.path.join("scripts/ci-ios-sim", e["path"] if isinstance(e, dict) else e))
                      for e in self.overlay["targets"][target][key + ":REPLACE"]]
                self.assertEqual([p for p in ship if not p.startswith("iOS/Vendor/")], ci)
                self.assertTrue(any(p.startswith("iOS/Vendor/") for p in ship))
        with open(os.path.join(ROOT, "scripts", "ci-ios-sim", "project.yml"), encoding="utf-8") as f:
            text = f.read()
        self.assertNotIn("Vendor/", "".join(l for l in text.splitlines(True) if not l.lstrip().startswith("#")))

    def test_G42_stub_declares_every_sherpa_symbol_live_voice_uses(self):
        import re
        with open(os.path.join(ROOT, "iOS", "App", "LiveVoice.swift"), encoding="utf-8") as f:
            used = set(re.findall(r"\bSherpaOnnx[A-Za-z]+", f.read())) - {"SherpaOnnxC"}
        stub = os.path.join(ROOT, "scripts", "ci-ios-sim", "stub")
        with open(os.path.join(stub, "SherpaOnnxC.h"), encoding="utf-8") as f:
            header = f.read()
        with open(os.path.join(stub, "SherpaOnnxCStub.c"), encoding="utf-8") as f:
            body = f.read()
        self.assertTrue(used)
        for symbol in sorted(used):
            with self.subTest(symbol=symbol):
                self.assertRegex(header, rf"\b{symbol}\b")
        functions = re.findall(r"\b(SherpaOnnx[A-Za-z]+)\(", header)
        self.assertEqual(sorted(functions), sorted(s for s in used if s not in re.findall(r"\} (SherpaOnnx\w+);", header)))
        for fn in functions:
            self.assertRegex(body, rf"\b{fn}\(")
        self.assertNotIn("return &", body)  # nothing is ever created
        self.assertIn("CI-only link stub", header)


class WorkflowAlignmentTests(unittest.TestCase):
    """G36 and G37: ci.yml has every public matrix job and artifact step of the policy tables, and runs these
    tests; the policy check (G30) then fixes their runners, needs, conditions and artifact inputs."""

    @classmethod
    def setUpClass(cls):
        with open(os.path.join(ROOT, ".github", "workflows", "ci.yml"), encoding="utf-8") as f:
            cls.doc = WP.parse_yaml(f.read())
        cls.jobs = cls.doc["jobs"]

    def test_G36_every_public_job_exists_with_its_condition(self):
        for job_id, (runner, needs, cond) in WP.PUBLIC_JOBS.items():
            with self.subTest(job=job_id):
                job = self.jobs[job_id]
                self.assertEqual(job["runs-on"], runner)
                self.assertEqual(list(job["needs"]), needs)
                self.assertEqual(WP._norm(job["if"]), WP._norm(cond))
        public = {j for j, job in self.jobs.items() if WP._requires(job.get("if"), [WP.PUBLIC_REPO])}
        self.assertEqual(public, set(WP.PUBLIC_JOBS))

    def test_G36_changes_job_outputs_has_linux(self):
        changes = self.jobs["changes"]
        self.assertEqual(changes["outputs"]["has_linux"], "${{ steps.linux.outputs.has_linux }}")
        step = [s for s in changes["steps"] if s.get("id") == "linux"]
        self.assertEqual(len(step), 1)
        self.assertIn("scripts/ci_matrix.py has-linux", step[0]["run"])
        self.assertIn("has_linux=true|has_linux=false) ;;", step[0]["run"])  # anything else fails the step
        linux = {j for j, (_, _, cond) in WP.PUBLIC_JOBS.items() if WP.HAS_LINUX in cond}
        self.assertEqual(linux, {"linux-simd", "linux-deb-2204", "linux-install-matrix", "linux-arm64"})

    def test_G37_every_artifact_step_exists_once(self):
        seen = []
        for job_id, job in self.jobs.items():
            for step in job["steps"]:
                uses = step.get("uses", "")
                if uses.startswith(("actions/upload-artifact", "actions/download-artifact")):
                    seen.append((job_id, uses))
        self.assertEqual(sorted(seen), sorted(WP.ARTIFACTS))

    def test_G37_the_tests_run_in_ci(self):
        run_text = "".join(s.get("run", "") for s in self.jobs["site-checks"]["steps"])
        self.assertIn("scripts/test_ci_matrix.py", run_text)
        self.assertIn("scripts/test_workflow_policy.py", run_text)
        self.assertIn("scripts/test_public_docs.py", run_text)

    def test_G67_every_listed_file_runs_once_on_linux(self):
        run = "python3 -I scripts/python_test_manifest.py run "
        with open(os.path.join(HERE, "python-test-manifest.json"), encoding="utf-8") as f:
            listed = set(json.load(f))
        ran = []
        for job_id, job in self.jobs.items():
            for step in job["steps"]:
                lines = [line for line in step.get("run", "").splitlines() if "python_test_manifest.py" in line and " run " in line]
                if lines:
                    self.assertIn(job_id, ("site-checks", "public-boundary"))
                    self.assertEqual(set(step), {"name", "run"})  # no if, no env, no other shell
                    self.assertFalse(set(job) & {"if", "needs", "strategy", "env", "defaults"})
                    self.assertTrue(all(line.startswith(run) for line in lines), lines)
                    ran += [line[len(run):] for line in lines]
        self.assertEqual(sorted(ran), sorted(listed))  # an extra word such as `|| true` is a difference too
        self.assertEqual(self.jobs["core"]["steps"][-1], {"name": "Python test results of this Mac", "if": "${{ !cancelled() }}",
                                                          "run": 'cat "$RUNNER_TEMP/python-suites.log"'})
        boundary = self.jobs["public-boundary"]
        self.assertEqual((boundary["runs-on"], boundary["timeout-minutes"], len(boundary["steps"])), ("ubuntu-latest", "15", 3))
        self.assertEqual([s["run"] for s in boundary["steps"][1:]],
                         [run + "scripts/test_public_test_branch.py", run + "scripts/test_public_scan.py"])
        self.assertIn("python3 -I scripts/test_python_test_manifest.py\n", "".join(s.get("run", "") for s in self.jobs["site-checks"]["steps"]))

    def test_G37_core_packs_only_the_cli_and_its_bundle(self):
        pack = [s for s in self.jobs["core"]["steps"] if "ci_matrix.py pack" in s.get("run", "")]
        self.assertEqual(len(pack), 1)
        self.assertEqual(WP._norm(pack[0]["if"]), WP._norm(WP.PUBLIC_REPO))
        line = pack[0]["run"].split("ci_matrix.py pack", 1)[1].replace("\\\n", " ").split()
        self.assertEqual(line, ["--out", "ci-artifacts/macos-cli", "--name", "taipo-cli", '"$bin/taipo"',
                                '"$bin/Taipo_TaipoCore.bundle"'])

    def test_G38_macos_steps_use_the_checks(self):
        compat = "".join(s.get("run", "") for s in self.jobs["macos-15-compat"]["steps"])
        for needle in ("ci_matrix.py verify ci-artifacts/macos-cli --expect taipo-cli.tar", "ci_matrix.py unpack",
                       "macos-compat --min 14.0", "--no-model"):
            self.assertIn(needle, compat)
        build = self.jobs["macos-15-build"]
        self.assertEqual(build["env"]["DEVELOPER_DIR"], "/Applications/Xcode_26.3.app/Contents/Developer")
        self.assertIn("swift test --no-parallel", "".join(s.get("run", "") for s in build["steps"]))
        with open(os.path.join(ROOT, "scripts", "ci-fixtures", "macos-compat-no-model.json"), encoding="utf-8") as f:
            self.assertTrue(json.load(f)["cases"])

    def test_G38_public_macos_swift_jobs_have_uv_before_the_tests(self):
        # Y4 scores through scripts/asr/s2twp.py with uv; without uv its verdict is UNDERPOWERED_INCONCLUSIVE.
        # uv comes from scripts/ci-uv.sh: one pinned release, SHA-256 checked, never brew or a floating version.
        for job_id in ("core", "macos-15-build"):
            with self.subTest(job=job_id):
                runs = [s.get("run", "") for s in self.jobs[job_id]["steps"]]
                uv = [i for i, r in enumerate(runs) if r.strip() == "scripts/ci-uv.sh"]
                tests = [i for i, r in enumerate(runs) if "swift test" in r]
                self.assertEqual(len(uv), 1)
                self.assertLess(uv[0], tests[0])
                self.assertFalse(any("brew install" in r for r in runs))
        uv_step = [s for s in self.jobs["core"]["steps"] if s.get("run", "").strip() == "scripts/ci-uv.sh"][0]
        self.assertEqual(WP._norm(uv_step["if"]), WP._norm(WP.PUBLIC_REPO))
        with open(os.path.join(HERE, "ci-uv.sh"), encoding="utf-8") as f:
            script = f.read()
        self.assertRegex(script, r"\nUV_VERSION=[0-9]+\.[0-9]+\.[0-9]+\n")
        self.assertRegex(script, r"\nUV_SHA256=[0-9a-f]{64}\n")
        self.assertIn("shasum -a 256 -c", script)
        self.assertIn("https://github.com/astral-sh/uv/releases/download/$UV_VERSION/", script)

    def test_G39_linux_steps_use_the_checks(self):
        install = "".join(s.get("run", "") for s in self.jobs["linux-install-matrix"]["steps"])
        for needle in ("ci_matrix.py verify ci-artifacts/debs --expect taipo-ibus.deb --expect fcitx5-taipo.deb",
                       "elf --max-glibc 2.35 --machine x86_64 --package-file fcitx5-taipo:fcitx5-taipo.so",
                       "/usr/lib/taipo/libexec/taipo-ibus-engine", "/usr/lib/taipo/lib/libtaipo_core.so",
                       "/debs/taipo-ibus.deb /debs/fcitx5-taipo.deb", "doctor --framework ibus --json",
                       "ci_matrix.py doctor", "su - tester"):
            self.assertIn(needle, install)
        self.assertNotIn("$(", install)  # a command substitution that matches nothing still passes (Astra)
        self.assertNotIn("*", install)
        images = list(self.jobs["linux-install-matrix"]["strategy"]["matrix"]["image"])
        self.assertEqual([i.split("@")[0] for i in images], ["ubuntu:22.04", "ubuntu:24.04", "debian:12"])
        self.assertTrue(all("@sha256:" in i for i in images))
        build = "".join(s.get("run", "") + str(s.get("env", "")) for s in self.jobs["linux-deb-2204"]["steps"])
        self.assertIn("ubuntu:22.04@sha256:", build)
        self.assertIn("sums --out ci-artifacts/debs --from \"$RUNNER_TEMP/out\" 'taipo-ibus.deb=taipo-ibus_*.deb' "
                      "'fcitx5-taipo.deb=fcitx5-taipo_*.deb'", " ".join(build.replace("\\\n", " ").split()))

    def test_G42_ios_sim_job_runs_the_pinned_helpers(self):
        job = self.jobs["ios-sim"]
        self.assertEqual(job["timeout-minutes"], "30")
        self.assertEqual(set(job), {"needs", "if", "runs-on", "timeout-minutes", "steps"})
        steps = job["steps"]
        self.assertEqual(steps[0], {"uses": "actions/checkout@v4", "with": {"persist-credentials": "false"}})
        runs = [s.get("run", "").strip() for s in steps]
        self.assertEqual(runs[-2:], ["scripts/ci-xcodegen.sh", "scripts/ci-ios-sim.sh"])
        self.assertEqual([s.get("uses") for s in steps if "uses" in s], ["actions/checkout@v4"])
        self.assertFalse(any("env" in s or "if" in s for s in steps))
        self.assertFalse(any("brew" in r or "secrets." in r or "Vendor" in r for r in runs))

    def test_G42_xcodegen_is_one_pinned_release(self):
        with open(os.path.join(HERE, "ci-xcodegen.sh"), encoding="utf-8") as f:
            script = f.read()
        with open(os.path.join(HERE, "ci-ios-sim.sh"), encoding="utf-8") as f:
            sim_script = f.read()
        import re
        version = re.search(r"\nXCODEGEN_VERSION=([0-9]+\.[0-9]+\.[0-9]+)\n", script)
        self.assertIsNotNone(version)
        self.assertRegex(script, r"\nXCODEGEN_SHA256=[0-9a-f]{64}\n")
        self.assertIn("shasum -a 256 -c", script)
        self.assertIn("https://github.com/yonaskolb/XcodeGen/releases/download/$XCODEGEN_VERSION/xcodegen.zip", script)
        self.assertIn('= "Version: $XCODEGEN_VERSION"', script)
        self.assertNotIn("brew install", script)
        self.assertIn(f"\nXCODEGEN_VERSION={version.group(1)}\n", sim_script)
        for needle in ("test ! -e iOS/Vendor", "--spec scripts/ci-ios-sim/project.yml", "ci_matrix.py ios-simulator",
                       "CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO", "-resultBundlePath",
                       "ci_matrix.py ios-results", '--xcodebuild-exit "$code"', "simctl delete"):
            self.assertIn(needle, sim_script)
        code = [l for l in sim_script.splitlines() if not l.startswith("#") and "test ! -e iOS/Vendor" not in l]
        self.assertFalse([l for l in code if "Vendor" in l])

    def test_G40_three_simd_processes(self):
        simd = "".join(s.get("run", "") for s in self.jobs["linux-simd"]["steps"])
        for mode in ("auto", "no-vnni", "scalar"):
            self.assertIn(f"simd --mode {mode} -- cargo test --locked -- --show-output", simd)  # prints branch_hits
        arm = "".join(s.get("run", "") for s in self.jobs["linux-arm64"]["steps"])
        self.assertIn('test "$(uname -m)" = aarch64', arm)
        self.assertIn("simd --mode auto -- cargo test --locked -- --show-output", arm)
        self.assertIn("cargo build --release --locked", arm)
        self.assertNotIn("build-deb", arm)


if __name__ == "__main__":
    unittest.main()
