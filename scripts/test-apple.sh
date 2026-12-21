#!/bin/bash
# Runs the iPad simulator tests of one target: bash scripts/test-apple.sh target [list]
# `list` (comma separated target/class[/test]) picks what to run; without it, scripts/test-scope.txt does
# (one per line, # for comments); when both are empty, the whole target runs. Items of other targets are
# ignored, and a target with none of its own in a non-empty list does not run at all.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
# xcodebuild refuses to overwrite a result bundle from an earlier run.
rm -rf build/SimulatorTests.xcresult
python3 Tests/Fixtures/server.py --port 8765 --bind 127.0.0.1 --directory Tests/Fixtures > build/web-fixture.log 2>&1 &
fixture_pid=$!
trap 'kill "$fixture_pid" 2>/dev/null || true' EXIT
device_id=$(xcrun simctl list devices available -j | python3 -c 'import json,sys; d=[x for runtime,group in json.load(sys.stdin)["devices"].items() if "iOS-27" in runtime for x in group if x.get("isAvailable") and "iPad Pro" in x["name"]]; d.sort(key=lambda x:("M4" in x["name"] or "M5" in x["name"],"13-inch" in x["name"]),reverse=True); assert d,"No available iPadOS 27 iPad Pro simulator"; print(d[0]["udid"])')
suite=${1:?target}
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
set +e
xcodebuild -project FileManager.xcodeproj -scheme FileManager -configuration Debug \
  -destination "platform=iOS Simulator,id=$device_id" -derivedDataPath build/TestDerivedData -clonedSourcePackagesDirPath build/DerivedData/SourcePackages \
  -resultBundlePath build/SimulatorTests.xcresult -parallel-testing-enabled NO \
  CODE_SIGNING_ALLOWED=NO ${filter[@]+"${filter[@]}"} test 2>&1 | tee build/xcodebuild.log | awk '/Test Case .* (started|passed|failed)|error:|Testing failed|\*\* / {print; fflush()}'
status=${PIPESTATUS[0]}
grep -E 'error:|Test Case .*(passed|failed)|Testing failed|\*\* ' build/xcodebuild.log | sort -u | head -200
exit $status
