"""Package only the current built .app; preserve Unix modes and add notices."""
from pathlib import Path
import os
import stat
import zipfile

root = Path(__file__).resolve().parents[1]
# FM_DERIVED_DATA: a DerivedData folder elsewhere (a build volume with more space); packages stay in build/DerivedData.
derived = Path(os.environ.get("FM_DERIVED_DATA", root / "build/DerivedData"))
app = derived / "Build/Products/Release-iphoneos/FileManager.app"
destination = Path(os.environ.get("FM_IPA_OUTPUT", root / "build/FileManager-unsigned.ipa"))
pending = destination.with_suffix(".ipa.pending")
if not (app / "Info.plist").is_file() or not (app / "FileManager").is_file():
    raise SystemExit("Build output is incomplete; run build-ipa.sh on macOS first.")
try:
    with zipfile.ZipFile(pending, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=6) as archive:
        for item in sorted(app.rglob("*")):
            name = "Payload/FileManager.app/" + item.relative_to(app).as_posix()
            if item.is_symlink():
                info = zipfile.ZipInfo(name)
                info.create_system = 3
                info.external_attr = (stat.S_IFLNK | 0o777) << 16
                archive.writestr(info, os.readlink(item).encode())
            elif item.is_file():
                archive.write(item, name)
        for dependency in ("vlckit", "libarchive-swift"):
            checkout = root / "build/DerivedData/SourcePackages/checkouts" / dependency
            if dependency == "libarchive-swift" and (root / "build/Dependencies/libarchive-swift").is_dir():
                checkout = root / "build/Dependencies/libarchive-swift"
            notices = [p for p in checkout.glob("*") if p.is_file() and any(term in p.name.lower() for term in ("license", "copying", "notice"))]
            if not notices:
                raise SystemExit(f"Missing license notices for {dependency}; refusing incomplete packaging.")
            for notice in notices:
                archive.write(notice, f"Payload/FileManager.app/ThirdPartyNotices/{dependency}/{notice.name}")
            if dependency == "libarchive-swift" and (checkout / "FileManager-dependency.json").is_file():
                archive.write(checkout / "FileManager-dependency.json", "Payload/FileManager.app/ThirdPartyNotices/libarchive-swift/Build.json")
    pending.replace(destination)
finally:
    pending.unlink(missing_ok=True)
