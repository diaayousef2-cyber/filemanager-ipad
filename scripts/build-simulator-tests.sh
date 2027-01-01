#!/bin/bash
# Build the exact simulator test products once; shards unpack the same binaries.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
device_id=$(bash scripts/simulator-device.sh)
xcodebuild build-for-testing -project FileManager.xcodeproj -scheme FileManager -configuration Debug \
  -destination "platform=iOS Simulator,id=$device_id" -derivedDataPath build/TestDerivedData \
  -clonedSourcePackagesDirPath build/DerivedData/SourcePackages \
  -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=NO \
  2>&1 | tee build/simulator-build.log
products=build/TestDerivedData/Build/Products
python3 - "$products" <<'PY'
import json, pathlib, platform, subprocess, sys
products=pathlib.Path(sys.argv[1])
files=sorted(products.glob("*.xctestrun"))
if len(files)!=1:
    raise SystemExit(f"Expected one xctestrun from the FileManager scheme: got {len(files)}")
def out(*args): return subprocess.check_output(args,text=True).strip()
manifest={
  "commit":out("git","rev-parse","HEAD"),
  "xcode":out("xcodebuild","-version"),
  "sdk":out("xcrun","--sdk","iphonesimulator","--show-sdk-version"),
  "arch":platform.machine(),
  "xctestrun":files[0].name,
}
(products/"filemanager-test-build.json").write_text(json.dumps(manifest))
PY
# Tar preserves .app/.xctest executable modes and symlinks. The outer Actions
# artifact is uncompressed (this archive is already gzip-compressed).
tar -C build/TestDerivedData/Build -cf - Products | gzip -1 > build/SimulatorProducts.tar.gz
