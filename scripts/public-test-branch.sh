#!/usr/bin/env bash
# Pushes the public content of one commit to the test branch ci/ios-test of the public repo, to run ci.yml before the
# merge. What is pushed stays public for good, also after the branch is deleted. Spec 019 Behavior 18 has the rules.
#
#   scripts/public-test-branch.sh --source REV [--dry-run | --check] [--run] [--repo DIR] [--branch ci/ios-test]
#   scripts/public-test-branch.sh --delete COMMIT      delete the test branch, if it still holds this public commit
#
# FALLBACK while GitHub Actions cannot start (Behavior 24): `--branch main --source SHA [--dry-run | --check]` pushes a commit
# of private main to public main from this Mac. The commit may be older than the head, as with a public-* tag; the scripts
# and the lists of the head check it. Each push needs its own approval, public-main/<SHA>-<number>.json, which one run uses
# up, also a run that fails. The normal way stays a public-* tag.
#
# Before the push, scripts/public_scan.py must have read every new line of this public tree (Behavior 21). Its record is on
# the private branch public-approvals. Without a record the script makes the check itself, which takes some minutes.
#
#   --dry-run   check only, without the leak check of public_scan.py; also says when a push would be refused
#   --check     like a push, with the leak check and its record, but push nothing. A public-* tag needs that record too.
#   --run       after the push: start ci.yml, wait for its end, print the result and delete the branch. The exit code
#               is 0 only when CI passed and the branch is gone.
#
# Test mode (PUBLIC_SYNC_TEST_MODE=1) needs --public LOCAL_DIRECTORY and accepts TAIPO_PYTHON, PUBLIC_SCAN_AGENT
# (a fake model) and PUBLIC_TEST_BRANCH_HOOK, a command that tests use to simulate a race or tampering. It runs with STAGE=resolved (the
# refs are read), scanned (the leak check is done), push (just before the push), pushed and delete (just before the deletion); PUB is the repo that
# pushes. --run and --delete in test mode need PUBLIC_TEST_BRANCH_GH, a fake gh.
set -euo pipefail
{  # bash reads up to the closing brace before it runs anything: the file may change while --run waits for CI

TEST_BRANCH="ci/ios-test"
PUBLIC_SLUG="unknowntpo/taipo"
PUBLIC_URL="https://github.com/unknowntpo/taipo.git"
PRIVATE_URLS=("https://github.com/unknowntpo/taipo-private.git" "https://github.com/unknowntpo/taipo-private"
              "git@github.com:unknowntpo/taipo-private.git")
NOREPLY_NAME="Eric Chang"
NOREPLY_EMAIL="10594519+unknowntpo@users.noreply.github.com"
MAIN_REF="refs/remotes/origin/main"
APPROVALS="public-approvals"
APPROVALS_REF="refs/remotes/origin/$APPROVALS"
SELF="scripts/public-test-branch.sh"
SYNC_FILES=(scripts/public-sync.sh scripts/public_leak_gate.py scripts/workflow_policy.py scripts/public_rules.py
            scripts/public_list.py scripts/public_scan.py)
RUN_LIMIT=1000

used_up=""
fail() { echo "public-test-branch: $*; nothing pushed$used_up" >&2; exit 1; }

source_rev="" delete="" dry_run=0 check=0 run_ci=0 repo="." branch="$TEST_BRANCH" public=""
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) dry_run=1; shift; continue ;;
    --check) check=1; shift; continue ;;
    --run) run_ci=1; shift; continue ;;
    --source|--delete|--repo|--branch|--public) [ $# -ge 2 ] || fail "$1 needs a value" ;;
    *) fail "unknown option $1" ;;
  esac
  case "$1" in
    --source) source_rev="$2" ;;
    --delete) delete="$2"; [[ "$delete" =~ ^[0-9a-f]{40}$ ]] || fail "--delete needs the 40-digit ID of the public commit" ;;
    --repo) repo="$2" ;;
    --branch) branch="$2" ;;
    --public) public="$2" ;;
  esac
  shift 2
done

for_main="" release=""  # not quoted below, to be several words or none
if [ "$branch" = main ]; then
  [ "$run_ci$delete" = 0 ] || fail "--branch main stands without --run and --delete"
  for_main="--for-main unused" release="--release"  # which approval counts; the checks of a formal sync
else
  [ "$branch" = "$TEST_BRANCH" ] || fail "the only target is the branch $TEST_BRANCH"
fi
if [ -n "$delete" ]; then
  [ -z "$source_rev" ] && [ "$dry_run$check$run_ci" = 000 ] || fail "--delete stands alone"
else
  [ -n "$source_rev" ] || fail "--source is required"
  [ $((dry_run + check + run_ci)) -le 1 ] || [ "$check" -eq 0 ] || fail "--check stands without --dry-run and --run"
fi
[ "$source_rev" != worktree ] || fail "--source must be a commit"
if [ "${PUBLIC_SYNC_TEST_MODE:-}" = 1 ]; then
  case "$public" in *://*|*@*:*) fail "test mode pushes only to a local directory" ;; esac
  [ -d "$public" ] || fail "test mode pushes only to a local directory"
  [ "$run_ci$delete" = 0 ] || [ -n "${PUBLIC_TEST_BRANCH_GH:-}" ] || fail "--run and --delete in test mode need PUBLIC_TEST_BRANCH_GH"
  ci_polls=5 ci_pause=0
else
  [ -z "$public" ] || fail "--public is for test mode only"
  [ -z "${TAIPO_PYTHON:-}${PUBLIC_TEST_BRANCH_HOOK:-}${PUBLIC_TEST_BRANCH_GH:-}${PUBLIC_SCAN_AGENT:-}" ] \
    || fail "TAIPO_PYTHON, PUBLIC_TEST_BRANCH_HOOK, PUBLIC_TEST_BRANCH_GH and PUBLIC_SCAN_AGENT are for test mode only"
  public="$PUBLIC_URL" ci_polls=360 ci_pause=30  # 3 hours
fi
python="${TAIPO_PYTHON:-python3}" gh="${PUBLIC_TEST_BRANCH_GH:-gh}" slug="github.com/$PUBLIC_SLUG"
# No inherited GIT_* variable, no global or system config, no hook: none of them can redirect the push or add a ref.
# The settings below reach every git call, also those of public-sync.sh, and win over the config of the private repo.
# Every git call here names its repo with -C: without it, git would read the config of the caller's directory.
for v in $(compgen -e | grep '^GIT_' || true); do unset "$v"; done
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_NO_REPLACE_OBJECTS=1 GIT_TERMINAL_PROMPT=0
export GIT_CONFIG_COUNT=4
export GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0=/dev/null
export GIT_CONFIG_KEY_1=core.fsmonitor GIT_CONFIG_VALUE_1=false
export GIT_CONFIG_KEY_2=credential.helper GIT_CONFIG_VALUE_2=
export GIT_CONFIG_KEY_3=credential.https://github.com.helper GIT_CONFIG_VALUE_3='!gh auth git-credential'

# Git diagnostics can quote file names or content (Behavior 16), so git's stderr never reaches the output.
work="$(mktemp -d "${TMPDIR:-/tmp}/public-test-branch.XXXXXX")"
trap 'rm -rf "$work"' EXIT
pub=""
pgit() { git -C "$repo" "$@" 2>/dev/null; }
qgit() { git -C "$pub" "$@" 2>/dev/null; }
remote_head() { # <pgit|qgit> <branch>: its commit on origin. ls-remote matches the end of a name: take the exact one
  "$1" ls-remote --refs origin "refs/heads/$2" | awk -v ref="refs/heads/$2" '$2 == ref { print $1 }'
}
unmoved() { # <pgit|qgit> <branch> <commit> <its name>
  local now  # assigned first, here and below: a failure of $(...) inside a test would only make the test look at its output
  now="$(remote_head "$1" "$2")" && [ "$now" = "$3" ] || fail "$4 moved during the check, or cannot be read; run again"
}
rules() { "$python" -I "$work/scripts/public_rules.py" "$@" 2>/dev/null; }
hook() { [ -z "${PUBLIC_TEST_BRANCH_HOOK:-}" ] || STAGE="$1" PUB="$pub" sh -c "$PUBLIC_TEST_BRANCH_HOOK"; }
# git itself resolves the fetch and push addresses; both must be exactly the public repo.
address_ok() {
  local fetch push
  fetch="$(qgit remote get-url --all origin)" && push="$(qgit remote get-url --push --all origin)" && [ "$fetch" = "$public" ] && [ "$push" = "$public" ]
}
active_runs() { # fails unless the answer is a complete list: RUN_LIMIT rows can be a cut one
  "$gh" run list -R "$slug" --branch "$TEST_BRANCH" --limit "$RUN_LIMIT" --json databaseId,status 2>/dev/null \
    | "$python" -I -c 'import json, sys
runs = json.load(sys.stdin)
if type(runs) is not list or len(runs) >= int(sys.argv[1]): sys.exit(1)
if not all(type(r) is dict and type(r.get("databaseId")) is int and type(r.get("status")) is str for r in runs): sys.exit(1)
print(*[r["databaseId"] for r in runs if r["status"] != "completed"])' "$RUN_LIMIT" 2>/dev/null
}
delete_branch() { # <the public commit that the branch must hold>; returns only when the branch is gone
  local want="$1" now runs
  keep() { echo "public-test-branch: $1; $TEST_BRANCH is NOT deleted. Run again: $SELF --delete $want" >&2; exit 1; }
  now="$(remote_head qgit "$TEST_BRANCH")" || keep "cannot read $TEST_BRANCH of the public repo"
  [ -n "$now" ] || { echo "$TEST_BRANCH does not exist: nothing to delete"; return 0; }
  if [ "$now" != "$want" ]; then
    echo "public-test-branch: WARNING: $TEST_BRANCH holds $now, not $want. Somebody pushed it later, so it is NOT deleted" >&2
    exit 1
  fi
  runs="$(active_runs)" || keep "cannot read the CI runs of $TEST_BRANCH"
  [ -z "$runs" ] || keep "CI still runs on it (run $runs)"
  hook delete
  address_ok || keep "the push address is not the public repo"
  qgit push -q --no-follow-tags --force-with-lease="refs/heads/$TEST_BRANCH:$want" origin ":refs/heads/$TEST_BRANCH" \
    || keep "the deletion was rejected (no permission, or the branch moved)"
  now="$(remote_head qgit "$TEST_BRANCH")" && [ -z "$now" ] || keep "the branch is still there after the deletion"
  echo "deleted: $TEST_BRANCH of the public repo (was $want). Its commit and CI runs can stay visible"
}

if [ -n "$delete" ]; then
  pub="$work/delete.git"
  git init -q --bare "$pub" 2>/dev/null && qgit remote add origin "$public" || fail "cannot prepare the deletion"
  delete_branch "$delete"
  exit 0
fi
repo="$(git -C "$repo" rev-parse --show-toplevel 2>/dev/null)" || fail "cannot find the private repo"

# 1. Private main, the approvals and the source commit, read once; everything below uses these ids.
origin_url="$(pgit config --get remote.origin.url)" || fail "the private repo has no origin"
url="$(pgit ls-remote --get-url origin)" && [ "$url" = "$origin_url" ] || fail "a git setting rewrites the address of origin"
if [ "${PUBLIC_SYNC_TEST_MODE:-}" != 1 ]; then
  known=0; for u in "${PRIVATE_URLS[@]}"; do [ "$origin_url" = "$u" ] && known=1; done
  [ "$known" -eq 1 ] || fail "origin is not the private repo"
fi
pgit fetch -q --no-tags origin "+refs/heads/main:$MAIN_REF" || fail "cannot fetch private main"
main_sha="$(pgit rev-parse --verify "$MAIN_REF^{commit}")" || fail "private main not found"
pgit cat-file -e "$main_sha:$SELF" || fail "$SELF is not on private main yet; merge it first"
pgit cat-file blob "$main_sha:$SELF" | cmp -s - "${BASH_SOURCE[0]}" \
  || fail "this copy of $SELF is not the one on private main; run the copy of an up-to-date checkout"
source_sha="$(pgit rev-parse --verify "$source_rev^{commit}")" || fail "the source commit was not found"
[ "$branch" != main ] || pgit merge-base --is-ancestor "$source_sha" "$main_sha" || fail "the source is not on private main ($main_sha)"
approvals_sha=""
if pgit fetch -q --no-tags origin "+refs/heads/$APPROVALS:$APPROVALS_REF"; then
  approvals_sha="$(pgit rev-parse --verify "$APPROVALS_REF^{commit}")" || fail "$APPROVALS not found"
fi
echo "source: $source_sha (private main $main_sha)"
hook resolved

# 2. The scripts of private main, and what would refuse a push: no approval, or a source that only this computer has.
mkdir -p "$work/scripts" "$work/sync"
for f in "${SYNC_FILES[@]}"; do
  pgit cat-file blob "$main_sha:$f" > "$work/$f" || fail "$f is not on private main"
done
on_origin() { # no commit is left when the branches of origin are taken away
  local heads left
  heads="$(pgit ls-remote --heads origin | cut -f1)" \
    && left="$(pgit rev-list -1 --ignore-missing "$source_sha" --not $heads)" && [ -z "$left" ]
}
refusal=""
if [ -z "$approvals_sha" ]; then refusal="cannot read the branch $APPROVALS of the private repo"
elif ! rules approval --repo "$repo" --ref "$approvals_sha" --source "$source_sha" $for_main; then
  refusal="no valid approval record for $source_sha"
elif ! on_origin; then refusal="$source_sha is on no branch of origin; push it there first"; fi
[ -z "$refusal" ] || [ "$dry_run$check" != 00 ] || fail "$refusal"
if [ "$branch" = main ] && [ "$dry_run$check" = 00 ]; then  # before the checks: a run that fails has used its approval too
  run_mark="$("$python" -I -c 'import secrets; print(secrets.token_hex(16))')" || fail "cannot make an ID for this run"
  "$python" -I "$work/scripts/public_scan.py" claim --repo "$repo" --source "$source_sha" --run "$run_mark" 2>/dev/null \
    && approvals_sha="$(pgit rev-parse --verify "$APPROVALS_REF^{commit}")" || fail "cannot mark the approval as used, or cannot read the mark back"
  for_main="--for-main $run_mark"
  used_up=". The approval is used up: the next run needs a new one"
fi

# 3. Build the public tree and check it with the lists of the source. public-sync.sh --dry-run leaves its directory,
# with the objects and the ids that the gate scanned, inside $work, which is deleted at exit. Dropped from its output:
# the path of that directory, the commit for public main, a missing leak check record (step 5 looks), and the names of the changed files (printed after step 4).
[ -z "$release" ] || release="--release --main-ref $main_sha"  # the head that was read above, also when the ref moves
TMPDIR="$work/sync" bash "$work/scripts/public-sync.sh" --dry-run $release --public "$public" --repo "$repo" --source "$source_sha" \
  | sed -e '/^tree: /d' -e '/^dry run: would push /d' -e '/^scan-record: /,$d' -e $'/^[A-Z]\t/d' \
  || fail "the public content check failed (if public commits are not ported: rebase the source on private main)"
set -- "$work"/sync/public-sync.*
[ $# -eq 1 ] && [ -d "$1/public.git" ] && [ -s "$1/verified" ] || fail "the check left no verified objects"
pub="$1/public.git" tree="$(sed -n 's/^tree //p' "$1/verified")"

# 4. The commit to push: always a new one on public main that names the source and nobody else. The same check as in
# the audit then reads it with the lists of private main, so a branch cannot weaken a list or release a file itself.
public_main="$(qgit rev-parse --verify refs/heads/main)" || fail "cannot read public main"
commit_ok() { # one parent, the tree, and what the audit accepts as a sync commit of the source (PB6)
  local ids synced
  ids="$(qgit rev-parse "$commit^@" "$commit^{tree}")" && [ "$ids" = "$public_main"$'\n'"$tree" ] \
    && synced="$(rules reconcile --repo "$pub" --source "$source_sha" --head "$commit")" && [ "$synced" = "$source_sha" ]
}
gate_ok() { # the leak gate on the raw commit, with its whole message. It writes the full ids that it hashed
  local lists f ids
  for lists in "$main_sha" "$source_sha"; do  # the lists of private main decide; those of an older source can only refuse more
    for f in .public-exclude private/asr-eval/sentences.tsv private/leak-patterns.txt private/leak-phrases.txt; do
      pgit cat-file blob "$lists:$f" > "$work/${f##*/}" || return 1
    done
    rm -f "$work/gated"
    "$python" -I "$work/scripts/public_leak_gate.py" --git-dir "$pub" --commit "$commit" --exclude "$work/.public-exclude" --corpus "$work/sentences.tsv" \
      --patterns "$work/leak-patterns.txt" --phrases "$work/leak-phrases.txt" --verified "$work/gated" 2>/dev/null \
      && ids="$(cat "$work/gated")" && [ "$ids" = "tree $tree"$'\n'"commit $commit" ] || return 1
  done
}
if [ "$branch" = main ]; then  # the commit that public-sync.sh made and scanned
  old_tree="$(qgit rev-parse "$public_main^{tree}")" || fail "cannot read the tree of public main"
  if [ "$tree" = "$old_tree" ]; then echo "already in sync: nothing to push"; exit 0; fi
  commit="$(sed -n 's/^commit //p' "$1/verified")"
  commit_ok || fail "the checked commit is not a sync commit of the source on public main"
  for_main="$for_main --public-parent $public_main --public-tree $tree"  # what the owner saw
  [ -n "$refusal" ] || rules approval --repo "$repo" --ref "$approvals_sha" --source "$source_sha" $for_main \
    || refusal="the approval is not for this public main and tree"
  [ "$dry_run$check" != 00 ] || [ -z "$refusal" ] || fail "$refusal"
else
commit="$(printf 'Sync from private main\n\nSynced-From: %s\n' "$source_sha" \
  | GIT_AUTHOR_NAME="$NOREPLY_NAME" GIT_AUTHOR_EMAIL="$NOREPLY_EMAIL" \
    GIT_COMMITTER_NAME="$NOREPLY_NAME" GIT_COMMITTER_EMAIL="$NOREPLY_EMAIL" \
    qgit commit-tree --no-gpg-sign "$tree" -p "$public_main" -F -)" || fail "cannot write the test commit"
rules test-commit --repo "$pub" --commit "$commit" --source "$source_sha" --main "$main_sha" --head "$public_main" \
  || fail "the check with the lists of private main failed (a new or newly public path must be in its .public-exclude first)"
fi
qgit diff-tree -r --no-renames --name-status "$public_main" "$commit" || fail "cannot list the changed files"
echo "commit for $branch: $commit tree $tree (public main $public_main)"
if [ "$dry_run" -eq 1 ]; then
  if [ -z "$approvals_sha" ] || ! rules scan-record --repo "$pub" --ref "$approvals_sha" --tree "$tree" --source "$source_sha" --main "$main_sha"; then
    echo "a push would start the leak check of this tree first, or stop at its findings (to make it now: --check)"
  fi
  echo "dry run: nothing pushed${refusal:+; a push would be refused: $refusal}"; exit 0
fi

# 5. The leak check of this tree (Behavior 21): its record on public-approvals, or the check itself. The check adds a
# record to that branch, so the branch is read again, and the approval must still be there.
"$python" -I "$work/scripts/public_scan.py" ensure --repo "$repo" --store "$pub" --tree "$tree" --base "$public_main" \
  --source "$source_sha" --main "$main_sha" 2>/dev/null || fail "the leak check did not pass"
hook scanned
pgit fetch -q --no-tags origin "+refs/heads/$APPROVALS:$APPROVALS_REF" \
  && approvals_sha="$(pgit rev-parse --verify "$APPROVALS_REF^{commit}")" || fail "cannot read the branch $APPROVALS"
rules scan-record --repo "$pub" --ref "$approvals_sha" --tree "$tree" --source "$source_sha" --main "$main_sha" || fail "no valid leak check record for tree $tree"
[ "$check" -eq 0 ] || { echo "leak check only: nothing pushed${refusal:+; a push would be refused: $refusal}"; exit 0; }
rules approval --repo "$repo" --ref "$approvals_sha" --source "$source_sha" $for_main || fail "no valid approval record for $source_sha"

# 6. Push the checked id to one branch only. `origin` of the clone is the public repo. The lease is the value read
# here, so a concurrent move rejects the push. Everything that the checks above read must still be there.
old="$(remote_head qgit "$branch")" || fail "cannot read $branch of the public repo"
hook push
[ "$branch" != main ] || { commit_ok && gate_ok; } || fail "the commit to push does not pass the last check"
unmoved pgit main "$main_sha" "private main"
unmoved pgit "$APPROVALS" "$approvals_sha" "$APPROVALS"
unmoved qgit main "$public_main" "public main"
address_ok || fail "the push address is not the public repo"
if [ "$branch" = main ]; then  # no force and no lease: only a fast-forward of the head that was checked can pass
  qgit push -q --no-follow-tags origin "$commit:refs/heads/main" || { now="$(remote_head qgit main)" && [ "$now" = "$commit" ]; } \
    || { echo "public-test-branch: push rejected, or its answer was lost: look at public main first$used_up" >&2; exit 1; }
else
qgit push -q --no-follow-tags --force-with-lease="refs/heads/$TEST_BRANCH:$old" origin "$commit:refs/heads/$TEST_BRANCH" \
  || fail "push rejected (no permission, or $TEST_BRANCH moved)"
fi
hook pushed

# 7. Read the branch back into an empty repo: the commit and the tree must be the checked ones.
back="$work/back.git"
bgit() { git -C "$back" "$@" 2>/dev/null; }
if ! { git init -q --bare "$back" 2>/dev/null && bgit fetch -q --no-tags --depth 1 "$public" "refs/heads/$branch" \
       && ids="$(bgit rev-parse FETCH_HEAD "FETCH_HEAD^{tree}")" && [ "$ids" = "$commit"$'\n'"$tree" ]; }; then
  echo "public-test-branch: pushed, but $branch does not hold the checked commit $commit; CI not started, branch not deleted" >&2; exit 1
fi
echo "pushed: $branch ${old:-(new)} -> $commit"
[ "$branch" != main ] || exit 0
echo "to delete the branch by hand: $SELF --delete $commit"

# 8. Start CI, wait for its end, print the result and delete the branch. GitHub takes a branch name, not a commit, so the run must be checked: its head is the checked commit.
if [ "$run_ci" -eq 1 ]; then
  ci_fail() { echo "public-test-branch: pushed, but $*. $TEST_BRANCH is NOT deleted. When no CI needs it: $SELF --delete $commit" >&2; exit 1; }
  url="$("$gh" workflow run ci.yml -R "$slug" --ref "$TEST_BRANCH")" || ci_fail "ci.yml did not start"
  run_id="$(printf '%s\n' "$url" | sed -n "s|.*/$PUBLIC_SLUG/actions/runs/\([0-9][0-9]*\).*|\1|p" | head -1)"
  [ -n "$run_id" ] || ci_fail "gh did not name the CI run; find it with: gh run list -R $PUBLIC_SLUG --branch $TEST_BRANCH"
  head_sha=""
  for _ in 1 2 3 4 5; do  # a new run can take a moment to become readable
    head_sha="$("$gh" run view "$run_id" -R "$slug" --json headSha -q .headSha 2>/dev/null)" && [ -n "$head_sha" ] && break
    head_sha=""; sleep 1
  done
  [ "$head_sha" = "$commit" ] \
    || ci_fail "CI run $run_id is for ${head_sha:-an unknown commit}, not $commit; cancel it: gh run cancel $run_id -R $PUBLIC_SLUG"
  echo "started ci.yml for $commit: gh run watch $run_id -R $PUBLIC_SLUG"
  result=""
  for ((i = 0; i < ci_polls; i++)); do
    state="$("$gh" run view "$run_id" -R "$slug" --json status,conclusion -q '.status + " " + .conclusion' 2>/dev/null)" || state=""
    case "$state" in "completed "*) result="${state#completed }"; break ;; esac
    sleep "$ci_pause"
  done
  [ -n "$result" ] || ci_fail "the end of CI run $run_id was not seen"
  echo "CI result: $result https://$slug/actions/runs/$run_id"
  delete_branch "$commit"
  [ "$result" = success ] || { echo "public-test-branch: CI did not pass: $result" >&2; exit 1; }
fi
exit 0
}
