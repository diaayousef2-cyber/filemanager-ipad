#!/bin/bash
# Record only an owner-approved session on the staged test copy. All outputs go to a fresh folder.
#   bash scripts/ipad-record.sh <name> <seconds>
set -euo pipefail
cd "$(dirname "$0")/.."; export PYTHONUTF8=1 MSYS_NO_PATHCONV=1
name=${1:-}; seconds=${2:-}
[[ $# == 2 && "$name" =~ ^[A-Za-z0-9][A-Za-z0-9_-]*$ && "$seconds" =~ ^[1-9][0-9]{0,3}$ ]] && ((seconds <= 3600)) || { echo "Usage: ipad-record.sh <name> <1–3600 seconds>" >&2; exit 2; }
out=build/ipad/$name; P=.tools/ipad/Scripts/pymobiledevice3.exe; mkdir -p build/ipad
mkdir "$out" || { echo "Output exists; previous evidence left untouched" >&2; exit 2; }
film=; log=
trap 'for p in "${film:-}" "${log:-}"; do if [[ -n "$p" ]]; then kill "$p" 2>/dev/null || :; wait "$p" 2>/dev/null || :; fi; done' EXIT
timeout $((seconds + 60)) "$P" developer core-device screen-capture record "$out/film.mp4" --duration "$seconds" > "$out/film.log" 2>&1 & film=$!
timeout "$seconds" "$P" syslog live --process-name LiveProcess > "$out/log.txt" 2> "$out/log.err" & log=$!
start=$SECONDS; end=$((start + seconds))
while ((SECONDS < end)) && kill -0 "$film" 2>/dev/null; do
  if sample=$(timeout 20 "$P" developer dvt sysmon process single --filter name=LiveProcess -k pid -k cpuUsage -k physFootprint 2>>"$out/cpu.err"); then
    printf '%ss %s\n' "$((SECONDS-start))" "$sample" >> "$out/cpu.txt"
  else printf '%ss sample unavailable\n' "$((SECONDS-start))" >> "$out/cpu.err"; fi
  sleep 2
done
wait "$film"; film=
s=0; wait "$log" || s=$?; log=
[[ $s == 0 || $s == 124 ]] || { echo "syslog failed ($s); see $out/log.err" >&2; exit "$s"; }
[[ -s "$out/film.mp4" ]] || { echo "No recording captured" >&2; exit 1; }
ls -la "$out"
