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
  checks:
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

SYNC = """\
name: public-sync
on:
  push:
    branches: [main]
  workflow_dispatch:
    inputs:
      dry_run:
        type: boolean
        default: true
permissions:
  contents: read
jobs:
  dry-run:
    if: github.repository == 'unknowntpo/taipo-private' && github.ref == 'refs/heads/main' && github.event_name == 'workflow_dispatch' && inputs.dry_run
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
        with:
          persist-credentials: false
      - run: scripts/public-sync.sh --dry-run
  sync:
    if: >-
      github.repository == 'unknowntpo/taipo-private' && github.ref == 'refs/heads/main' &&
      (github.event_name == 'push' && vars.PUBLIC_SYNC_ENABLED == 'true' || github.event_name == 'workflow_dispatch' && !inputs.dry_run)
    runs-on: ubuntu-latest
    environment: public-sync
    steps:
      - uses: actions/checkout@v4
        with:
          persist-credentials: false
      - name: Sync
        env:
          PUBLIC_DEPLOY_KEY: ${{ secrets.PUBLIC_DEPLOY_KEY }}
        run: scripts/public-sync.sh --public git@github.com:unknowntpo/taipo.git
"""


def rules(findings):
    return sorted({f.split(" ", 1)[1] for f in findings})


class ParserTests(unittest.TestCase):
    """G30: the YAML subset parser reads the repository's workflows and fails closed on anything else."""

    def setUp(self):
        self.wp = load()

    def test_G30_parses_mappings_sequences_flow_and_block_scalars(self):
        doc = self.wp.parse_yaml(CI)
        self.assertEqual(doc["on"]["push"]["branches"], ["main"])
        self.assertEqual(doc["jobs"]["checks"]["steps"][0]["uses"], "actions/checkout@v4")
        run = doc["jobs"]["checks"]["steps"][1]["run"]
        self.assertIn('echo "a: b" # not a comment', run)
        self.assertEqual(doc["jobs"]["checks"]["runs-on"].line, 10)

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


class PrivatePolicyTests(unittest.TestCase):
    """G30 and G27: public-sync.yml reaches the deploy key only from private main, in the sync step."""

    def setUp(self):
        self.wp = load()

    def check(self, text):
        return self.wp.check_workflow("public-sync.yml", text, public=False)

    def test_G30_sync_workflow_passes(self):
        self.assertEqual(self.check(SYNC), [])

    def test_G30_sync_job_must_be_main_only(self):
        no_ref = SYNC.replace("github.ref == 'refs/heads/main' &&\n", "\n")
        self.assertIn("workflow-secret", rules(self.check(no_ref)))
        either = SYNC.replace("github.ref == 'refs/heads/main' &&\n", "github.ref == 'refs/heads/main' ||\n")
        self.assertIn("workflow-secret", rules(self.check(either)))

    def test_G30_sync_conditions_are_exact(self):
        # Astra reproduction B: a quoted `(` and a top-level || in the sync condition.
        sneaky = SYNC.replace("refs/heads/main' &&\n", "refs/heads/main' && '(' || true ||\n")
        self.assertTrue({"workflow-job", "workflow-secret"} <= set(rules(self.check(sneaky))))
        dry = SYNC.replace("&& inputs.dry_run\n", "&& inputs.dry_run || true\n")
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
        in_run = SYNC.replace("        run: scripts/public-sync.sh --public", "        run: echo ${{ secrets.PUBLIC_DEPLOY_KEY }}; scripts/public-sync.sh --public")
        self.assertIn("workflow-secret", rules(self.check(in_run)))

    def test_G30_key_only_in_the_sync_step_env(self):
        leaked = SYNC.replace("      - run: scripts/public-sync.sh --dry-run\n",
                              "      - run: scripts/public-sync.sh --dry-run\n"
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
