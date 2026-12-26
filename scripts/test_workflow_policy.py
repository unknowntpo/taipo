#!/usr/bin/env python3
"""Spec 019 G30: unit tests for scripts/workflow_policy.py (standard library only).

Run: python3 -I scripts/test_workflow_policy.py [TestClass]   (or python3 -m pytest scripts/test_workflow_policy.py)
"""
import importlib.util
import os
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)


def load():
    spec = importlib.util.spec_from_file_location("workflow_policy", os.path.join(HERE, "workflow_policy.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


CI = """\
name: ci
on:
  pull_request:
  push:
    branches: [main]
permissions:
  contents: read
jobs:
  site-checks:
    runs-on: ubuntu-latest
    timeout-minutes: 5
    steps:
      - uses: actions/checkout@v4
        with:
          persist-credentials: false
      - name: Test
        run: |
          echo "a: b" # not a comment inside a block scalar
          python3 scripts/check-release-consistency.py
"""

PAGES = """\
name: pages
on:
  push:
    branches: [main]
  workflow_dispatch:
permissions:
  contents: read
jobs:
  deploy:
    if: github.repository == 'unknowntpo/taipo' && github.ref == 'refs/heads/main'
    runs-on: ubuntu-latest
    permissions:
      contents: read
      pages: write
      id-token: write
    environment:
      name: github-pages
      url: ${{ steps.deployment.outputs.page_url }}
    steps:
      - uses: actions/checkout@v4
        with:
          persist-credentials: false
      - uses: actions/configure-pages@v5
      - uses: actions/upload-pages-artifact@v3
        with:
          path: site
      - id: deployment
        uses: actions/deploy-pages@v4
"""

# The private workflow file is absent in a public checkout.
SYNC = """name: public-sync
on:
  push:
    tags: ['public-*']
  workflow_dispatch:
permissions:
  contents: read
concurrency:
  group: public-sync
  cancel-in-progress: false
jobs:
  dry-run:
    if: github.repository == 'unknowntpo/taipo-private' && github.ref == 'refs/heads/main' && github.event_name == 'workflow_dispatch'
    runs-on: ubuntu-latest
    timeout-minutes: 10
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0
          persist-credentials: false
      - name: Dry run
        run: scripts/public-sync.sh --dry-run --release --public https://github.com/unknowntpo/taipo.git --source "$GITHUB_SHA"
  sync:
    if: >-
      github.repository == 'unknowntpo/taipo-private' && startsWith(github.ref, 'refs/tags/public-') &&
      github.event_name == 'push' && github.event.created && !github.event.deleted && !github.event.forced && github.run_attempt == '1'
    runs-on: ubuntu-latest
    timeout-minutes: 10
    environment: public-sync
    steps:
      - uses: actions/checkout@v4
        with:
          ref: refs/heads/main
          fetch-depth: 0
          persist-credentials: false
      - name: Sync
        env:
          PRIVATE_READ_TOKEN: ${{ github.token }}
          PUBLIC_DEPLOY_KEY: ${{ secrets.PUBLIC_DEPLOY_KEY }}
        run: |
""" + "".join(f"          {line}\n" for line in load().SYNC_RUN.splitlines())


def rules(findings):
    return sorted({f.split(" ", 1)[1] for f in findings})


class ParserTests(unittest.TestCase):
    """G30: the YAML subset parser reads the repository's workflows and fails closed on anything else."""

    def setUp(self):
        self.wp = load()

    def test_G30_parses_mappings_sequences_flow_and_block_scalars(self):
        doc = self.wp.parse_yaml(CI)
        self.assertEqual(doc["on"]["push"]["branches"], ["main"])
        self.assertEqual(doc["jobs"]["site-checks"]["steps"][0]["uses"], "actions/checkout@v4")
        run = doc["jobs"]["site-checks"]["steps"][1]["run"]
        self.assertIn('echo "a: b" # not a comment', run)
        self.assertEqual(doc["jobs"]["site-checks"]["runs-on"].line, 10)

    def test_G30_unsupported_yaml_fails_closed(self):
        bad = {
            "anchor": CI.replace("runs-on: ubuntu-latest", "runs-on: &r ubuntu-latest"),
            "alias": CI.replace("runs-on: ubuntu-latest", "runs-on: *r"),
            "tag": CI.replace("runs-on: ubuntu-latest", "runs-on: !!str ubuntu-latest"),
            "flow-map": CI.replace("contents: read", "contents: {a: b}"),
            "two-docs": CI + "---\nname: x\n",
            "duplicate-key": CI.replace("permissions:", "name: again\npermissions:"),
            "tab": CI.replace("    runs-on", "\t  runs-on"),
            "merge-key": CI.replace("    timeout-minutes: 5", "    <<: x"),
        }
        for name, text in bad.items():
            with self.subTest(name=name):
                with self.assertRaises(self.wp.YamlError):
                    self.wp.parse_yaml(text)


    def test_G30_unquoted_colon_space_fails(self):
        # 8f41cb7 ci.yml:271: GitHub's parser reads `.deb: the` as a second mapping and rejects the whole file.
        line_271 = "      - name: Native release build (no .deb: the packaging scripts are amd64 only)\n"
        bad = {
            "ci-yml-271": CI.replace("      - name: Test\n", line_271 + "        run: 'true'\n      - name: Test\n"),
            "trailing-colon": CI.replace("      - name: Test\n", "      - name: Test:\n"),
            "flow-item": CI.replace("branches: [main]", "branches: [main, a: b]"),
        }
        for name, text in bad.items():
            with self.subTest(name=name):
                with self.assertRaises(self.wp.YamlError):
                    self.wp.parse_yaml(text)
                self.assertIn("workflow-parse", rules(self.wp.check_workflow("ci.yml", text, public=True)))
        quoted = CI.replace("      - name: Test\n", "      - name: 'Native release build (no .deb: the scripts)'\n"
                                                       "        run: 'true'\n      - name: Test\n")
        self.assertEqual(self.wp.check_workflow("ci.yml", quoted, public=True), [])

    def test_G30_folded_scalars_match_yaml(self):
        text = CI.replace("      - name: Test\n", "      - name: >-\n          a\n          b\n\n          c\n        run: 'true'\n"
                                                       "      - name: Test\n")
        self.assertEqual(self.wp.parse_yaml(text)["jobs"]["site-checks"]["steps"][1]["name"], "a b\nc")
        self.assertEqual(self.wp.check_workflow("ci.yml", text, public=True), [])
        deeper = text.replace("          b\n", "            b\n")
        with self.assertRaises(self.wp.YamlError):
            self.wp.parse_yaml(deeper)

    def test_G30_standard_yaml_parser_cross_checks_every_workflow(self):
        parsers = self.wp.standard_parsers()
        self.assertIn("ruby", parsers)  # macOS and ubuntu-latest both ship ruby; the gate needs one parser
        for parser in parsers:
            with self.subTest(parser=parser):
                self.assertEqual(cross_check_workflows(self.wp, ROOT, parser), [])
                bad = CI.replace("      - name: Test\n", "      - name: no .deb: the scripts\n        run: 'true'\n"
                                                           "      - name: Test\n")
                with self.assertRaises(self.wp.YamlError):
                    self.wp.standard_tree(bad, parser)
        # A value both parsers accept but read differently (a \t escape) fails closed.
        escape = CI.replace("      - name: Test\n", '      - name: "a\\tb"\n        run: \'true\'\n      - name: Test\n')
        self.assertIn("workflow-parse", rules(self.wp.check_workflow("ci.yml", escape, public=True)))
        # No standard parser on the machine: fail closed instead of trusting the subset parser alone.
        saved = self.wp.standard_parsers
        try:
            self.wp.standard_parsers = lambda: []
            self.assertIn("workflow-parse", rules(self.wp.check_workflow("ci.yml", CI, public=True)))
        finally:
            self.wp.standard_parsers = saved


    def test_G30_cross_check_tells_private_from_public_checkouts(self):
        # The private repo (.public-exclude present) must hold all four workflows; the public copy must hold
        # ci.yml, pages.yml and windows-core.yml and must not hold the excluded public-sync.yml. A missing file is a problem, not a skip.
        parser = self.wp.standard_parsers()[0]
        texts = {"ci.yml": CI, "pages.yml": PAGES, "windows-core.yml": CI, "public-sync.yml": SYNC}
        public = ("ci.yml", "pages.yml", "windows-core.yml")
        cases = {
            "private-complete": (True, (*public, "public-sync.yml"), []),
            "private-without-sync": (True, public, ["public-sync.yml: missing"]),
            "private-without-pages": (True, ("ci.yml", "windows-core.yml", "public-sync.yml"), ["pages.yml: missing"]),
            "public-complete": (False, public, []),
            "public-without-windows": (False, ("ci.yml", "pages.yml"), ["windows-core.yml: missing"]),
            "public-with-sync": (False, (*public, "public-sync.yml"),
                                 ["public-sync.yml: present in a public checkout"]),
            "public-without-ci": (False, ("pages.yml", "windows-core.yml"), ["ci.yml: missing"]),
        }
        for name, (private, files, expected) in cases.items():
            with self.subTest(name=name), tempfile.TemporaryDirectory(prefix="taipo-wf-") as d:
                os.makedirs(os.path.join(d, ".github", "workflows"))
                if private:
                    with open(os.path.join(d, ".public-exclude"), "w") as f:
                        f.write("private/\n.public-exclude\n.github/workflows/public-sync.yml\n")
                for w in files:
                    with open(os.path.join(d, ".github", "workflows", w), "w") as f:
                        f.write(texts[w])
                self.assertEqual(cross_check_workflows(self.wp, d, parser), expected)
        with tempfile.TemporaryDirectory(prefix="taipo-wf-") as d:
            os.makedirs(os.path.join(d, ".github", "workflows"))
            for w, text in (("ci.yml", CI.replace("      - name: Test\n", "      - name: no .deb: x\n        run: 'true'\n"
                                                                     "      - name: Test\n")), ("pages.yml", PAGES), ("windows-core.yml", CI)):
                with open(os.path.join(d, ".github", "workflows", w), "w") as f:
                    f.write(text)
            self.assertEqual([p.split(":")[0] for p in cross_check_workflows(self.wp, d, parser)], ["ci.yml"])


def cross_check_workflows(wp, root, parser):
    """Problems of the standard YAML parser cross-check of root's workflows. A checkout with .public-exclude is the
    private repo: ci.yml, pages.yml, windows-core.yml and public-sync.yml must all exist. Without it the checkout is the
    public copy: the first three must exist and public-sync.yml, which the export excludes, must not."""
    folder = os.path.join(root, ".github", "workflows")
    private = os.path.exists(os.path.join(root, ".public-exclude"))
    problems = []
    for name in ("ci.yml", "pages.yml", "windows-core.yml") + (("public-sync.yml",) if private else ()):
        path = os.path.join(folder, name)
        if not os.path.isfile(path):
            problems.append(f"{name}: missing")
            continue
        with open(path, encoding="utf-8") as f:
            text = f.read()
        try:
            if wp.standard_tree(text, parser) != wp.plain(wp.parse_yaml(text)):
                problems.append(f"{name}: the standard parser reads it differently")
        except wp.YamlError as e:
            problems.append(f"{name}: {e}")
    if not private and os.path.lexists(os.path.join(folder, "public-sync.yml")):
        problems.append("public-sync.yml: present in a public checkout")
    return problems


class PublicPolicyTests(unittest.TestCase):
    """G30: public workflows may not add secrets, privileged events, unlisted runners, actions or uploads."""

    def setUp(self):
        self.wp = load()

    def check(self, name, text):
        return self.wp.check_workflow(name, text, public=True)

    def test_G30_known_workflows_pass(self):
        self.assertEqual(self.check("ci.yml", CI), [])
        self.assertEqual(self.check("pages.yml", PAGES), [])

    def test_G30_unknown_workflow(self):
        self.assertEqual(rules(self.check("release.yml", CI)), ["workflow-unknown"])
        self.assertEqual(rules(self.check("public-sync.yml", SYNC)), ["workflow-unknown"])

    def test_G30_secrets(self):
        step = "      - run: echo ok\n"
        cases = {
            "named": step.replace("echo ok", "echo ${{ secrets.NPM_TOKEN }}"),
            "dynamic": step.replace("echo ok", "echo ${{ secrets[format('{0}', 'NPM_TOKEN')] }}"),
            "dump": step.replace("echo ok", "echo '${{ toJSON(secrets) }}'"),
            "spaced": step.replace("echo ok", "echo ${{ secrets . NPM_TOKEN }}"),
            "token": step.replace("echo ok", "echo ${{ secrets.GITHUB_TOKEN }}"),
            "if": "      - if: secrets.NPM_TOKEN != ''\n        run: echo ok\n",
            "upper-case": step.replace("echo ok", "echo ${{ SECRETS.NPM_TOKEN }}"),
        }
        for name, extra in cases.items():
            with self.subTest(name=name):
                self.assertIn("workflow-secret", rules(self.check("ci.yml", CI + extra)))

    def test_G30_secrets_inherit_and_reusable_workflows(self):
        text = CI + "  reuse:\n    uses: other/repo/.github/workflows/x.yml@v1\n    secrets: inherit\n"
        self.assertTrue({"workflow-secret", "workflow-job"} <= set(rules(self.check("ci.yml", text))))

    def test_G30_privileged_events(self):
        for event in ("pull_request_target", "workflow_run", "issue_comment"):
            with self.subTest(event=event):
                text = CI.replace("  pull_request:\n", f"  pull_request:\n  {event}:\n")
                self.assertIn("workflow-event", rules(self.check("ci.yml", text)))
        self.assertIn("workflow-event", rules(self.check("ci.yml", CI.replace("on:\n  pull_request:\n  push:\n    branches: [main]\n", "on: [pull_request_target]\n"))))

    def test_G30_runners(self):
        for runner in ("self-hosted", "[self-hosted, macOS, ARM64]", "macos-14-large",
                       "${{ fromJSON('[\"self-hosted\"]') }}"):
            with self.subTest(runner=runner):
                text = CI.replace("runs-on: ubuntu-latest", f"runs-on: {runner}")
                self.assertIn("workflow-runner", rules(self.check("ci.yml", text)))

    def test_G30_uploads_and_caches(self):
        upload = "      - uses: actions/upload-artifact@v4\n        with:\n          path: .\n"
        self.assertIn("workflow-upload", rules(self.check("ci.yml", CI + upload)))
        cache = "      - uses: actions/cache@v4\n        with:\n          path: ~/.cache\n          key: k\n"
        self.assertIn("workflow-upload", rules(self.check("ci.yml", CI + cache)))
        for path in (".", "site/..", "./site", "docs", "site/**"):
            with self.subTest(path=path):
                text = PAGES.replace("path: site", f"path: {path}")
                self.assertIn("workflow-upload", rules(self.check("pages.yml", text)))

    def test_G30_pages_upload_only_from_public_main(self):
        no_ref = PAGES.replace(" && github.ref == 'refs/heads/main'", "")
        self.assertIn("workflow-upload", rules(self.check("pages.yml", no_ref)))
        no_repo = PAGES.replace("github.repository == 'unknowntpo/taipo' && ", "")
        self.assertIn("workflow-upload", rules(self.check("pages.yml", no_repo)))
        either = PAGES.replace(" && github.ref", " || github.ref")
        self.assertIn("workflow-upload", rules(self.check("pages.yml", either)))
        branch = PAGES.replace("branches: [main]", "branches: [main, dev]")
        self.assertIn("workflow-upload", rules(self.check("pages.yml", branch)))

    def test_G30_actions_and_permissions(self):
        self.assertIn("workflow-action", rules(self.check("ci.yml", CI + "      - uses: someone/action@main\n")))
        self.assertIn("workflow-action", rules(self.check("ci.yml", CI + "      - uses: ./local-action\n")))
        self.assertIn("workflow-permissions", rules(self.check("ci.yml", CI.replace("  contents: read\n", "  contents: write\n"))))
        self.assertIn("workflow-permissions", rules(self.check("ci.yml", CI.replace("permissions:\n  contents: read\n", "permissions: write-all\n"))))
        self.assertIn("workflow-permissions", rules(self.check("ci.yml", CI.replace("permissions:\n  contents: read\n", ""))))
        job_perm = CI.replace("    timeout-minutes: 5\n", "    timeout-minutes: 5\n    permissions:\n      packages: write\n")
        self.assertIn("workflow-permissions", rules(self.check("ci.yml", job_perm)))

    def test_G30_quotes_inside_expressions(self):
        # Astra reproduction B: a `}}` or `(` inside a string is string text, not syntax.
        step = "      - run: echo ok\n"
        sneaky = step.replace("echo ok", "echo ${{ '}}' && secrets.FAKE }}")
        self.assertIn("workflow-secret", rules(self.check("ci.yml", CI + sneaky)))
        escaped = step.replace("echo ok", "echo ${{ 'it''s }}' && secrets.FAKE }}")
        self.assertIn("workflow-secret", rules(self.check("ci.yml", CI + escaped)))
        paren = PAGES.replace("refs/heads/main'", "refs/heads/main' && '(' || true")
        self.assertTrue({"workflow-job", "workflow-upload"} <= set(rules(self.check("pages.yml", paren))))
        for bad in ("echo ${{ 'open }}", "echo ${{ \"x\" }}", "echo ${{ github.sha"):
            with self.subTest(bad=bad):
                self.assertIn("workflow-parse", rules(self.check("ci.yml", CI + step.replace("echo ok", bad))))

    def test_G30_pages_conditions_and_permissions(self):
        extra_clause = PAGES.replace("refs/heads/main'\n", "refs/heads/main' && true\n")
        self.assertIn("workflow-job", rules(self.check("pages.yml", extra_clause)))
        other_job = PAGES.replace("  deploy:\n", "  publish:\n")
        self.assertIn("workflow-job", rules(self.check("pages.yml", other_job)))
        top = PAGES.replace("permissions:\n  contents: read\njobs:", "permissions:\n  contents: read\n  pages: write\njobs:")
        self.assertIn("workflow-permissions", rules(self.check("pages.yml", top)))
        spaced = PAGES.replace("github.repository == 'unknowntpo/taipo' &&", "github.repository   ==  'unknowntpo/taipo'  &&")
        self.assertEqual(self.check("pages.yml", spaced), [])

    def test_G30_checkout_keeps_no_credentials(self):
        for name, text in (("ci.yml", CI), ("pages.yml", PAGES)):
            for value in (None, "true", "${{ false }}"):
                with self.subTest(name=name, value=value):
                    if value is None:
                        changed = text.replace("        with:\n          persist-credentials: false\n", "", 1)
                    else:
                        changed = text.replace("persist-credentials: false", f"persist-credentials: {value}", 1)
                    self.assertIn("workflow-action", rules(self.check(name, changed)))

    def test_G30_parse_error_is_a_finding(self):
        self.assertEqual(rules(self.check("ci.yml", CI.replace("runs-on: ubuntu-latest", "runs-on: *r"))),
                         ["workflow-parse"])

    def test_G30_findings_never_print_values(self):
        findings = self.check("ci.yml", CI + "      - run: echo ${{ secrets.ZORBLE_TOKEN }}\n")
        self.assertTrue(findings)
        self.assertFalse(any("ZORBLE" in f for f in findings), findings)


with open(os.path.join(ROOT, ".github", "workflows", "ci.yml"), encoding="utf-8") as _f:
    REAL_CI = _f.read()


class PublicMatrixPolicyTests(unittest.TestCase):
    """G37 and G36: the public matrix jobs, their runners and conditions, and the artifact steps are exactly
    the ones in PUBLIC_JOBS and ARTIFACTS; any other use fails."""

    def setUp(self):
        self.wp = load()

    def check(self, text):
        return self.wp.check_workflow("ci.yml", text, public=True)

    def mutate(self, old, new, count=1):
        self.assertIn(old, REAL_CI)
        return REAL_CI.replace(old, new, count)

    def test_G37_real_ci_passes(self):
        self.assertEqual(self.check(REAL_CI), [])
        self.assertEqual(self.wp.policy_problems(), [])

    def test_G37_artifact_scope(self):
        files = "          path: |\n            ci-artifacts/macos-cli/taipo-cli.tar\n            ci-artifacts/macos-cli/SHA256SUMS\n"
        cli = "          name: taipo-cli-macos-arm64\n" + files + "          retention-days: 1\n"
        cases = {
            "whole-checkout": self.mutate(files, "          path: .\n"),
            "build-folder": self.mutate(files, "          path: .build/release\n"),
            "extra-file": self.mutate(files, files + "            ci-artifacts/macos-cli/all.tar\n"),
            "long-retention": self.mutate(cli, cli.replace("retention-days: 1", "retention-days: 30")),
            "no-retention": self.mutate(cli, cli.replace("          retention-days: 1\n", "")),
            "extra-input": self.mutate(cli, cli + "          include-hidden-files: true\n"),
            "other-name": self.mutate(cli, cli.replace("taipo-cli-macos-arm64", "everything")),
            # core also runs in the private repo, so its upload step must be public only.
            "private-upload": self.mutate("        if: github.repository == 'unknowntpo/taipo'\n        uses: actions/upload-artifact@v4",
                                          "        uses: actions/upload-artifact@v4"),
            "either-repo": self.mutate("        if: github.repository == 'unknowntpo/taipo'\n        uses: actions/upload-artifact@v4",
                                       "        if: github.repository == 'unknowntpo/taipo' || true\n        uses: actions/upload-artifact@v4"),
            "download-path": self.mutate("          path: ci-artifacts/debs\n      - name: Verify",
                                         "          path: /tmp\n      - name: Verify"),
        }
        for name, text in cases.items():
            with self.subTest(name=name):
                self.assertIn("workflow-upload", rules(self.check(text)))
        other_job = REAL_CI.replace("  public-sync-dry-run:\n",
                                    "  extra:\n    runs-on: ubuntu-latest\n    steps:\n"
                                    "      - uses: actions/download-artifact@v4\n        with:\n"
                                    "          name: taipo-debs-2204\n          path: ci-artifacts/debs\n"
                                    "  public-sync-dry-run:\n")
        self.assertIn("workflow-upload", rules(self.check(other_job)))
        old_action = self.mutate("uses: actions/upload-artifact@v4", "uses: actions/upload-artifact@v3")
        self.assertIn("workflow-action", rules(self.check(old_action)))

    def test_G37_no_continue_on_error(self):
        cases = {
            "job": self.mutate("    runs-on: ubuntu-24.04-arm\n", "    runs-on: ubuntu-24.04-arm\n    continue-on-error: true\n"),
            "step": self.mutate("      - name: Architecture\n", "      - name: Architecture\n        continue-on-error: true\n"),
        }
        for name, text in cases.items():
            with self.subTest(name=name):
                self.assertIn("workflow-job", rules(self.check(text)))

    def test_G37_nothing_runs_between_pack_and_upload(self):
        # Astra: a step before ci.yml:106 wrote the whole checkout into the approved folder as all.tar.
        upload = "      - name: Upload CLI\n"
        smuggle = ("      - name: Extra\n        if: github.repository == 'unknowntpo/taipo'\n"
                   "        run: tar -cf ci-artifacts/macos-cli/all.tar .\n")
        pack_run = "          python3 -I scripts/ci_matrix.py pack --out ci-artifacts/macos-cli --name taipo-cli \\\n"
        cases = {
            "all-tar-before-upload": self.mutate(upload, smuggle + upload),
            "pack-changed": self.mutate(pack_run, pack_run.replace("--name taipo-cli", "--name taipo-cli-x")),
            "pack-extra-path": self.mutate('"$bin/Taipo_TaipoCore.bundle"\n', '"$bin/Taipo_TaipoCore.bundle" .\n'),
            "pack-private-too": self.mutate("      - name: Pack CLI for macos-15-compat\n        if: github.repository == 'unknowntpo/taipo'\n",
                                            "      - name: Pack CLI for macos-15-compat\n"),
            "folder-upload": self.mutate("          path: |\n            ci-artifacts/macos-cli/taipo-cli.tar\n"
                                         "            ci-artifacts/macos-cli/SHA256SUMS\n",
                                         "          path: ci-artifacts/macos-cli\n"),
            "debs-before-upload": self.mutate("      - uses: actions/upload-artifact@v4\n        with:\n          name: taipo-debs-2204\n",
                                              "      - run: cp -r . ci-artifacts/debs/\n"
                                              "      - uses: actions/upload-artifact@v4\n        with:\n          name: taipo-debs-2204\n"),
        }
        for name, text in cases.items():
            with self.subTest(name=name):
                self.assertIn("workflow-upload", rules(self.check(text)))


    def test_G36_public_jobs_are_exact(self):
        cond = "    if: github.repository == 'unknowntpo/taipo' && needs.changes.outputs.has_linux == 'true'\n    runs-on: ubuntu-24.04-arm\n"
        cases = {
            "private-too": self.mutate(cond, cond.replace("github.repository == 'unknowntpo/taipo' && ", "")),
            "no-linux-gate": self.mutate(cond, cond.replace(" && needs.changes.outputs.has_linux == 'true'", "")),
            "or": self.mutate(cond, cond.replace(" && needs", " || needs")),
            "needs": self.mutate("    needs: [changes, core]\n", "    needs: [changes]\n"),
            "swift-gate": self.mutate("    if: github.repository == 'unknowntpo/taipo' && needs.changes.outputs.needs_swift == 'true'\n    runs-on: macos-15\n    timeout-minutes: 45\n",
                                      "    if: github.repository == 'unknowntpo/taipo'\n    runs-on: macos-15\n    timeout-minutes: 45\n"),
        }
        for name, text in cases.items():
            with self.subTest(name=name):
                self.assertIn("workflow-job", rules(self.check(text)))

    def test_G36_every_ci_job_is_listed_exactly(self):
        # Another runner for a listed job, including the public-only macos-15, macos-26 and ubuntu-24.04-arm.
        for runner in ("macos-15", "macos-26", "ubuntu-24.04-arm", "ubuntu-24.04"):
            with self.subTest(runner=runner):
                text = CI.replace("runs-on: ubuntu-latest", f"runs-on: {runner}")
                self.assertIn("workflow-runner", rules(self.check(text)))
        arm = self.mutate("    runs-on: ubuntu-24.04-arm\n", "    runs-on: ubuntu-24.04\n")
        self.assertIn("workflow-runner", rules(self.check(arm)))
        for runner in ("macos-15-xlarge", "ubuntu-22.04", "macos-14", "macos-26"):
            with self.subTest(runner=runner):
                text = self.mutate("    runs-on: macos-15\n", f"    runs-on: {runner}\n")
                self.assertIn("workflow-runner", rules(self.check(text)))
        unlisted = self.mutate("  public-sync-dry-run:\n", "  extra:\n    runs-on: ubuntu-latest\n    steps:\n"
                               "      - run: 'true'\n  public-sync-dry-run:\n")
        cases = {
            "unlisted-job": unlisted,
            "renamed-job": self.mutate("  linux-arm64:\n", "  linux-arm:\n"),
            "core-condition": self.mutate("    if: needs.changes.outputs.needs_swift == 'true'\n",
                                          "    if: needs.changes.outputs.needs_swift != 'false'\n"),
            "condition-added": self.mutate("  site-checks:\n    runs-on: ubuntu-latest\n",
                                           "  site-checks:\n    if: github.event_name == 'push'\n    runs-on: ubuntu-latest\n"),
            "needs-added": self.mutate("  site-checks:\n    runs-on: ubuntu-latest\n",
                                       "  site-checks:\n    needs: [changes]\n    runs-on: ubuntu-latest\n"),
            "dry-run-public": self.mutate("    if: github.repository == 'unknowntpo/taipo-private'\n    runs-on: ubuntu-latest\n",
                                          "    runs-on: ubuntu-latest\n"),
        }
        for name, text in cases.items():
            with self.subTest(name=name):
                self.assertIn("workflow-job", rules(self.check(text)))
        self.assertEqual(set(self.wp.CI_JOBS), set(self.wp.parse_yaml(REAL_CI)["jobs"]))

    def test_G67_public_boundary_job_is_unconditional_and_never_self_hosted(self):
        self.assertEqual(self.wp.CI_JOBS["public-boundary"], ("ubuntu-latest", None, None))
        head = "  public-boundary:\n"
        start = REAL_CI.index(head)
        job = REAL_CI[start:REAL_CI.index("  core:\n", start)]
        runner = "    runs-on: ubuntu-latest\n"
        step = "      - name: Public test branch tests"
        scan = "      - name: Leak check tests"
        self.assertEqual((job.count(runner), job.count(step), job.count(scan)), (1, 1, 1))

        def changed(old, new):
            return REAL_CI.replace(job, job.replace(old, new))
        cases = {
            "if-false": (changed(runner, "    if: false\n" + runner), "workflow-job"),
            "private-only": (changed(runner, f"    if: {self.wp.PRIVATE_REPO}\n" + runner), "workflow-job"),
            "needs": (changed(runner, "    needs: [changes]\n" + runner), "workflow-job"),
            "may-fail": (changed(runner, runner + "    continue-on-error: true\n"), "workflow-job"),
            "step-may-fail": (changed(step, "      - continue-on-error: true\n        name: Public test branch tests"), "workflow-job"),
            "scan-may-fail": (changed(scan, "      - continue-on-error: true\n        name: Leak check tests"), "workflow-job"),
            "core-runner": (changed(runner, f"    runs-on: {self.wp.CORE_RUNNER}\n"), "workflow-runner"),
            "self-hosted": (changed(runner, "    runs-on: self-hosted\n"), "workflow-runner"),
            "self-hosted-list": (changed(runner, "    runs-on: [self-hosted, macOS, ARM64]\n"), "workflow-runner"),
        }
        for name, (text, rule) in cases.items():
            with self.subTest(name=name):
                self.assertNotEqual(text, REAL_CI)
                self.assertIn(rule, rules(self.check(text)))
        self.assertEqual(self.check(REAL_CI.replace(job, "")), [])  # so the next test must notice a removed job
        self.assertNotEqual(set(self.wp.CI_JOBS), set(self.wp.parse_yaml(REAL_CI.replace(job, ""))["jobs"]))

    def test_G36_linux_job_runs_in_both_repos_without_setup_python(self):
        self.assertEqual(self.wp.CI_JOBS["linux"], ("ubuntu-24.04", None, None))
        head = "  linux:\n"
        runner = "    runs-on: ubuntu-24.04\n    timeout-minutes: 20\n"
        checkout = "      - uses: actions/checkout@v4\n        with:\n          persist-credentials: false\n      - name: Python 3.12 venv\n"
        # mutate() changes the first match: the linux job is the first job with this runner and checkout.
        self.assertLess(REAL_CI.index(head), REAL_CI.index(runner))
        self.assertLess(REAL_CI.index(runner), REAL_CI.index("  site-checks:\n"))
        self.assertLess(REAL_CI.index(checkout), REAL_CI.index("  site-checks:\n"))
        cases = {
            "public-only": (self.mutate(runner, "    if: github.repository == 'unknowntpo/taipo'\n" + runner), "workflow-job"),
            "has-linux-needs": (self.mutate(runner, "    needs: [changes]\n" + runner), "workflow-job"),
            "latest-runner": (self.mutate(runner, runner.replace("ubuntu-24.04", "ubuntu-latest")), "workflow-runner"),
            "setup-python": (self.mutate(checkout, checkout.replace(
                "      - name: Python 3.12 venv\n",
                "      - uses: actions/setup-python@v5\n        with:\n          python-version: '3.12'\n"
                "      - name: Python 3.12 venv\n")), "workflow-action"),
            "checkout-credentials": (self.mutate(checkout, checkout.replace(
                "        with:\n          persist-credentials: false\n", "")), "workflow-action"),
        }
        for name, (text, rule) in cases.items():
            with self.subTest(name=name):
                self.assertIn(rule, rules(self.check(text)))

    def test_G42_ios_sim_is_public_only_and_exact(self):
        head = ("  ios-sim:\n    needs: [changes]\n"
                "    if: github.repository == 'unknowntpo/taipo' && needs.changes.outputs.needs_swift == 'true'\n"
                "    runs-on: macos-26\n    timeout-minutes: 30\n")
        last = "      - name: iOS unit tests on a simulator without models\n        run: scripts/ci-ios-sim.sh\n"
        self.assertIn(head, REAL_CI)
        self.assertIn(last, REAL_CI)
        job_rule = {
            "private-repo": head.replace("'unknowntpo/taipo'", "'unknowntpo/taipo-private'"),
            "either-repo": head.replace("github.repository == 'unknowntpo/taipo' && ", ""),
            "or": head.replace(" && needs", " || needs"),
            "not-false": head.replace("needs_swift == 'true'", "needs_swift != 'false'"),
            "no-swift-gate": head.replace(" && needs.changes.outputs.needs_swift == 'true'", ""),
            "needs-core": head.replace("needs: [changes]", "needs: [changes, core]"),
            "job-continue-on-error": head + "    continue-on-error: true\n",
            "renamed": head.replace("  ios-sim:", "  ios-simulator:"),
        }
        for name, new in job_rule.items():
            with self.subTest(name=name):
                self.assertIn("workflow-job", rules(self.check(self.mutate(head, new))))
        step_rule = self.mutate(last, last + "        continue-on-error: true\n")
        self.assertIn("workflow-job", rules(self.check(step_rule)))
        for runner in ("macos-15", "macos-26-xlarge", "self-hosted", "ubuntu-24.04"):
            with self.subTest(runner=runner):
                text = self.mutate(head, head.replace("runs-on: macos-26", f"runs-on: {runner}"))
                self.assertIn("workflow-runner", rules(self.check(text)))
        secrets = {
            "step-env": last + "        env:\n          ASC_KEY: ${{ secrets.ASC_KEY }}\n",
            "in-run": last.replace("scripts/ci-ios-sim.sh", "scripts/ci-ios-sim.sh ${{ secrets.MATCH_PASSWORD }}"),
            "github-token": last + "        env:\n          GH: ${{ secrets.GITHUB_TOKEN }}\n",
        }
        for name, new in secrets.items():
            with self.subTest(name=name):
                self.assertIn("workflow-secret", rules(self.check(self.mutate(last, new))))
        self.assertIn("workflow-secret", rules(self.check(self.mutate(head, head + "    secrets: inherit\n"))))
        uploads = {
            "xcresult": last + ("      - uses: actions/upload-artifact@v4\n        with:\n          name: ios-sim\n"
                                "          path: ${{ runner.temp }}/ios-sim/ios-sim.xcresult\n"),
            "reuse-cli-name": last + ("      - uses: actions/upload-artifact@v4\n        with:\n"
                                      "          name: taipo-cli-macos-arm64\n          path: |\n"
                                      "            ci-artifacts/macos-cli/taipo-cli.tar\n"
                                      "            ci-artifacts/macos-cli/SHA256SUMS\n"
                                      "          retention-days: 1\n          if-no-files-found: error\n"),
            "cache": last + "      - uses: actions/cache@v4\n        with:\n          path: iOS/Vendor\n          key: k\n",
        }
        for name, new in uploads.items():
            with self.subTest(name=name):
                self.assertIn("workflow-upload", rules(self.check(self.mutate(last, new))))
        checkout = ("      - uses: actions/checkout@v4\n        with:\n          persist-credentials: false\n"
                    "      - name: Toolchain\n        run: |\n          sw_vers\n          xcodebuild -version\n")
        self.assertEqual(REAL_CI.count(checkout), 1)
        self.assertIn("workflow-action", rules(self.check(self.mutate(checkout, checkout.replace(
            "          persist-credentials: false\n", "          persist-credentials: true\n")))))
        self.assertEqual(self.wp.PUBLIC_JOBS["ios-sim"],
                         ("macos-26", ["changes"], f"{self.wp.PUBLIC_REPO} && {self.wp.NEEDS_SWIFT}"))

    def test_G37_policy_tables_check_themselves(self):
        artifacts = dict(self.wp.ARTIFACTS)
        key = ("core", "actions/upload-artifact@v4")
        try:
            for bad in ({"retention-days": "7"}, {"retention-days": "0"}, {"path": "."}, {"path": "ci-artifacts/../x"},
                        {"path": "ci-artifacts/macos-cli"}, {"path": "ci-artifacts/macos-cli/taipo-cli.tar\n"},
                        {"path": "ci-artifacts/macos-cli/a.tar\nci-artifacts/other/SHA256SUMS\n"}):
                with self.subTest(bad=bad):
                    self.wp.ARTIFACTS[key] = dict(artifacts[key], **bad)
                    self.assertTrue(self.wp.policy_problems())
            self.wp.ARTIFACTS[key] = artifacts[key]
            down = ("macos-15-compat", "actions/download-artifact@v4")
            self.wp.ARTIFACTS[down] = dict(artifacts[down], path="ci-artifacts/other")
            self.assertTrue(self.wp.policy_problems())  # download folder is not the upload folder
            self.wp.ARTIFACTS[down] = artifacts[down]
            self.wp.ARTIFACTS[("site-checks", "actions/upload-artifact@v4")] = artifacts[key]
            self.assertTrue(self.wp.policy_problems())
        finally:
            self.wp.ARTIFACTS.clear()
            self.wp.ARTIFACTS.update(artifacts)
        jobs = dict(self.wp.PUBLIC_JOBS)
        try:
            self.wp.PUBLIC_JOBS["linux-simd"] = ("ubuntu-24.04", ["changes"], "needs.changes.outputs.has_linux == 'true'")
            self.assertTrue(self.wp.policy_problems())
        finally:
            self.wp.PUBLIC_JOBS.clear()
            self.wp.PUBLIC_JOBS.update(jobs)
        self.assertEqual(self.wp.policy_problems(), [])
        self.wp.WINDOWS_JOBS["windows-core"] = ("windows-2025", None, None)
        self.assertEqual(self.wp.policy_problems(), ["windows-core: not public only"])


class WindowsWorkflowTests(unittest.TestCase):
    """G30 and G36: windows-core.yml runs only in the public repo, on the one free Windows runner, with a read-only token and
    one action that is pinned to a commit."""

    CHECKOUT = "actions/checkout@11d5960a326750d5838078e36cf38b85af677262"
    IF = "    if: github.repository == 'unknowntpo/taipo'\n"

    def setUp(self):
        self.wp = load()
        with open(os.path.join(ROOT, ".github", "workflows", "windows-core.yml"), encoding="utf-8") as f:
            self.text = f.read()

    def rejects(self, rule, cases):
        for name, (old, new) in cases.items():
            with self.subTest(name=name):
                self.assertEqual(self.text.count(old), 1)
                findings = self.wp.check_workflow("windows-core.yml", self.text.replace(old, new), public=True)
                self.assertIn(rule, rules(findings))

    def test_G36_windows_core_passes_in_both_repos(self):
        for public in (True, False):
            self.assertEqual(self.wp.check_workflow("windows-core.yml", self.text, public=public), [])

    def test_G36_windows_core_runner_and_condition_are_exact(self):
        self.assertEqual(self.wp.PUBLIC_WORKFLOWS["windows-core.yml"]["runners"], {"windows-2025"})
        runner = "    runs-on: windows-2025\n"
        self.rejects("workflow-runner", {r: (runner, f"    runs-on: {r}\n") for r in (
            "self-hosted", "[self-hosted, Windows, X64]", "windows-latest", "windows-2025-16core", "ubuntu-latest",
            "${{ fromJSON('[\"self-hosted\"]') }}", "${{ github.event.inputs.runner }}")})
        self.rejects("workflow-job", {
            "no-condition": (self.IF, ""),
            "private-repo": (self.IF, self.IF.replace("taipo'", "taipo-private'")),
            "any-repo": (self.IF, self.IF.replace("\n", " || always()\n")),
            "needs": (self.IF, self.IF + "    needs: [other]\n"),
            "second-job": ("jobs:\n", "jobs:\n  more:\n" + self.IF + runner + "    steps:\n      - run: echo ok\n"),
            "continue-on-error": (runner, runner + "    continue-on-error: true\n"),
        })

    def test_G30_windows_core_action_is_pinned_to_a_commit(self):
        self.assertRegex(self.CHECKOUT, r"@[0-9a-f]{40}$")
        self.assertEqual(self.wp.PUBLIC_WORKFLOWS["windows-core.yml"]["actions"], {self.CHECKOUT})
        self.rejects("workflow-action", {a: (self.CHECKOUT, a) for a in (
            "actions/checkout@v4", "actions/checkout@v4.4.0", "actions/checkout@main", self.CHECKOUT[:-1],
            "actions/checkout@" + "0" * 40, "someone/checkout@11d5960a326750d5838078e36cf38b85af677262")})
        self.rejects("workflow-action", {
            "keeps-token": ("persist-credentials: false", "persist-credentials: true"),
            "another-action": ("      - name: Pinned Rust toolchain\n", "      - uses: someone/rust@v1\n      - name: Pinned Rust toolchain\n"),
        })

    def test_G30_windows_core_events_permissions_and_secrets(self):
        self.rejects("workflow-event", {
            "pull_request_target": ("  pull_request:\n", "  pull_request_target:\n"),
            "workflow_run": ("  pull_request:\n", "  pull_request:\n  workflow_run:\n"),
            "schedule": ("  pull_request:\n", "  pull_request:\n  schedule:\n    - cron: '0 0 * * *'\n"),
            "other-branch": ("[main, ci/ios-test]", "[main, ci/ios-test, dev]"),
            "no-test-branch": ("[main, ci/ios-test]", "[main]"),
            "tags": ("    branches: [main, ci/ios-test]\n", "    branches: [main, ci/ios-test]\n    tags: ['*']\n"),
            "no-dispatch": ("  workflow_dispatch:\n", ""),
        })
        top = "permissions:\n  contents: read\n"
        self.rejects("workflow-permissions", {
            "write": (top, top.replace("read", "write")), "write-all": (top, "permissions: write-all\n"), "none-given": (top, ""),
            "more": (top, top + "  id-token: write\n"), "job": (self.IF, self.IF + "    permissions:\n      contents: write\n"),
        })
        run = "        run: git config --global core.autocrlf false\n"
        self.rejects("workflow-secret", {
            "token": (run, run + "        env:\n          T: ${{ secrets.GITHUB_TOKEN }}\n"),
            "inherit": (self.IF, self.IF + "    secrets: inherit\n"),
        })


class RerunWorkflowTests(unittest.TestCase):
    """G30: rerun-steps.yml may start only on a push to ci/ios-test that changes it. It never comes to main, so it is not in this repository."""

    TEXT = """name: rerun-steps
on:
  push:
    branches: [ci/ios-test]
    paths: [.github/workflows/rerun-steps.yml]
permissions:
  contents: read
jobs:
  rerun-macos-15:
    if: github.repository == 'unknowntpo/taipo'
    runs-on: macos-15
    steps:
      - run: bash run.sh
      - uses: actions/upload-artifact@ea165f8d65b6e75b540449e92b4886f43607fa02
        with:
          name: rerun-macos-15
          path: taipo-rerun-2026.12/out
          retention-days: 3
          if-no-files-found: error
"""

    def setUp(self):
        self.wp = load()

    def test_G30_rerun_steps_starts_only_on_the_test_branch(self):
        self.assertEqual(self.wp.check_workflow("rerun-steps.yml", self.TEXT, public=True), [])
        branches, paths = "    branches: [ci/ios-test]\n", "    paths: [.github/workflows/rerun-steps.yml]\n"
        for name, (old, new) in {
            "main": (branches, "    branches: [main]\n"),
            "main-too": (branches, "    branches: [main, ci/ios-test]\n"),
            "every-branch": (branches, ""),
            "pattern": (branches, "    branches: ['**']\n"),
            "tags": (branches, branches + "    tags: ['*']\n"),
            "every-file": (paths, ""),
            "dispatch": (paths, paths + "  workflow_dispatch:\n"),
            "pull-request": (paths, paths + "  pull_request:\n"),
        }.items():
            with self.subTest(name=name):
                self.assertEqual(self.TEXT.count(old), 1)
                self.assertIn("workflow-event", rules(self.wp.check_workflow("rerun-steps.yml", self.TEXT.replace(old, new), public=True)))

    def test_G30_rerun_steps_is_not_on_main(self):
        self.assertFalse(os.path.lexists(os.path.join(ROOT, ".github", "workflows", "rerun-steps.yml")))


class PrivatePolicyTests(unittest.TestCase):
    """G30 and G27: public-sync.yml reaches the deploy key only on a publish tag push, in the sync step."""

    def setUp(self):
        self.wp = load()

    def check(self, text):
        return self.wp.check_workflow("public-sync.yml", text, public=False)

    def test_G30_sync_workflow_passes(self):
        self.assertEqual(self.check(SYNC), [])

    def test_G64_publish_workflow_entry_points(self):
        path = os.path.join(ROOT, ".github", "workflows", "public-sync.yml")
        if os.path.isfile(path):
            with open(path, encoding="utf-8") as f:
                workflow = f.read()
        else:
            workflow = SYNC
        self.assertEqual(self.check(workflow), [])

    def test_G64_policy_rejects_review_mutations(self):
        workflow = SYNC
        for number, old, new in (
            (9, "unset PUBLIC_DEPLOY_KEY", ":"),
            (10, 'chmod 600 "$key"', ":"),
            (11, "trap 'rm -f \"$key\"' EXIT", ":"),
            (12, ' --tag-ref "$GITHUB_REF"', ""),
            (13, "StrictHostKeyChecking=yes", "StrictHostKeyChecking=no"),
            (14, "cancel-in-progress: false", "cancel-in-progress: true"),
            (15, ' --tag-ref "$GITHUB_REF" --source "$GITHUB_SHA"', ' --tag-ref "$GITHUB_REF" --source HEAD'),
        ):
            with self.subTest(number=number):
                self.assertEqual(workflow.count(old), 1)
                self.assertIn("workflow-job", rules(self.check(workflow.replace(old, new))))

    def test_G64_policy_rejects_publish_trigger_and_dispatch_changes(self):
        self.assertEqual(self.check(SYNC), [])
        for old, new, rule in (
            ("    tags: ['public-*']", "    branches: [main]\n    tags: ['public-*']", "workflow-event"),
            ("['public-*']", "['*']", "workflow-event"),
            ("  workflow_dispatch:\n", "  workflow_dispatch:\n    inputs:\n      write:\n        type: boolean\n", "workflow-event"),
            ("github.event_name == 'push' && github.event.created", "(github.event_name == 'push' || github.event_name == 'workflow_dispatch') && github.event.created", "workflow-job"),
            (" && !github.event.forced", "", "workflow-job"),
            (" && github.run_attempt == '1'", "", "workflow-job"),
            ("github.run_attempt == '1'", "github.run_attempt == 1", "workflow-job"),
            ("          PRIVATE_READ_TOKEN:", "          OTHER_TOKEN:", "workflow-job"),
            ("    environment: public-sync", "    concurrency: override\n    environment: public-sync", "workflow-job"),
            ("--dry-run --release", "--release", "workflow-job"),
            ("ref: refs/heads/main", "ref: ${{ github.ref }}", "workflow-job"),
        ):
            with self.subTest(new=new):
                self.assertIn(old, SYNC)
                self.assertIn(rule, rules(self.check(SYNC.replace(old, new, 1))))

    def test_G30_sync_job_must_be_tag_only(self):
        no_ref = SYNC.replace("startsWith(github.ref, 'refs/tags/public-') &&\n", "\n")
        self.assertIn("workflow-secret", rules(self.check(no_ref)))
        either = SYNC.replace("startsWith(github.ref, 'refs/tags/public-') &&\n", "startsWith(github.ref, 'refs/tags/public-') ||\n")
        self.assertIn("workflow-secret", rules(self.check(either)))

    def test_G30_sync_conditions_are_exact(self):
        # Astra reproduction B: a quoted `(` and a top-level || in the sync condition.
        sneaky = SYNC.replace("refs/tags/public-') &&\n", "refs/tags/public-') && '(' || true ||\n")
        self.assertTrue({"workflow-job", "workflow-secret"} <= set(rules(self.check(sneaky))))
        dry = SYNC.replace("&& github.event_name == 'workflow_dispatch'\n", "&& github.event_name == 'workflow_dispatch' || true\n")
        self.assertIn("workflow-job", rules(self.check(dry)))
        self.assertIn("workflow-action", rules(self.check(SYNC.replace("persist-credentials: false", "persist-credentials: true", 1))))

    def test_G30_key_only_in_the_one_last_sync_step(self):
        # Astra reproduction B-extra: another step of the sync job.
        extra = "      - name: Extra\n        env:\n          X: ${{ secrets.PUBLIC_DEPLOY_KEY }}\n        run: true\n"
        before = SYNC.replace("      - name: Sync\n", extra + "      - name: Sync\n")
        self.assertIn("workflow-secret", rules(self.check(before)))
        after = SYNC + "      - name: Later\n        run: cat \"$RUNNER_TEMP/public_deploy_key\"\n"
        self.assertIn("workflow-secret", rules(self.check(after)))
        plain_before = SYNC.replace("      - name: Sync\n", "      - run: echo setup\n      - name: Sync\n")
        self.assertIn("workflow-secret", rules(self.check(plain_before)))
        twice = SYNC.replace("      - name: Sync\n", "      - name: Sync\n        run: true\n      - name: Sync\n")
        self.assertIn("workflow-secret", rules(self.check(twice)))
        other_key = SYNC.replace("          PUBLIC_DEPLOY_KEY: ${{", "          KEY: ${{")
        self.assertIn("workflow-secret", rules(self.check(other_key)))
        wrapped = SYNC.replace("${{ secrets.PUBLIC_DEPLOY_KEY }}", "x${{ secrets.PUBLIC_DEPLOY_KEY }}")
        self.assertIn("workflow-secret", rules(self.check(wrapped)))
        in_run = SYNC.replace("          scripts/public-sync.sh --public",
                              "          echo ${{ secrets.PUBLIC_DEPLOY_KEY }}; scripts/public-sync.sh --public")
        self.assertIn("workflow-secret", rules(self.check(in_run)))

    def test_G30_key_only_in_the_sync_step_env(self):
        leaked = SYNC.replace("      - name: Dry run\n",
                              "      - name: Dry run\n"
                              "        env:\n          K: ${{ secrets.PUBLIC_DEPLOY_KEY }}\n")
        self.assertIn("workflow-secret", rules(self.check(leaked)))
        job_env = SYNC.replace("    environment: public-sync\n",
                               "    environment: public-sync\n    env:\n      K: ${{ secrets.PUBLIC_DEPLOY_KEY }}\n")
        self.assertIn("workflow-secret", rules(self.check(job_env)))
        no_env = SYNC.replace("    environment: public-sync\n", "")
        self.assertIn("workflow-secret", rules(self.check(no_env)))


class TestSwitchTests(unittest.TestCase):
    """G27: no workflow may turn on the sync script's test mode or its pre-push hook."""

    def test_G27_test_switches_fail(self):
        wp = load()
        for switch in ("PUBLIC_SYNC_TEST_MODE: 1", "PUBLIC_SYNC_BEFORE_PUSH: echo", "TAIPO_PYTHON: /usr/bin/true"):
            with self.subTest(switch=switch):
                text = SYNC.replace("          PUBLIC_DEPLOY_KEY:", f"          {switch}\n          PUBLIC_DEPLOY_KEY:")
                self.assertIn("workflow-job", rules(wp.check_workflow("public-sync.yml", text, public=False)))


class RepositoryTests(unittest.TestCase):
    """G30: this repository's own workflows pass; the command line and the leak gate run the same checks."""

    def test_G30_own_workflows_pass(self):
        r = subprocess.run([sys.executable, "-I", os.path.join(HERE, "workflow_policy.py"), "--root", ROOT],
                           capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_G30_command_line_reports_path_line_rule(self):
        d = tempfile.mkdtemp(prefix="taipo-wf-")
        os.makedirs(os.path.join(d, ".github", "workflows"))
        with open(os.path.join(d, ".github", "workflows", "ci.yml"), "w") as f:
            f.write(CI + "      - run: echo ${{ secrets.ZORBLE_TOKEN }}\n")
        r = subprocess.run([sys.executable, "-I", os.path.join(HERE, "workflow_policy.py"), "--root", d, "--public"],
                           capture_output=True, text=True)
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn(".github/workflows/ci.yml:20 workflow-secret", r.stdout.splitlines(), r.stdout)
        self.assertNotIn("ZORBLE", r.stdout + r.stderr)


if __name__ == "__main__":
    unittest.main()
