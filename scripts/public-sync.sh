#!/usr/bin/env bash
# Spec 019: sync private main to the public repo as one fast-forward squash commit.
#
#   scripts/public-sync.sh [--dry-run] [--public PATH_OR_URL] [--source REV|worktree] [--repo DIR] [--branch main]
#
# The public tree = the files that .public-exclude names as public. The list must classify every path of the private
# tree; there is no mode that skips this check. Only scripts/public_list.py reads the list (Behavior 19).
# The leak gate (scripts/public_leak_gate.py) must pass on the exact Git tree and commit that would be pushed,
# or nothing is pushed. --dry-run builds the tree and the commit, runs the gate, lists the changed files and
# keeps the temporary directory; it pushes nothing and changes no repo. Without --public a dry run only builds
# and gates the tree. --source worktree uses the working tree (tracked and untracked, not ignored) instead of
# a commit.
#
# A real sync (no --dry-run) pushes only to a PUBLIC_URLS entry and branch main, only a source commit on
# private main (--main-ref, default refs/remotes/origin/main), and refuses every test override below.
# Test mode (PUBLIC_SYNC_TEST_MODE=1) allows the overrides and accepts only a local directory as --public:
#   --exclude-file, --corpus, --patterns, --phrases replace the files read from the private tree;
#   --main-ref names the private main ref;
#   PUBLIC_SYNC_BEFORE_PUSH: a command run just before the push (tests use it to simulate a race or tampering;
#   PUBLIC_SYNC_WORK is the temporary directory);
#   TAIPO_PYTHON: the gate's interpreter (default python3; it always runs with -I).
# Dry runs accept the overrides too (G19 scans the public copy of this repo with made-up inputs).
set -euo pipefail

NOREPLY_NAME="Eric Chang"
NOREPLY_EMAIL="10594519+unknowntpo@users.noreply.github.com"
PUBLIC_SLUG="unknowntpo/taipo"
PUBLIC_URLS=("git@github.com:unknowntpo/taipo.git" "https://github.com/unknowntpo/taipo.git")

dry_run=0 public="" source_rev="HEAD" repo="." branch="main" main_ref=""
exclude_file="" corpus="" patterns="" phrases=""
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) dry_run=1; shift ;;
    --public) public="$2"; shift 2 ;;
    --source) source_rev="$2"; shift 2 ;;
    --repo) repo="$2"; shift 2 ;;
    --branch) branch="$2"; shift 2 ;;
    --main-ref) main_ref="$2"; shift 2 ;;
    --exclude-file) exclude_file="$2"; shift 2 ;;
    --corpus) corpus="$2"; shift 2 ;;
    --patterns) patterns="$2"; shift 2 ;;
    --phrases) phrases="$2"; shift 2 ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
done

fail() { echo "public-sync: $*; fail closed" >&2; exit 1; }
summary() { if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then echo "$*" >> "$GITHUB_STEP_SUMMARY"; fi; }

# 0. Push guard (Behavior 15): a real sync takes no override and goes only to the public main.
test_mode=0; [ "${PUBLIC_SYNC_TEST_MODE:-}" = 1 ] && test_mode=1
if [ "$dry_run" -eq 0 ]; then
  if [ "$test_mode" -eq 0 ]; then
    [ -z "$exclude_file$corpus$patterns$phrases$main_ref" ] || fail "test overrides are not allowed in a real sync"
    [ -z "${PUBLIC_SYNC_BEFORE_PUSH:-}" ] || fail "PUBLIC_SYNC_BEFORE_PUSH is not allowed in a real sync"
    [ -z "${TAIPO_PYTHON:-}" ] || fail "TAIPO_PYTHON is not allowed in a real sync (the gate runs with python3)"
    known=0; for u in "${PUBLIC_URLS[@]}"; do [ "$public" = "$u" ] && known=1; done
    [ "$known" -eq 1 ] || fail "--public is not the public repo"
    [ "$branch" = main ] || fail "a real sync pushes only to main"
  else
    case "$public" in *://*|*@*:*) fail "test mode pushes only to a local directory" ;; esac
    [ -d "$public" ] || fail "test mode pushes only to a local directory"
  fi
  [ "$source_rev" != worktree ] || fail "--source worktree is for dry runs only"
fi
main_ref="${main_ref:-refs/remotes/origin/main}"

scripts="$(cd "$(dirname "$0")" && pwd)"
gate_py="$scripts/public_leak_gate.py"
python="${TAIPO_PYTHON:-python3}"
work="$(mktemp -d "${TMPDIR:-/tmp}/public-sync.XXXXXX")"
# Behavior 16: git diagnostics can quote file names, attribute lines or content, so they never reach the log.
# Every git call sends stderr to $work/diag; a failure prints only the step name and the exit code.
diag="$work/diag"
: > "$diag"
on_exit() {
  local n=0
  [ -s "$diag" ] && n="$(wc -l < "$diag" | tr -d ' ')"
  [ "$n" -eq 0 ] || echo "public-sync: git wrote $n diagnostic line(s); hidden" >&2
  [ "$dry_run" -eq 1 ] || rm -rf "$work"
}
trap on_exit EXIT
step() { # <step name> <command...>: stdout passes through; stderr goes to $diag.
  local name="$1" rc=0; shift
  "$@" 2>>"$diag" || rc=$?
  [ "$rc" -eq 0 ] || fail "$name failed (exit $rc; git diagnostics hidden)"
}
repo="$(step "find the private repo" git -C "$repo" rev-parse --show-toplevel)"
pgit() { git -C "$repo" "$@"; }

# 1. The private tree.
if [ "$source_rev" = worktree ]; then
  index="$work/index"
  git_index="$(step "find the private index" pgit rev-parse --path-format=absolute --git-path index)"
  if [ -f "$git_index" ]; then cp "$git_index" "$index"; fi
  GIT_INDEX_FILE="$index" step "stage the working tree" pgit add -A
  tree="$(GIT_INDEX_FILE="$index" step "write the working tree" pgit write-tree)"
  private_sha="$(step "read HEAD" pgit rev-parse --verify HEAD)"
else
  private_sha="$(step "resolve the source commit" pgit rev-parse --verify "$source_rev^{commit}")"
  tree="$(step "read the source tree" pgit rev-parse "$private_sha^{tree}")"
fi
echo "private: $private_sha"
if [ "$dry_run" -eq 0 ]; then
  main_sha="$(pgit rev-parse --verify -q "$main_ref^{commit}" 2>>"$diag")" || fail "private main ($main_ref) not found"
  pgit merge-base --is-ancestor "$private_sha" "$main_sha" 2>>"$diag" || fail "the source commit is not on private main"
fi

# 2. Inputs read from the private tree. The gate stops when one is empty or only comments; PB1 below stops when one is
# not a regular file.
from_tree() { # <path-in-tree> <override> <dest>
  if [ -n "$2" ]; then cp "$2" "$3" 2>/dev/null || fail "$1 override not found"
  else step "read $1" pgit cat-file blob "$tree:$1" > "$3"; fi
}
from_tree .public-exclude "$exclude_file" "$work/exclude"
from_tree private/asr-eval/sentences.tsv "$corpus" "$work/corpus.tsv"
from_tree private/leak-patterns.txt "$patterns" "$work/patterns.txt"
from_tree private/leak-phrases.txt "$phrases" "$work/phrases.txt"
rules() { "$python" -I "$scripts/public_rules.py" "$@"; }

# 2b. Every path of the private tree is private or public, never neither or both (Behavior 19: PB1, PB2, PB3).
# Only the rule results reach the log (Behavior 16).
rules check --repo "$repo" --tree "$tree" --rules "$work/exclude" --redact 2>>"$diag" \
  || fail "public boundary (paths: python3 -I scripts/public_rules.py check)"

# 3. The object store: a bare clone of the public repo (or an empty one without --public) that borrows the
# private objects through alternates. The given repos are never changed.
pub="$work/public.git"
if [ -n "$public" ]; then
  git clone -q --bare --single-branch --branch "$branch" "$public" "$pub" 2>>"$diag" || fail "cannot clone $branch of the public repo"
else
  step "create the scratch repo" git init -q --bare "$pub"
fi
qgit() { git -C "$pub" "$@"; }
step "find the private objects" pgit rev-parse --path-format=absolute --git-path objects > "$pub/objects/info/alternates"

# The public tree: the raw entries of the private tree that the list names as public, written with update-index only.
# No checkout, archive or add runs, so no filter, eol or working-tree-encoding attribute touches a blob: the public
# blobs are the private blobs. The gate below checks every path of the result against the list again.
step "list the public files" rules public-files --repo "$pub" --tree "$tree" --rules "$work/exclude" > "$work/kept"
GIT_INDEX_FILE="$work/public-index" step "write the public index" qgit update-index -z --index-info < "$work/kept"
new_tree="$(GIT_INDEX_FILE="$work/public-index" step "write the public tree" qgit write-tree)"
[ "$dry_run" -eq 1 ] && echo "tree: $work/tree"

# The gate scans the raw objects of the tree (and commit) to push, straight from the object store. It writes
# per-rule counts and redacted findings (never a path or content) to $gate_summary, which goes to the job
# summary on every path, and the ids it hashed itself to $verified.
gate_summary="$work/gate.md"
verified="$work/verified"
run_gate() { # --git-tree TREE | --commit COMMIT
  rm -f "$verified"
  local extra=()
  [ "$dry_run" -eq 1 ] && [ ! -e "$work/tree" ] && extra=(--extract "$work/tree")
  "$python" -I "$gate_py" --git-dir "$pub" "$@" --exclude "$work/exclude" --corpus "$work/corpus.tsv" \
    --patterns "$work/patterns.txt" --phrases "$work/phrases.txt" --summary "$gate_summary" --verified "$verified" \
    ${extra[@]+"${extra[@]}"}; }
gate_failed() {
  summary "Private \`$private_sha\` — leak gate failed; nothing pushed."; summary "$(cat "$gate_summary" 2>/dev/null)"
  fail "leak gate"
}
scanned() { sed -n "s/^$1 //p" "$verified" 2>/dev/null; }
[ -n "$public" ] || {
  [ "$dry_run" -eq 1 ] || fail "--public is required without --dry-run"
  run_gate --git-tree "$new_tree" || gate_failed
  [ "$(scanned tree)" = "$new_tree" ] || fail "the scanned tree does not match the public tree"
  echo "gate: ok"
  summary "Dry run: private \`$private_sha\` — public tree built and gated (no public repo given)."; summary "$(cat "$gate_summary")"
  exit 0
}

public_head="$(step "read the public head" qgit rev-parse --verify "refs/heads/$branch")"
echo "public: $public_head"

# 5. Every public commit since the last sync is a sync commit or was ported into private main. What counts as a sync
# commit is decided in scripts/public_rules.py (PublicHistory), also for the audit. `base` = the private commit of the
# last sync. Who may push such a commit at all is the job of the public branch protection (Spec 019, Behavior 9).
rc=0; base="$(rules reconcile --repo "$pub" --source "$private_sha" --head "$public_head" 2>>"$diag")" || rc=$?
[ "$rc" -ne 3 ] || fail "public commits not ported into private main (git am them with Ported-From: $PUBLIC_SLUG@<full sha>): $base"
[ "$rc" -eq 0 ] || fail "read the public history failed (exit $rc)"

# 6. Already in sync: gate the public tree as it is.
# Assigned first: a failure of $(...) inside a test would only make the test false.
public_tree="$(step "read the public tree" qgit rev-parse "$public_head^{tree}")"
if [ "$new_tree" = "$public_tree" ]; then
  run_gate --git-tree "$new_tree" || gate_failed
  [ "$(scanned tree)" = "$new_tree" ] || fail "the scanned tree does not match the public tree"
  echo "gate: ok"
  echo "already in sync"
  [ "$dry_run" -eq 1 ] && summary "Dry run:"
  summary "Private \`$private_sha\` — public \`$public_head\` already in sync."; summary "$(cat "$gate_summary")"
  exit 0
fi

# 6b. No new public file is the exact content of a private file, also one of an old private commit (PB4).
# The paths never reach the log; a local dry run keeps them in $work/copies.
step "compare with the private files" rules copies --repo "$pub" --source "$private_sha" --tree "$new_tree" \
  --head "$public_head" --rules "$work/exclude" > "$work/copies"
ncopies="$(wc -l < "$work/copies" | tr -d ' ')"
[ "$ncopies" -eq 0 ] || fail "$ncopies new public file(s) have the exact content of a private file (paths: copies in the directory above tree: of a local dry run; to publish one on purpose: .public-exclude)"

# 7. The commit message (Behavior 7): a fixed title and the Synced-From trailer; private commit titles never
# reach it. External contributors keep credit as Co-authored-by, only with a GitHub noreply email.
coauthors="" omitted=0
log_range="$private_sha"; [ -n "$base" ] && log_range="$base..$private_sha"
# Assigned first: a git failure inside <(...) would be lost.
ported_authors="$(step "list the ported authors" pgit log --format='%an%x09%ae%x09%(trailers:key=Ported-From,valueonly,separator=%x2C)' "$log_range")"
while IFS=$'\t' read -r name email ported; do
  [ -n "$ported" ] || continue
  [ "$email" = "$NOREPLY_EMAIL" ] && continue
  grep -qixF "$email" "$work/patterns.txt" && continue
  if ! printf '%s\n' "$email" | grep -Eqx '([0-9]+\+)?[A-Za-z0-9-]+@users\.noreply\.github\.com'; then
    omitted=$((omitted + 1)); continue
  fi
  case "$name" in *'<'*|*'>'*|'') omitted=$((omitted + 1)); continue ;; esac
  line="Co-authored-by: $name <$email>"
  case "$coauthors" in *"$line"*) ;; *) coauthors="$coauthors$line"$'\n' ;; esac
done <<< "$ported_authors"
[ "$omitted" -eq 0 ] || echo "public-sync: $omitted external author(s) without a GitHub noreply email left out of Co-authored-by"

msg="$work/message"
{ printf 'Sync from private main\n\nSynced-From: %s\n' "$private_sha"; printf '%s' "$coauthors"; } > "$msg"
commit="$(GIT_AUTHOR_NAME="$NOREPLY_NAME" GIT_AUTHOR_EMAIL="$NOREPLY_EMAIL" \
  GIT_COMMITTER_NAME="$NOREPLY_NAME" GIT_COMMITTER_EMAIL="$NOREPLY_EMAIL" \
  step "write the sync commit" qgit commit-tree --no-gpg-sign "$new_tree" -p "$public_head" -F "$msg")"

# 8. The gate on the raw commit and tree objects; the object check; then the fast-forward push.
run_gate --commit "$commit" || gate_failed
echo "gate: ok"
# What is pushed is what was scanned: the gate hashed the commit bytes and every blob it scanned, rebuilt the
# tree from those hashes and wrote the ids to $verified; they must be the commit and tree to push, and the only
# parent must be the public head that was reconciled.
verify_objects() {
  [ "$(scanned tree)" = "$new_tree" ] || fail "the scanned tree does not match the tree to push"
  [ "$(scanned commit)" = "$commit" ] || fail "the scanned commit does not match the commit to push"
  [ "$(qgit rev-parse "$commit^{tree}" 2>>"$diag")" = "$new_tree" ] || fail "the commit does not point at the scanned tree"
  [ "$(qgit rev-list --parents -n1 "$commit" 2>>"$diag")" = "$commit $public_head" ] || fail "the commit parent is not the public head"
}
verify_objects
echo "verified: commit $commit tree $new_tree"
# Printed only after the gate passes: a leaking path must not reach the log.
changes="$(step "list the changed files" qgit diff-tree -r --no-renames --name-status "$public_head^{tree}" "$new_tree")"
nchanges="$(printf '%s\n' "$changes" | wc -l | tr -d ' ')"
echo "changes: $nchanges files"
printf '%s\n' "$changes"
changed_list() { summary "<details><summary>$nchanges changed files</summary>"; summary ""
  summary "$(printf '%s\n' "$changes" | sed 's/^/    /')"; summary ""; summary "</details>"; }
if [ "$dry_run" -eq 1 ]; then
  echo "dry run: would push $commit onto $public_head"
  summary "Dry run: private \`$private_sha\` — would push \`$commit\` onto public \`$public_head\`, $nchanges files changed."
  changed_list; summary "$(cat "$gate_summary")"
  exit 0
fi
if [ "$test_mode" -eq 1 ] && [ -n "${PUBLIC_SYNC_BEFORE_PUSH:-}" ]; then PUBLIC_SYNC_WORK="$work" sh -c "$PUBLIC_SYNC_BEFORE_PUSH"; fi
verify_objects
qgit push -q "$public" "$commit:refs/heads/$branch" 2>>"$diag" || fail "push rejected (public $branch moved?); rerun the sync"
echo "pushed: $public_head..$commit"
summary "Private \`$private_sha\` — public \`$public_head\` → \`$commit\`, $nchanges files changed."
changed_list; summary "$(cat "$gate_summary")"
