#!/bin/bash
# Runs the iPad simulator tests: bash scripts/test-apple.sh [target[/class[/test]]]
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
# xcodebuild refuses to overwrite a result bundle from an earlier run.
rm -rf build/SimulatorTests.xcresult
python3 Tests/Fixtures/server.py --port 8765 --bind 127.0.0.1 --directory Tests/Fixtures > build/web-fixture.log 2>&1 &
fixture_pid=$!
trap 'kill "$fixture_pid" 2>/dev/null || true' EXIT
device_id=$(xcrun simctl list devices available -j | python3 -c 'import json,sys; d=[x for group in json.load(sys.stdin)["devices"].values() for x in group if x.get("isAvailable") and "iPad Pro" in x["name"]]; d.sort(key=lambda x:("M4" in x["name"] or "M5" in x["name"],"13-inch" in x["name"]),reverse=True); assert d,"No available iPad Pro simulator"; print(d[0]["udid"])')
filter=()
[ -n "${1:-}" ] && filter=(-only-testing "$1")
xcodebuild -project FileManager.xcodeproj -scheme FileManager -configuration Debug \
  -destination "platform=iOS Simulator,id=$device_id" -derivedDataPath build/TestDerivedData -clonedSourcePackagesDirPath build/DerivedData/SourcePackages \
  -resultBundlePath build/SimulatorTests.xcresult -parallel-testing-enabled NO \
  CODE_SIGNING_ALLOWED=NO ${filter[@]+"${filter[@]}"} test 2>&1 | tee build/xcodebuild.log | grep -E 'error:|warning: unre|Test Case|Test Suite|Testing failed|\*\* |^\s+.*failed' || true
[ "${PIPESTATUS[0]}" = 0 ] || grep -q '\*\* TEST SUCCEEDED \*\*' build/xcodebuild.log
