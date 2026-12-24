#!/bin/bash
# Measures how an iPad simulator settles on the GitHub Mac, without the app (.github/workflows/probe.yml):
#   plain    iPadOS 27 as it comes
#   trimmed  the same with the Mac's and the simulator's background work turned off
#   older    iPadOS 26.5 under the same Xcode 27, trimmed as well
set -uo pipefail
cd "$(dirname "$0")/.."; kind=${1:?kind}; out=build/probe; mkdir -p "$out"; exec > >(tee "$out/steps.txt") 2>&1
start=$SECONDS; stage() { printf '[%4ds] %s\n' $((SECONDS - start)) "$*"; }
limit() { perl -e 'alarm shift; exec @ARGV or exit 127' "$@"; }
state() { stage "$1: load $(sysctl -n vm.loadavg), $(memory_pressure -Q 2>/dev/null | tail -1), $(sysctl -n vm.swapusage)"; }
sw_vers; xcodebuild -version; sysctl hw.memsize hw.ncpu; df -h / | tail -1; state "Before"
runtime=iOS-27
if [ "$kind" != plain ]; then
  sudo mdutil -a -i off >/dev/null 2>&1
  for job in com.apple.metadata.mds com.apple.photoanalysisd com.apple.mediaanalysisd com.apple.triald; do sudo launchctl bootout "system/$job" 2>/dev/null; launchctl bootout "gui/$(id -u)/$job" 2>/dev/null; done
fi
if [ "$kind" = older ]; then
  runtime=iOS-26; limit 900 xcodebuild -downloadPlatform iOS -buildVersion 26.5 2>&1 | tail -3; stage "Older system fetched"
fi
xcrun simctl list runtimes; xcrun simctl list devicetypes | grep iPad
id=$(xcrun simctl list runtimes -j | python3 -c 'import json,sys; r=[x for x in json.load(sys.stdin)["runtimes"] if sys.argv[1] in x["identifier"] and x["isAvailable"]]; print(r[0]["identifier"] if r else "")' "$runtime")
[ -n "$id" ] || { echo "No such system here"; exit 1; }
type=$(xcrun simctl list devicetypes -j | python3 -c 'import json,sys; t=[x["identifier"] for x in json.load(sys.stdin)["devicetypes"] if "iPad" in x["name"] and "11-inch" in x["name"] and "M4" in x["name"] and "Pro" in x["name"]]; print(t[0])')
device=$(xcrun simctl create Probe "$type" "$id"); stage "Created $device $type $id"
limit 90 xcrun simctl boot "$device"; limit 400 xcrun simctl bootstatus "$device" -b | tail -1; state "Started"
if [ "$kind" != plain ]; then
  # Work of a freshly started iPad that no picture of the app needs.
  for job in com.apple.Spotlight com.apple.searchd com.apple.spotlightknowledged com.apple.photoanalysisd com.apple.mediaanalysisd com.apple.triald com.apple.assistantd com.apple.siriknowledged com.apple.suggestd com.apple.duetexpertd com.apple.healthd com.apple.chronod com.apple.PosterBoard com.apple.newsd com.apple.gamed com.apple.itunesstored com.apple.appstored com.apple.cloudd com.apple.bird com.apple.intelligenceplatformd com.apple.biomed com.apple.knowledgeconstructiond; do
    for domain in system "user/$(id -u)" "gui/$(id -u)"; do limit 10 xcrun simctl spawn "$device" launchctl bootout "$domain/$job" 2>/dev/null && echo "off: $job"; done
  done
  state "Trimmed"
fi
for n in $(seq 1 16); do
  before=$SECONDS; limit 60 xcrun simctl io "$device" screenshot "$out/home-$n.png" >/dev/null 2>&1; took=$((SECONDS - before))
  state "Look $n, picture took ${took}s"; ps -Aro %cpu=,rss=,comm= | head -6 | sed 's|/.*/||'
  one=$(sysctl -n vm.loadavg | awk '{print int($2)}'); [ "$one" -lt 6 ] && [ "$took" -lt 4 ] && break
  sleep 15
done
stage "Settled or given up"
before=$SECONDS; limit 90 xcrun simctl launch "$device" com.apple.Preferences; stage "Settings app: $((SECONDS - before))s"
for n in 1 2 3; do sleep 5; before=$SECONDS; limit 60 xcrun simctl io "$device" screenshot "$out/settings-$n.png" >/dev/null 2>&1; state "Settings picture $n took $((SECONDS - before))s"; done
ps -Aro rss=,%cpu=,comm= | sort -rn | head -25 | sed 's|/.*/||'
exit 0
