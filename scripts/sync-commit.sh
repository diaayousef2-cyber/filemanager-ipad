#!/bin/bash
# Like sync-mirror.sh, but sends the last commit instead of the working folder: for use while files are being edited.
#   bash scripts/sync-commit.sh "message" <branch> [<branch> ...]
set -euo pipefail
cd "$(dirname "$0")/.."
message=$1; shift
mirror=$(cd ../filemanager-ipad-polish && pwd)
git -C "$mirror" rm -rq --cached . ; find "$mirror" -mindepth 1 -maxdepth 1 ! -name .git -exec rm -rf {} +
git -c core.autocrlf=false archive HEAD -- . ':!*.md' ':!audit' ':!docs' ':!report.txt' ':!.DS_Store' | tar -x -C "$mirror"
cd "$mirror"; git add -A 2>/dev/null
git -c user.name='File Manager Reviewer' -c user.email="$(git log -1 --format=%ae pubmirror/dec23-fixes)" commit -qm "$message" || echo "Nothing new to commit"
for branch in "$@"; do git push -qf https://github.com/diaayousef2-cyber/filemanager-ipad.git "HEAD:refs/heads/$branch"; done
git rev-parse HEAD
