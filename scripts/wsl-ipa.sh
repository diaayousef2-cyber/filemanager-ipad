#!/bin/bash
# Builds the installable IPA in WSL, without a Mac: Release, optimized, Apple's iOS 27.1 SDK, minimum iOS 27.0.
# From Git Bash in the project folder (steps, times and limits: audit/TESTING-GUIDE.txt, A9):
#     bash scripts/wsl-ipa.sh                      # the working tree -> build/FileManager-wsl.ipa
#     bash scripts/wsl-ipa.sh --commit 5632f48     # a commit -> build/FileManager-wsl-5632f48.ipa, to compare with GitHub
# Needs what wsl-compile.sh needs, and ~/apple-build/ipa/tools (cmake, ninja, rcodesign).
# Only a Mac can compile the asset catalog. Its result and the icons come from the last IPA built by GitHub, and only
# while their source is still the same. Everything else comes from the source and the pinned libraries.
set -uo pipefail
if [[ "$(uname -s)" != Linux ]]; then
  cd "$(dirname "$0")/.." || exit 2
  # The IPA GitHub built, and the commit it was built from. Change both together.
  reference=build/FileManager-3.0-untested.ipa; built=5632f48
  export GIT_OPTIONAL_LOCKS=0
  parts=(App Extractor Packages/FileManagerCore project.yml Tests/ArchiveFuzz.c scripts/package-ipa.py scripts/ipa-entitlements.py scripts/prepare-archives.py scripts/wsl-ipa.py)
  assets=(App/Resources/Assets.xcassets)
  [ -f "$reference" ] || { echo "Missing: $reference (the IPA from GitHub with the compiled icons)."; exit 2; }
  mkdir -p build || exit 2
  snapshot=$(mktemp "build/wsl-ipa-source.XXXXXXXX.tar") || exit 2
  trap 'rm -f -- "$snapshot"' EXIT
  if [ "${1:-}" = --commit ]; then
    commit=$(git rev-parse --short "${2:?}^{commit}") || exit 2; name=FileManager-wsl-$commit.ipa
    git diff --quiet $built "$commit" -- "${assets[@]}" || { echo "The app icon changed since $built: $reference cannot supply it. Build once on GitHub first."; exit 4; }
    git -c core.autocrlf=false archive --format=tar -o "$snapshot" "$commit" "${parts[@]:0:5}" scripts/package-ipa.py scripts/ipa-entitlements.py scripts/prepare-archives.py || exit 2
    tar --force-local -rf "$snapshot" scripts/wsl-ipa.py || exit 2
  else
    name=FileManager-wsl.ipa
    git diff --quiet $built -- "${assets[@]}" && [ -z "$(git ls-files --others -- "${assets[@]}")" ] ||
      { echo "The app icon changed since $built: $reference cannot supply it. Build once on GitHub first."; exit 4; }
    tar --force-local --exclude=.DS_Store --exclude=__pycache__ --exclude=.build -cf "$snapshot" "${parts[@]}" || exit 2
  fi
  here=$(pwd -W); here="/mnt/$(echo "${here:0:1}" | tr A-Z a-z)${here:2}"
  export MSYS_NO_PATHCONV=1
  wsl.exe -d Ubuntu -- bash "$here/scripts/wsl-ipa.sh" "$here" "$name" "$reference" "$here/$snapshot"; exit $?
fi

# Acquire the real lock BEFORE replacing the shell's running copy. Its fd survives exec.
if [[ "$0" != "$HOME/apple-build/ipa/run.sh" ]]; then
  mkdir -p "$HOME/apple-build/ipa" || exit 2
  exec 8>"$HOME/apple-build/ipa/lock"
  flock -n 8 || { echo "Another IPA build is running."; exit 3; }
  cp "$0" "$HOME/apple-build/ipa/run.sh" || exit 2
  exec bash "$HOME/apple-build/ipa/run.sh" "$@"
fi
project=$1; name=$2; reference=$project/$3
D=~/apple-build; W=$D/ipa; T=$W/tree; O=$W/out; LOG=$W/ipa.log; . $D/env.sh; export TMPDIR=$D/tmp
XC=~/.config/xtool/components; DEV=$XC/xcode/Xcode.app/Contents/Developer
SDK=$DEV/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS27.1.sdk
SWIFTLIB=$DEV/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift; RT=$DEV/Toolchains/XcodeDefault.xctoolchain/usr/lib/clang/21
LD=$XC/darwin-toolchain/bin/ld64.lld  # xtool's: the Swift toolchain's own linker does not know the iOS 27 SDK
export PATH=$W/tools/cmake/bin:$W/tools:$PATH
stop() { echo "STOPPED: $1"; exit 1; }
step() { echo "$(printf '%4d' $SECONDS) s  $1"; }
# Direct invocation of this internal copy is unsupported; an inherited fd proves admission.
if ! { true >&8; } 2>/dev/null; then echo "Use scripts/wsl-ipa.sh"; exit 2; fi
mkdir -p $O $T $TMPDIR; : > $LOG
rm -rf $W/tree.new; mkdir $W/tree.new; tar xf "${4:?separate source snapshot required}" -C $W/tree.new || exit 2
# Windows checks some text files out with CRLF; the repository and GitHub have LF.
grep -rlIU $'\r$' $W/tree.new | tr '\n' '\0' | xargs -0 -r sed -i 's/\r$//'
rsync -rc --delete --exclude=/build $W/tree.new/ $T/ || exit 2; rm -rf $W/tree.new || exit 2

# 1. The libraries must be the versions the project names.
pin() { python3 -c 'import runpy, sys; print(runpy.run_path(sys.argv[1])[sys.argv[2]])' $T/scripts/prepare-archives.py "$1"; }
grep -q 'revision: b6c74182c7b73b497b0072ac6730a290508881ec' $T/project.yml || stop "the project uses another VLCKit; put its zip into deps/vlc.zip, then change this line and the next."
[ "$(sha256sum < $D/deps/vlc.zip | cut -c1-64)" = 0b64fb3008c1a4d8d8733d96e3ac726522fc814a4f026a0b1ac94bbd7bb4533d ] || stop "deps/vlc.zip is not the expected VLCKit."
[ "$(sha256sum < $D/deps/la.tar.gz | cut -c1-64)" = "$(pin SHA256)" ] || stop "deps/la.tar.gz is not the libarchive the project uses."
[ "$(git -C $D/deps/wrapper rev-parse HEAD)" = "$(pin WRAPPER_COMMIT)" ] && [ -z "$(git -C $D/deps/wrapper status --porcelain -- Sources)" ] || stop "deps/wrapper is not the libarchive-swift the project uses."
[ -d $W/fw/VLCKit.framework ] || { mkdir -p $W/fw $W/unzip; unzip -q $D/deps/vlc.zip 'VLCKit.xcframework/ios-arm64/VLCKit.framework/*' -d $W/unzip && mv $W/unzip/VLCKit.xcframework/ios-arm64/VLCKit.framework $W/fw/; } || stop "VLCKit could not be unpacked."
python3 $T/Extractor/scripts/prepare-python.py >> $LOG 2>&1 || stop "Python could not be prepared, see $LOG"
PYKIT=$T/build/Dependencies/python/Python.xcframework/ios-arm64

# 2. libarchive, as prepare-archives.py builds it (kept until its version or its options change; the first time 2 minutes).
OPTIONS=$(python3 -c 'import runpy, sys; print(" ".join(runpy.run_path(sys.argv[1])["build_options"]()))' $T/scripts/prepare-archives.py)
if [ "$(cat $W/la-build/stamp 2>/dev/null)" != "$(pin SHA256) $OPTIONS" ]; then
  rm -rf $W/la $W/la-build; mkdir -p $W/la; tar xzf $D/deps/la.tar.gz -C $W/la --strip-components=1
  # libarchive gives an unknown clang the options of the Linux linker; Apple's clang it knows.
  cmake -S $W/la -B $W/la-build -G Ninja -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT=$SDK -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=18.0 \
    -DZLIB_LIBRARY=$SDK/usr/lib/libz.tbd -DZLIB_INCLUDE_DIR=$SDK/usr/include $OPTIONS -DCMAKE_C_COMPILER=$D/swift/usr/bin/clang \
    -DCMAKE_C_COMPILER_ID=AppleClang -DCMAKE_C_COMPILER_ID_RUN=1 -DCMAKE_C_COMPILER_VERSION=21.0.0 -DCMAKE_C_STANDARD_COMPUTED_DEFAULT=17 -DCMAKE_C_EXTENSIONS_COMPUTED_DEFAULT=ON \
    -DCMAKE_C_COMPILER_TARGET=arm64-apple-ios18.0 -DCMAKE_C_FLAGS="-resource-dir $RT" -DCMAKE_EXE_LINKER_FLAGS="--ld-path=$LD -mlinker-version=1200" \
    -DCMAKE_AR=$D/swift/usr/bin/llvm-ar -DCMAKE_RANLIB=$D/swift/usr/bin/llvm-ranlib -DCMAKE_INSTALL_NAME_TOOL=/bin/true >> $LOG 2>&1 &&
  nice cmake --build $W/la-build --target archive_static --parallel 4 >> $LOG 2>&1 || stop "libarchive did not compile, see $LOG"
  echo "$(pin SHA256) $OPTIONS" > $W/la-build/stamp
fi
step "libraries ready"

# Two Swift builds inside WSL at once need more memory than it has: the lock shared with wsl-compile.sh; build/wsl-ipa-busy tells Windows.
busy=$project/build/wsl-ipa-busy; trap 'rm -f "$busy"' EXIT
exec 9> $D/lock; flock -n 9 || { echo "Waiting: another compile runs in WSL."; flock 9; }
touch "$busy"

# 3. C and Swift, optimized. The flags Xcode uses for Release; packages in their own language mode and minimum version.
rm -f $O/obj/*.o; mkdir -p $O/{obj,mods,cg,ca}
cp $T/Packages/FileManagerCore/Sources/CGuard/include/*.h $O/cg/; echo 'module CGuard { header "CGuard.h" export * }' > $O/cg/module.modulemap
cp $W/la/libarchive/{archive,archive_entry}.h $O/ca/; echo 'module CArchive { header "archive.h" header "archive_entry.h" export * }' > $O/ca/module.modulemap
for source in $T/Packages/FileManagerCore/Sources/CGuard/*.c $(find $T/App $T/Extractor/App -name '*.c'); do
  clang -target arm64-apple-ios27.0 -isysroot $SDK -resource-dir $RT -Os -F $PYKIT -I $O/cg -c "$source" -o "$O/obj/$(basename "$source" .c)-c.o" >> $LOG 2>&1 || stop "$(basename "$source") did not compile, see $LOG"
done
[ -z "$(find $T/App $T/Extractor/App -name '*.m' -o -name '*.mm' -o -name '*.cpp' -o -name '*.metal' -o -name '*.xcstrings' -o -name '*.strings')" ] || stop "the app has a kind of source file this script does not know."
: > $O/key
swift_module() { # name, minimum iOS, then extra compiler flags; the sources come on standard input
  local name=$1 minimum=$2 out=$O/obj/$1; shift 2; mkdir -p $out; sort > $out/files
  # A module is compiled again only when a source, an option or a module before it changed.
  local key; key=$( { echo "$(cat $O/key) $name $minimum $* $(swiftc --version 2>/dev/null)"; declare -f swift_module; tr '\n' '\0' < $out/files | xargs -0 sha256sum; cat $O/cg/*.h $O/ca/*.h $T/Extractor/App/*.h; } | sha256sum)
  [ "$key" != "$(cat $out/stamp 2>/dev/null)" ] || { echo "$key" > $O/key; step "$name unchanged"; return; }
  mv $out/files $O/files; rm -rf $out; mkdir $out; mv $O/files $out/
  python3 - $out <<'P'
import json, sys
out = sys.argv[1]
table = {path: {"object": f"{out}/{number}-{path.split('/')[-1][:-6]}.o"} for number, path in enumerate(open(out + "/files").read().splitlines())}
json.dump(table, open(out + "/map.json", "w"))
P
  sed -i 's/.*/"&"/' $out/files
  (cd $out && nice swiftc -resource-dir $SWIFTLIB -Xcc -resource-dir -Xcc $D/swift/usr/lib/swift/clang -sdk $SDK -target arm64-apple-ios$minimum \
    -module-cache-path $W/cache -external-plugin-path "$XC/darwin-toolchain/plugins#$XC/darwin-toolchain/bin/OpenAppleMacrosServer" \
    -Xfrontend -enable-cross-import-overlays -no-color-diagnostics -O -whole-module-optimization -num-threads "${JOBS:-4}" -parse-as-library \
    -I $O/mods -I $O/cg -I $O/ca -F $W/fw -F $PYKIT -module-name $name -output-file-map map.json \
    -emit-module -emit-module-path $O/mods/$name.swiftmodule -c @files "$@") >> $LOG 2>&1 || { grep -E 'error:' $LOG | sort -u | head -20; tail -3 $LOG | cut -c1-300; stop "$name did not compile, see $LOG"; }
  echo "$key" > $out/stamp; echo "$key" > $O/key; step "$name compiled"
}
find $T/Packages/FileManagerCore/Sources/FileManagerCore -name '*.swift' | swift_module FileManagerCore 27.0 -swift-version 5 -DSWIFT_PACKAGE || exit 1
find $D/deps/wrapper/Sources -name '*.swift' | swift_module LibArchive 18.0 -swift-version 6 -DSWIFT_PACKAGE || exit 1
find $T/App $T/Extractor/App -name '*.swift' | swift_module FileManager 27.0 -swift-version 5 -strict-concurrency=complete -import-objc-header $T/Extractor/App/Bridging.h || exit 1
rm -f "$busy"; exec 9>&-

# 4. The program. The frameworks and the Swift libraries are named in the object files.
# VLCKit has a libarchive of its own (same version, but with bzip2 and iconv), and its functions are visible.
# Xcode's order puts VLCKit first, so the app uses those and takes only what is missing from ours. Same order here.
find $O/obj -name '*.o' | sort > $O/objects
$LD -arch arm64 -platform_version ios 27.0 27.1 -syslibroot $SDK -o $O/FileManager -filelist $O/objects -lz -weak_framework Python -framework VLCKit $W/la-build/libarchive/libarchive.a \
  -dead_strip -rpath @executable_path/Frameworks -headerpad 0x2000 -encryptable -fixup_chains -adhoc_codesign \
  -L $SWIFTLIB/iphoneos -L $SDK/usr/lib/swift -F $W/fw -F $PYKIT \
  -lobjc -lSystem $RT/lib/darwin/libclang_rt.ios.a > $W/link.log 2>&1 || { head -40 $W/link.log | cut -c1-400; stop "the program did not link, see $W/link.log"; }
sort $W/link.log | uniq -c | sort -rn | head -10 | cut -c1-300
step "program linked"

# 5. The app folder, the signature that carries the entitlements, the IPA, and the check of the result.
python3 $T/scripts/wsl-ipa.py assemble $T $W "$reference" $SDK || stop "the app folder is not complete."
app=$T/build/DerivedData/Build/Products/Release-iphoneos/FileManager.app
rcodesign sign --binary-identifier local.personal.filemanager --entitlements-xml-file $T/App/FileManager.entitlements $O/FileManager $app/FileManager >> $LOG 2>&1 || stop "the program could not be signed, see $LOG"
chmod 755 $app/FileManager
# Historical --commit packagers predate validation-before-publication: verify their output too.
FM_IPA_OUTPUT=$W/$name python3 $T/scripts/package-ipa.py && python3 $T/scripts/ipa-entitlements.py $W/$name || stop "the IPA is not complete."
python3 $T/scripts/wsl-ipa.py check $W/$name "$reference" $SDK || stop "the IPA is not good; it was not copied to build/."
cp $W/$name "$project/build/$name.part" && mv "$project/build/$name.part" "$project/build/$name" || stop "the IPA could not be copied."
step "Created build/$name"
