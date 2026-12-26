#!/usr/bin/env python3
"""Spec 019 Behavior 14: declarative policy for GitHub Actions workflows.

Usage:
  workflow_policy.py [--root DIR] [--public]

Checks every file in DIR/.github/workflows (default: the repository of this script). A workflow listed in
PUBLIC_WORKFLOWS is checked against its public entry. With --public (the leak gate uses the same mode on the
generated public tree) any other file fails as workflow-unknown; without it, files listed in
PRIVATE_WORKFLOWS (never published: .public-exclude) are checked against their private entry.

Workflows are parsed, not grepped, with a strict YAML subset parser: block mappings and sequences, flow
sequences of plain or quoted scalars, quoted scalars and block scalars (| and >). Anchors, aliases, tags,
flow mappings, merge keys, duplicate keys, tabs, multi-line plain scalars, plain scalars with `: ` or a
trailing `:`, and multiple documents fail as workflow-parse (fail closed): GitHub's parser must never see
something this one did not. Every workflow is also parsed by a standard YAML parser (PyYAML when it imports,
and Ruby's Psych when `ruby` is on PATH); a parse error there, a different tree, or no standard parser at all
fails as workflow-parse.

Expressions (`${{ ... }}` and every if: value) are tokenized with GitHub's expression syntax: single-quoted
strings ('' escapes a quote), identifiers, numbers, operators and brackets. A `}}` or `(` inside a string is
string text. An unterminated expression or an unknown character fails as workflow-parse. A job of a workflow
with a JOB_IFS entry must have exactly the approved if: condition (compared token by token); any other job id
or condition fails (workflow-job). A deploy secret may appear only as the whole env value of its one named
step, in its one job, after which no step runs. Every actions/checkout step needs `persist-credentials:
false`.

Output: `path:line rule`, one per finding; values are never printed. Exit 0 = clean, 1 = findings.
Standard library only, plus a standard YAML parser (PyYAML, or the `ruby` binary). Python 3.10+.
"""
import argparse
import functools
import json
import os
import re
import shutil
import subprocess
import sys

WORKFLOW_DIR = ".github/workflows"

# The only self-hosted runner expression allowed, exactly: private repo -> the private runner labels, any other
# repository -> GitHub-hosted macOS. Spec 019 Behavior 2.
CORE_RUNNER = ("${{ github.repository == 'unknowntpo/taipo-private' && "
               "fromJSON('[\"self-hosted\",\"macOS\",\"ARM64\"]') || 'macos-26' }}")
PUBLIC_REPO = "github.repository == 'unknowntpo/taipo'"
PUBLIC_MAIN = [PUBLIC_REPO, "github.ref == 'refs/heads/main'"]
PRIVATE_REPO = "github.repository == 'unknowntpo/taipo-private'"
# Spec 019: the publish job is only for new tags, and manual runs only preview main.
PAGES_IF = " && ".join(PUBLIC_MAIN)
SYNC_DRY_RUN_IF = PRIVATE_REPO + " && github.ref == 'refs/heads/main' && github.event_name == 'workflow_dispatch'"
SYNC_CLAUSES = [PRIVATE_REPO, "startsWith(github.ref, 'refs/tags/public-')", "github.event_name == 'push'",
                "github.event.created", "!github.event.deleted", "!github.event.forced", "github.run_attempt == '1'"]
SYNC_IF = " && ".join(SYNC_CLAUSES)
SYNC_CHECKOUT = {"uses": "actions/checkout@v4", "with": {"fetch-depth": "0", "persist-credentials": "false"}}
SYNC_MAIN_CHECKOUT = {**SYNC_CHECKOUT, "with": {**SYNC_CHECKOUT["with"], "ref": "refs/heads/main"}}
SYNC_PREVIEW = {"name": "Dry run",
                "run": 'scripts/public-sync.sh --dry-run --release --public https://github.com/unknowntpo/taipo.git --source "$GITHUB_SHA"'}

SYNC_CONCURRENCY = {"group": "public-sync", "cancel-in-progress": "false"}
SYNC_RUN = r"""if [ -z "$PUBLIC_DEPLOY_KEY" ]; then echo "PUBLIC_DEPLOY_KEY is not set; fail closed" >&2; exit 1; fi
key="$RUNNER_TEMP/public_deploy_key"
trap 'rm -f "$key"' EXIT
printf '%s\n' "$PUBLIC_DEPLOY_KEY" > "$key"
chmod 600 "$key"
unset PUBLIC_DEPLOY_KEY
# GitHub's published SSH host key (docs: "GitHub's SSH key fingerprints").
echo "github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl" > "$RUNNER_TEMP/known_hosts"
export GIT_SSH_COMMAND="ssh -i $key -o IdentitiesOnly=yes -o UserKnownHostsFile=$RUNNER_TEMP/known_hosts -o StrictHostKeyChecking=yes"
scripts/public-sync.sh --public git@github.com:unknowntpo/taipo.git --tag-ref "$GITHUB_REF" --source "$GITHUB_SHA"
"""
SYNC_STEP = {
    "name": "Sync",
    "env": {"PRIVATE_READ_TOKEN": "${{ github.token }}", "PUBLIC_DEPLOY_KEY": "${{ secrets.PUBLIC_DEPLOY_KEY }}"},
    "run": SYNC_RUN,
}

# The public cross-device matrix of ci.yml (Spec 019 G36–G40, G42): job id -> (runner, needs, the exact if:). These
# jobs run only in the public repo, where GitHub-hosted standard runners are free; the Linux ones also wait
# for linux/ (has_linux).
NEEDS_SWIFT = "needs.changes.outputs.needs_swift == 'true'"
HAS_LINUX = "needs.changes.outputs.has_linux == 'true'"
PUBLIC_JOBS = {
    "macos-15-compat": ("macos-15", ["changes", "core"], f"{PUBLIC_REPO} && {NEEDS_SWIFT}"),
    "macos-15-build": ("macos-15", ["changes"], f"{PUBLIC_REPO} && {NEEDS_SWIFT}"),
    "ios-sim": ("macos-26", ["changes"], f"{PUBLIC_REPO} && {NEEDS_SWIFT}"),
    "linux-simd": ("ubuntu-24.04", ["changes"], f"{PUBLIC_REPO} && {HAS_LINUX}"),
    "linux-deb-2204": ("ubuntu-24.04", ["changes"], f"{PUBLIC_REPO} && {HAS_LINUX}"),
    "linux-install-matrix": ("ubuntu-24.04", ["changes", "linux-deb-2204"], f"{PUBLIC_REPO} && {HAS_LINUX}"),
    "linux-arm64": ("ubuntu-24.04-arm", ["changes"], f"{PUBLIC_REPO} && {HAS_LINUX}"),
}
# Every job of ci.yml, exactly (None: no needs / no if). A new job, or another runner, needs or condition, fails.
CI_JOBS = {
    "changes": ("ubuntu-latest", None, None),
    "site-checks": ("ubuntu-latest", None, None),
    # Both repos, never conditional and never self-hosted: the slow public boundary tests (Behavior 20).
    "public-boundary": ("ubuntu-latest", None, None),
    # Both repos: the Linux module tests (linux/tests, the Rust core, the native builds, install.sh end to end).
    "linux": ("ubuntu-24.04", None, None),
    "core": (CORE_RUNNER, ["changes"], NEEDS_SWIFT),
    "public-sync-dry-run": ("ubuntu-latest", None, "github.repository == 'unknowntpo/taipo-private'"),
    **PUBLIC_JOBS,
}
# Every job of windows-core.yml: the Rust core on real Windows, only in the public repo.
WINDOWS_JOBS = {"windows-core": ("windows-2025", None, PUBLIC_REPO)}
# rerun-steps.yml: the test set TW-IME-Bench 2026.12 from its published zip. The file is only on ci/ios-test, never on main.
RERUN_UPLOAD = "actions/upload-artifact@ea165f8d65b6e75b540449e92b4886f43607fa02"  # v4.6.2; a tag can move
RERUN_JOBS = {f"rerun-{mac}": (mac, None, PUBLIC_REPO) for mac in ("macos-15", "macos-26")}
# (job, action) -> the exact `with:` of the one artifact step allowed there. The step (or its job) must require
# PUBLIC_REPO; uploads keep at most MAX_RETENTION_DAYS and list each file by name (never a folder), so nothing
# else that lands in the folder is uploaded. The files are the ones scripts/ci_matrix.py writes.
MAX_RETENTION_DAYS = 3
CLI_FILES = "ci-artifacts/macos-cli/taipo-cli.tar\nci-artifacts/macos-cli/SHA256SUMS\n"
DEB_FILES = "ci-artifacts/debs/taipo-ibus.deb\nci-artifacts/debs/fcitx5-taipo.deb\nci-artifacts/debs/SHA256SUMS\n"
ARTIFACTS = {
    ("core", "actions/upload-artifact@v4"): {"name": "taipo-cli-macos-arm64", "path": CLI_FILES,
                                             "retention-days": "1", "if-no-files-found": "error"},
    ("macos-15-compat", "actions/download-artifact@v4"): {"name": "taipo-cli-macos-arm64",
                                                          "path": "ci-artifacts/macos-cli"},
    ("linux-deb-2204", "actions/upload-artifact@v4"): {"name": "taipo-debs-2204", "path": DEB_FILES,
                                                       "retention-days": "1", "if-no-files-found": "error"},
    ("linux-install-matrix", "actions/download-artifact@v4"): {"name": "taipo-debs-2204",
                                                               "path": "ci-artifacts/debs"},
}
# (job, upload action) -> the exact step right before the upload: the one step that writes the artifact folder
# (ci_matrix.py pack and sums refuse a folder that is not empty). No step may run between it and the upload.
PRODUCERS = {
    ("core", "actions/upload-artifact@v4"): {
        "name": "Pack CLI for macos-15-compat",
        "if": PUBLIC_REPO,
        "run": ("swift build -c release --product taipo\n"
                "bin=$(swift build -c release --show-bin-path)\n"
                "python3 -I scripts/ci_matrix.py pack --out ci-artifacts/macos-cli --name taipo-cli \\\n"
                "  \"$bin/taipo\" \"$bin/Taipo_TaipoCore.bundle\"\n"),
    },
    ("linux-deb-2204", "actions/upload-artifact@v4"): {
        "name": "Package list",
        "run": ("python3 -I scripts/ci_matrix.py sums --out ci-artifacts/debs --from \"$RUNNER_TEMP/out\" \\\n"
                "  'taipo-ibus.deb=taipo-ibus_*.deb' 'fcitx5-taipo.deb=fcitx5-taipo_*.deb'\n"),
    },
}

# One entry per workflow file. Values are compared exactly; anything not listed fails.
PUBLIC_WORKFLOWS = {
    "ci.yml": {
        "events": {"pull_request", "push", "workflow_dispatch"},
        "permissions": {"contents": "read"},
        "runners": {"ubuntu-latest", "ubuntu-24.04", "ubuntu-24.04-arm", "macos-15", "macos-26", CORE_RUNNER},
        "actions": {"actions/checkout@v4", "actions/upload-artifact@v4", "actions/download-artifact@v4"},
        "secrets": {},
        "uploads": {},
        "jobs": CI_JOBS,
        "artifacts": ARTIFACTS,
    },
    "windows-core.yml": {
        "events": {"pull_request", "push", "workflow_dispatch"},
        "exact_events": {"push": {"branches": ["main", "ci/ios-test"]}, "pull_request": "", "workflow_dispatch": ""},
        "permissions": {"contents": "read"},
        "runners": {"windows-2025"},
        "actions": {"actions/checkout@11d5960a326750d5838078e36cf38b85af677262"},  # v4.4.0; a tag can move
        "secrets": {},
        "uploads": {},
        "jobs": WINDOWS_JOBS,
    },
    "rerun-steps.yml": {
        "events": {"push"},
        "exact_events": {"push": {"branches": ["ci/ios-test"], "paths": [".github/workflows/rerun-steps.yml"]}},
        "permissions": {"contents": "read"},
        "runners": {"macos-15", "macos-26"},
        "actions": {RERUN_UPLOAD},
        "secrets": {},
        "uploads": {},
        "jobs": RERUN_JOBS,
        "artifacts": {(job, RERUN_UPLOAD): {"name": job, "path": "taipo-rerun-2026.12/out", "retention-days": "3",
                                            "if-no-files-found": "error"} for job in RERUN_JOBS},
    },
    "pages.yml": {
        "events": {"push", "workflow_dispatch"},
        "push_branches": ["main"],
        "permissions": {"contents": "read"},
        # Pages and OIDC write only in the deploy job.
        "job_permissions": {"deploy": {"contents": "read", "pages": "write", "id-token": "write"}},
        "job_ifs": {"deploy": PAGES_IF},
        "runners": {"ubuntu-latest"},
        "actions": {"actions/checkout@v4", "actions/configure-pages@v5", "actions/upload-pages-artifact@v3",
                    "actions/deploy-pages@v4"},
        "secrets": {},
        # action -> the only path it may upload, and the job condition it needs (every clause, joined by &&).
        "uploads": {"actions/upload-pages-artifact@v3": ("site", PUBLIC_MAIN)},
    },
}
PRIVATE_WORKFLOWS = {
    "public-sync.yml": {
        "events": {"push", "workflow_dispatch"},
        "exact_events": {"push": {"tags": ["public-*"]}, "workflow_dispatch": ""},
        "permissions": {"contents": "read"},
        "runners": {"ubuntu-latest"},
        "actions": {"actions/checkout@v4"},
        "job_ifs": {"dry-run": SYNC_DRY_RUN_IF, "sync": SYNC_IF},
        # secret -> where it may appear: (job, environment, if clauses, step name). Only as the whole value of
        # the env key of the same name, in the one step with that name, which is the last step of the job;
        # every earlier step is an actions/checkout step.
        "secrets": {"PUBLIC_DEPLOY_KEY": ("sync", "public-sync", SYNC_CLAUSES, "Sync")},
        "uploads": {},
    },
}

PRIVILEGED_EVENTS = {"pull_request_target", "workflow_run", "issue_comment", "pull_request_review_comment",
                     "discussion_comment"}
UPLOAD_ACTIONS = ("actions/upload-artifact", "actions/download-artifact", "actions/upload-pages-artifact",
                  "actions/cache")
TOP_KEYS = {"name", "run-name", "on", "permissions", "concurrency", "jobs", "env", "defaults"}
JOB_KEYS = {"name", "needs", "if", "runs-on", "timeout-minutes", "steps", "outputs", "environment", "permissions",
            "concurrency", "env", "defaults", "strategy"}
# No continue-on-error at either level: a required job or step must not pass when it fails.
STEP_KEYS = {"name", "id", "if", "uses", "with", "run", "env", "shell", "working-directory", "timeout-minutes"}
TEST_SWITCHES = ("PUBLIC_SYNC_TEST_MODE", "PUBLIC_SYNC_BEFORE_PUSH", "TAIPO_PYTHON")
PERMISSION_LEVEL = {"none": 0, "read": 1, "write": 2}
RULES = ["workflow-unknown", "workflow-parse", "workflow-event", "workflow-permissions", "workflow-job",
         "workflow-runner", "workflow-action", "workflow-secret", "workflow-upload"]


# ---------------------------------------------------------------------------------------------------------
# YAML subset parser. Every node remembers its 1-based line.

class YamlError(Exception):
    def __init__(self, line, what):
        super().__init__(f"line {line}: {what}")
        self.line = line


class YStr(str):
    line = 0


class YMap(dict):
    line = 0


class YList(list):
    line = 0


def _node(cls, value, line):
    n = cls(value)
    n.line = line
    return n


def _strip_comment(line):
    quote = None
    for i, c in enumerate(line):
        if quote:
            if c == quote:
                quote = None
        elif c in "'\"" and (i == 0 or line[i - 1] in " [,:-"):
            quote = c
        elif c == "#" and (i == 0 or line[i - 1] in " \t"):
            return line[:i]
    return line


def _unquote(text, line):
    if text.startswith('"'):
        if len(text) < 2 or not text.endswith('"'):
            raise YamlError(line, "unterminated double-quoted scalar")
        body = text[1:-1]
        if re.search(r'(?<!\\)"', body):
            raise YamlError(line, "unsupported double-quoted scalar")
        return body.replace('\\"', '"').replace("\\\\", "\\")
    if text.startswith("'"):
        if len(text) < 2 or not text.endswith("'"):
            raise YamlError(line, "unterminated single-quoted scalar")
        body = text[1:-1]
        if re.search(r"(?<!')'(?!')", body.replace("''", "")):
            raise YamlError(line, "unsupported single-quoted scalar")
        return body.replace("''", "'")
    return text


def _scalar(text, line):
    text = text.strip()
    if not text:
        return _node(YStr, "", line)
    if text[0] in "&*!%@`{|>" or text.startswith("? ") or text in ("---", "..."):
        raise YamlError(line, "unsupported YAML syntax")
    if text[0] == "[":
        return _flow_seq(text, line)
    _plain_ok(text, line)
    return _node(YStr, _unquote(text, line), line)


def _plain_ok(text, line):
    """A plain (unquoted) scalar may not hold `: ` or end with `:`; YAML reads that as a mapping (ci.yml:271)."""
    if text[0] not in "'\"" and (": " in text or text.endswith(":")):
        raise YamlError(line, "plain scalar with ': ' (quote it)")


def _flow_seq(text, line):
    if not text.endswith("]"):
        raise YamlError(line, "multi-line flow sequence")
    body = text[1:-1].strip()
    items, cur, quote = [], "", None
    for c in body:
        if quote:
            cur += c
            if c == quote:
                quote = None
        elif c in "'\"":
            quote = c
            cur += c
        elif c in "[]{}":
            raise YamlError(line, "nested flow collection")
        elif c == ",":
            items.append(cur)
            cur = ""
        else:
            cur += c
    if quote:
        raise YamlError(line, "unterminated quote in flow sequence")
    if body:
        items.append(cur)
    out = YList()
    out.line = line
    for item in items:
        item = item.strip()
        if not item or item[0] in "&*!":
            raise YamlError(line, "unsupported flow sequence item")
        _plain_ok(item, line)
        out.append(_node(YStr, _unquote(item, line), line))
    return out


def _split_key(content, line):
    """Returns (key, rest) for `key: rest` / `key:`, or None when content is not a mapping entry."""
    if content[0] in "'\"":
        q = content[0]
        end = content.find(q, 1)
        if end < 0 or not content[end + 1:].startswith(":"):
            return None
        key, rest = content[1:end], content[end + 2:]
        if rest and not rest.startswith(" "):
            return None
        return key, rest.strip()
    m = re.match(r"([^\s'\"#\[\]{},&*!|>%@`][^:]*?|-[^\s:][^:]*?):(?: (.*)|$)", content)
    if not m:
        return None
    key = m.group(1).rstrip()
    if key == "<<":
        raise YamlError(line, "merge key")
    if key.startswith("? "):
        raise YamlError(line, "complex key")
    return key, (m.group(2) or "").strip()


class _Parser:
    def __init__(self, text):
        self.raw = text.split("\n")
        self.i = 0

    def peek(self):
        """(indent, content) of the next significant line, skipping blanks and comments; None at the end."""
        while self.i < len(self.raw):
            line = self.raw[self.i]
            lead = line[:len(line) - len(line.lstrip(" \t"))]
            if "\t" in lead and line.strip():
                raise YamlError(self.i + 1, "tab in indentation")
            content = _strip_comment(line).rstrip()
            if content.strip():
                if content.strip() in ("---", "...") or content.startswith("%"):
                    raise YamlError(self.i + 1, "document marker or directive")
                return len(content) - len(content.lstrip(" ")), content.strip()
            self.i += 1
        return None

    def parse_document(self):
        s = self.peek()
        if s is None:
            raise YamlError(1, "empty document")
        if s[0] != 0:
            raise YamlError(self.i + 1, "indented document")
        node = self.parse_block(0)
        if self.peek() is not None:
            raise YamlError(self.i + 1, "content after the document")
        return node

    def parse_block(self, indent):
        _, content = self.peek()
        if content == "-" or content.startswith("- "):
            return self.parse_seq(indent)
        return self.parse_map(indent)

    def parse_map(self, indent):
        m = YMap()
        m.line = self.i + 1
        while True:
            s = self.peek()
            if s is None or s[0] < indent:
                break
            if s[0] > indent:
                raise YamlError(self.i + 1, "unexpected indentation (multi-line plain scalar?)")
            if s[1] == "-" or s[1].startswith("- "):
                break
            line = self.i + 1
            kv = _split_key(s[1], line)
            if kv is None:
                raise YamlError(line, "expected a mapping entry")
            key, rest = kv
            if key in m:
                raise YamlError(line, "duplicate key")
            self.i += 1
            m[_node(YStr, key, line)] = self.parse_value(rest, indent, line, seq_ok=True)
        return m

    def parse_seq(self, indent):
        out = YList()
        out.line = self.i + 1
        while True:
            s = self.peek()
            if s is None or s[0] < indent:
                break
            if s[0] > indent:
                raise YamlError(self.i + 1, "unexpected indentation")
            if not (s[1] == "-" or s[1].startswith("- ")):
                break
            line = self.i + 1
            item = s[1][1:].lstrip(" ")
            if item and item[0] not in "'\"[" and _split_key(item, line) is not None:
                # `- key: value` starts a mapping whose keys sit at the column of `key`.
                column = indent + len(s[1]) - len(item)
                self.raw[self.i] = " " * column + item
                out.append(self.parse_map(column))
            else:
                self.i += 1
                out.append(self.parse_value(item, indent, line, seq_ok=False))
        return out

    def parse_value(self, rest, indent, line, seq_ok):
        if rest[:1] in ("|", ">"):
            return self.block_scalar(rest, indent, line)
        if rest:
            return _scalar(rest, line)
        s = self.peek()
        if s is not None and s[0] > indent:
            return self.parse_block(s[0])
        if seq_ok and s is not None and s[0] == indent and (s[1] == "-" or s[1].startswith("- ")):
            return self.parse_seq(indent)
        return _node(YStr, "", line)

    def block_scalar(self, header, indent, line):
        if not re.fullmatch(r"[|>][-+]?", header):
            raise YamlError(line, "unsupported block scalar header")
        lines = []
        while self.i < len(self.raw):
            raw = self.raw[self.i]
            if raw.strip() and len(raw) - len(raw.lstrip(" ")) <= indent:
                break
            if "\t" in raw[:len(raw) - len(raw.lstrip(" \t"))] and raw.strip():
                raise YamlError(self.i + 1, "tab in indentation")
            lines.append(raw)
            self.i += 1
        while lines and not lines[-1].strip():
            lines.pop()
        body = [l for l in lines if l.strip()]
        cut = min((len(l) - len(l.lstrip(" ")) for l in body), default=0)
        text_lines = [l[cut:] for l in lines]
        if header[0] == "|":
            text = "\n".join(text_lines)
        else:
            # Folding: a break between two lines is a space; each empty line is a newline. More-indented lines
            # keep their breaks in YAML, which this parser does not model: fail closed.
            if any(l[:1] == " " for l in text_lines if l.strip()):
                raise YamlError(line, "more-indented line in a folded scalar")
            text, breaks, started = "", 0, False
            for l in text_lines:
                if not l.strip():
                    breaks += 1
                    continue
                text += ("\n" * breaks if breaks or not started else " ") + l
                breaks, started = 0, True
        if not header.endswith("-"):
            text += "\n"
        return _node(YStr, text, line)


def parse_yaml(text):
    return _Parser(text).parse_document()


# ---------------------------------------------------------------------------------------------------------
# Standard YAML parsers: the same text must give the same tree (mappings, sequences, scalar text).

RUBY_TREE = r"""
STDIN.set_encoding("UTF-8")
def conv(n)
  abort "anchor or alias" if n.respond_to?(:anchor) && n.anchor
  abort "tag" if n.respond_to?(:tag) && n.tag
  case n
  when Psych::Nodes::Mapping
    h = {}
    n.children.each_slice(2) do |k, v|
      key = conv(k)
      abort "complex key" unless key.is_a?(String)
      abort "duplicate key" if h.key?(key)
      h[key] = conv(v)
    end
    h
  when Psych::Nodes::Sequence then n.children.map { |c| conv(c) }
  when Psych::Nodes::Scalar then n.value
  else abort "unsupported node"
  end
end
begin
  docs = Psych.parse_stream(STDIN.read).children
rescue Psych::SyntaxError => e
  STDERR.puts "line #{e.line}"
  exit 1
end
abort "not one document" unless docs.size == 1
puts JSON.generate(conv(docs[0].root))
"""


def _ruby_tree(text):
    env = {k: v for k, v in os.environ.items() if not k.startswith(("RUBY", "GEM"))}
    r = subprocess.run(["ruby", "-ryaml", "-rjson", "-e", RUBY_TREE], input=text, capture_output=True, text=True,
                       env=env)
    if r.returncode != 0:
        m = re.match(r"line (\d+)", r.stderr)
        raise YamlError(int(m.group(1)) if m else 0, "standard YAML parser (ruby)")
    return json.loads(r.stdout)


def _pyyaml_tree(text):
    import yaml

    def conv(n):
        if isinstance(n, yaml.MappingNode):
            out = {}
            for k, v in n.value:
                if not isinstance(k, yaml.ScalarNode) or k.value in out:
                    raise YamlError(k.start_mark.line + 1, "standard YAML parser (pyyaml)")
                out[k.value] = conv(v)
            return out
        if isinstance(n, yaml.SequenceNode):
            return [conv(c) for c in n.value]
        return n.value

    try:
        docs = list(yaml.compose_all(text, Loader=yaml.SafeLoader))
    except yaml.YAMLError as e:
        mark = getattr(e, "problem_mark", None)
        raise YamlError(mark.line + 1 if mark else 0, "standard YAML parser (pyyaml)")
    if len(docs) != 1:
        raise YamlError(0, "standard YAML parser (pyyaml)")
    return conv(docs[0])


@functools.lru_cache(maxsize=None)
def _available():
    out = []
    try:
        import yaml  # noqa: F401
        out.append("pyyaml")
    except ImportError:
        pass
    if shutil.which("ruby"):
        try:
            if _ruby_tree("a: b\n") == {"a": "b"}:
                out.append("ruby")
        except (YamlError, OSError, ValueError):
            pass
    return tuple(out)


def standard_parsers():
    """Names of the standard YAML parsers on this machine ("pyyaml", "ruby")."""
    return list(_available())


@functools.lru_cache(maxsize=256)
def _standard_tree(text, parser):
    return json.dumps(_pyyaml_tree(text) if parser == "pyyaml" else _ruby_tree(text))


def standard_tree(text, parser):
    """The tree of text by a standard parser (dicts, lists, scalar text); raises YamlError."""
    return json.loads(_standard_tree(text, parser))


def plain(node):
    """The subset parser's tree as plain dicts, lists and strings."""
    if isinstance(node, dict):
        return {str(k): plain(v) for k, v in node.items()}
    if isinstance(node, list):
        return [plain(v) for v in node]
    return str(node)


def _first_difference(node, other):
    """Line of the first subset node that differs from the standard tree (0 when unknown)."""
    if isinstance(node, dict) and isinstance(other, dict):
        for k, v in node.items():
            if k not in other:
                return k.line
            d = _first_difference(v, other[k])
            if d is not None:
                return d
        return getattr(node, "line", 0) if set(other) - set(node) else None
    if isinstance(node, list) and isinstance(other, list):
        for v, o in zip(node, other):
            d = _first_difference(v, o)
            if d is not None:
                return d
        return getattr(node, "line", 0) if len(node) != len(other) else None
    if isinstance(node, str) and not isinstance(node, (dict, list)) and node == other:
        return None
    return getattr(node, "line", 0)


# ---------------------------------------------------------------------------------------------------------
# Policy checks.

class ExprError(Exception):
    pass


TOKEN = re.compile(r"\s+|'(?:[^']|'')*'|0x[0-9a-fA-F]+|-?\d+(?:\.\d+)?(?:[eE][-+]?\d+)?|[A-Za-z_][A-Za-z0-9_-]*"
                   r"|&&|\|\||==|!=|<=|>=|[<>!().\[\],*]")


def _tokens_until(text, i, stop):
    """Tokens of text[i:] up to `stop` outside a string (or the end when stop is None); (tokens, end index)."""
    out = []
    while True:
        if stop is not None and text.startswith(stop, i):
            return out, i
        if i >= len(text):
            if stop is None:
                return out, i
            raise ExprError("unterminated expression")
        m = TOKEN.match(text, i)
        if not m:
            raise ExprError("unknown character")
        if not m.group().isspace():
            out.append(m.group())
        i = m.end()


def expressions(value):
    """Token lists of every ${{ ... }} in a scalar. A string token may hold `}}`."""
    out, i = [], 0
    while True:
        j = value.find("${{", i)
        if j < 0:
            return out
        toks, end = _tokens_until(value, j + 3, "}}")
        out.append(toks)
        i = end + 2


def condition_tokens(value):
    """Tokens of an if: value: one ${{ }} around the whole value, or a bare expression."""
    text = value.strip()
    if "${{" in text:
        if not text.startswith("${{"):
            raise ExprError("text around the expression")
        toks, end = _tokens_until(text, 3, "}}")
        if text[end + 2:].strip():
            raise ExprError("text after the expression")
        return toks
    return _tokens_until(text, 0, None)[0]


def _clauses(tokens):
    """The top-level && clauses of a condition, each as a space-joined token string; None with a top-level ||."""
    depth, parts, cur = 0, [], []
    for t in tokens:
        if t in ("(", "["):
            depth += 1
        elif t in (")", "]"):
            depth -= 1
            if depth < 0:
                return None
        if depth == 0 and t == "||":
            return None
        if depth == 0 and t == "&&":
            parts.append(" ".join(cur))
            cur = []
            continue
        cur.append(t)
    if depth != 0:
        return None
    parts.append(" ".join(cur))
    return parts


def _norm(condition):
    return " ".join(condition_tokens(condition))


def _requires(condition, clauses):
    try:
        parts = _clauses(condition_tokens(condition or ""))
    except ExprError:
        return False
    return parts is not None and all(_norm(c) in parts for c in clauses)


def _walk(node, path=()):
    """Yields (path, scalar) for every scalar, keys included."""
    if isinstance(node, dict):
        for k, v in node.items():
            yield path + (k,), k
            yield from _walk(v, path + (k,))
    elif isinstance(node, list):
        for i, v in enumerate(node):
            yield from _walk(v, path + (i,))
    else:
        yield path, node


def _secret_refs(path, value):
    """Secret references in a scalar: (name, or None for a dynamic reference). if: values are expressions.
    Raises ExprError for an expression that does not tokenize."""
    exprs = expressions(value)
    if path and path[-1] == "if":
        exprs.append(condition_tokens(value))
    for toks in exprs:
        for i, t in enumerate(toks):
            if t.lower() != "secrets" or (i > 0 and toks[i - 1] == "."):
                continue
            if i + 2 < len(toks) and toks[i + 1] == "." and re.fullmatch(r"[A-Za-z_][A-Za-z0-9_-]*", toks[i + 2]):
                yield toks[i + 2]
            else:
                yield None


def _events(on):
    if isinstance(on, dict):
        return list(on.keys()), on
    if isinstance(on, list):
        return list(on), {}
    return [on], {}


def check_workflow(name, text, public=True):
    """Findings (`.github/workflows/<name>:<line> <rule>`) for one workflow file."""
    where = f"{WORKFLOW_DIR}/{name}"
    findings = []

    def hit(line, rule):
        f = f"{where}:{line} {rule}"
        if f not in findings:
            findings.append(f)

    policy = PUBLIC_WORKFLOWS.get(name) if public else (PUBLIC_WORKFLOWS.get(name) or PRIVATE_WORKFLOWS.get(name))
    if policy is None:
        hit(0, "workflow-unknown")
        return findings
    try:
        doc = parse_yaml(text)
    except YamlError as e:
        hit(e.line, "workflow-parse")
        return findings
    if not isinstance(doc, dict):
        hit(1, "workflow-parse")
        return findings
    parsers = standard_parsers()
    if not parsers:
        hit(0, "workflow-parse")
        return findings
    for parser in parsers:
        try:
            other = standard_tree(text, parser)
        except YamlError as e:
            hit(e.line, "workflow-parse")
            return findings
        if other != plain(doc):
            hit(_first_difference(doc, other) or 0, "workflow-parse")
            return findings

    for key in doc:
        if key not in TOP_KEYS:
            hit(key.line, "workflow-job")

    # Events.
    on = doc.get("on")
    if on is None:
        hit(0, "workflow-event")
        on = YMap()
    events, details = _events(on)
    for e in events:
        if e in PRIVILEGED_EVENTS or e not in policy["events"]:
            hit(getattr(e, "line", 0), "workflow-event")
    push_ok = True
    if "push_branches" in policy:
        push = details.get("push") if isinstance(details, dict) else None
        branches = push.get("branches") if isinstance(push, dict) else None
        push_ok = (isinstance(push, dict) and list(branches or []) == policy["push_branches"]
                   and set(push.keys()) <= {"branches", "paths"})

    if "exact_events" in policy and plain(on) != policy["exact_events"]:
        hit(getattr(on, "line", 0), "workflow-event")

    # Permissions: required at the top; nothing above the policy at either level.
    def check_permissions(perms, line, required, allowed_scopes=None):
        if perms is None:
            if required:
                hit(line, "workflow-permissions")
            return
        if not isinstance(perms, dict):
            hit(getattr(perms, "line", line), "workflow-permissions")
            return
        for scope, level in perms.items():
            allowed = (allowed_scopes or policy["permissions"]).get(scope, "none")
            if level not in PERMISSION_LEVEL or PERMISSION_LEVEL[level] > PERMISSION_LEVEL[allowed]:
                hit(scope.line, "workflow-permissions")

    check_permissions(doc.get("permissions"), 0, True)

    jobs = doc.get("jobs")
    if not isinstance(jobs, dict) or not jobs:
        hit(getattr(jobs, "line", 0), "workflow-job")
        jobs = {}

    if name == "public-sync.yml":
        preview, sync = jobs.get("dry-run"), jobs.get("sync")
        if (not isinstance(preview, dict) or set(preview) - {"if", "runs-on", "timeout-minutes", "steps"}
                or plain(preview.get("steps")) != [SYNC_CHECKOUT, SYNC_PREVIEW] or {"defaults", "env"} & doc.keys()):
            hit(getattr(preview, "line", 0), "workflow-job")
        if plain(doc.get("concurrency")) != SYNC_CONCURRENCY:
            hit(getattr(doc.get("concurrency"), "line", 0), "workflow-job")
        if plain(doc.get("permissions")) != {"contents": "read"}:
            hit(getattr(doc.get("permissions"), "line", 0), "workflow-permissions")
        if (not isinstance(sync, dict) or set(sync) - {"if", "runs-on", "timeout-minutes", "environment", "steps"}
                or sync.get("environment") != "public-sync"
                or plain(sync.get("steps")) != [SYNC_MAIN_CHECKOUT, SYNC_STEP]):
            hit(getattr(sync, "line", 0), "workflow-job")

    # The sync script's test switches never appear in a workflow (Behavior 15).
    for path, value in _walk(doc):
        if any(t in value for t in TEST_SWITCHES):
            hit(getattr(value, "line", 0), "workflow-job")

    # Expressions must tokenize; if: conditions of JOB_IFS workflows must be the approved ones.
    for path, value in _walk(doc):
        try:
            list(_secret_refs(path, value))
        except ExprError:
            hit(getattr(value, "line", 0), "workflow-parse")
    job_ifs = policy.get("job_ifs")
    if job_ifs is not None:
        for job_id, job in jobs.items():
            cond = job.get("if") if isinstance(job, dict) else None
            try:
                ok = job_id in job_ifs and isinstance(cond, str) and _norm(cond) == _norm(job_ifs[job_id])
            except ExprError:
                ok = False
            if not ok:
                hit(getattr(cond, "line", job_id.line), "workflow-job")

    # Secrets: allowed names only, never dynamic; a deploy secret only as the whole env value of its one step.
    for path, value in _walk(doc):
        try:
            refs = list(_secret_refs(path, value))
        except ExprError:
            continue
        for secret in refs:
            line = getattr(value, "line", 0)
            if secret is None or secret not in policy["secrets"]:
                hit(line, "workflow-secret")
                continue
            job_name, environment, clauses, step_name = policy["secrets"][secret]
            job = jobs.get(job_name)
            steps = job.get("steps") if isinstance(job, dict) else None
            ok = (len(path) == 6 and path[0] == "jobs" and path[1] == job_name and path[2] == "steps"
                  and path[4] == "env" and path[5] == secret and isinstance(steps, list)
                  and isinstance(job, dict) and job.get("environment") == environment
                  and _requires(job.get("if"), clauses) and expressions(value) == [["secrets", ".", secret]]
                  and value.strip().startswith("${{") and value.strip().endswith("}}"))
            if ok:
                named = [i for i, st in enumerate(steps) if isinstance(st, dict) and st.get("name") == step_name]
                earlier = steps[:path[3]]
                ok = (named == [path[3]] and path[3] == len(steps) - 1
                      and all(isinstance(st, dict) and isinstance(st.get("uses"), str)
                              and st["uses"].startswith("actions/checkout@") for st in earlier))
            if not ok:
                hit(line, "workflow-secret")

    for job_id, job in jobs.items():
        if not isinstance(job, dict):
            hit(job_id.line, "workflow-job")
            continue
        for key in job:
            if key == "secrets":
                hit(key.line, "workflow-secret")
            elif key not in JOB_KEYS:
                hit(key.line, "workflow-job")
        check_permissions(job.get("permissions"), job_id.line, False,
                          policy.get("job_permissions", {}).get(job_id, policy["permissions"]))
        runner = job.get("runs-on")
        if not isinstance(runner, str) or runner not in policy["runners"]:
            hit(getattr(runner, "line", job_id.line), "workflow-runner")
        table = policy.get("jobs")
        if table is not None and job_id not in table:
            hit(job_id.line, "workflow-job")
        elif table is not None:
            want_runner, want_needs, want_if = table[job_id]
            if runner != want_runner:
                hit(getattr(runner, "line", job_id.line), "workflow-runner")
            needs = job.get("needs")
            needs = [needs] if isinstance(needs, str) else needs
            cond = job.get("if")
            try:
                cond_ok = cond is None if want_if is None else isinstance(cond, str) and _norm(cond) == _norm(want_if)
            except ExprError:
                cond_ok = False
            if (list(needs) if needs is not None else None) != want_needs or not cond_ok:
                hit(getattr(cond, "line", job_id.line), "workflow-job")
        steps = job.get("steps")
        if not isinstance(steps, list):
            hit(job_id.line, "workflow-job")
            continue
        for index, step in enumerate(steps):
            if not isinstance(step, dict):
                hit(getattr(step, "line", job_id.line), "workflow-job")
                continue
            for key in step:
                if key not in STEP_KEYS:
                    hit(key.line, "workflow-job")
            uses = step.get("uses")
            if uses is None:
                continue
            if uses not in policy["actions"]:
                hit(uses.line, "workflow-action")
            if isinstance(uses, str) and uses.startswith("actions/checkout@"):
                with_ = step.get("with")
                if not isinstance(with_, dict) or with_.get("persist-credentials") != "false":
                    hit(uses.line, "workflow-action")
            if uses.startswith(UPLOAD_ACTIONS):
                rule = policy["uploads"].get(uses)
                with_ = step.get("with") if isinstance(step.get("with"), dict) else {}
                artifact = policy.get("artifacts", {}).get((job_id, uses))
                if artifact is not None:
                    producer = PRODUCERS.get((job_id, uses))
                    if (plain(with_) != artifact
                            or not (_requires(job.get("if"), [PUBLIC_REPO]) or _requires(step.get("if"), [PUBLIC_REPO]))):
                        hit(uses.line, "workflow-upload")
                    elif producer is not None and (
                            index == 0 or plain(steps[index - 1]) != producer
                            or sum(1 for st in steps if plain(st) == producer) != 1):
                        hit(uses.line, "workflow-upload")
                elif (rule is None or with_.get("path") != rule[0] or set(with_.keys()) - {"path"}
                        or not _requires(job.get("if"), rule[1]) or not push_ok):
                    hit(uses.line, "workflow-upload")
    if not push_ok and not policy["uploads"]:
        hit(getattr(on, "line", 0), "workflow-event")
    return findings


def policy_problems():
    """Problems of the policy tables themselves (Spec 019 G37): uploads keep at most MAX_RETENTION_DAYS, only
    under ci-artifacts/, and every artifact job is a public job or core."""
    problems = []
    upload_dirs = {}
    for (job, action), with_ in ARTIFACTS.items():
        if job not in PUBLIC_JOBS and job != "core":
            problems.append(f"{job}: artifact outside the public matrix")
        path = with_.get("path", "")
        if action.startswith("actions/upload-artifact@"):
            files = path.splitlines()
            dirs = {f.rsplit("/", 1)[0] for f in files}
            if (not path.endswith("\n") or len(set(files)) != len(files) or len(dirs) != 1
                    or not all(re.fullmatch(r"ci-artifacts/[a-z0-9-]+/[A-Za-z0-9][A-Za-z0-9._-]*", f) for f in files)
                    or not any(f.endswith("/SHA256SUMS") for f in files)):
                problems.append(f"{job}: artifact path")
            upload_dirs[with_.get("name")] = dirs
            days = with_.get("retention-days", "")
            if not days.isdigit() or not 1 <= int(days) <= MAX_RETENTION_DAYS:
                problems.append(f"{job}: retention-days")
            if (job, action) not in PRODUCERS:
                problems.append(f"{job}: upload without a producer step")
        elif not re.fullmatch(r"ci-artifacts/[a-z0-9-]+", path):
            problems.append(f"{job}: artifact path")
    for (job, action), with_ in ARTIFACTS.items():
        if action.startswith("actions/download-artifact@") and upload_dirs.get(with_.get("name")) != {with_.get("path")}:
            problems.append(f"{job}: download path is not the upload folder")
    for job, (runner, needs, cond) in [*PUBLIC_JOBS.items(), *WINDOWS_JOBS.items()]:
        if not _requires(cond, [PUBLIC_REPO]):
            problems.append(f"{job}: not public only")
    return problems


def check_dir(root, public):
    """Findings for every file in <root>/.github/workflows (sorted by name)."""
    findings = []
    wf = os.path.join(root, WORKFLOW_DIR)
    if not os.path.isdir(wf):
        return findings
    for name in sorted(os.listdir(wf)):
        path = os.path.join(wf, name)
        if os.path.isdir(path) or os.path.islink(path):
            findings.append(f"{WORKFLOW_DIR}/{name}:0 workflow-unknown")
            continue
        with open(path, encoding="utf-8", errors="replace") as f:
            findings += check_workflow(name, f.read(), public=public)
    return findings


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--root", default=os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    ap.add_argument("--public", action="store_true", help="only PUBLIC_WORKFLOWS may exist")
    args = ap.parse_args()
    findings = [f"scripts/workflow_policy.py:0 policy ({p})" for p in policy_problems()]
    findings += check_dir(args.root, args.public)
    for f in findings:
        print(f)
    print(f"workflow policy: {len(findings)} findings", file=sys.stderr)
    return 1 if findings else 0


if __name__ == "__main__":
    sys.exit(main())
