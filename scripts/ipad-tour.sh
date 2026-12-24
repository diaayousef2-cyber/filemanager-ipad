#!/bin/bash
# Walks through FM 3.0 Test on the connected iPad, with a picture of every stop and a film of the whole walk (needs iPadOS 27.3
# or later; before that the iPad refused to record). Only with the owner's go-ahead in this session; audit/TESTING-GUIDE.txt, Part D.
#   bash scripts/ipad-tour.sh <tour> [film seconds]     tours: scripts/ipad-tours/<tour>.txt, steps as in ipad-batch.py, # comments
# Result: build/ipad/<tour>/  1.png ...  sheet.png  film.mp4  moves.png (the frames in which most changes, in order)
# The iPad: landscape, camera on the left, untouched. A film counts as screen recording: the private library locks.
set -uo pipefail
cd "$(dirname "$0")/.."; export PYTHONUTF8=1 MSYS_NO_PATHCONV=1
tour=$1; out=build/ipad/$tour; py=.tools/ipad/Scripts/python.exe
mapfile -t steps < <(sed 's/#.*//' "scripts/ipad-tours/$tour.txt" | tr -s ' \t\r' '\n\n\n' | grep .)
seconds=${2:-$(printf '%s\n' "${steps[@]}" | awk -F: '/^tap|^hold/{t+=1.1} /^drag|^pinch/{t+=2} /^wait/{t+=$2} /^shot/{t+=0.6} END{print int(t*1.15+9)}')}
mkdir -p "$out"; echo "${#steps[@]} steps, film of $seconds s"
if [ "$seconds" != 0 ]; then timeout $((seconds + 40)) .tools/ipad/Scripts/pymobiledevice3.exe developer core-device screen-capture record "$out/film.mp4" --duration "$seconds" > "$out/film.log" 2>&1 & sleep 4; fi
timeout $((seconds + 90)) $py scripts/ipad-batch.py "$out" "${steps[@]}" 2>&1 | tail -2
wait
[ "$seconds" = 0 ] || { ffmpeg -v error -y -i "$out/film.mp4" -vf "transpose=1,scale=605:-2,select='gt(scene,0.012)',tile=5x8" -frames:v 1 -update 1 "$out/moves.png"
  ffprobe -v error -show_entries stream=avg_frame_rate,duration -of csv=p=0 "$out/film.mp4"; }
