#!/bin/bash
# Shows an area's screens: builds the last commit plus that area's own files on the GitHub Mac, runs its tour in an
# iPad simulator and downloads the pictures and a recording. Takes 15 to 60 minutes; run it in the background.
#   bash scripts/ui-tour.sh <area> <TourClass[/test][,...]> <path> [<path> ...]
# Paths are files or folders that replace those of the last commit (deleted files disappear too).
set -euo pipefail
cd "$(dirname "$0")/.."
area=$1; scope=$2; shift 2
repo=diaayousef2-cyber/filemanager-ipad; root=$PWD; work="$(cygpath -m "${TEMP:-/tmp}")/fm-tour-$area"; out="$root/build/tour/$area"
rm -rf "$work" "$out"; mkdir -p "$out"
git clone -q --no-checkout ../filemanager-ipad-polish "$work"
git -c core.autocrlf=false archive HEAD | tar -x -C "$work"
for path in "$@"; do
  case "$path" in /*|*..*|.git*|.claude*) echo "refused: $path"; exit 2;; esac
  rm -rf "${work:?}/$path"
  if [ -e "$path" ]; then mkdir -p "$(dirname "$work/$path")"; cp -r "$path" "$work/$path"; fi
done
# How a tour runs belongs to it: the only file of .github that is taken from here.
cp .github/workflows/screens.yml "$work/.github/workflows/screens.yml"; cp scripts/tour.sh scripts/simulator-device.sh "$work/scripts/"
rm -rf "$work/audit" "$work/docs" "$work/.claude" "$work/report.txt"; find "$work" -name '*.md' -not -path '*/.git/*' -delete
python - "$work" "$scope" <<'PY'
import pathlib, sys
names = [n.strip() for n in sys.argv[2].split(",") if n.strip()]
pathlib.Path(sys.argv[1], "scripts/tour-scope.txt").write_text(",".join(n if n.startswith("FileManagerTests/") else "FileManagerUITests/" + n for n in names) + "\n", newline="\n")
PY
cd "$work"; mail=$(git log -1 --format=%ae)
git add -A 2>/dev/null; git -c user.name='File Manager Reviewer' -c user.email="$mail" commit -qm "Screen tour: $area"
[ -z "${DRY:-}" ] || { git show --stat --oneline HEAD | tail -8; exit 0; }
sha=$(git rev-parse HEAD); git push -qf "https://github.com/$repo.git" "HEAD:refs/heads/screens/$area"; echo "pushed $sha"
id=; for _ in $(seq 12); do id=$(gh run list -R $repo -w "Screen tour" -c "$sha" --json databaseId -q '.[0].databaseId'); [ -n "$id" ] && break; sleep 10; done
[ -n "$id" ] || { echo "no run started"; exit 3; }
for try in 1 2 3 4 5 6 7 8; do
  until [ "$(gh run view "$id" -R $repo --json status -q .status 2>/dev/null)" = completed ]; do sleep 30; done
  job=$(gh run view "$id" -R $repo --json jobs -q '.jobs[0].databaseId')
  gh api "repos/$repo/check-runs/$job/annotations" -q '.[].message' 2>/dev/null | grep -q "not acquired by Runner" || break
  echo "no Mac available (attempt $try)"; [ "$try" = 8 ] && exit 5
  sleep 60; gh run rerun "$id" -R $repo; sleep 20
done
echo "tour: $(gh run view "$id" -R $repo --json conclusion -q .conclusion)"
for part in tour-build look-0-boot look-1-plain look-2-still look-3-moving look-4-busy tour-units; do gh run download "$id" -R $repo -n $part -D "$out/$part" 2>/dev/null || true; done
gh run download "$id" -R $repo -n tour -D "$out" || { echo "no pictures; build log:"; gh run view "$id" -R $repo --log-failed | tail -40; exit 4; }
python - "$out" <<'PY'
# Gives the pictures the names of their steps, and prints compile errors and missing controls.
import json, pathlib, re, sys
sys.stdout.reconfigure(encoding="utf-8")
out = pathlib.Path(sys.argv[1])
for manifest in out.rglob("manifest.json"):
    for test in json.loads(manifest.read_text(encoding="utf-8")):
        for item in test.get("attachments", []):
            source = manifest.parent / item["exportedFileName"]
            name = re.sub(r"_\d+_[0-9A-F-]{36}(?=\.\w+$)", "", item.get("suggestedHumanReadableName") or source.name)
            if source.is_file(): source.replace(out / re.sub(r'[<>:"/\\|?*]', "-", name))
for log in out.rglob("xcodebuild.log"):
    text = log.read_text(encoding="utf-8", errors="replace")
    for line in sorted(set(re.findall(r"^.*(?:error:|TOUR ).*$", text, re.M)))[:60]: print(line[-260:])
print(*sorted(str(p) for p in out.glob("*.png")), sep="\n")
print(*[str(p) for p in out.rglob("tour.mp4")], sep="\n")
PY
