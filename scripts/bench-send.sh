#!/bin/bash
# Sends the last commit and a list of steps to the test bench on GitHub's Mac (scripts/bench.sh) and waits for its results.
#   bash scripts/bench-send.sh start                              gets a Mac for up to 6 hours
#   bash scripts/bench-send.sh <new name> "<step>" ["<step>" ...]   results in build/bench/<name>/
#   bash scripts/bench-send.sh alive                              what the Mac does now (every 2 minutes)
#   bash scripts/bench-send.sh fetch <new folder>                  the results so far
#   bash scripts/bench-send.sh ping                               a round without steps: shows the Mac that it is still needed
#   bash scripts/bench-send.sh end                                gives the Mac back. Always do this when the work is done.
set -uo pipefail
cd "$(dirname "$0")/.."; url=https://github.com/diaayousef2-cyber/filemanager-ipad.git; name=${1:?name}; shift
case ${FM_BENCH_SLOT:-1} in
1) prefix=bench; outroot=build/bench;;
[2345678]) prefix=bench/slot$FM_BENCH_SLOT; outroot=build/$prefix;;
*) echo "FM_BENCH_SLOT must be 1 to 8" >&2; exit 2;;
esac
case $name in
start) # Waits until there is a Mac; a request that found none within 15 minutes is made again.
  revision=$(TASK=$(printf 'start\n%s' "$(date -u +%Y%m%dT%H%M%S)") bash scripts/sync-commit.sh "Test bench" "$prefix/start" | tail -1) || exit 1
  echo "sent $revision"; sleep 20; repo=diaayousef2-cyber/filemanager-ipad
  id=
  for _ in $(seq 12); do
    id=$(gh run list -R $repo -b "$prefix/start" -c "$revision" -L 1 --json databaseId --jq '.[0].databaseId') || id=
    [ -z "$id" ] || [ "$id" = null ] || break
    sleep 5
  done
  [ -n "$id" ] && [ "$id" != null ] || { echo "No run was found for $revision; check Actions before submitting again" >&2; exit 1; }; echo "run $id"
  # Don't retry a boot/build failure on an already acquired Mac as though it
  # were a queue miss; preserve the failed run and its boot-evidence artifact.
  retries=0
  for _ in $(seq 240); do
    read -r state began <<< "$(gh run view "$id" -R $repo --json status,jobs --jq '.status+" "+(([.jobs[0].steps[]?|select(.name=="Set up job" and .status=="completed")]|length)|tostring)')"
    [ "$state" = in_progress ] && [ "${began:-0}" -gt 0 ] && { echo "The bench has a Mac; simulator readiness is checked separately"; exit 0; }
    if [ "$state" = completed ]; then
      if [ "${began:-0}" -gt 0 ] || [ "$retries" -ge 3 ]; then echo "Bench ended; inspect run $id" >&2; exit 1; fi
      retries=$((retries + 1)); echo "No Mac, try $retries"; gh run rerun "$id" -R $repo || exit 1; sleep 30
    fi
    sleep 30
  done; exit 1;;
alive) git fetch -q --depth 1 "$url" "$prefix/alive" && git show FETCH_HEAD:alive.txt || exit 1; date -u; exit;;
fetch) # <new folder>: whatever the bench has sent last, also of a round that another session started
  [ ! -e "${1:?folder}" ] || { echo "$1 exists already"; exit 2; }
  git -c core.autocrlf=false clone -q --depth 1 -b "$prefix/results" "$url" "$1" || exit 1
  rm -rf "$1/.git" || exit 1
  for file in "$1/steps.txt" "$1/done.txt"; do [ ! -f "$file" ] || cat "$file"; done; exit 0;;
ping) TASK=ping bash scripts/sync-commit.sh "Test bench: ping" "$prefix/next"; exit;;
end) TASK=$'end\nend' bash scripts/sync-commit.sh "Test bench: end" "$prefix/next"; exit;;
esac
# Places 1 and 2: the Mac without a simulator (core, checks). Places 3 through 8: the ones with it (units, walk).
steps=()
for step in "$@"; do
  case ${FM_BENCH_SLOT:-1}:$step in
  [12]:core*|[345678]:units*|[345678]:walk*) steps+=("$step");;
  [12]:checks\ *) steps+=("units ${step#checks }");; # scripts/tour.sh knows on which Mac it is
  *) echo "Places 1 and 2 run core and checks, 3 through 8 units and walk: $step" >&2; exit 2;;
  esac
done
set -- "${steps[@]}"
out=$outroot/$name; [ ! -e "$out" ] || { echo "$out exists already"; exit 2; }
sent=$(TASK=$(printf '%s\n' "$name" "$@") bash scripts/sync-commit.sh "Test bench: $name" "$prefix/next" | tail -1) || exit 1; echo "sent $sent"
mkdir -p "$out"; git init -q "$out/.fetch"; seen=; end=$((SECONDS + ${BENCH_WAIT:-10800}))
while [ $SECONDS -lt $end ]; do
  now=$(git ls-remote "$url" "refs/heads/$prefix/results" | cut -f1)
  if [ -n "$now" ] && [ "$now" != "$seen" ]; then
    seen=$now; git -C "$out/.fetch" fetch -q --depth 1 "$url" "$prefix/results" 2>/dev/null && git -C "$out/.fetch" -c core.autocrlf=false checkout -qf FETCH_HEAD
    if [ "$(cat "$out/.fetch/commit.txt" 2>/dev/null)" = "$sent" ] && [ -e "$out/.fetch/done.txt" ]; then break; fi
  fi
  sleep 20
done
if [ "$(cat "$out/.fetch/commit.txt" 2>/dev/null)" != "$sent" ]; then
  echo "No result from $sent yet; earlier result not mistaken for this round" >&2; exit 1
fi
rm -rf "$out/.fetch/.git" || exit 1
mv "$out/.fetch"/* "$out"/ || exit 1
rmdir "$out/.fetch" || exit 1
for file in "$out/steps.txt" "$out/done.txt"; do [ ! -f "$file" ] || cat "$file"; done
[ -f "$out/done.txt" ] || { echo "Round still pending; partial results preserved" >&2; exit 1; }
