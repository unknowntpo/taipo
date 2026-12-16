#!/bin/sh
# ci-needs-swift.sh [RANGE]: print needs_swift=true|false for the CI Swift suite.
# The Swift suite is skipped only when git lists the changed files without error, the list is not
# empty, and every path (renames split into delete + add) matches the non-Swift prefixes below.
# Any doubt (no range, a git error, an empty list) runs the suite. No pipes into grep -q, so a
# SIGPIPE can never turn into a skip.
set -eu
pattern='^(site/|linux/|README\.md$|CHANGELOG\.md$|LICENSE$|NOTICE$|MODEL_LICENSE\.md$|THIRD_PARTY_NOTICES\.md$|docs/pm/|docs/process/)'
range=${1:-}
needs=true
if [ -n "$range" ]; then
  list=$(mktemp)
  trap 'rm -f "$list"' EXIT
  if git diff --no-renames --name-only "$range" >"$list" 2>/dev/null && [ -s "$list" ]; then
    total=$(wc -l <"$list")
    other=$(grep -Evc "$pattern" "$list" || true) # grep -c prints 0 and exits 1 when nothing matches
    case $other in
      0) needs=false ;;
    esac
    echo "changed files: $total, outside the non-Swift paths: $other" >&2
  fi
fi
echo "needs_swift=$needs"
