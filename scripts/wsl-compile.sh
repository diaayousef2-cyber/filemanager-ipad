#!/bin/bash
# Compiles the iPad app in WSL with Apple's SDK: the core and its tests, the archive library, the app and its unit tests.
# Nothing is linked or run. From Git Bash in the project folder:
#     bash scripts/wsl-compile.sh            # the working tree; prints every error once, about five minutes
#     bash scripts/wsl-compile.sh --no-tests
# Needs ~/apple-build in Ubuntu: swift/ (swift.org toolchain), libs/ (libncurses6), env.sh, deps/vlc.zip, deps/la
# (libarchive source), deps/wrapper (libarchive-swift), and Xcode 27.1 installed with "xtool xcode install --slim".
# Exit 0 only when everything compiled. Full log: ~/apple-build/app.log in Ubuntu.
set -u
if [[ "$(uname -s)" != Linux ]]; then
  cd "$(dirname "$0")/.." || exit 2
  mkdir -p build || exit 2
  snapshot=$(mktemp "build/wsl-source.XXXXXXXX.tar") || exit 2
  trap 'rm -f -- "$snapshot"' EXIT
  tar --force-local -cf "$snapshot" App Extractor/App Extractor/Tests Packages/FileManagerCore/Sources Packages/FileManagerCore/Tests Tests/App || exit 2
  here=$(pwd -W); here="/mnt/$(echo "${here:0:1}" | tr A-Z a-z)${here:2}"
  export MSYS_NO_PATHCONV=1
  wsl.exe -d Ubuntu -- bash "$here/scripts/wsl-compile.sh" "$here/$snapshot" "$@"; exit $?
fi
D=~/apple-build; H=$D/tree; O=$D/out; LOG=$D/app.log; . $D/env.sh; export TMPDIR=$D/tmp
exec 9> $D/lock; flock -n 9 || { echo "Another compile is running."; exit 3; }
# Only changed files get a new date.
rm -rf $D/tree.new || exit 2; mkdir -p $H $D/tree.new $O/{mods,core,arch,app,tests,coretests,fw,cg,ca} $TMPDIR
tar xf "$1" -C $D/tree.new || exit 2
rsync -rc --delete $D/tree.new/ $H/ || exit 2; rm -rf $D/tree.new || exit 2

XC=~/.config/xtool/components; DEV=$XC/xcode/Xcode.app/Contents/Developer; PLAT=$DEV/Platforms/iPhoneOS.platform/Developer
FLAGS=(-resource-dir $DEV/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift -Xcc -resource-dir -Xcc $D/swift/usr/lib/swift/clang
  -sdk $PLAT/SDKs/iPhoneOS27.1.sdk -target arm64-apple-ios27.0 -swift-version 5 -module-cache-path $O/cache
  -external-plugin-path "$XC/darwin-toolchain/plugins#$XC/darwin-toolchain/bin/OpenAppleMacrosServer"
  -Xfrontend -enable-cross-import-overlays -no-color-diagnostics -Onone -DDEBUG -enable-testing -enable-batch-mode -j "${JOBS:-6}"
  -parse-as-library -incremental -I $O/mods -I $O/cg -I $O/ca -F $O/fw)
cp $H/Packages/FileManagerCore/Sources/CGuard/include/*.h $O/cg/; echo 'module CGuard { header "CGuard.h" export * }' > $O/cg/module.modulemap
cp $D/deps/la/libarchive/{archive,archive_entry}.h $O/ca/; echo 'module CArchive { header "archive.h" header "archive_entry.h" export * }' > $O/ca/module.modulemap

compile() { # name, folder, then extra compiler flags; the sources come on standard input
  local name=$1 out=$2 start=$SECONDS; shift 2
  sort | sed 's/.*/"&"/' > $out/files
  python3 - $out <<'P'
import hashlib, json, sys
out = sys.argv[1]; table = {"": {"swift-dependencies": out + "/module.swiftdeps"}}
for line in open(out + "/files"):
    path = line.strip().strip('"'); base = out + "/" + path.split("/")[-1][:-6] + "-" + hashlib.md5(path.encode()).hexdigest()[:8]
    table[path] = {"object": base + ".o", "swift-dependencies": base + ".swiftdeps", "dependencies": base + ".d"}
json.dump(table, open(out + "/map.json", "w"))
P
  (cd $out && nice swiftc "${FLAGS[@]}" -module-name $name -output-file-map map.json -emit-module -emit-module-path $O/mods/$name.swiftmodule -c @files "$@") >> $LOG 2>&1
  local code=$?; echo "$name: $([ $code = 0 ] && echo ok || echo FAILED), $((SECONDS-start)) s, $(wc -l < $out/files) files"; return $code
}
: > $LOG; status=0
find $H/Packages/FileManagerCore/Sources/FileManagerCore -name '*.swift' | compile FileManagerCore $O/core &&
# The package's own tests build in Swift 6 mode; the package manager would make Bundle.module.
{ [ "${2:-}" = --no-tests ] || { echo 'import Foundation
extension Bundle { static var module: Bundle { .main } }' > $O/coretests/BundleModule.swift
  { find $H/Packages/FileManagerCore/Tests/FileManagerCoreTests -name '*.swift' -not -path '*/Fixtures/*'; echo $O/coretests/BundleModule.swift; } |
  compile FileManagerCoreTests $O/coretests -swift-version 6 -F $PLAT/Library/Frameworks -I $PLAT/usr/lib; }; } &&
find $D/deps/wrapper/Sources -name '*.swift' | compile LibArchive $O/arch &&
find $H/App $H/Extractor/App -name '*.swift' | compile FileManager $O/app -strict-concurrency=complete -import-objc-header $H/Extractor/App/Bridging.h &&
{ [ "${2:-}" = --no-tests ] || { find $H/Tests/App -name '*.swift'; echo $H/Extractor/Tests/DetectionTests.swift; } |
  compile FileManagerTests $O/tests -strict-concurrency=complete -F $PLAT/Library/Frameworks -I $PLAT/usr/lib; } || status=1
grep -E '^(/[^:]+:[0-9]+:[0-9]+|<unknown>:0): (error|fatal error): |^(error|fatal error): ' $LOG | sed "s#$H/##" | sort -u > $D/errors.txt
echo "errors: $(wc -l < $D/errors.txt)"; cut -c1-300 $D/errors.txt | head -80
[ $status = 0 ] || [ -s $D/errors.txt ] || tail -15 $LOG | cut -c1-300
exit $status
