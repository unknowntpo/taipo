#!/usr/bin/env python3
"""Spec 019 Behavior 21: does a test fail when a protection of the leak check, its records or the pre-push hook is removed?

  python3 -I scripts/mutate_public_scan.py [--jobs 3]

The same procedure as scripts/mutate_public_test_branch.py, with the tests of scripts/test_public_scan.py."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # -I drops the script directory
import mutate_public_test_branch as M  # noqa: E402

C, R, T, SYNC, HOOK = "public_scan.py", "public_rules.py", "public-test-branch.sh", "public-sync.sh", "public-pre-push.sh"
PUSH, ANSWER, READ = "PushTests.test_", "AnswerTests.test_", "ReadTests.test_"
OVERLAP, RECORD, RELEASE, HOOKS = "OverlapTests.test_G73_", "RecordTests.test_G70_", "ReleaseTests.test_G75_", "HookTests.test_G76_"
BAD = ANSWER + "G69_every_bad_answer_fails_twice_and_leaves_no_record"
COMPLETE = RECORD + "a_record_must_show_a_complete_check_of_this_tree"
LEFT_OUT = READ + "G71_lines_are_left_out_only_when_their_content_is_checked"
MOVED, INPUTS = READ + "G77_", "InputTests.test_G78_"
LAST = RELEASE.replace("G75_", "G80_") + "a_change_of_the_records_at_the_last_moment_stops_the_release"
PAGES = "OverlapTests.test_G81_"
FIRST = "OverlapTests.test_G79_an_overlap_stops_before_the_model"
DECIDE = PUSH + "G72_findings_stop_the_push_until_the_owner_decides"
NEEDS, ENTRY = RELEASE + "a_release_needs_the_record_of_its_tree", RELEASE + "the_real_entry_point_always_asks_for_the_record"
MUTANTS = [
    # the push script
    ("the push goes on when the check fails", T, ' || fail "the leak check did not pass"', ' || true', [DECIDE]),
    ("the record is not read again after the check", T, 'rules scan-record --repo "$pub" --ref "$approvals_sha" --tree "$tree" --source "$source_sha" --main "$main_sha" || fail',
     "true || fail", [PUSH + "G70_a_record_that_changes_after_the_check_stops_the_push"]),
    ("the approval is not read again after the check", T, 'rules approval --repo "$repo" --ref "$approvals_sha" --source "$source_sha" $for_main || fail',
     "true || fail", [PUSH + "G70_an_approval_that_goes_during_the_check_stops_the_push"]),
    ("--check pushes", T, '[ "$check" -eq 0 ] || { echo', "true || { echo", [PUSH + "G68_a_dry_run_asks_no_model_and_check_pushes_nothing"]),
    ("--check goes with other options", T, ' || [ "$check" -eq 0 ] || fail "--check stands', ' || true || fail "--check stands',
     [PUSH + "G68_a_dry_run_asks_no_model_and_check_pushes_nothing"]),
    ("the fake model outside test mode", T, "${PUBLIC_SCAN_AGENT:-}", "", [PUSH + "G69_no_switch_turns_the_check_off"]),
    # the answer of the model
    ("a missed made-up line passes", C, "        if not missed:\n", "        if True:\n", [BAD, PUSH + "G69_a_missed_line_stops_the_push"]),
    ("no second try", C, "for _ in range(2):\n        rng", "for _ in range(1):\n        rng", [ANSWER + "G69_the_second_try_can_pass", BAD]),
    ("a third try", C, "for _ in range(2):\n        rng", "for _ in range(3):\n        rng", [BAD]),
    ("the code at the end is not compared", C, ' or answer["code"] != code or', " or", [BAD]),
    ("more keys are accepted", C, 'set(answer) != {"code", "findings"}', "False", [BAD]),
    ("an entry that does not exist is accepted", C, " or not 0 <= f[\"entry\"] < count", "", [BAD]),
    ("a category that does not exist is accepted", C, "or f[\"category\"] not in R.CATEGORIES or", "or", [BAD]),
    ("text around the answer is accepted", C, "answer = json.loads(text,", 'answer = json.loads(text[text.index("{"):],', [BAD]),
    ("a Markdown fence is accepted", C, "answer = json.loads(text,", 'answer = json.loads(re.sub(r"^```(?:json)?\\n|\\n```$", "", text),', [BAD]),
    ("only the plain Markdown fence is accepted", C, "answer = json.loads(text,", 'answer = json.loads(re.sub(r"^```\\n|\\n```$", "", text),', [BAD]),
    ("an entry may come twice", C, ' or f["entry"] in found:', ":", [BAD]),
    ("the model may add words", C, 'set(f) != {"entry", "category"}', 'not {"entry", "category"} <= set(f)', [BAD]),
    ("an error of the model program is ignored", C, 'if process.returncode != 0 or status != "SUCCESS" or', "if", [BAD]),
    ("the wait has no end", C, "timeout=TIMEOUT + 15", "timeout=None", [ANSWER + "G69_an_answer_that_never_comes_fails"]),
    ("one failed part is ignored", C, "                    job.cancel()\n                raise\n", "                    job.cancel()\n",
     [ANSWER + "G69_one_failed_part_fails_the_whole_check"]),
    ("the model keeps its tools", C, "\ntools: []\n", "\n", [ANSWER + "G74_the_model_gets_the_text_on_stdin_and_no_tools"]),
    ("nothing is denied", C, '"--settings", SETTINGS', '"--settings", \'{"permissions": {"deny": []}}\'',
     [ANSWER + "G74_the_model_gets_the_text_on_stdin_and_no_tools"]),
    # what is read
    ("text that passed before is read again", C, "for known in [files_of(store, base), *passed_files(store, records)]:", "for known in [files_of(store, base)]:",
     [READ + "G71_only_new_text_is_read"]),
    ("text that did not pass counts as known", R, "        return {t: self.passed_record(t)[\"source\"] for t in sorted(trees) if self.problem(t) is None}",
     "        return {t: self.load(scan_path(t, self.inputs))[\"source\"] for t in sorted(trees)}", [READ + "G71_only_new_text_is_read"]),
    ("the names of new files are not read", C, "            if path not in before:", "            if False:",
     [READ + "G71_only_new_text_is_read"]),
    ("the rest of a long line is cut off", C, "for i in range(0, len(line), ENTRY_CHARS):", "for i in range(0, 1):", [READ + "G71_every_character_is_in_a_part"]),
    ("a next part has no file name", C, "                size, last = 0, None\n", "                size = 0\n", [READ + "G71_every_character_is_in_a_part"]),
    ("the made-up lines are all at the start", C, "at = max(1, rng.randint(low, high))", "at = 1",
     [READ + "G71_a_part_has_made_up_lines_in_each_third_and_they_differ"]),
    ("the made-up lines are always the same", C, "rng.choice(decoys[category])", "decoys[category][0].replace('{d}', '1').replace('{x}', 'a')",
     [READ + "G71_a_part_has_made_up_lines_in_each_third_and_they_differ"]),
    ("a table is left out by its name", C, "path in ZHUYIN_TABLES and zhuyin_line(line, pairs)", "path in ZHUYIN_TABLES", [LEFT_OUT]),
    ("every table is left out", C, "path in ZHUYIN_TABLES and zhuyin_line(line, pairs)", "zhuyin_line(line, pairs)", [LEFT_OUT]),
    ("a lock file is left out by its name", C, "path in LOCK_FILES and LOCK_LINE.fullmatch(line)", "path in LOCK_FILES", [LEFT_OUT]),
    ("every checksum is left out", C, "path in LOCK_FILES and LOCK_LINE.fullmatch(line)", "LOCK_LINE.fullmatch(line)", [LEFT_OUT]),
    # only the same text in the same file is known
    ("a file is known by its content alone", C, "if blob not in before.get(p, ())}", "if blob not in {b for ids in before.values() for b in ids}}",
     [MOVED + "an_approved_text_in_another_file_is_a_new_question"]),
    ("a line of another file is known", C, 'known, seen = {line.strip() for text in self.known_text[path] for line in text.split("\\n")}, set()',
     'known, seen = {line.strip() for ids in before.values() for d in blobs(store, ids).values() for line in (text_of(d) or "").split("\\n")}, set()',
     [MOVED + "an_approved_text_in_another_file_is_a_new_question", MOVED + "text_of_public_main_in_another_file_is_read_too"]),
    ("a new line is read once for all files", C, ' for line in text.split("\\n")}, set()\n', ' for line in text.split("\\n")}, self.__dict__.setdefault("seen", set())\n',
     [MOVED + "the_same_new_text_in_two_files_is_two_questions"]),
    ("an overlap of another file is known", C, "window not in before", "not any(window in k for k in known.values())",
     [MOVED + "an_approved_overlap_in_another_file_is_a_new_question"]),
    # the inputs
    *((f"a change of {name} is not seen", R, f'"{name}"' + rest, f'"public_list.py"' + rest if name != "public_list.py" else f'"public_scan.py"' + rest,
       [INPUTS + "a_changed_program_makes_the_check_run_again"])
      for name, rest in (("public_scan.py", ", "), ("public_rules.py", ", "), ("public_list.py", ", "), ("public_leak_gate.py", ")"))),
    ("a change of the prompt or the made-up lines is not seen", R, "    private = {*of_main.values(), *of_source.values()}\n",
     "    digest = hashlib.sha256()\n    private = {b for f in (of_main, of_source) for p, b in f.items() if not p.startswith('private/public-scan/')}\n",
     [INPUTS + "a_changed_input_makes_the_check_run_again"]),
    ("private main is not a part of the inputs", R, "{*of_main.values(), *of_source.values()}", "{*of_source.values()}", [INPUTS + "private_main_and_the_source_both_count"]),
    ("the source is not a part of the inputs", R, "{*of_main.values(), *of_source.values()}", "{*of_main.values()}", [INPUTS + "private_main_and_the_source_both_count"]),
    ("a missing prompt is no problem", R, "if not {SCAN_PROMPT, SCAN_DECOY_FILE} <= set(of_main):", "of_main = {SCAN_PROMPT: '', SCAN_DECOY_FILE: '', **of_main}\n    if False:",
     [INPUTS + "a_missing_input_stops_the_check"]),
    ("a record with other inputs counts", R, "            paths = [wanted]\n", "", [RECORD.replace("G70_", "G78_") + "an_older_record_does_not_stand_in_for_the_one_of_now"]),
    ("a release takes a record with other inputs", R, "ScanRecords(repo, ref, scan_inputs(repo, main, commit)).problem(tree)", "ScanRecords(repo, ref).problem(tree)",
     [RELEASE + "a_release_needs_a_record_with_the_inputs_of_now", HOOKS.replace("G76_", "G78_") + "the_hook_wants_a_record_with_the_inputs_of_now"]),
    ("the record names a private file", R, 'digest.update(f"{of_main[SCAN_PROMPT]} {of_main[SCAN_DECOY_FILE]}\\0".encode())\n    private =', 'return of_main[SCAN_PROMPT].ljust(64, "0")\n    private =',
     [INPUTS + "the_digest_says_nothing_about_one_private_file"]),
    # the comparison with private/
    ("nothing is compared with private/", C, "in_order(overlaps(new, args.store, [args.main, args.source]))", "[]",
     [OVERLAP + "text_that_is_also_in_a_private_file_is_a_finding"]),
    ("the limit is nine", C, "HAN_RUN = 8 ", "HAN_RUN = 9 ", [OVERLAP + "the_limit_is_eight_characters"]),
    ("the limit is seven", C, "HAN_RUN = 8 ", "HAN_RUN = 7 ", [OVERLAP + "the_limit_is_eight_characters"]),
    ("escaped text is not read", C, "for text in (GATE.unescape(line),)", "for text in (line,)", [OVERLAP + "escaped_and_many_places_in_one_line_are_found"]),
    ("public text counts too", C, " and window not in before", "", [OVERLAP + "text_that_the_file_had_already_is_no_finding"]),
    ("a page is not compared without its inline tags", C, "    for path, page in new.pages.items():\n", "    for path, page in ():\n",
     [PAGES + "inline_tags_do_not_hide_a_sentence", PAGES + "what_a_reader_does_not_see_does_not_cut_a_sentence"]),
    ("only the text without tags is compared", C, "for path, number, line in new.lines for text", "for path, number, line in () for text",
     [PAGES + "the_lines_of_a_page_are_still_compared", OVERLAP + "text_that_is_also_in_a_private_file_is_a_finding"]),
    ("paragraphs are joined", C, "        if tag in BLOCKS:\n", "        if False:\n", [PAGES + "two_paragraphs_are_not_one_sentence"]),
    ("an unknown tag ends a sentence", C, "        if tag in BLOCKS:\n", '        if tag in BLOCKS or "-" in tag:\n', [PAGES + "inline_tags_do_not_hide_a_sentence"]),
    ("the lines that a page had already count too", C, "for p in places], known[path], same))", "for p in places], set(), same))", [PAGES + "text_that_the_page_had_already_is_no_finding"]),
    ("the markup that a page had already counts too", C, "known[path], same))", "known[path], ()))", [PAGES + "text_that_the_page_had_already_is_no_finding"]),
    ("other markup makes a text known", C, "source[places[i]:places[i + HAN_RUN - 1]])", '"")', [PAGES + "two_texts_that_the_page_had_apart_are_new_together"]),
    ("a space that was asked for is dropped", C, '"[ \\t\\r\\f]*\\n[ \\t\\r\\n\\f]*|"', 'r"\\s*\\n\\s*|"', [PAGES + "two_paragraphs_are_not_one_sentence"]),
    ("marks of direction cut a sentence", C, "\\u200b-\\u200f", "\\u200b-\\u200d", [PAGES + "what_a_reader_does_not_see_does_not_cut_a_sentence"]),
    ("the start of the paragraph is named", C, "lines[match.start() + start]", "lines[0]", [PAGES + "the_first_line_of_the_text_is_named"]),
    ("a line end that is written as a reference counts", C, "bisect.bisect_left(ends, p) + 1 for p", 'bisect.bisect_left(ends, p) + 1 + page[:p].count("&#10;") for p', [PAGES + "the_first_line_of_the_text_is_named"]),
    ("a later line is named", C, 'sorted(findings, key=lambda f: f["line"], reverse=True)', "reversed(findings)", [PAGES + "the_first_line_of_the_text_is_named"]),
    ("no page can be read", C, "                 for parts in Page(source).paragraphs]\n", "                 for parts in Page(source).paragraphs]\n        raise AssertionError\n", [PAGES + "what_a_reader_does_not_see_does_not_cut_a_sentence", PAGES + "the_lines_of_a_page_are_still_compared"]),
    ("a page that cannot be read passes", C, '        raise Failed(f"{path} cannot be read as HTML") from e\n', "        return []\n", [PAGES + "a_page_that_cannot_be_read_stops_the_check"]),
    ("only the source is compared", C, "[args.main, args.source]))", "[args.source]))", [OVERLAP + "the_private_files_of_main_and_of_the_source_count"]),
    ("only private main is compared", C, "[args.main, args.source]))", "[args.main]))", [OVERLAP + "the_private_files_of_main_and_of_the_source_count"]),
    ("the model is asked before the comparison", C, "    if records.undecided(found):\n", "    read_all(new.lines, prompt, decoys)\n    if records.undecided(found):\n",
     [FIRST, "OverlapTests.test_G79_one_open_overlap_is_enough_to_stop"]),
    ("an overlap does not stop the check", C, "    if records.undecided(found):\n", "    if False:\n", [FIRST]),
    ("a decision about an overlap does not count", C, "    if records.undecided(found):\n", "    if found:\n", [FIRST]),
    ("a check that stopped counts as passed", R, 'OVERLAPS = "public-scan-overlap/"', 'OVERLAPS = "public-scan/"', [FIRST]),
    # findings and decisions
    ("the output has the private file name", C, "        raise Failed(\"new text also stands in a private file; nothing",
     "        print([p for p in files_of(args.store, args.main) if p.startswith('private/')])\n        raise Failed(\"new text also stands in a private file; nothing",
     [OVERLAP + "text_that_is_also_in_a_private_file_is_a_finding"]),
    ("a record may have more fields in a finding", R, 'set(f) == {"id", "path", "line", "category"}', '{"id", "path", "line", "category"} <= set(f)', [COMPLETE]),
    ("a decision without a name", C, "if not args.by.strip() or not args.reason.strip():", "if False:", [DECIDE]),
    ("the line number is a part of a finding", C, 'f"{kind}\\0{path}\\0{text}"', 'f"{kind}\\0{path}\\0{number}\\0{text}"',
     [READ + "G72_a_decision_holds_while_the_text_stays"]),
    ("the file is no part of a finding", C, 'f"{kind}\\0{path}\\0{text}"', 'f"{kind}\\0{text}"', [MOVED + "an_approved_text_in_another_file_is_a_new_question"]),
    # records
    ("a record for another tree counts", R, 'if r.get("tree") != tree:', "if False:", [COMPLETE]),
    ("a record counts for other inputs than its name says", R, ' and r["inputs"] == inputs):', "):", [COMPLETE]),
    ("a record of the fake model counts", R, 'test = os.environ.get("PUBLIC_SYNC_TEST_MODE") == "1"', "test = True",
     [RECORD + "a_record_of_the_fake_model_counts_in_test_mode_only", ENTRY]),
    ("the lines need not add up", R, 'if lines["read"] + sum(lines["left_out"].values()) != lines["total"]:', "if False:", [COMPLETE]),
    ("too few made-up lines count", R, ' or decoys["planted"] < SCAN_DECOYS * r["parts"]', "", [COMPLETE]),
    ("a missed made-up line in a record counts", R, ' or decoys.get("caught") != decoys["planted"]:', ":", [COMPLETE]),
    ("a changed record counts", R, "self.changed = set(changed_records(repo, ref, *folders))", "self.changed = set()",
     [RECORD + "records_are_only_added", PUSH + "G70_a_record_that_changes_after_the_check_stops_the_push"]),
    ("a record can be written over", C, "            if path in files:\n", "            if False:\n", [RECORD + "records_are_only_added"]),
    ("a record may go to any repository", C, "if not (os.path.isdir(url) if TEST_MODE else url in PRIVATE_URLS):", "if False:",
     [RECORD + "a_record_goes_only_to_the_private_repository"]),
    # the release
    ("a release needs no record", SYNC, '  scan_record || fail "no valid', '  true || fail "no valid', [NEEDS, ENTRY]),
    ("a release needs a record in test mode only", SYNC, 'if [ "$test_mode" -eq 0 ] || [ "${PUBLIC_SYNC_TEST_RECORDS:-}" = 1 ]; then',
     'if [ "${PUBLIC_SYNC_TEST_RECORDS:-}" = 1 ]; then', [ENTRY]),
    ("a release takes the record of another tree", SYNC, '--ref "$approvals_sha" --tree "$new_tree"', '--ref "$approvals_sha" --tree "$(pgit ls-tree -r --name-only "$approvals_sha" | sed -n "s|.*/\\(.*\\)-.*|\\1|p" | head -1)"', [NEEDS]),
    ("the records are not read again before a release", SYNC, "  refs+=(refs/heads/public-approvals)\n", "", [LAST]),
    ("another state of the records is accepted", SYNC, 'want="$approvals_sha" changed=', 'want="$(printf "%s\\n" "$remote_refs" | grep public-approvals | cut -f1)" changed=', [LAST]),
    ("records that cannot be read are accepted", SYNC, '|| fail "cannot read private main or publish tag, or public-approvals; get approval and use a new tag"', '|| refs=()', [LAST]),
    # the hook
    ("the hook looks at no commit", HOOK, 'done < "$work/new"', "done < /dev/null", [HOOKS + "a_push_without_a_record_is_refused_in_every_worktree"]),
    ("the hook looks at the last commit only", HOOK, "git rev-list --stdin >", "git rev-list -1 --stdin >", [HOOKS + "a_checked_tree_goes_through_and_hides_no_other_commit"]),
    ("the hook knows one spelling of the address", HOOK, "*/unknowntpo/taipo|*:unknowntpo/taipo) ;;", "*/unknowntpo/taipo) ;;",
     [HOOKS + "other_repositories_are_not_touched"]),
    ("the hook stops other repositories", HOOK, "*) exit 0 ;; esac", "*) ;; esac", [HOOKS + "other_repositories_are_not_touched"]),
    ("the hook goes on without the records", HOOK, '|| refuse "cannot read the leak check records"', "|| true", [HOOKS + "what_cannot_be_read_is_refused"]),
    ("the push address of the records is not checked", C, 'if git(repo, "remote", "get-url", "--push", "--all", "origin").strip() != url:', "if False:",
     [RECORD + "a_record_is_not_pushed_to_another_address"]),
    ("the hook takes any origin", HOOK, '*) refuse "origin is not the private repo" ;; esac', "*) ;; esac", [HOOKS + "what_cannot_be_read_is_refused"]),
]
M.TESTS = "test_public_scan.py"
M.FILES = (C, R, T, SYNC, HOOK, "public_list.py", "public_leak_gate.py", "workflow_policy.py", "test_public_test_branch.py", M.TESTS)
M.MUTANTS = MUTANTS

if __name__ == "__main__":
    sys.exit(M.main())
