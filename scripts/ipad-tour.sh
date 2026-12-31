#!/bin/bash
# Run an explicitly authorized tour of the staged test copy on the physical iPad. Never reuse old evidence.
#   bash scripts/ipad-tour.sh <tour> [film seconds; 0 = screenshots only]
set -euo pipefail
cd "$(dirname "$0")/.."; export PYTHONUTF8=1 MSYS_NO_PATHCONV=1
tour=${1:-}; [[ $# -le 2 && "$tour" =~ ^[A-Za-z0-9][A-Za-z0-9_-]*$ ]] || { echo "Invalid tour name" >&2; exit 2; }
script="scripts/ipad-tours/$tour.txt"; [[ -f "$script" ]] || { echo "Unknown tour: $tour" >&2; exit 2; }
py=.tools/ipad/Scripts/python.exe; out=build/ipad/$tour
steps=()
while IFS= read -r line || [[ -n "$line" ]]; do
  line=${line%%#*}; line=${line%$'\r'}; read -r -a parts <<<"$line"; steps+=("${parts[@]}")
done < "$script"
"$py" scripts/ipad-batch.py --validate "${steps[@]}"  # before recording OR tapping
estimate=$(printf '%s\n' "${steps[@]}" | awk -F: '/^tap|^hold/{t+=1.1} /^drag|^pinch/{t+=2} /^wait/{t+=$2} /^shot/{t+=0.6} END{print int(t*1.15+9)}')
seconds=${2:-$estimate}; [[ "$seconds" =~ ^(0|[1-9][0-9]{0,3})$ ]] && ((seconds <= 3600)) || { echo "Film duration must be 0–3600 s" >&2; exit 2; }
mkdir -p build/ipad; mkdir "$out" || { echo "Output exists; choose a fresh run (previous evidence unchanged)" >&2; exit 2; }
echo "${#steps[@]} steps, film of $seconds s"
film=
trap 'if [[ -n "${film:-}" ]]; then kill "$film" 2>/dev/null || :; wait "$film" 2>/dev/null || :; fi' EXIT
if ((seconds)); then
  timeout $((seconds + 40)) .tools/ipad/Scripts/pymobiledevice3.exe developer core-device screen-capture record "$out/film.mp4" --duration "$seconds" > "$out/film.log" 2>&1 & film=$!
  sleep 4
fi
budget=$((estimate+90))
timeout "$budget" "$py" scripts/ipad-batch.py "$out/stills" "${steps[@]}"
# Keep the documented top-level screenshot names. Stills are in a newly created directory owned by this run.
shopt -s nullglob; for f in "$out"/stills/*.png; do mv "$f" "$out/"; done
rmdir "$out/stills"
if [[ -n "$film" ]]; then
  wait "$film"; film=
  [[ -s "$out/film.mp4" ]] || { echo "No recording captured" >&2; exit 1; }
  ffmpeg -v error -n -i "$out/film.mp4" -vf "transpose=1,scale=605:-2,select='gt(scene,0.012)',tile=5x8" -frames:v 1 -update 1 "$out/moves.png"
  ffprobe -v error -show_entries stream=avg_frame_rate,duration -of csv=p=0 "$out/film.mp4"
fi
