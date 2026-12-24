#!/bin/bash
# Films the iPad while the owner uses it. "Show Touches" in Settings shows the fingers. The film also notes faults of the app:
#   bash scripts/ipad-record.sh <name> <seconds>
# Result: build/ipad/<name>/film.mp4, log.txt (the test app's messages), cpu.txt (its processor and memory every 2 seconds).
# While it films, the private library locks. Only with the owner's go-ahead in this session.
set -uo pipefail
cd "$(dirname "$0")/.."; export PYTHONUTF8=1 MSYS_NO_PATHCONV=1
name=$1; seconds=$2; out=build/ipad/$name; P=.tools/ipad/Scripts/pymobiledevice3.exe; mkdir -p "$out"
[ ! -e "$out/film.mp4" ] || { echo "$out has a film already; choose another name"; exit 2; }
timeout $((seconds + 60)) $P developer core-device screen-capture record "$out/film.mp4" --duration "$seconds" > "$out/film.log" 2>&1 & film=$!
timeout "$seconds" $P syslog live --process-name LiveProcess > "$out/log.txt" 2>/dev/null &
end=$((SECONDS + seconds))
while [ $SECONDS -lt $end ] && kill -0 $film 2>/dev/null; do
  timeout 20 $P developer dvt sysmon process single --filter name=LiveProcess -k pid -k cpuUsage -k physFootprint 2>/dev/null | tr -d '\n ' >> "$out/cpu.txt"; echo " $((seconds - end + SECONDS))s" >> "$out/cpu.txt"
done
wait $film; tail -1 "$out/film.log" | cut -c1-200; ls -la "$out"
