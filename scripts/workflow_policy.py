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
flow mappings, merge keys, duplicate keys, tabs, multi-line plain scalars and multiple documents fail as
workflow-parse (fail closed): GitHub's parser must never see something this one did not.

Expressions (`${{ ... }}` and every if: value) are tokenized with GitHub's expression syntax: single-quoted
strings ('' escapes a quote), identifiers, numbers, operators and brackets. A `}}` or `(` inside a string is
string text. An unterminated expression or an unknown character fails as workflow-parse. A job of a workflow
with a JOB_IFS entry must have exactly the approved if: condition (compared token by token); any other job id
or condition fails (workflow-job). A deploy secret may appear only as the whole env value of its one named
step, in its one job, after which no step runs. Every actions/checkout step needs `persist-credentials:
false`.

Output: `path:line rule`, one per finding; values are never printed. Exit 0 = clean, 1 = findings.
Standard library only. Python 3.10+.
"""
import argparse
import os
import re
import sys

WORKFLOW_DIR = ".github/workflows"

# The only self-hosted runner expression allowed, exactly: private repo -> the private runner labels, any other
# repository -> GitHub-hosted macOS. Spec 019 Behavior 2.
CORE_RUNNER = ("${{ github.repository == 'unknowntpo/taipo-private' && "
               "fromJSON('[\"self-hosted\",\"macOS\",\"ARM64\"]') || 'macos-26' }}")
PUBLIC_MAIN = ["github.repository == 'unknowntpo/taipo'", "github.ref == 'refs/heads/main'"]
PRIVATE_MAIN = ["github.repository == 'unknowntpo/taipo-private'", "github.ref == 'refs/heads/main'"]
# The only if: conditions allowed for the jobs of these workflows (job id -> condition). Spec 019 Behaviors 11, 14.
PAGES_IF = " && ".join(PUBLIC_MAIN)
SYNC_DRY_RUN_IF = " && ".join(PRIVATE_MAIN) + " && github.event_name == 'workflow_dispatch' && inputs.dry_run"
SYNC_IF = (" && ".join(PRIVATE_MAIN) + " && (github.event_name == 'push' && vars.PUBLIC_SYNC_ENABLED == 'true' || "
           "github.event_name == 'workflow_dispatch' && !inputs.dry_run)")

# One entry per workflow file. Values are compared exactly; anything not listed fails.
PUBLIC_WORKFLOWS = {
    "ci.yml": {
        "events": {"pull_request", "push", "workflow_dispatch"},
        "permissions": {"contents": "read"},
        "runners": {"ubuntu-latest", "macos-26", CORE_RUNNER},
        "actions": {"actions/checkout@v4"},
        "secrets": {},
        "uploads": {},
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
        "push_branches": ["main"],
        "permissions": {"contents": "read"},
        "runners": {"ubuntu-latest"},
        "actions": {"actions/checkout@v4"},
        "job_ifs": {"dry-run": SYNC_DRY_RUN_IF, "sync": SYNC_IF},
        # secret -> where it may appear: (job, environment, if clauses, step name). Only as the whole value of
        # the env key of the same name, in the one step with that name, which is the last step of the job;
        # every earlier step is an actions/checkout step.
        "secrets": {"PUBLIC_DEPLOY_KEY": ("sync", "public-sync", PRIVATE_MAIN, "Sync")},
        "uploads": {},
    },
}

PRIVILEGED_EVENTS = {"pull_request_target", "workflow_run", "issue_comment", "pull_request_review_comment",
                     "discussion_comment"}
UPLOAD_ACTIONS = ("actions/upload-artifact", "actions/upload-pages-artifact", "actions/cache")
TOP_KEYS = {"name", "run-name", "on", "permissions", "concurrency", "jobs", "env", "defaults"}
JOB_KEYS = {"name", "needs", "if", "runs-on", "timeout-minutes", "steps", "outputs", "environment", "permissions",
            "concurrency", "env", "defaults", "strategy", "continue-on-error"}
STEP_KEYS = {"name", "id", "if", "uses", "with", "run", "env", "shell", "working-directory", "continue-on-error",
             "timeout-minutes"}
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
    return _node(YStr, _unquote(text, line), line)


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
        text = "\n".join(text_lines) if header[0] == "|" else " ".join(l.strip() for l in text_lines if l.strip())
        if not header.endswith("-"):
            text += "\n"
        return _node(YStr, text, line)


def parse_yaml(text):
    return _Parser(text).parse_document()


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
        steps = job.get("steps")
        if not isinstance(steps, list):
            hit(job_id.line, "workflow-job")
            continue
        for step in steps:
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
                if (rule is None or with_.get("path") != rule[0] or set(with_.keys()) - {"path"}
                        or not _requires(job.get("if"), rule[1]) or not push_ok):
                    hit(uses.line, "workflow-upload")
    if not push_ok and not policy["uploads"]:
        hit(getattr(on, "line", 0), "workflow-event")
    return findings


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
    findings = check_dir(args.root, args.public)
    for f in findings:
        print(f)
    print(f"workflow policy: {len(findings)} findings", file=sys.stderr)
    return 1 if findings else 0


if __name__ == "__main__":
    sys.exit(main())
