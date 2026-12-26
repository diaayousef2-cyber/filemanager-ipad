#!/usr/bin/env python3
"""Downloads what Advanced Detection needs into build/Dependencies/python: Python for iOS (BeeWare's
Python-Apple-support) and the pure Python packages, at the versions and checksums of
Extractor/versions.json. Nothing is kept in the repository.

    python3 Extractor/scripts/prepare-python.py              # for the Xcode project
    python3 Extractor/scripts/prepare-python.py --packages   # only the packages (host tests)
"""
from __future__ import annotations

import hashlib
import json
import shutil
import sys
import tarfile
import tempfile
import urllib.request
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
OUT = ROOT / "build/Dependencies/python"
VERSIONS = json.loads((ROOT / "Extractor/versions.json").read_text(encoding="utf-8"))


def download(url: str, sha256: str, target: Path) -> None:
    digest = hashlib.sha256()
    with urllib.request.urlopen(url, timeout=120) as response, target.open("wb") as output:
        while piece := response.read(1 << 20):
            digest.update(piece)
            output.write(piece)
    if digest.hexdigest() != sha256:
        raise SystemExit("SHA-256 mismatch: " + url)


def packages(work: Path) -> None:
    folder = work / "packages"
    for name, item in VERSIONS["packages"].items():
        with urllib.request.urlopen(f"https://pypi.org/pypi/{name}/{item['version']}/json", timeout=60) as response:
            files = json.load(response)["urls"]
        address = next(file["url"] for file in files if file["filename"] == item["file"])
        wheel = work / item["file"]
        download(address, item["sha256"], wheel)
        with zipfile.ZipFile(wheel) as archive:
            for member in archive.namelist():
                parts = member.split("/")
                if ".." in parts or member.startswith("/") or "\\" in member:
                    raise SystemExit("Unexpected path in " + item["file"])
                # The packages themselves and their licenses; no scripts, manuals or shell completions.
                if parts[0].endswith(".data") or "__pyinstaller" in parts or member.endswith("/"):
                    continue
                if parts[0].endswith(".dist-info") and not any(word in parts[-1].lower() for word in ("license", "copying", "notice", "metadata")):
                    continue
                archive.extract(member, folder)
        wheel.unlink()


def framework(work: Path) -> None:
    item = VERSIONS["python"]
    archive = work / item["file"]
    download(f"https://github.com/beeware/Python-Apple-support/releases/download/{item['tag']}/{item['file']}", item["sha256"], archive)
    with tarfile.open(archive, "r:gz") as bundle:
        bundle.extractall(work, members=[member for member in bundle.getmembers() if member.name.startswith(("Python.xcframework/", "VERSIONS"))], filter="data")
    archive.unlink()


def main() -> None:
    only = "--packages" in sys.argv[1:]
    wanted = json.dumps(dict(VERSIONS, complete=not only), sort_keys=True)
    stamp = OUT / "stamp.json"
    if stamp.is_file() and stamp.read_text() in (wanted, json.dumps(dict(VERSIONS, complete=True), sort_keys=True)):
        print("Using the Python files already prepared")
        return
    OUT.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="python-", dir=OUT.parent) as temporary:
        work = Path(temporary) / "python"
        work.mkdir()
        packages(work)
        if not only:
            framework(work)
        (work / "stamp.json").write_text(wanted)
        shutil.rmtree(OUT, ignore_errors=True)
        shutil.move(str(work), OUT)
    print("Prepared Python in", OUT.relative_to(ROOT))


if __name__ == "__main__":
    main()
