#!/bin/bash
# Runs on GitHub's Mac (.github/workflows/bench.yml): waits for work, does it, sends the results, waits again.
# Work is the file bench-task.txt in the last commit of bench/next. Its first line names the task, each other line is one step:
#   units FileManagerTests/<class>[/<test>],...      walk FileManagerUITests/<class>[/<test>],...      core [filter]      end
# It stays until it is told to end, or until shortly before GitHub's limit of 6 hours.
set -uo pipefail
opened=${BENCH_SINCE:-$(date +%s)}
cd "$GITHUB_WORKSPACE"
prefix=${BENCH_PREFIX:-bench}; case "$prefix" in bench|bench/slot[2345678]) ;; *) echo "Invalid bench prefix" >&2; exit 2;; esac
stage() { printf '[%s UTC] %s\n' "$(date -u '+%H:%M:%S')" "$*"; }
address="https://x-access-token:$BENCH_TOKEN@github.com/$GITHUB_REPOSITORY.git"; results="$RUNNER_TEMP/results"
send() { # what: everything of this task so far, as the only commit of its branch
  find "$results" -type f -size +90M -delete
  ( cd "$results" && rm -rf .git && git init -q && git add -A && git -c user.name=bench -c user.email=bench@localhost commit -qm "$1" && git push -qf "$address" "HEAD:refs/heads/$prefix/results" ) 2>&1 | sed "s/$BENCH_TOKEN/***/g"
}
keep() { # folder of build/ -> result
  mkdir -p "$results/$1"; shift
  for from in "$@"; do [ ! -e "$from" ] || cp -R "$from" "$results/$step/"; done
}
# Every two minutes a sign of life on bench/alive: a Mac without memory says nothing any more, and no log can be read before the end.
echo "starting the simulator" > "$RUNNER_TEMP/now.txt"; alive="$RUNNER_TEMP/alive"; mkdir -p "$alive"
( while sleep 120; do
    { date -u; cat "$RUNNER_TEMP/now.txt"; uptime; memory_pressure -Q | tail -1; ps -Aro %cpu=,rss=,comm= | head -6 | sed 's|/.*/||'; tail -4 build/look/0-boot/steps.txt; } > "$alive/alive.txt" 2>/dev/null
    ( cd "$alive" && rm -rf .git && git init -q && git add -A && git -c user.name=bench -c user.email=bench@localhost commit -qm alive && git push -qf "$address" "HEAD:refs/heads/$prefix/alive" ) >/dev/null 2>&1
  done ) & beat=$!; trap 'kill $beat 2>/dev/null' EXIT
# The simulator first, on the fresh Mac: started after a build it took all the memory and never got ready.
if [ "$prefix" = bench ] || [ "$prefix" = bench/slot2 ]; then
  bash scripts/tour.sh quiet </dev/null; booted=0 # the Mac without a simulator
elif [ "${FM_BENCH_PREBOOTED:-0}" = 1 ]; then
  # Validate the already running simulator again after dependency setup; never
  # boot a fresh one after tests. The workflow's first gate saved its picture.
  perl -e 'alarm shift; exec @ARGV or exit 127' 75 xcrun simctl io "$(cat build/device.txt)" screenshot build/look/0-boot/ready.png </dev/null
  booted=$?
else
  bash scripts/tour.sh boot </dev/null; booted=$?
fi
mkdir -p "$results/0-boot"; cp -R build/look "$results/0-boot/"; echo start > "$results/commit.txt"
# A simulator that did not start is started again on this Mac. The Mac is kept in any case.
for _ in 1 2; do
  [ "$booted" = 0 ] && break
  stage "Simulator not ready ($booted), once more"; xcrun simctl shutdown all; bash scripts/tour.sh boot </dev/null; booted=$?
done
cp -R build/look "$results/0-boot/"; send "simulator: $booted"
# Ignore a task left by an earlier Mac only after checking its exact commit.
last=; first=1
while [ $SECONDS -lt 20400 ]; do
  if ! now=$(git ls-remote origin "refs/heads/$prefix/next" | cut -f1); then sleep 15; continue; fi
  if [ -z "$now" ]; then first=0; sleep 15; continue; fi
  if [ "$now" = "$last" ]; then sleep 15; continue; fi
  # A task may be replaced between ls-remote and fetch. Never run the replacement
  # under the old SHA, and never consume the task on a transient Git failure.
  if ! git fetch -q --depth 1 origin "$prefix/next" || ! fetched=$(git rev-parse --verify FETCH_HEAD) || [ "$fetched" != "$now" ]; then
    stage "Task changed or fetch failed; polling again"; sleep 15; continue
  fi
  if [ "$first" = 1 ]; then
    submitted=$(git log -1 --format=%ct "$now") || { sleep 15; continue; }
    if [ "$submitted" -lt "$opened" ]; then first=0; last=$now; sleep 15; continue; fi
  fi
  git checkout -qf "$now" || { stage "Could not check out $now; polling again"; sleep 15; continue; }
  first=0; last=$now
  task=$(sed -n 1p bench-task.txt | tr -d '\r'); stage "Task $task, $now"; rm -rf "$results"; mkdir -p "$results"; echo "$now" > "$results/commit.txt"
  grep -q '^end' bench-task.txt && { echo end > "$results/done.txt"; send "$task: end"; break; }
  if grep -qE '^(units|walk)' bench-task.txt; then
    began=$SECONDS; xcodegen generate >/dev/null 2>&1; echo "$task: building" > "$RUNNER_TEMP/now.txt"; bash scripts/tour.sh build </dev/null; built=$?; pkill -f 'SWBBuildService|XCBBuildService'; stage "Built in $((SECONDS - began)) s: $built"
    step=0-build; keep $step build/log; [ $built = 0 ] || { echo "build failed" > "$results/done.txt"; send "$task: build failed"; continue; }
    send "$task: built"
  fi
  n=0
  while read -r kind what; do
    [ -n "$kind" ] || continue
    n=$((n + 1)); step=$n-$kind; echo "$task: $step $what" > "$RUNNER_TEMP/now.txt"; began=$SECONDS; rm -rf build/units build/tour build/core
    case $kind in
      units|walk) echo "$what" > scripts/tour-scope.txt; bash scripts/tour.sh "$kind" </dev/null; status=$?; keep "$step" build/units build/tour;;
      core) mkdir -p build/core; swift test --package-path Packages/FileManagerCore ${what:+--filter "$what"} > build/core/log.txt 2>&1 </dev/null; status=$?; tail -3 build/core/log.txt; keep "$step" build/core;;
      *) status="unknown step";;
    esac
    stage "$step: $status, $((SECONDS - began)) s"; echo "$kind $what: $status, $((SECONDS - began)) s" >> "$results/steps.txt"; send "$task: $step"
  done < <(sed 1d bench-task.txt | tr -d '\r')
  echo ready > "$results/done.txt"; send "$task: done"; echo waiting > "$RUNNER_TEMP/now.txt"
done
stage "The bench closes"
