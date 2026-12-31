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
# The selected methods must actually run. xcodebuild can exit successfully for an
# empty or stale selection; preserve its summary and fail closed on that outcome.
expected_count() {
  python3 scripts/simulator-matrix.py --expected "$1" "$(tr -d '\r\n' < scripts/tour-scope.txt)"
}
record_summary() { # bundle, output folder, expected methods
  local bundle=$1 out=$2 expected=$3
  [ -d "$bundle" ] || { stage "No test result bundle"; return 1; }
  limit 75 xcrun xcresulttool get test-results summary --path "$bundle" > "$out/summary.json" || return 1
  python3 - "$out/summary.json" "$expected" <<'PY_SUMMARY'
import json, sys
with open(sys.argv[1]) as f:
    result = json.load(f)
count = result.get("totalTestCount")
if count is None:
    if not any(key in result for key in ("passedTests", "failedTests", "skippedTests")):
        raise SystemExit("Simulator result has no test counts")
    count = sum(result.get(key, 0) for key in ("passedTests", "failedTests", "skippedTests"))
expected = int(sys.argv[2])
print(f"{count} tests recorded for {expected} selected methods")
if count < expected:
    raise SystemExit("Not all selected tests ran")
if result.get("failedTests", 0):
    raise SystemExit("Simulator reports failed tests")
PY_SUMMARY
}
tests() { # result bundle, seconds for a test, seconds in all, filters
  local bundle=$1 each=$2 all=$3 run; shift 3; rm -rf "$bundle"
  run=$(find "$products" -maxdepth 1 -name '*.xctestrun' | head -1)
  limit "$all" xcodebuild test-without-building -xctestrun "$run" -destination "platform=iOS Simulator,id=$(device)" -resultBundlePath "$bundle" \
    -parallel-testing-enabled NO -collect-test-diagnostics never -test-timeouts-enabled YES \
    -default-test-execution-time-allowance "$each" -maximum-test-execution-time-allowance "$each" "$@"
}
# The test website. Tests begin only when it answers: a request before that says nothing about the app.
fixture() { # folder for its log
  python3 Tests/Fixtures/server.py --port 8765 --bind 127.0.0.1 --directory Tests/Fixtures > "$1/fixture.log" 2>&1 & helpers+=($!)
  for _ in $(seq 15); do
    curl --noproxy '*' -sf --head --max-time 2 http://127.0.0.1:8765/browser-controls/first >/dev/null && return 0
    sleep 1
  done
  stage "The test website does not answer"; tail -20 "$1/fixture.log"; return 1
}
# An app that takes all the memory takes the Mac and every log with it: it is written down and ended before that.
crashes() { # folder: the system's reports of every crash of the app in the last hour
  sleep 5; mkdir -p "$1/crashes"
  find ~/Library/Logs/DiagnosticReports -name 'FileManager*' -mmin -60 -exec cp {} "$1/crashes/" \; 2>/dev/null; rmdir "$1/crashes" 2>/dev/null || true
}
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
# The Mac's own apps and services take processor and memory from the simulator and the tests, and none is needed here.
# They are switched off for this login; what comes back or refuses is frozen. Only ever on GitHub's throwaway Mac.
# Before the simulator starts: it has processes with the same names. Left alone: Finder, Dock, the window server, logs,
# crash reports, networking, signing, and everything of Xcode.
quiet() { # folder for its log
  [ "${GITHUB_ACTIONS:-}" = true ] || return 0
  local out=$1 me name left waiting=; me=$(id -u); mkdir -p "$out"
  ps -Aro %cpu=,rss=,comm= | sed 's|/.*/||' | sort -k2 -rn | head -60 > "$out/mac-before.txt"
  for name in News Stocks Weather Tips Photos Music TV Podcasts Books Mail Messages FaceTime Calendar Reminders Notes Maps Home Freeform Shortcuts Siri "App Store" "System Settings" Safari "Google Chrome" "Microsoft Edge" Firefox OneDrive; do pkill -x "$name"; done
  # Services of the system for the person at the Mac: photos, mail, cloud, Siri, suggestions, news, games, updates, widgets.
  local names='photoanalysisd|mediaanalysisd|photolibraryd|cloudphotod|cloudd|bird|assistantd|assistant_service|siriactionsd|siriinferenced|siriknowledged|sirittsd|corespeechd|suggestd|knowledge-agent|knowledgeconstructiond|spotlightknowledged|corespotlightd|parsecd|parsec-fbf|duetexpertd|contextstored|triald|newsd|weatherd|stocksd|tipsd|gamed|homed|remindd|calaccessd|CalendarAgent|maild|icloudmailagent|imagent|callservicesd|identityservicesd|passd|walletd|financed|healthd|fitcored|amsengagementd|amsaccountsd|AMPLibraryAgent|AMPDevicesAgent|promotedcontentd|adprivacyd|ScreenTimeAgent|UsageTrackingAgent|familycircled|findmylocateagent|searchpartyuseragent|routined|sharingd|rapportd|chronod|NotificationCenter|ControlCenter|WallpaperAgent|softwareupdated|SoftwareUpdateNotificationManager|appstoreagent|appstored|mdworker_shared|mds_stores|BiomeAgent|biomesyncd|proactived|intelligenceplatformd|modelcatalogd|generativeexperiencesd|translationd|textunderstandingd'
  launchctl list | awk 'NR>1{print $3}' | grep -E '^com[.]apple[.]' | grep -Ei "($names|photo|siri|news|weather|stocks|tips|gamed|homed|remind|calendar|icloud|cloudd|suggest|knowledge|parsec|triald|screentime|wallpaper|notificationcenter|controlcenter|chronod|amsengagement|promotedcontent|biome|spotlight)" \
    | grep -Eiv 'xcode|dt[.]|coresimulator|security|trust' | sort -u > "$out/mac-labels.txt"
  while read -r name; do ( limit 10 launchctl disable "gui/$me/$name"; limit 10 launchctl bootout "gui/$me/$name" ) </dev/null >> "$out/mac-off.txt" 2>&1 & waiting="$waiting $!"; done < "$out/mac-labels.txt"
  # Only these: a bare "wait" could wait for the log of this very script.
  [ -z "$waiting" ] || wait $waiting
  left=$(ps -Ao pid=,comm= | awk '{pid=$1; $1=""; sub(/.*\//,""); sub(/^ /,""); print pid, $0}' | grep -E "^[0-9]+ ($names)\$" | awk '{print $1}')
  for name in $left; do sudo -n kill -STOP "$name" 2>/dev/null && ps -o pid=,comm= -p "$name" >> "$out/mac-frozen.txt"; done
  ps -Aro %cpu=,rss=,comm= | sed 's|/.*/||' | sort -k2 -rn | head -60 > "$out/mac-after.txt"
  stage "Built-in apps and services: $(wc -l < "$out/mac-labels.txt" | tr -d ' ') switched off, $(cat "$out/mac-frozen.txt" 2>/dev/null | wc -l | tr -d ' ') frozen, $(memory_pressure -Q | tail -1)"
}
# A fresh iPad starts every widget of every app at once, about 30 of them: over 5 GB, on a Mac with 7. No picture needs
# them. Their host is frozen the moment it appears (ended, it would only be started again), and what it had begun is ended.
nowidgets() {
  mkdir -p build/look/0-boot
  nohup bash -c 'end=$((SECONDS + 21000)); while [ $SECONDS -lt $end ]; do
      for pid in $(pgrep -x chronod); do case "$(ps -o state= -p "$pid")" in T*) ;; *) kill -STOP "$pid" 2>/dev/null || sudo kill -STOP "$pid"; echo "$(date -u +%H:%M:%S) froze chronod $pid";; esac; done
      # Ads, mail, home, reminders, suggestions and knowledge indexing kept a Mac at a load of 500 for 20 minutes.
      for name in amsengagementd promotedcontentd maild icloudmailagent homed remindd suggestd spotlightknowledged spotlightknowledged.updater photoanalysisd BackgroundShortcutRunner \
                  siriactionsd siriinferenced calaccessd routined fitcored healthd gamed parsecd ImagePlaygroundPosterExtension PridePosterExtension PhotosPosterProvider WeatherPoster AegirPoster EmojiPosterExtension MercuryPosterExtension ExtragalacticPoster Unity2025Poster UnityPoster GradientPosterExtension CollectionsPoster ShortcutsTopHitsExtension MessagesActionExtension; do
        for pid in $(pgrep -f "/$name( |\$)"); do case "$(ps -o state=,command= -p "$pid")" in T*) ;; *simruntime*|*CoreSimulator*) kill -STOP "$pid" 2>/dev/null && echo "$(date -u +%H:%M:%S) froze $name $pid";; esac; done; done
      pkill -9 -f "simruntime/.*/PlugIns/.*[.]appex/" && echo "$(date -u +%H:%M:%S) ended widgets"
      sleep 1; done' > build/look/0-boot/widgets.txt 2>&1 &
}
helpers=(); trap '[ ${#helpers[@]} -eq 0 ] || kill "${helpers[@]}" 2>/dev/null' EXIT

# On the reserved bench the simulator was booted before the build. Install and
# launch the *actual* just-built app explicitly: this verifies startup and
# saves visual evidence even if XCTest's separate UI service stalls. No owner
# data: the debug argument creates a new temporary synthetic library.
restart_simulator() { # on the same Mac: what hangs there is mostly the simulator, not the app
  stage "Restarting the simulator"; limit 60 xcrun simctl shutdown "$(device)" || true
  limit 120 xcrun simctl boot "$(device)" || true
  limit 420 xcrun simctl bootstatus "$(device)" -b | tail -1; calm "Simulator again" 150
}
again() { # part, status, log: a run in which no test ever began is done once more, with a restarted simulator
  [ "$2" = 142 ] && [ -z "${FM_AGAIN:-}" ] && ! grep -q "Test Case" "$3" || return 0
  stage "No test began"; [ ${#helpers[@]} -eq 0 ] || kill "${helpers[@]}" 2>/dev/null
  cp "$3" "${3%.log}-first.log"; restart_simulator; FM_AGAIN=1 exec bash scripts/tour.sh "$1"
}
bench_smoke() {
  local app bundle launched pid try
  app="$products/Debug-iphonesimulator/FileManager.app"
  [ -d "$app" ] || { stage "Built simulator app missing"; return 1; }
  bundle=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Info.plist") || return 1
  limit 180 xcrun simctl install "$(device)" "$app" || { stage "Simulator app install failed"; return 1; }
  limit 30 xcrun simctl get_app_container "$(device)" "$bundle" app >/dev/null || return 1
  limit 20 xcrun simctl ui "$(device)" appearance light || true
  # The build kept the Mac fully busy: the first start right after it can take minutes.
  calm "After the build" 150; launched=
  for try in 1 2; do
    launched=$(limit 180 xcrun simctl launch --terminate-running-process "$(device)" "$bundle" --look-ui-fixture --still-ui) && break
    stage "Built app launch, try $try: no answer; load $(sysctl -n vm.loadavg)"; launched=
    limit 35 xcrun simctl io "$(device)" screenshot "build/log/smoke-failed-$try.png" || true
    limit 40 xcrun simctl spawn "$(device)" log show --last 4m --style compact --predicate 'eventMessage CONTAINS "filemanager" OR process == "FileManager"' 2>&1 | tail -400 > "build/log/smoke-failed-$try.log" || true
    [ $try = 1 ] || continue
    restart_simulator
  done
  [ -n "$launched" ] || { stage "Built app launch failed"; return 1; }
  printf '%s\n' "$launched"; pid=${launched##*: }; sleep 8
  if ! [[ "$pid" =~ ^[0-9]+$ ]] || ! kill -0 "$pid" 2>/dev/null; then
    stage "Built app stopped before startup screenshot"
    limit 40 xcrun simctl spawn "$(device)" log show --last 1m --style compact --predicate 'process == "FileManager"' > build/log/smoke.log 2>&1 || true
    return 1
  fi
  ps -o %cpu=,rss=,time= -p "$pid" > build/log/smoke-load.txt
  limit 35 xcrun simctl io "$(device)" screenshot build/log/smoke-light.png || stage "Light screenshot unavailable"
  if limit 20 xcrun simctl ui "$(device)" appearance dark; then
    sleep 3; limit 35 xcrun simctl io "$(device)" screenshot build/log/smoke-dark.png || stage "Dark screenshot unavailable"
  fi
  limit 20 xcrun simctl ui "$(device)" appearance light || true
  limit 25 xcrun simctl spawn "$(device)" log show --last 1m --style compact --predicate 'process == "FileManager" AND messageType >= 16' > build/log/smoke.log 2>&1 || true
  limit 20 xcrun simctl terminate "$(device)" "$bundle" || true
  stage "Built app startup smoke complete"
}

[ "${1:-}" != quiet ] || { sudo mdutil -a -i off >/dev/null 2>&1; quiet build/look/0-boot; exit 0; }

# Places 1 and 2 are the Mac without a simulator: core tests, and "checks <steps of scripts/check.py>", which arrive here.
case ${BENCH_PREFIX:-} in bench|bench/slot2)
  case ${1:?part} in
  build) mkdir -p build/log; pkill -f 'froze chronod'; limit 90 xcrun simctl shutdown all; pkill -x Simulator; stage "No simulator on this Mac: $(xcrun simctl list devices booted | grep -c Booted) running" | tee build/log/build.log; exit 0;;
  units) mkdir -p build/units; python3 -m pip install -q --break-system-packages -r WindowsRecovery/requirements.txt tree-sitter tree-sitter-swift > build/units/pip.log 2>&1
    # The recovery tool refuses links, and /var is one; "timeout" and ffmpeg do not come with macOS.
    export TMPDIR; TMPDIR=$(cd "${TMPDIR:-/tmp}" && pwd -P); export PATH="$PWD/build/tools:$PATH" HOMEBREW_NO_AUTO_UPDATE=1; mkdir -p build/tools
    command -v timeout >/dev/null || brew install coreutils >> build/units/pip.log 2>&1
    command -v timeout >/dev/null || ln -sf "$(command -v gtimeout)" build/tools/timeout
    ! grep -q repeatmovie scripts/tour-scope.txt || command -v ffmpeg >/dev/null || brew install ffmpeg >> build/units/pip.log 2>&1
    limit 3000 python3 scripts/check.py --only "$(tr -d '\r\n' < scripts/tour-scope.txt)" > build/units/checks.log 2>&1; status=$?; sed -n '/=== Summary/,$p' build/units/checks.log; exit $status;;
  *) echo "This Mac has no simulator" >&2; exit 2;;
  esac;;
esac

case ${1:?part} in
build)
  mkdir -p build/log; stage "Building" | tee build/log/build.log
  xcodebuild build-for-testing -project FileManager.xcodeproj -scheme FileManager -configuration Debug -destination 'generic/platform=iOS Simulator' ARCHS=arm64 \
    -derivedDataPath build/TestDerivedData -clonedSourcePackagesDirPath build/DerivedData/SourcePackages CODE_SIGNING_ALLOWED=NO >> build/log/build.log 2>&1
  status=$?; stage "Build ended: $status" | tee -a build/log/build.log
  grep -E '(error|fatal error):' build/log/build.log | sort -u | cut -c1-300 | head -40
  if [ "$status" = 0 ] && [ -s build/device.txt ]; then
    # Evidence only: the tests decide. A build that succeeded is never thrown away for it.
    bench_smoke 2>&1 | tee -a build/log/smoke-steps.txt; echo "startup check: ${PIPESTATUS[0]}" | tee -a build/log/smoke-steps.txt
  fi
  exit "$status";;
boot)
  # The owner's size; the 13-inch screen has a third more to draw on a Mac without a real graphics card.
  out=build/look/0-boot; mkdir -p $out; exec > >(tee "$out/steps.txt") 2>&1
  sysctl -n hw.memsize hw.ncpu; sudo mdutil -a -i off >/dev/null 2>&1; quiet "$out"; calm "Mac" 300
  FM_SIM_SIZE=11-inch bash scripts/simulator-device.sh > build/device.txt; stage "Starting the simulator $(device)"; nowidgets
  # Boot before the first test/build round; bootstatus is authoritative even if already booted.
  limit 120 xcrun simctl boot "$(device)" || stage "Boot request returned nonzero; verifying state"
  if ! limit 600 xcrun simctl bootstatus "$(device)" -b | tail -2; then stage "Simulator did not complete boot"; exit 1; fi
  stage "Started"; calm "Simulator" 780; ps -Aro %cpu=,rss=,comm= | sed 's|/.*/||' | sort -k2 -rn > "$out/processes.txt"
  if ! limit 100 xcrun simctl io "$(device)" screenshot "$out/empty.png"; then stage "Simulator did not produce a home-screen picture"; exit 1; fi
  stage "Picture of the home screen: ready"
  cat "$out/widgets.txt" | tail -20; app=$(find "$products" -maxdepth 2 -name FileManager.app 2>/dev/null | head -1); [ -n "$app" ] || { sort -k2 -rn "$out/processes.txt" | head -20; exit 0; }
  limit 240 xcrun simctl install "$(device)" "$app" || { stage "Simulator app install failed"; exit 1; }
  stage "Installed"; calm "Installed" 180; exit 0;;
look)
  # look <name> <argument ...>: the app alone, from plain to everything, each in its own step: the last one that saved its folder was harmless.
  out=build/look/$2; mkdir -p "$out"; exec > >(tee "$out/steps.txt") 2>&1; shift 2
  app=$(find "$products" -maxdepth 2 -name FileManager.app | head -1); bundle=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$app/Info.plist")
  fixture "$out" || exit 1; guard "$out"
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
  mkdir -p build/units; fixture build/units || exit 1; expected=$(expected_count FileManagerTests) || exit 2
  tests build/Units.xcresult 120 2000 "${filters[@]}" -skip-testing:FileManagerTests/DetectionTests/testChallengeScriptsRunInWebKit 2>&1 | tee build/units/xcodebuild.log | grep -E "Test (Case|Suite).*(passed|failed)|error:|\*\* "
  status=${PIPESTATUS[0]}; again units "$status" build/units/xcodebuild.log; [ "$status" = 0 ] || crashes build/units; record_summary build/Units.xcresult build/units "$expected" || { [ "$status" != 0 ] || status=1; }
  exit "$status";;
walk)
  filters=(); while read -r item; do filters+=("$item"); done < <(scope FileManagerUITests)
  [ ${#filters[@]} -gt 0 ] || { echo "No tours asked for."; exit 0; }
  mkdir -p build/tour; fixture build/tour || exit 1; guard build/tour; expected=$(expected_count FileManagerUITests) || exit 2
  # bash lets background commands ignore the interrupt that ends a recording: waiting for it never ended.
  perl -e '$SIG{INT}="DEFAULT"; exec @ARGV' xcrun simctl io "$(device)" recordVideo --codec h264 --force build/tour/tour.mp4 >/dev/null 2>&1 & recorder=$!
  ( n=0; while sleep 40; do pid=$(pgrep -f 'FileManager.app/FileManager' | head -1); [ -n "$pid" ] || continue; n=$((n + 1)); limit 25 sample "$pid" 1 -file "build/tour/busy-$n.txt"; done ) >/dev/null 2>&1 & helpers+=($!)
  # The two real folder-color journeys repeatedly receive XCTest's 60-second
  # context-menu animation-completion timeout even when the menu is settled.
  # Keep its normal animation/idleness checks, but allow these exact standalone
  # selectors enough time to complete their actual reopen and final assertions.
  each=${FM_TEST_SECONDS:-600}
  if [ -z "${FM_TEST_SECONDS:-}" ] && [ "${#filters[@]}" -eq 1 ]; then
    case "${filters[0]}" in
      -only-testing:FileManagerUITests/ExplorerControlDesignUITests/testFolderColorCancelThenReopenKeepsDefaultOnRenamedEmptyFolder|\
      -only-testing:FileManagerUITests/ExplorerControlDesignUITests/testFolderColorApplyThenReopenAndResetOnRenamedEmptyFolder) each=900;;
    esac
  fi
  # The limit lies below that of the step, so that what there is can still be read out.
  tests build/Tour.xcresult "$each" 1900 "${filters[@]}" > build/tour/xcodebuild.log 2>&1; status=$?
  stage "Walk ended: $status"; grep -E "TOUR|error:|Test Case|\*\* " build/tour/xcodebuild.log | cut -c1-260 | tail -80
  kill -INT "$recorder" 2>/dev/null; for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$recorder" 2>/dev/null || break; sleep 1; done; kill -9 "$recorder" 2>/dev/null
  again walk "$status" build/tour/xcodebuild.log
  [ "$status" = 0 ] || crashes build/tour
  limit 100 xcrun xcresulttool export attachments --path build/Tour.xcresult --output-path build/tour/pictures
  record_summary build/Tour.xcresult build/tour "$expected" || { [ "$status" != 0 ] || status=1; }
  exit "$status";;
esac
