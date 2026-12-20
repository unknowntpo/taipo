#!/usr/bin/env python3
"""Spec 019 Behavior 18: does a test fail when a protection of public-test-branch.sh is removed?

  python3 -I scripts/mutate_public_test_branch.py [--jobs 3]

First the unchanged scripts must pass every test. Then each mutant removes one protection in a temporary copy and runs
the tests named for it; every one of them must fail. Exit 1 when the baseline fails, a mutant does not apply exactly
once or has invalid syntax, or a test still passes. Only local fixture repositories are used."""
import argparse
import os
import re
import shutil
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor

HERE = os.path.dirname(os.path.abspath(__file__))
TESTS = "test_public_test_branch.py"
T, R = "public-test-branch.sh", "public_rules.py"
FILES = (T, R, "public-sync.sh", "public_list.py", "public_leak_gate.py", "workflow_policy.py", TESTS)
OPT = "TargetTests.test_G44_other_options_are_refused"
CON, PUSH, SYNC = "ContentTests.test_G45_", "PushTests.test_G46_", "SyncTests.test_G47_a_merged_test_commit_"
SET, RACE, VER = "SettingsTests.test_G49_", "RaceTests.test_G50_", "VersionTests.test_G58_"
OBJ, REF, RUN = "ObjectTests.test_G59_", "RefNameTests.test_G60_", "RunTests.test_G61_"
APP, DEL = "ApprovalTests.test_G62_", "DeleteTests.test_G63_"
PUSH_ADDRESS = ('[ "$(qgit remote get-url --all origin)" = "$public" ] && '
                '[ "$(qgit remote get-url --push --all origin)" = "$public" ]')
# (what is removed, file, old text, new text, the tests that must fail)
MUTANTS = [
    ("the target is not checked", T, '[ "$branch" = "$TEST_BRANCH" ] ||', "true ||",
     ["TargetTests.test_G44_only_the_test_branch_is_a_target"]),
    ("--source is not required", T, '[ -n "$source_rev" ] ||', "true ||", [OPT]),
    ("--source worktree is accepted", T, '[ "$source_rev" != worktree ] ||', "true ||", [OPT]),
    ("test mode accepts no local directory", T, '[ -d "$public" ] ||', "true ||",
     ["TargetTests.test_G44_test_mode_needs_a_local_directory"]),
    ("--run in test mode without a fake gh", T, '[ "$run_ci$delete" = 0 ] || [ -n "${PUBLIC_TEST_BRANCH_GH:-}" ] ||',
     "true ||", [OPT]),
    ("--public outside test mode", T, '[ -z "$public" ] ||', "true ||", [OPT]),
    ("test variables outside test mode", T,
     '[ -z "${TAIPO_PYTHON:-}${PUBLIC_TEST_BRANCH_HOOK:-}${PUBLIC_TEST_BRANCH_GH:-}" ]', "true", [OPT]),
    ("the caller's GIT_* variables stay", T, "for v in $(compgen -e | grep '^GIT_' || true); do unset \"$v\"; done", "",
     [SET + "git_dir_and_index_variables", SET + "config_variables"]),
    ("the global config is read", T, "export GIT_CONFIG_GLOBAL=/dev/null ", "export ", [SET + "global_config_rewrites"]),
    ("hooks run", T, "GIT_CONFIG_KEY_0=core.hooksPath", "GIT_CONFIG_KEY_0=x.y", [SET + "no_hook_runs"]),
    ("origin may be rewritten", T, '[ "$(pgit ls-remote --get-url origin)" = "$origin_url" ]', "true",
     [SET + "a_rewritten_origin_is_refused"]),
    ("origin may be any repo", T, '[ "$known" -eq 1 ] ||', "true ||", [SET + "origin_must_be_the_private_repo"]),
    ("private main is not fetched", T, 'pgit fetch -q --no-tags origin "+refs/heads/main:$MAIN_REF" ||', "true ||",
     [CON + "missing_inputs_stop_the_push"]),
    ("a main without the script is accepted", T, 'pgit cat-file -e "$main_sha:$SELF" ||', "true ||",
     [VER + "a_main_without_the_script_is_refused"]),
    ("another version of the script runs", T, 'pgit cat-file blob "$main_sha:$SELF" | cmp -s - "${BASH_SOURCE[0]}"',
     "true", [VER + "another_version_on_main_is_refused"]),
    ("the sync scripts come from the source", T, 'pgit cat-file blob "$main_sha:$f" > "$work/$f"',
     'pgit cat-file blob "$source_sha:$f" > "$work/$f"', [CON + "a_branch_cannot_replace_the_gate"]),
    ("only the lists of the source", R, "[private_main, source], folder)", "[source], folder)",
     [CON + "a_branch_cannot_weaken_the_lists"]),
    ("the second scan uses the path list of the source", R, "list_of(args.repo, args.main), folder)", "list_of(args.repo, args.source), folder)",
     [CON + "a_branch_cannot_make_a_private_path_public", CON + "a_path_that_private_main_does_not_know_is_refused",
      CON + "a_branch_cannot_release_a_copy_of_a_private_file"]),
    ("copies of a private file pass", R, "    if copies:\n", "    if False:\n",
     [CON + "a_branch_cannot_release_a_copy_of_a_private_file", CON + "a_copy_of_a_newer_private_file_is_refused"]),
    ("copies are compared with the source only", R, "private_copies(repo, [private_main, source], commit", "private_copies(repo, [source], commit",
     [CON + "a_copy_of_a_newer_private_file_is_refused"]),
    ("lists joined without a line break", R, 'f.write("\\n".join(', 'f.write("".join(',
     [CON + "a_branch_cannot_weaken_the_lists"]),
    ("the lists are read by ref name", T, '--main "$main_sha"', '--main "$(pgit rev-parse "$MAIN_REF")"', [RACE + "the_lists_come_from_the_main_that_was_read"]),
    ("the source is read by name again", T, '--repo "$repo" --source "$source_sha" \\\n  | sed', '--repo "$repo" --source "$source_rev" \\\n  | sed',
     [RACE + "a_moved_source_branch_does_not_change_the_push"]),
    ("a failed check does not stop", T, '  || fail "the public content check failed (if', '  || echo "ignored (if',
     [CON + "forbidden_content_is_blocked"]),
    ("the deleted directory is printed", T, "-e '/^tree: /d' ", "", [PUSH + "push_replace_and_dry_run"]),
    ("the commit for public main is printed", T, " -e '/^dry run: would push /d'", "",
     [PUSH + "push_replace_and_dry_run"]),
    ("changed names are printed before the second scan", T, " -e $'/^[A-Z]\\t/d'", "",
     [CON + "a_branch_cannot_make_a_private_path_public", CON + "a_copy_of_a_newer_private_file_is_refused"]),
    ("the last check may have findings", T, '  || fail "the check with the lists of private main failed', '  || echo "ignored',
     [CON + "a_branch_cannot_make_a_private_path_public", CON + "a_copy_of_a_newer_private_file_is_refused"]),
    ("the second scan finds nothing", R, "return findings + gate.findings\n", "return findings\n",
     [CON + "a_branch_cannot_weaken_the_lists", CON + "a_path_that_private_main_does_not_know_is_refused"]),
    ("the scanned tree is not compared", R, 'if f"tree {tree}" != header[0]:', "if False:", [OBJ + "a_scan_of_other_bytes_stops"]),
    ("the files are not those of the source", R, "[history.sync_problem(commit)] if p]", "[None] if p]",
     [OBJ + "a_commit_with_another_tree_stops"]),
    ("--dry-run pushes", T, '[ "$dry_run" -eq 0 ] ||', "true ||", [PUSH + "push_replace_and_dry_run"]),
    ("the old value is read without -C", T, 'old="$(remote_head qgit "$TEST_BRANCH")"',
     'old="$(git ls-remote --refs "$public" "refs/heads/$TEST_BRANCH" | cut -f1)"', [SET + "config_of_the_private_repo"]),
    ("any ref with the same ending", T, "'$2 == ref { print $1 }'", "'{ print $1 }'",
     [REF + "a_public_branch_with_the_same_ending", REF + "a_private_branch_with_the_same_ending"]),
    ("a moved private main is ignored", T, 'unmoved pgit main "$main_sha" "private main"\n', "",
     [RACE + "a_moved_private_main_stops_the_push"]),
    ("a moved public main is ignored", T, 'unmoved qgit main "$public_main" "public main"\n', "",
     [RACE + "a_moved_public_main_stops_the_push"]),
    ("changed approvals are ignored", T, 'unmoved pgit "$APPROVALS" "$approvals_sha" "$APPROVALS"\n', "",
     [APP + "approvals_that_change_during_the_check_stop", APP + "approvals_that_cannot_be_read_before_the_push_stop"]),
    ("the approvals are read by ref name", T, '--ref "$approvals_sha"', '--ref "$APPROVALS_REF"',
     [APP + "only_the_approvals_that_were_read_first_count"]),
    ("the source may be on this computer only", T, 'elif ! on_origin; then', "elif false; then",
     [APP + "a_source_that_is_not_on_the_private_remote_stops"]),
    ("an unknown branch of origin is an error", T, " --ignore-missing", "",
     [APP + "a_source_that_is_not_on_the_private_remote_stops"]),
    ("the push address is not checked", T, PUSH_ADDRESS, "true", [SET + "the_resolved_push_address_is_checked"]),
    ("tags may follow", T, '--no-follow-tags --force-with-lease="refs/heads/$TEST_BRANCH:$old"',
     '--force-with-lease="refs/heads/$TEST_BRANCH:$old"', [SET + "no_tag_is_pushed"]),
    ("no lease", T, '--force-with-lease="refs/heads/$TEST_BRANCH:$old"', "--force",
     [PUSH + "a_moved_branch_rejects_the_push"]),
    ("the branch is not read back", T, "if ! { git init", "if false && ! { git init", [RACE + "the_branch_is_read_back"]),
    ("the CI run is not checked", T, '[ "$head_sha" = "$commit" ]', "true",
     [RUN + "a_run_of_another_commit_fails", RUN + "an_unreadable_run_fails"]),
    ("the CI run is read only once", T, "for _ in 1 2 3 4 5; do", "for _ in 1; do",
     [RUN + "a_run_that_is_readable_later_passes"]),
    ("a CI run without an address passes", T, '[ -n "$run_id" ] || ci_fail', '[ -n "$run_id" ] || exit 0; true || ci_fail',
     [RUN + "a_run_without_an_address_fails"]),
    ("a failed CI start is ignored", T, '|| ci_fail "ci.yml did not start"', "|| true", [RUN + "a_failed_start_fails"]),
    ("the branch is not deleted after CI", T, '  delete_branch "$commit"\n', "", [DEL + "the_branch_goes_after_each_result_of_ci"]),
    ("the branch stays when CI fails", T, '  delete_branch "$commit"\n', '  [ "$result" != success ] || delete_branch "$commit"\n',
     [DEL + "the_branch_goes_after_each_result_of_ci"]),
    ("a failed CI run exits with 0", T, '[ "$result" = success ] ||', "true ||", [DEL + "the_branch_goes_after_each_result_of_ci"]),
    ("the script does not wait for CI", T, 'case "$state" in "completed "*)', 'case "$state" in *)',
     [DEL + "the_branch_stays_while_ci_runs"]),
    ("CI without an end counts as ended", T, '[ -n "$result" ] || ci_fail', 'true || ci_fail', [DEL + "ci_without_an_end_keeps_the_branch"]),
    ("the running script is read line by line", T, ("{  # bash reads", "\nexit 0\n}\n"), ("# bash reads", "\nexit 0\n"),
     [DEL + "the_script_may_change_while_it_waits"]),
    ("delete: the commit is not checked", T, 'if [ "$now" != "$want" ]; then', "if false; then",
     [DEL + "a_branch_with_another_commit_stays"]),
    ("delete: no lease", T, '--force-with-lease="refs/heads/$TEST_BRANCH:$want"', "--force",
     [DEL + "a_branch_that_moves_at_the_last_moment_stays"]),
    ("delete: active CI runs are ignored", T, '[ -z "$runs" ] ||', "true ||", [DEL + "another_ci_run_keeps_the_branch"]),
    ("delete: only running CI counts as active", T, 'if r["status"] != "completed"', 'if r["status"] == "in_progress"',
     [DEL + "another_ci_run_keeps_the_branch"]),
    ("delete: unreadable CI runs count as none", T, 'runs="$(active_runs)" || keep "cannot read the CI runs of $TEST_BRANCH"',
     'runs="$(active_runs)" || runs=""', [DEL + "unreadable_ci_runs_keep_the_branch"]),
    ("delete: any JSON counts as a list", T, "type(runs) is not list or ", "", [DEL + "unreadable_ci_runs_keep_the_branch"]),
    ("delete: a false value counts as an empty list", T, "json.load(sys.stdin)\n", "json.load(sys.stdin) or []\n",
     [DEL + "unreadable_ci_runs_keep_the_branch"]),
    ("delete: a run needs no ID", T, 'type(r.get("databaseId")) is int and ', "", [DEL + "unreadable_ci_runs_keep_the_branch"]),
    ("delete: a run needs no status", T, ' and type(r.get("status")) is str', "", [DEL + "unreadable_ci_runs_keep_the_branch"]),
    ("delete: a cut list is accepted", T, " or len(runs) >= int(sys.argv[1])", "", [DEL + "a_list_of_ci_runs_at_the_limit_keeps_the_branch"]),
    ("delete: a rejected deletion is ignored", T, '|| keep "the deletion was rejected (no permission, or the branch moved)"',
     "|| return 0", [DEL + "a_failed_deletion_fails"]),
    ("delete: the result is not read back", T, 'now="$(remote_head qgit "$TEST_BRANCH")" && [ -z "$now" ] ||', "true ||",
     [DEL + "a_branch_that_comes_back_fails"]),
    ("delete: the push address is not checked", T, 'address_ok || keep', "true || keep", [DEL + "the_address_is_checked"]),
    ("delete: an unreadable public repo counts as no branch", T, 'now="$(remote_head qgit "$TEST_BRANCH")" || keep', 'now="$(remote_head qgit "$TEST_BRANCH")" || true || keep',
     [DEL + "an_unreadable_public_repo_fails"]),
    ("delete: an absent branch is an error", T, '[ -n "$now" ] || {', 'true || {', [DEL + "delete_alone"]),
    ("delete: any text counts as a commit", T, '[[ "$delete" =~ ^[0-9a-f]{40}$ ]] ||', "true ||", [OPT]),
    ("delete: other options are ignored", T, '[ -z "$source_rev" ] && [ "$dry_run$run_ci" = 00 ] ||', "true ||", [OPT]),
    ("no approval record is needed", T, '[ -z "$refusal" ] || [ "$dry_run" -eq 1 ] || fail "$refusal"', "",
     [APP + "no_record_stops_also_with_the_content_of_public_main", APP + "no_approvals_branch_stops"]),
    ("an unreadable approvals branch passes", T, 'refusal="cannot read the branch $APPROVALS of the private repo"', ":",
     [APP + "no_approvals_branch_stops"]),
    ("an old copy of the approvals branch is used", T,
     'if pgit fetch -q --no-tags origin "+refs/heads/$APPROVALS:$APPROVALS_REF"; then',
     'if pgit fetch -q --no-tags origin "+refs/heads/$APPROVALS:$APPROVALS_REF" || pgit rev-parse -q "$APPROVALS_REF"; then',
     [APP + "a_deleted_approvals_branch_stops"]),
    ("the result of the record check is ignored", T, 'refusal="no valid approval record for $source_sha"', ":",
     [APP + "no_record_stops_also_with_the_content_of_public_main"]),
    ("the record check comes from the source", T, 'elif ! rules approval --repo',
     'elif ! "$python" -I <(git -C "$repo" show "$source_sha:scripts/public_rules.py") approval --repo', [APP + "the_source_branch_cannot_approve_itself"]),
    ("the dry run hides the refusal", T, "${refusal:+; a push would be refused: $refusal}", "",
     [APP + "a_dry_run_says_that_a_push_would_be_refused"]),
    ("record: the check always exits with 0", R, "return 1 if findings else 0", "return 0",
     [APP + "no_record_stops_also_with_the_content_of_public_main"]),
    ("record: a missing file passes", R, 'return [f"{source}: no approval record"]', "return []",
     [APP + "no_record_stops_also_with_the_content_of_public_main"]),
    ("record: broken JSON passes", R, 'return [f"{source}: the approval record is not valid JSON"]', "return []",
     [APP + "broken_json_stops"]),
    ("record: a key may repeat", R, "if len(dict(pairs)) != len(pairs):", "if False:", [APP + "broken_json_stops"]),
    ("record: a JSON list passes", R, 'return [f"{source}: the approval record is not a JSON object"]', "return []",
     [APP + "broken_json_stops"]),
    ("record: a blank field passes", R, " or not record[field].strip()]", "]", [APP + "a_missing_or_blank_field_stops"]),
    ("record: a missing field passes", R, "if not isinstance(record.get(field), str) or", "if field in record and",
     [APP + "a_missing_or_blank_field_stops"]),
    ("record: another commit passes", R, 'if record["commit"] != source:', "if False:",
     [APP + "a_record_that_names_another_commit_stops"]),
    ("record: the form of the date is not checked", R, 'if not re.fullmatch(r"[0-9]{4}-[0-9]{2}-[0-9]{2}", record["approved_on"]):',
     'if len(record["approved_on"]) < 8:', [APP + "a_wrong_date_stops"]),
    ("record: a date that does not exist passes", R, 'datetime.date.fromisoformat(record["approved_on"])', "pass",
     [APP + "a_wrong_date_stops"]),
    ("record: a later change passes", R, 'changed = f"{RECORDS}{source}.json" in changed_records(repo, ref)', "changed = False",
     [APP + "a_record_that_was_changed_later_stops"]),
    ("sync: the source need not be on private main", R, "        if source not in self.private_commits:\n", "        if False:\n",
     [SYNC + "stops_the_sync_when_its_source_is_not_on_private_main"]),
    ("sync: no test commit is a sync point", R, "if history.sync_problem(commit) is None:", "if False:",
     [SYNC + "is_a_sync_point_when_its_source_is_on_private_main"]),
    ("sync: Ported-From is ignored", R, "foreign += [commit] if commit not in history.ported else []", "foreign += [commit]",
     ["SyncTests.test_G47_a_ported_from_trailer_recovers_the_sync"]),
]


def run_tests(folder, *names):
    r = subprocess.run([sys.executable, "-I", os.path.join(folder, TESTS), *names], stdout=subprocess.PIPE,
                       stderr=subprocess.STDOUT, universal_newlines=True)
    ran = re.search(r"^Ran (\d+) tests?", r.stdout, re.M)
    return r.returncode, int(ran.group(1)) if ran else 0, r.stdout


def copy():
    folder = tempfile.mkdtemp(prefix="taipo-mutant-")
    for name in FILES:
        shutil.copy(os.path.join(HERE, name), folder)
    return folder


def mutate(mutant):
    """(caught, one table row per test)"""
    what, name, old, new, tests = mutant
    folder = copy()
    try:
        path = os.path.join(folder, name)
        with open(path, encoding="utf-8") as f:
            text = f.read()
        for before, after in zip(old, new) if isinstance(old, tuple) else [(old, new)]:
            if text.count(before) != 1 or before == after or not tests:
                return False, [f"| NOT APPLIED ({text.count(before)} matches, {len(tests)} tests) | {what} | | |"]
            text = text.replace(before, after)
        with open(path, "w", encoding="utf-8") as f:
            f.write(text)
        parse = ["bash", "-n", path] if name.endswith(".sh") else [
            sys.executable, "-I", "-c", "import ast, sys; ast.parse(open(sys.argv[1], encoding='utf-8').read())", path]
        if subprocess.run(parse, stderr=subprocess.DEVNULL).returncode:
            return False, [f"| INVALID SYNTAX | {what} | | |"]
        caught, rows = True, []
        for test in tests:
            code, ran, out = run_tests(folder, test)
            failed = code != 0 and ran == 1 and "FAILED (failures=" in out  # a failed assertion, not a broken test
            caught = caught and failed
            why = next((l for l in out.splitlines() if l.startswith("AssertionError")), "").replace("|", "/")
            rows.append(f"| {'caught' if failed else 'NOT CAUGHT'} | {what} | `{test.split('.')[1]}` | {why[:110]} |")
        return caught, rows
    finally:
        shutil.rmtree(folder, ignore_errors=True)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--jobs", type=int, default=3)
    jobs = ap.parse_args().jobs
    with open(os.path.join(HERE, TESTS), encoding="utf-8") as f:
        classes = re.findall(r"^class (\w+Tests)\((?:Gh)?Case\)", f.read(), re.M)
    folder = copy()
    try:
        with ThreadPoolExecutor(jobs) as pool:
            base = list(pool.map(lambda c: run_tests(folder, c), classes))
            bad = [out for code, ran, out in base if code or not ran]
            if bad:
                print("baseline failed; no mutant was run\n" + "\n".join(bad))
                return 1
            print(f"baseline: {sum(ran for _, ran, _ in base)} tests passed\n", flush=True)
            print("| Result | Protection removed | Test | Failure |\n| --- | --- | --- | --- |", flush=True)
            missed = 0
            for caught, rows in pool.map(mutate, MUTANTS):
                missed += not caught
                print("\n".join(rows), flush=True)
    finally:
        shutil.rmtree(folder, ignore_errors=True)
    print(f"\n{len(MUTANTS) - missed} of {len(MUTANTS)} mutants caught")
    return 1 if missed else 0


if __name__ == "__main__":
    sys.exit(main())
