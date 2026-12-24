#!/bin/bash
# Frees the GitHub queue: stops every unfinished run of the public repository, then checks that they really ended.
#   bash scripts/github-clear.sh [run id to keep ...]
set -uo pipefail
R=diaayousef2-cyber/filemanager-ipad; keep=" $* "
live() { for s in queued in_progress waiting pending requested; do gh api "repos/$R/actions/runs?status=$s&per_page=50" --jq '.workflow_runs[]|"\(.id) \(.name) (\(.head_branch))"'; done | tr -d '\r' | sort -u |
  while read -r id rest; do case "$keep" in *" $id "*) ;; *) echo "$id $rest";; esac; done; }
runs=$(live); [ -n "$runs" ] || { echo "Nothing to stop."; exit 0; }
echo "$runs" | while read -r id rest; do echo "stopping $id $rest"; gh api -X POST "repos/$R/actions/runs/$id/cancel" >/dev/null 2>&1; done
for i in 1 2 3 4 5 6 7 8 9; do
  sleep 10; runs=$(live); [ -n "$runs" ] || { echo "All stopped."; exit 0; }
  [ $i = 3 ] && echo "$runs" | while read -r id rest; do gh api -X POST "repos/$R/actions/runs/$id/force-cancel" >/dev/null 2>&1; done
done
echo "Still ending (GitHub can take a while; each holds at most the Macs it already has):"; echo "$runs"; exit 1
