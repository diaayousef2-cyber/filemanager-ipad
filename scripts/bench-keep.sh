#!/bin/bash
# Keeps a Mac of GitHub ready (scripts/bench.sh) for as long as there is work: gets one, tries it out, and an hour
# before it has to stop gets the next one in its other place and tries that out too. Two can run beside each other,
# each in the background:
#   bash scripts/bench-keep.sh tests   [run]     places 1 and 2, for all that needs no simulator (core, checks)
#   bash scripts/bench-keep.sh screens [run]     places 3 and 4, for all that needs it (units, walk)
# Places 5 through 8 are independent simulator benches, managed directly with FM_BENCH_SLOT=5, 6, 7 or 8
# and bash scripts/bench-send.sh, not extra places in either rolling pair. Never let a keeper adopt them.
# run: a Mac that was already given for the first place. The place in use is in build/bench/place-tests.txt and
# place-screens.txt: FM_BENCH_SLOT=$(cat build/bench/place-tests.txt) bash scripts/bench-send.sh ...
# A Mac is never given back here: what does not work is said ("NEEDS A LOOK") and put right on the same Mac. One that
# ended by itself is replaced at once. All ends when the work is done: touch build/bench/finished, then bench-send.sh end.
set -uo pipefail
cd "$(dirname "$0")/.."; repo=diaayousef2-cyber/filemanager-ipad; use=${1:?tests or screens}; given=${2:-}
case $use in
tests) slot=${FM_FIRST:-1}; both=3; trial="checks cguard";;
screens) slot=${FM_FIRST:-3}; both=7; trial="walk FileManagerUITests/LookTour/testEarly";;
*) echo "tests or screens" >&2; exit 2;;
esac
case $use:$slot in
  tests:[12]|screens:[34]) ;;
  *) echo "Invalid starting place $slot for $use; manage places 5 through 8 directly" >&2; exit 2;;
esac
mkdir -p build/bench
say() { echo "[$(date '+%H:%M')] $use: $*"; }
state() { gh run view "$1" -R $repo --json status --jq .status 2>/dev/null; }
while :; do
  ready=
  for try in 1 2 3; do
    log=build/bench/start-$slot.log
    if [ -n "$given" ]; then id=$given; given=
    else
      FM_BENCH_SLOT=$slot bash scripts/bench-send.sh start > $log 2>&1; got=$?; id=$(sed -n 's/^run //p' $log | tail -1)
      [ $got = 0 ] || { say "place $slot, try $try: no Mac"; tail -2 $log; continue; }
    fi
    began=$(date -d "$(gh run view "$id" -R $repo --json jobs --jq '.jobs[0].startedAt')" +%s); say "place $slot: Mac of run $id, since $(date -d "@$began" '+%H:%M')"
    gone=
    # Builds the app and runs one small thing: what this Mac can do is known before real work goes there.
    # Tests may fail; 142 means that they never began.
    name=trial-$(date '+%d-%H%M%S'); folder=build/bench/$name; [ $slot = 1 ] || folder=build/bench/slot$slot/$name
    FM_BENCH_SLOT=$slot BENCH_WAIT=7200 bash scripts/bench-send.sh "$name" "$trial" > build/bench/trial-$slot.log 2>&1 & sender=$!
    while kill -0 $sender 2>/dev/null; do # a Mac that ended by itself gives no answer
      sleep 30; case "$(gh run view "$id" -R $repo --json status,jobs --jq '.status+" "+([.jobs[0].steps[]|select(.name=="Work")|.conclusion]|join(""))' 2>/dev/null)" in
      completed*|*" skipped"|*" failure") sleep 40; kill $sender 2>/dev/null; gone=1; break;; esac
    done; wait $sender 2>/dev/null
    if [ -n "$gone" ] && [ ! -s "$folder/steps.txt" ]; then say "place $slot: the Mac of run $id ended by itself"; continue; fi
    result=$(tail -1 "$folder/steps.txt" 2>/dev/null); say "place $slot, trial: ${result:-no result}"
    case $result in ""|*": 142,"*) say "place $slot: NEEDS A LOOK, $(cat "$folder/done.txt" 2>/dev/null || echo "no answer"), see $folder; the Mac is kept";; esac
    ready=1; break
  done
  [ -n "$ready" ] || { say "NO USABLE MAC"; exit 1; }
  echo $slot > build/bench/place-$use.txt; say "READY: place $slot, until about $(date -d "@$((began + 20400))" '+%H:%M')"
  ended=
  while [ "$(date +%s)" -lt $((began + 16800)) ]; do
    sleep 240; [ ! -e build/bench/finished ] || { say "finished"; exit 0; }
    [ "$(state "$id")" != completed ] || { ended=1; break; }
    # Macs started before 25 December, 03:30 end after 100 minutes without work.
    prefix=bench; [ $slot = 1 ] || prefix=bench/slot$slot; url=https://github.com/$repo.git
    # A reference of its own: FETCH_HEAD belongs to whoever fetched last, also the other keeper.
    seen=refs/bench/keep$slot
    if git fetch -q --no-write-fetch-head --depth 1 "$url" "+$prefix/next:$seen" 2>/dev/null && last=$(git log -1 --format=%ct "$seen" 2>/dev/null) &&
       [ -n "$last" ] && [ $(($(date +%s) - last)) -gt 4500 ] &&
       FM_BENCH_SLOT=$slot bash scripts/bench-send.sh alive 2>/dev/null | sed -n 2p | grep -q '^waiting'; then
      FM_BENCH_SLOT=$slot bash scripts/bench-send.sh ping >/dev/null 2>&1; say "still needed: told the Mac"
    fi
  done
  if [ -n "$ended" ]; then say "the Mac ended by itself: getting another in place $slot"; continue; fi
  slot=$((both - slot)); say "one hour left: getting the next Mac in place $slot"
done
