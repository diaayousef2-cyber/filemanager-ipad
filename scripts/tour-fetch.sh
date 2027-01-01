#!/bin/bash
# Fetch the evidence of one named public CI run, preserving diagnostics even when the run failed.
#   bash scripts/tour-fetch.sh <numeric run ID> <new plain folder name under build>
set -euo pipefail
cd "$(dirname "$0")/.."
repo=diaayousef2-cyber/filemanager-ipad; id=${1:-}; name=${2:-}
[[ $# == 2 && "$id" =~ ^[1-9][0-9]*$ && "$name" =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]*$ ]] || { echo "Invalid run id or folder name" >&2; exit 2; }
out=build/$name; mkdir -p build; mkdir "$out" || { echo "Won't overwrite $out" >&2; exit 2; }
# Invalid IDs, lost access and network failures are errors, not endless polls. A cancelled job with zero steps does not
# prove lack of capacity: an owner cancellation must not be undone by an automatic rerun.
set +e
timeout 4h gh run watch "$id" -R "$repo" --interval 30 --exit-status; run_status=$?
set -e
gh run view "$id" -R "$repo" --json jobs --jq '.jobs[]|[.name,.conclusion,.startedAt,.completedAt]|@tsv' | tee "$out/jobs.tsv"
gh run download "$id" -R "$repo" -D "$out"
((run_status == 0)) || { echo "Run failed, timed out, or was cancelled; evidence: $out" >&2; exit "$run_status"; }
if ! find "$out" -type f ! -name jobs.tsv | grep . >/dev/null; then echo "No result artifacts" >&2; exit 1; fi
echo "Fetched completed run $id into $out"
