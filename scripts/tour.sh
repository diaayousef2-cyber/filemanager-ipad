#!/bin/bash
# The parts of a screen tour on the GitHub Mac, each a step of its own with its own limit and its own saved log:
#   build   compiles the app and its tests; no simulator runs meanwhile
#   boot    starts the simulator and installs the app
#   look    starts the app by itself, from plain to busy: pictures, what it is busy with and what it logs
#   units   runs the unit tests named in scripts/tour-scope.txt
#   walk    runs the tours named there, with a recording
set -uo pipefail
cd "$(dirname "$0")/.."
stage() { printf '[%s UTC] %s\n' "$(date -u '+%H:%M:%S')" "$*"; }
# macOS has no timeout command.
limit() { perl -e 'alarm shift; exec @ARGV or exit 127' "$@"; }
products=build/TestDerivedData/Build/Products
device() { cat build/device.txt; }
scope() { tr ',' '\n' < scripts/tour-scope.txt | grep -E "^$1(/|$)" | sed 's/^/-only-testing:/'; }
tests() { # result bundle, seconds for a test, seconds in all, filters
  local bundle=$1 each=$2 all=$3 run; shift 3; rm -rf "$bundle"
  run=$(find "$products" -maxdepth 1 -name '*.xctestrun' | head -1)
  limit "$all" xcodebuild test-without-building -xctestrun "$run" -destination "platform=iOS Simulator,id=$(device)" -resultBundlePath "$bundle" \
    -parallel-testing-enabled NO -collect-test-diagnostics never -test-timeouts-enabled YES \
    -default-test-execution-time-allowance "$each" -maximum-test-execution-time-allowance "$each" "$@"
}
fixture() { python3 Tests/Fixtures/server.py --port 8765 --bind 127.0.0.1 --directory Tests/Fixtures >/dev/null 2>&1 & helpers+=($!); }
# An app that takes all the memory takes the Mac and every log with it: it is written down and ended before that.
guard() { # folder
  ( while sleep 1; do
      pid=$(pgrep -f 'FileManager.app/FileManager' | head -1); [ -n "$pid" ] || continue
      rss=$(ps -o rss= -p "$pid" | tr -d ' '); echo "$(date -u '+%H:%M:%S') $(ps -o %cpu= -p "$pid") ${rss:-0}" >> "$1/load.txt"
      [ "${rss:-0}" -gt 2600000 ] || continue
      echo "TOO MUCH MEMORY: ${rss} KB" >> "$1/load.txt"; limit 20 sample "$pid" 1 -file "$1/memory-sample-$rss.txt"; kill -9 "$pid"
    done ) >/dev/null 2>&1 & helpers+=($!)
}
# A fresh Mac and a fresh simulator are busy with themselves for many minutes (load over 300). Whatever starts meanwhile
# never gets ready: wait until both are calm.
calm() { # name, longest wait in seconds
  local end=$((SECONDS + $2)) quiet=0 now
  while [ $SECONDS -lt $end ]; do
    now=$(sysctl -n vm.loadavg | awk '{print int($2)}'); stage "$1: load $(sysctl -n vm.loadavg), $(memory_pressure -Q | tail -1)"
    if [ "$now" -lt 20 ]; then quiet=$((quiet + 1)); [ $quiet -ge 2 ] && return 0; else quiet=0; fi
    sleep 15
  done
  stage "$1: not calm after $2 seconds"
}
# A fresh iPad starts every widget of every app at once, about 30 of them: over 5 GB, on a Mac with 7. No picture needs
# them. Their host is frozen the moment it appears (ended, it would only be started again), and what it had begun is ended.
nowidgets() {
  mkdir -p build/look/0-boot
  nohup bash -c 'end=$((SECONDS + 1500)); while [ $SECONDS -lt $end ]; do
      for pid in $(pgrep -x chronod); do case "$(ps -o state= -p "$pid")" in T*) ;; *) kill -STOP "$pid" 2>/dev/null || sudo kill -STOP "$pid"; echo "$(date -u +%H:%M:%S) froze chronod $pid";; esac; done
      pkill -9 -f "simruntime/.*/PlugIns/.*[.]appex/" && echo "$(date -u +%H:%M:%S) ended widgets"
      sleep 0.5; done' > build/look/0-boot/widgets.txt 2>&1 &
}
helpers=(); trap '[ ${#helpers[@]} -eq 0 ] || kill "${helpers[@]}" 2>/dev/null' EXIT

case ${1:?part} in
build)
  mkdir -p build/log; stage "Building" | tee build/log/build.log
  xcodebuild build-for-testing -project FileManager.xcodeproj -scheme FileManager -configuration Debug -destination 'generic/platform=iOS Simulator' ARCHS=arm64 \
    -derivedDataPath build/TestDerivedData -clonedSourcePackagesDirPath build/DerivedData/SourcePackages CODE_SIGNING_ALLOWED=NO >> build/log/build.log 2>&1
  status=$?; stage "Build ended: $status" | tee -a build/log/build.log
  grep -E '(error|fatal error):' build/log/build.log | sort -u | cut -c1-300 | head -40
  exit $status;;
boot)
  # The owner's size; the 13-inch screen has a third more to draw on a Mac without a real graphics card.
  out=build/look/0-boot; mkdir -p $out; exec > >(tee "$out/steps.txt") 2>&1
  sysctl -n hw.memsize hw.ncpu; sudo mdutil -a -i off >/dev/null 2>&1; calm "Mac" 300
  FM_SIM_SIZE=11-inch bash scripts/simulator-device.sh > build/device.txt; stage "Starting the simulator $(device)"; nowidgets
  limit 120 xcrun simctl boot "$(device)"; limit 600 xcrun simctl bootstatus "$(device)" | tail -2; stage "Started"
  calm "Simulator" 780; ps -Aro %cpu=,rss=,comm= | sed 's|/.*/||' | sort -k2 -rn > "$out/processes.txt"
  limit 100 xcrun simctl io "$(device)" screenshot "$out/empty.png"; stage "Picture of the home screen: $?"
  cat "$out/widgets.txt" | tail -20; app=$(find "$products" -maxdepth 2 -name FileManager.app 2>/dev/null | head -1); [ -n "$app" ] || { sort -k2 -rn "$out/processes.txt" | head -20; exit 0; }
  limit 240 xcrun simctl install "$(device)" "$app"; stage "Installed: $?"; calm "Installed" 180; exit 0;;
look)
  # look <name> <argument ...>: the app alone, from plain to everything, each in its own step: the last one that saved its folder was harmless.
  out=build/look/$2; mkdir -p "$out"; exec > >(tee "$out/steps.txt") 2>&1; shift 2
  app=$(find "$products" -maxdepth 2 -name FileManager.app | head -1); bundle=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Info.plist")
  fixture; guard "$out"
  limit 40 xcrun simctl launch --terminate-running-process "$(device)" "$bundle" "$@"; stage "Launched ($*): $?"
  for n in 1 2 3 4 5; do
    sleep 4; pid=$(pgrep -f 'FileManager.app/FileManager' | head -1)
    if [ -z "$pid" ]; then stage "The app is not running"; else
      renice 15 -p "$pid" >/dev/null 2>&1; stage "cpu, KB, time: $(ps -o %cpu=,rss=,time= -p "$pid")"
      [ $n = 3 ] && limit 30 sample "$pid" 2 -file "$out/sample.txt" >/dev/null 2>&1
    fi
    limit 25 xcrun simctl io "$(device)" screenshot "$out/$n.png" >/dev/null 2>&1 || stage "No picture"
    ps -Aro %cpu=,rss=,comm= | head -4
  done
  limit 40 xcrun simctl spawn "$(device)" log show --last 1m --style compact --predicate 'process == "FileManager" AND messageType >= 16' 2>/dev/null | tail -n 200 > "$out/log.txt"
  cp "$HOME"/Library/Logs/DiagnosticReports/FileManager* "$out/" 2>/dev/null
  limit 20 xcrun simctl terminate "$(device)" "$bundle"; stage "Done"; exit 0;;
units)
  filters=(); while read -r item; do filters+=("$item"); done < <(scope FileManagerTests)
  [ ${#filters[@]} -gt 0 ] || { echo "No unit tests asked for."; exit 0; }
  mkdir -p build/units; fixture
  tests build/Units.xcresult 120 2000 "${filters[@]}" 2>&1 | tee build/units/xcodebuild.log | grep -E "Test (Case|Suite).*(passed|failed)|error:|\*\* "
  exit "${PIPESTATUS[0]}";;
walk)
  filters=(); while read -r item; do filters+=("$item"); done < <(scope FileManagerUITests)
  [ ${#filters[@]} -gt 0 ] || { echo "No tours asked for."; exit 0; }
  mkdir -p build/tour; fixture; guard build/tour
  # bash lets background commands ignore the interrupt that ends a recording: waiting for it never ended.
  perl -e '$SIG{INT}="DEFAULT"; exec @ARGV' xcrun simctl io "$(device)" recordVideo --codec h264 --force build/tour/tour.mp4 >/dev/null 2>&1 & recorder=$!
  ( n=0; while sleep 40; do pid=$(pgrep -f 'FileManager.app/FileManager' | head -1); [ -n "$pid" ] || continue; n=$((n + 1)); limit 25 sample "$pid" 1 -file "build/tour/busy-$n.txt"; done ) >/dev/null 2>&1 & helpers+=($!)
  # The limit lies below that of the step, so that what there is can still be read out.
  tests build/Tour.xcresult "${FM_TEST_SECONDS:-600}" 1900 "${filters[@]}" > build/tour/xcodebuild.log 2>&1; status=$?
  stage "Walk ended: $status"; grep -E "TOUR|error:|Test Case|\*\* " build/tour/xcodebuild.log | cut -c1-260 | tail -80
  kill -INT "$recorder" 2>/dev/null; for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$recorder" 2>/dev/null || break; sleep 1; done; kill -9 "$recorder" 2>/dev/null
  limit 100 xcrun xcresulttool export attachments --path build/Tour.xcresult --output-path build/tour/pictures; exit $status;;
esac
