#!/bin/bash
# Project one reviewed commit into a parentless public-source commit. No real
# worktree/index is changed, no private ancestor is reachable, no network used.
set -euo pipefail
cd "$(dirname "$0")/.."
root=$(pwd -P); source_revision=$(git rev-parse --verify "${1:-HEAD}^{commit}")
message=${2:-Public build}
if command -v python >/dev/null 2>&1; then py=python; else py=python3; fi
# The selected commit owns the exact fixture/blob manifest; unreviewed binary
# data or credentials cannot pass even when accidentally committed under App.
"$py" scripts/public_fixture_policy.py "$source_revision"
gitdir=$(git rev-parse --absolute-git-dir)
mkdir -p build
build_root=$(cd build && pwd -P)
[ "$build_root" = "$root/build" ] || { echo "Build directory is outside the checkout" >&2; exit 2; }
scratch=$(mktemp -d "$build_root/.public-export.XXXXXXXX")
# This is the unique directory just created above, never a caller-provided path.
case "$(cd "$scratch" && pwd -P)" in "$build_root"/.public-export.*) ;; *) echo "Unexpected temporary directory" >&2; exit 2;; esac
trap 'rm -rf -- "$scratch"' EXIT
mkdir "$scratch/tree"
# Explicit top-level source allowlist. No private audit/owner docs or arbitrary
# tracked root files, and no untracked/staged working-folder content. Exclude
# notes at any depth, including accidentally tracked local assistant metadata.
exclude=(':(exclude,glob,icase)**/*.md' ':(exclude,glob,icase)**/.DS_Store' ':(exclude)scripts/ipad-tours')
for private in .git .github-local audit docs .claude .codex .tools .build .swiftpm build deriveddata .test-results __pycache__ .env; do
  exclude+=(":(exclude,glob,icase)**/$private" ":(exclude,glob,icase)**/$private/**")
done
git -c core.autocrlf=false archive "$source_revision" -- .gitattributes .gitignore .github App Extractor Packages Tests scripts WindowsRecovery project.yml "${exclude[@]}" | tar -x -C "$scratch/tree"
[ -z "${TASK:-}" ] || printf '%s\n' "$TASK" > "$scratch/tree/bench-task.txt"
# A temporary index next to, not inside, the staged tree leaves the owner's
# own index and sibling build worktree untouched.
export GIT_INDEX_FILE="$scratch/index"
git -C "$scratch/tree" --git-dir="$gitdir" --work-tree="$scratch/tree" read-tree --empty
git -C "$scratch/tree" --git-dir="$gitdir" --work-tree="$scratch/tree" -c core.autocrlf=false -c core.safecrlf=false add -f -A -- .
tree=$(git -C "$scratch/tree" --git-dir="$gitdir" --work-tree="$scratch/tree" write-tree)
# No parent: pushing a source snapshot never publishes the private repo history.
GIT_AUTHOR_NAME='File Manager Reviewer' GIT_AUTHOR_EMAIL='reviewer@users.noreply.github.com' \
GIT_COMMITTER_NAME='File Manager Reviewer' GIT_COMMITTER_EMAIL='reviewer@users.noreply.github.com' \
  git --git-dir="$gitdir" commit-tree "$tree" -m "$message (source $source_revision)"
