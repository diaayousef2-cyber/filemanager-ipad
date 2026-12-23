#!/bin/bash
# Copy the tracked source (no Markdown, audit or docs) into the public build checkout and commit it there.
#   bash scripts/sync-mirror.sh <branch> "message"     pushes HEAD of the checkout to <branch>
set -euo pipefail
cd "$(dirname "$0")/.."
mirror=../filemanager-ipad-polish
branch=$1; message=$2
list=$(mktemp); trap 'rm -f "$list"' EXIT
git ls-files -co --exclude-standard -- . ':!*.md' ':!audit' ':!docs' ':!.claude' ':!report.txt' ':!.DS_Store' > "$list"
python - "$list" "$mirror" <<'PY'
import pathlib, shutil, subprocess, sys
names = [n for n in pathlib.Path(sys.argv[1]).read_text(encoding="utf-8").splitlines() if pathlib.Path(n).is_file()]
mirror = pathlib.Path(sys.argv[2])
old = subprocess.run(["git", "ls-files"], cwd=mirror, capture_output=True, text=True, check=True).stdout.splitlines()
for name in set(old) - set(names):
    (mirror / name).unlink(missing_ok=True)
for name in names:
    target = mirror / name
    data = pathlib.Path(name).read_bytes()
    if not target.is_file() or target.read_bytes() != data:
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(data)
PY
cd "$mirror"
git add -A
git -c user.name='File Manager Reviewer' -c user.email="$(git log -1 --format=%ae pubmirror/dec23-fixes)" commit -qm "$message" || echo "Nothing new to commit"
git push -f https://github.com/diaayousef2-cyber/filemanager-ipad.git "HEAD:refs/heads/$branch"
git rev-parse HEAD
