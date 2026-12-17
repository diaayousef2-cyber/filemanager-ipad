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
python3 scripts/package-ipa.py
echo 'Created build/FileManager-unsigned.ipa — import into LiveContainer for signing.'
