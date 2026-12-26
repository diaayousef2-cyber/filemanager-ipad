#!/bin/bash
# Runs the iPad simulator tests of one target: bash scripts/test-apple.sh target [list]
# `list` (comma separated target/class[/test]) picks what to run; without it, scripts/test-scope.txt does
# (one per line, # for comments); when both are empty, the whole target runs. Items of other targets are
# ignored, and a target with none of its own in a non-empty list does not run at all.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
log=build/xcodebuild.log
: > "$log"
stage() { printf '[%s UTC] %s\n' "$(date -u '+%H:%M:%S')" "$*" | tee -a "$log"; }
# xcodebuild refuses to overwrite a result bundle from an earlier run.
rm -rf build/SimulatorTests.xcresult
python3 Tests/Fixtures/server.py --port 8765 --bind 127.0.0.1 --directory Tests/Fixtures > build/web-fixture.log 2>&1 &
fixture_pid=$!
trap 'kill "$fixture_pid" 2>/dev/null || true' EXIT
suite=${1:?target}
stage "Selecting iPadOS simulator for $suite"
device_id=$(bash scripts/simulator-device.sh)
only=${2:-}
[ -z "$only" ] && [ -f scripts/test-scope.txt ] && only=$(tr -d '\r' < scripts/test-scope.txt | grep -vE '^\s*(#|$)' | paste -sd, - || true)
filter=()
if [ -n "$only" ]; then
  IFS=',' read -ra items <<< "$only"
  for item in "${items[@]}"; do
    item=$(echo "$item" | xargs)
    [[ "$item" == "$suite" || "$item" == "$suite/"* ]] && filter+=(-only-testing "$item")
  done
  if [ ${#filter[@]} -eq 0 ]; then echo "Nothing of $suite in this run's scope ($only)."; exit 0; fi
else
  filter=(-only-testing "$suite")
fi
if [ "${FM_PREBUILT_TESTS:-0}" = "1" ]; then
  stage "Checking archived test products for $device_id"
  # Check that all shards execute the same exact commit/toolchain.
  xctestrun=$(python3 - <<'PYTHON'
import json, pathlib, platform, subprocess
root=pathlib.Path("build/TestDerivedData/Build/Products")
manifest=json.loads((root/"filemanager-test-build.json").read_text())
def out(*args): return subprocess.check_output(args,text=True).strip()
if (manifest["commit"],manifest["xcode"],manifest["sdk"],manifest["arch"]) != (
    out("git","rev-parse","HEAD"),out("xcodebuild","-version"),
    out("xcrun","--sdk","iphonesimulator","--show-sdk-version"),platform.machine()
):
    raise SystemExit("Simulator products belong to a different commit, toolchain or architecture.")
name=manifest["xctestrun"]
target=root/name
if pathlib.Path(name).name!=name or target.suffix!=".xctestrun" or not target.is_file():
    raise SystemExit("Simulator xctestrun artifact is missing.")
print(target)
PYTHON
)
  cmd=(xcodebuild test-without-building -xctestrun "$xctestrun"
       -destination "platform=iOS Simulator,id=$device_id"
       -resultBundlePath build/SimulatorTests.xcresult -parallel-testing-enabled NO
       "${filter[@]}")
else
  cmd=(xcodebuild -project FileManager.xcodeproj -scheme FileManager -configuration Debug
       -destination "platform=iOS Simulator,id=$device_id" -derivedDataPath build/TestDerivedData
       -clonedSourcePackagesDirPath build/DerivedData/SourcePackages
       -resultBundlePath build/SimulatorTests.xcresult -parallel-testing-enabled NO
       CODE_SIGNING_ALLOWED=NO "${filter[@]}" test)
fi
watchers=()
if [ "$suite" = FileManagerUITests ]; then
  # A screen that never comes to rest must not cost the pictures of all the others: every test has its limit, and the
  # whole run ends in time to save what there is. What the app was busy with is noted every minute.
  cmd+=(-test-timeouts-enabled YES -default-test-execution-time-allowance 420 -maximum-test-execution-time-allowance 420)
  mkdir -p build/tour
  ( sleep $((${FM_TOUR_MINUTES:-52} * 60)); stage "Out of time"; pkill -INT -f "xcodebuild .*FileManagerUITests" ) & watchers+=($!)
  ( n=0; while sleep 45; do pid=$(pgrep -f "FileManager.app/FileManager" | head -1) || continue; n=$((n + 1)); sample "$pid" 2 -file "build/tour/busy-$n.txt" >/dev/null 2>&1 || true; done ) & watchers+=($!)
  trap 'kill "$fixture_pid" "${watchers[@]}" 2>/dev/null || true' EXIT
fi
# After every failure xcodebuild gathers logs of the whole simulator, up to ten minutes each time.
cmd+=(-collect-test-diagnostics never)
stage "Starting $suite on $device_id"
set +e
"${cmd[@]}" 2>&1 | tee -a "$log" | awk 'NR==1 || /[Tt]est (Case|Suite|case|suite) |error:|[Tt]esting (failed|started)|\*\* / {print; fflush()}'
status=$? # pipefail also preserves a lost log/output stream as a failure.
set -e
if [ "$status" -ne 0 ]; then tail -n 60 "$log"; fi
exit "$status"
