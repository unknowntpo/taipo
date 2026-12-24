#!/bin/sh
# Spec 019 Behavior 21: a git pre-push hook against a push to the public repo that forgot scripts/public-test-branch.sh.
# Install it once; it serves every worktree of this clone:
#
#   h="$(git rev-parse --git-path hooks)/pre-push"; [ ! -e "$h" ] && install -m 755 scripts/public-pre-push.sh "$h"
#
# It lets a commit go to the public repo only when its public tree has a leak check record on public-approvals. A push to
# any other repo ends in the first lines. It only helps against forgetting. It is no lock: `git push --no-verify`, a computer
# without this hook, the GitHub website and the GitHub API do not run it.
url="$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]' | sed -e 's|/*$||' -e 's|\.git$||')"
case "$url" in */unknowntpo/taipo|*:unknowntpo/taipo) ;; *) exit 0 ;; esac

refuse() {
  echo "pre-push: $*; nothing pushed" >&2
  echo "pre-push: to push to the public repo: scripts/public-test-branch.sh --source <commit>" >&2
  exit 1
}
# The checks and the records come from the private repo as it is on GitHub now, not from this worktree.
origin="$(git remote get-url origin | tr '[:upper:]' '[:lower:]' | sed -e 's|/*$||' -e 's|\.git$||')"
case "$origin" in */unknowntpo/taipo-private|*:unknowntpo/taipo-private) ;; *) refuse "origin is not the private repo" ;; esac
git fetch -q --no-tags origin +refs/heads/main:refs/remotes/origin/main \
  +refs/heads/public-approvals:refs/remotes/origin/public-approvals 2>/dev/null || refuse "cannot read the leak check records"
work="$(mktemp -d "${TMPDIR:-/tmp}/public-pre-push.XXXXXX")" || refuse "no temporary directory"
trap 'rm -rf "$work"' EXIT
for f in public_rules.py public_list.py public_leak_gate.py public_scan.py workflow_policy.py; do
  git cat-file blob "refs/remotes/origin/main:scripts/$f" > "$work/$f" 2>/dev/null || refuse "scripts/$f is not on private main"
done
# What the public repo has already needs no record. A commit that this clone does not know is left out: more is checked.
git ls-remote "$2" 2>/dev/null > "$work/public" || refuse "cannot read the public repo"
cut -f1 "$work/public" | git cat-file --batch-check='%(objectname) %(objecttype)' 2>/dev/null \
  | sed -n -e 's/^\([0-9a-f]*\) commit$/^\1/p' > "$work/known"
while read -r _ sha ref _; do
  case "$sha" in *[!0]*) ;; *) continue ;; esac  # a deletion publishes nothing
  commit="$(git rev-parse --verify -q "$sha^{commit}")" || refuse "$ref is not a commit"
  { echo "$commit"; cat "$work/known"; } | git rev-list --stdin > "$work/new" 2>/dev/null || refuse "cannot list the commits of $ref"
  while read -r new; do
    python3 -I "$work/public_rules.py" scan-record --repo . --ref refs/remotes/origin/public-approvals \
      --tree "$(git rev-parse "$new^{tree}")" --main refs/remotes/origin/main >/dev/null 2>&1 \
      || refuse "commit $new for $ref has no valid leak check record"
  done < "$work/new"
done
exit 0
