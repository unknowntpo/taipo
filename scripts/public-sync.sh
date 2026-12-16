#!/usr/bin/env bash
# Spec 019: sync private main to the public repo as one fast-forward squash commit.
#
#   scripts/public-sync.sh [--dry-run] [--public PATH_OR_URL] [--source REV|worktree] [--repo DIR] [--branch main]
#
# The public tree = the private tree minus the paths in .public-exclude, which must keep REQUIRED_EXCLUDES.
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
REQUIRED_EXCLUDES=("private/" ".public-exclude" ".github/workflows/public-sync.yml")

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

gate_py="$(cd "$(dirname "$0")" && pwd)/public_leak_gate.py"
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

# 2. Inputs read from the private tree (fail closed when missing, empty or only comments).
from_tree() { # <path-in-tree> <override> <dest>
  if [ -n "$2" ]; then cp "$2" "$3" 2>/dev/null || fail "$1 override not found"
  elif pgit cat-file -e "$tree:$1" 2>/dev/null; then pgit cat-file blob "$tree:$1" > "$3" 2>>"$diag"
  else fail "$1 not found"; fi
  awk '/^[[:space:]]*#/ { next } /[^[:space:]]/ { found = 1 } END { exit !found }' "$3" || fail "$1 is empty"
}
from_tree .public-exclude "$exclude_file" "$work/exclude"
from_tree private/asr-eval/sentences.tsv "$corpus" "$work/corpus.tsv"
from_tree private/leak-patterns.txt "$patterns" "$work/patterns.txt"
from_tree private/leak-phrases.txt "$phrases" "$work/phrases.txt"
for req in "${REQUIRED_EXCLUDES[@]}"; do
  awk -v r="$req" '{ sub(/^[ \t]+/, ""); sub(/[ \t\r]+$/, ""); sub(/^\//, "") } $0 == r { f = 1 } END { exit !f }' \
    "$work/exclude" || fail ".public-exclude lacks the required entry $req"
done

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
mkdir -p "$work/empty"

# The public tree of a private tree: its raw entries minus the exclude list (anchored at the root; dir/ = whole
# directory), written with read-tree, ls-files and update-index only. No checkout, archive or add runs, so no
# filter, eol or working-tree-encoding attribute touches a blob: the public blobs are the private blobs.
public_tree_of() { # <private tree> <exclude file>; prints the tree id
  local line specs=()
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line#"${line%%[![:space:]]*}"}"; line="${line%"${line##*[![:space:]]}"}"
    case "$line" in ''|'#'*) continue ;; esac
    line="${line#/}"
    case "$line" in */) specs+=(":(exclude,glob)${line}**") ;; *) specs+=(":(exclude,glob)$line") ;; esac
  done < "$2"
  rm -f "$work/full-index" "$work/public-index"
  GIT_INDEX_FILE="$work/full-index" step "read the private tree" qgit read-tree "$1"
  GIT_INDEX_FILE="$work/full-index" step "list the public entries" \
    git -C "$work/empty" --git-dir="$pub" --work-tree="$work/empty" ls-files -z -s -- . ${specs[@]+"${specs[@]}"} > "$work/kept"
  GIT_INDEX_FILE="$work/public-index" step "write the public index" qgit update-index -z --index-info < "$work/kept"
  GIT_INDEX_FILE="$work/public-index" step "write the public tree" qgit write-tree
}
new_tree="$(public_tree_of "$tree" "$work/exclude")"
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

# 5. Every public commit since the last sync is a sync commit or was ported into private main.
# A sync commit (Behavior 9) is by noreply (author and committer), has one parent, is titled exactly
# "Sync from private main", its Synced-From is a full SHA in private history that is an ancestor of the source,
# and its tree is exactly the public tree of that private commit (rebuilt here with that commit's
# .public-exclude). The tree check is what a forged Synced-From cannot pass: a commit whose tree equals the
# public tree of an older private commit drops every earlier public change, so nothing unported is skipped.
# Who may push such a commit at all is the job of the public branch protection (Spec 019, Behavior 9).
synced_from() { qgit log -1 --format=%B "$1" 2>>"$diag" | sed -n 's/^Synced-From: \([0-9a-f]\{40\}\)$/\1/p' | tail -1; }
is_sync() {
  local c="$1" s body expected
  [ "$(qgit log -1 --format='%ae %ce' "$c" 2>>"$diag")" = "$NOREPLY_EMAIL $NOREPLY_EMAIL" ] || return 1
  [ "$(qgit rev-list --parents -n1 "$c" 2>>"$diag" | wc -w | tr -d ' ')" -eq 2 ] || return 1
  body="$(qgit log -1 --format=%B "$c" 2>>"$diag")"
  [ "$(printf '%s\n' "$body" | sed -n 1p)" = "Sync from private main" ] || return 1
  [ -z "$(printf '%s\n' "$body" | sed -n 2p)" ] || return 1
  s="$(synced_from "$c")"
  [ -n "$s" ] && pgit cat-file -e "$s^{commit}" 2>/dev/null && pgit merge-base --is-ancestor "$s" "$private_sha" 2>>"$diag" \
    || return 1
  pgit cat-file blob "$s:.public-exclude" > "$work/sync-exclude" 2>>"$diag" || return 1
  expected="$(public_tree_of "$(pgit rev-parse "$s^{tree}" 2>>"$diag")" "$work/sync-exclude")" || return 1
  [ "$(qgit rev-parse "$c^{tree}" 2>>"$diag")" = "$expected" ]
}
last_sync=""
for c in $(qgit log --format=%H -E --grep '^Synced-From: [0-9a-f]{40}$' "$public_head" 2>>"$diag"); do
  if is_sync "$c"; then last_sync="$c"; break; fi
done
range="$public_head"; [ -n "$last_sync" ] && range="$last_sync..$public_head"
ported="$(pgit log --format=%B "$private_sha" 2>>"$diag" | sed -n "s|^Ported-From: $PUBLIC_SLUG@\([0-9a-f]\{40\}\)\$|\1|p")"
foreign=""
# Assigned first: a failure inside $(...) in a for list would only end the subshell and leave the list empty.
public_commits="$(step "list the public commits" qgit rev-list "$range")"
for c in $public_commits; do
  printf '%s\n' "$ported" | grep -qxF "$c" || foreign="$foreign $c"
done
[ -z "$foreign" ] || fail "public commits not ported into private main (git am them with Ported-From: $PUBLIC_SLUG@<full sha>):$foreign"

# 6. Already in sync: gate the public tree as it is.
if [ "$new_tree" = "$(step "read the public tree" qgit rev-parse "$public_head^{tree}")" ]; then
  run_gate --git-tree "$new_tree" || gate_failed
  [ "$(scanned tree)" = "$new_tree" ] || fail "the scanned tree does not match the public tree"
  echo "gate: ok"
  echo "already in sync"
  [ "$dry_run" -eq 1 ] && summary "Dry run:"
  summary "Private \`$private_sha\` — public \`$public_head\` already in sync."; summary "$(cat "$gate_summary")"
  exit 0
fi

# 7. The commit message (Behavior 7): a fixed title and the Synced-From trailer; private commit titles never
# reach it. External contributors keep credit as Co-authored-by, only with a GitHub noreply email.
base=""; [ -n "$last_sync" ] && base="$(synced_from "$last_sync")"
coauthors="" omitted=0
log_range="$private_sha"; [ -n "$base" ] && log_range="$base..$private_sha"
while IFS=$'\t' read -r name email; do
  [ -n "$email" ] || continue
  [ "$email" = "$NOREPLY_EMAIL" ] && continue
  grep -qixF "$email" "$work/patterns.txt" && continue
  if ! printf '%s\n' "$email" | grep -Eqx '([0-9]+\+)?[A-Za-z0-9-]+@users\.noreply\.github\.com'; then
    omitted=$((omitted + 1)); continue
  fi
  case "$name" in *'<'*|*'>'*|'') omitted=$((omitted + 1)); continue ;; esac
  line="Co-authored-by: $name <$email>"
  case "$coauthors" in *"$line"*) ;; *) coauthors="$coauthors$line"$'\n' ;; esac
done < <(pgit log --format='%an%x09%ae' -E --grep "^Ported-From: $PUBLIC_SLUG@" "$log_range" 2>>"$diag")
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
