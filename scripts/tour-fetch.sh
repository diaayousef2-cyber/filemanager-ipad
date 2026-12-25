#!/bin/bash
# Waits for a screen tour on GitHub and fetches its results. Parts that never got a Mac are started again, at most three times.
#   bash scripts/tour-fetch.sh <run id> <new folder in build>
set -uo pipefail
cd "$(dirname "$0")/.."; repo=diaayousef2-cyber/filemanager-ipad; id=$1; out=build/$2; tries=0
[ ! -e "$out" ] || { echo "$out exists already"; exit 2; }
while :; do
  until [ "$(gh run view "$id" -R $repo --json status --jq .status 2>/dev/null)" = completed ]; do sleep 45; done
  waiting=$(gh run view "$id" -R $repo --json jobs --jq '[.jobs[]|select(.conclusion=="cancelled" and ([.steps[]|select(.conclusion=="success")]|length)==0)]|length')
  [ "${waiting:-0}" -gt 0 ] && [ $tries -lt 3 ] || break
  tries=$((tries + 1)); echo "$waiting parts got no Mac, try $tries"; gh run rerun "$id" -R $repo --failed; sleep 60
done
mkdir -p "$out"; gh run download "$id" -R $repo -D "$out"
gh run view "$id" -R $repo --json jobs --jq '.jobs[]|[.name,.conclusion,.startedAt,.completedAt]|@tsv'
for part in "$out"/*/; do echo "$part $(find "$part" -name '*.png' | wc -l) pictures"; done
