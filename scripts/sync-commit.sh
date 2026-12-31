#!/bin/bash
# Publish only a committed, allowlisted public source snapshot; no private
# history, local files or sibling checkout changes. Prints the verified SHA.
#   bash scripts/sync-commit.sh "message" <branch> [<branch> ...]
set -euo pipefail
cd "$(dirname "$0")/.."
message=$1; shift
[ "$#" -gt 0 ] || { echo "No public build branch supplied" >&2; exit 2; }
for branch in "$@"; do git check-ref-format "refs/heads/$branch" >/dev/null; done
revision=$(bash scripts/public-snapshot.sh HEAD "$message")
[ -n "$revision" ] || { echo "No public source commit produced" >&2; exit 1; }
remote=https://github.com/diaayousef2-cyber/filemanager-ipad.git
for branch in "$@"; do
  git push -qf "$remote" "$revision:refs/heads/$branch"
  observed=$(git ls-remote --exit-code "$remote" "refs/heads/$branch" | cut -f1)
  [ "$observed" = "$revision" ] || { echo "Public branch does not match $revision" >&2; exit 1; }
done
printf '%s\n' "$revision"
