#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ "$(uname -s)" != Darwin ]]; then
  echo 'Building an iOS IPA requires macOS and Xcode.' >&2; exit 1
fi
command -v xcodegen >/dev/null || { echo 'Install XcodeGen: brew install xcodegen' >&2; exit 1; }
python3 scripts/prepare-archives.py "$@"  # e.g. --no-fuzz without Homebrew llvm
python3 Extractor/scripts/prepare-python.py
xcodegen generate
# FM_DERIVED_DATA puts the build products on another volume (source packages stay in build/DerivedData).
DERIVED="${FM_DERIVED_DATA:-build/DerivedData}"
xcodebuild -project FileManager.xcodeproj -scheme FileManager -configuration Release \
  -sdk iphoneos -destination 'generic/platform=iOS' -derivedDataPath "$DERIVED" \
  -clonedSourcePackagesDirPath build/DerivedData/SourcePackages -jobs 4 \
  CODE_SIGNING_ALLOWED=NO build
# Signing tools take an app's wishes from the signature of its program file. Built without signing it has none, so the
# program alone gets an empty ("ad hoc") one that carries the entitlements: signed outside the bundle, which stays
# unsealed. It grants nothing by itself; tools that cannot keep the entitlements drop them and install the app as before.
program="$DERIVED/Build/Products/Release-iphoneos/FileManager.app/FileManager"
signing=$(mktemp -d); trap 'rm -rf "$signing"' EXIT
cp "$program" "$signing/FileManager"
codesign --force --sign - --timestamp=none --identifier local.personal.filemanager \
  --entitlements App/FileManager.entitlements "$signing/FileManager"
cp "$signing/FileManager" "$program"
python3 scripts/package-ipa.py
python3 scripts/ipa-entitlements.py build/FileManager-unsigned.ipa  # stops here if the IPA lacks them
echo 'Created build/FileManager-unsigned.ipa — import into LiveContainer for signing.'
