#!/usr/bin/env bash
# Pushes the public content of one commit to the test branch ci/ios-test of the public repo, to run ci.yml before the
# merge. What is pushed stays public for good, also after the branch is deleted. Spec 019 Behavior 18 has the rules.
#
#   scripts/public-test-branch.sh --source REV [--dry-run] [--run] [--repo DIR] [--branch ci/ios-test]
#   scripts/public-test-branch.sh --delete COMMIT      delete the test branch, if it still holds this public commit
#
#   --dry-run   check only; also says when a push would be refused
#   --run       after the push: start ci.yml, wait for its end, print the result and delete the branch. The exit code
#               is 0 only when CI passed and the branch is gone.
#
# Test mode (PUBLIC_SYNC_TEST_MODE=1) needs --public LOCAL_DIRECTORY and accepts TAIPO_PYTHON and
# PUBLIC_TEST_BRANCH_HOOK, a command that tests use to simulate a race or tampering. It runs with STAGE=resolved (the
# refs are read), push (just before the push), pushed and delete (just before the deletion); PUB is the repo that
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
            scripts/public_list.py)
RUN_LIMIT=1000

fail() { echo "public-test-branch: $*; nothing pushed" >&2; exit 1; }

source_rev="" delete="" dry_run=0 run_ci=0 repo="." branch="$TEST_BRANCH" public=""
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) dry_run=1; shift; continue ;;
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

[ "$branch" = "$TEST_BRANCH" ] || fail "the only target is the branch $TEST_BRANCH"
if [ -n "$delete" ]; then
  [ -z "$source_rev" ] && [ "$dry_run$run_ci" = 00 ] || fail "--delete stands alone"
else
  [ -n "$source_rev" ] || fail "--source is required"
fi
[ "$source_rev" != worktree ] || fail "--source must be a commit"
if [ "${PUBLIC_SYNC_TEST_MODE:-}" = 1 ]; then
  case "$public" in *://*|*@*:*) fail "test mode pushes only to a local directory" ;; esac
  [ -d "$public" ] || fail "test mode pushes only to a local directory"
  [ "$run_ci$delete" = 0 ] || [ -n "${PUBLIC_TEST_BRANCH_GH:-}" ] || fail "--run and --delete in test mode need PUBLIC_TEST_BRANCH_GH"
  ci_polls=5 ci_pause=0
else
  [ -z "$public" ] || fail "--public is for test mode only"
  [ -z "${TAIPO_PYTHON:-}${PUBLIC_TEST_BRANCH_HOOK:-}${PUBLIC_TEST_BRANCH_GH:-}" ] \
    || fail "TAIPO_PYTHON, PUBLIC_TEST_BRANCH_HOOK and PUBLIC_TEST_BRANCH_GH are for test mode only"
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
  [ "$(remote_head "$1" "$2")" = "$3" ] || fail "$4 moved during the check, or cannot be read; run again"
}
rules() { "$python" -I "$work/scripts/public_rules.py" "$@" 2>/dev/null; }
hook() { [ -z "${PUBLIC_TEST_BRANCH_HOOK:-}" ] || STAGE="$1" PUB="$pub" sh -c "$PUBLIC_TEST_BRANCH_HOOK"; }
# git itself resolves the fetch and push addresses; both must be exactly the public repo.
address_ok() { [ "$(qgit remote get-url --all origin)" = "$public" ] && [ "$(qgit remote get-url --push --all origin)" = "$public" ]; }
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
[ "$(pgit ls-remote --get-url origin)" = "$origin_url" ] || fail "a git setting rewrites the address of origin"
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
elif ! rules approval --repo "$repo" --ref "$approvals_sha" --source "$source_sha"; then
  refusal="no valid approval record for $source_sha"
elif ! on_origin; then refusal="$source_sha is on no branch of origin; push it there first"; fi
[ -z "$refusal" ] || [ "$dry_run" -eq 1 ] || fail "$refusal"

# 3. Build the public tree and check it with the lists of the source. public-sync.sh --dry-run leaves its directory,
# with the objects and the ids that the gate scanned, inside $work, which is deleted at exit. Dropped from its output:
# the path of that directory, the commit for public main, and the names of the changed files (printed after step 4).
TMPDIR="$work/sync" bash "$work/scripts/public-sync.sh" --dry-run --public "$public" --repo "$repo" --source "$source_sha" \
  | sed -e '/^tree: /d' -e '/^dry run: would push /d' -e $'/^[A-Z]\t/d' \
  || fail "the public content check failed (if public commits are not ported: rebase the source on private main)"
set -- "$work"/sync/public-sync.*
[ $# -eq 1 ] && [ -d "$1/public.git" ] && [ -s "$1/verified" ] || fail "the check left no verified objects"
pub="$1/public.git" tree="$(sed -n 's/^tree //p' "$1/verified")"

# 4. The commit to push: always a new one on public main that names the source and nobody else. The same check as in
# the audit then reads it with the lists of private main, so a branch cannot weaken a list or release a file itself.
public_main="$(qgit rev-parse --verify refs/heads/main)" || fail "cannot read public main"
commit="$(printf 'Sync from private main\n\nSynced-From: %s\n' "$source_sha" \
  | GIT_AUTHOR_NAME="$NOREPLY_NAME" GIT_AUTHOR_EMAIL="$NOREPLY_EMAIL" \
    GIT_COMMITTER_NAME="$NOREPLY_NAME" GIT_COMMITTER_EMAIL="$NOREPLY_EMAIL" \
    qgit commit-tree --no-gpg-sign "$tree" -p "$public_main" -F -)" || fail "cannot write the test commit"
rules test-commit --repo "$pub" --commit "$commit" --source "$source_sha" --main "$main_sha" --head "$public_main" \
  || fail "the check with the lists of private main failed (a new or newly public path must be in its .public-exclude first)"
qgit diff-tree -r --no-renames --name-status "$public_main" "$commit" || fail "cannot list the changed files"
echo "test commit: $commit tree $tree (public main $public_main)"
[ "$dry_run" -eq 0 ] || { echo "dry run: nothing pushed${refusal:+; a push would be refused: $refusal}"; exit 0; }

# 5. Push the checked id to the test branch only. `origin` of the clone is the public repo. The lease is the value read
# here, so a concurrent move rejects the push. Everything that the checks above read must still be there.
old="$(remote_head qgit "$TEST_BRANCH")" || fail "cannot read $TEST_BRANCH of the public repo"
hook push
unmoved pgit main "$main_sha" "private main"
unmoved pgit "$APPROVALS" "$approvals_sha" "$APPROVALS"
unmoved qgit main "$public_main" "public main"
address_ok || fail "the push address is not the public repo"
qgit push -q --no-follow-tags --force-with-lease="refs/heads/$TEST_BRANCH:$old" origin "$commit:refs/heads/$TEST_BRANCH" \
  || fail "push rejected (no permission, or $TEST_BRANCH moved)"
hook pushed

# 6. Read the branch back into an empty repo: the commit and the tree must be the checked ones.
back="$work/back.git"
bgit() { git -C "$back" "$@" 2>/dev/null; }
if ! { git init -q --bare "$back" 2>/dev/null && bgit fetch -q --no-tags --depth 1 "$public" "refs/heads/$TEST_BRANCH" \
       && [ "$(bgit rev-parse FETCH_HEAD "FETCH_HEAD^{tree}")" = "$(printf '%s\n%s' "$commit" "$tree")" ]; }; then
  echo "public-test-branch: pushed, but $TEST_BRANCH does not hold the checked commit $commit; CI not started, branch not deleted" >&2; exit 1
fi
echo "pushed: $TEST_BRANCH ${old:-(new)} -> $commit"
echo "to delete the branch by hand: $SELF --delete $commit"

# 7. Start CI, wait for its end, print the result and delete the branch. GitHub takes a branch name, not a commit, so the run must be checked: its head is the checked commit.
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
