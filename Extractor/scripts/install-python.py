#!/usr/bin/env python3
"""Xcode build phase: puts Python's library, the packages and fm_extract.py into the app.

iOS loads native code only from frameworks, so each extension module becomes one under Frameworks,
with a `.fwork` file in its old place that tells Python where it went (as BeeWare's own
`install_python` does; this one also leaves out what the app never uses and handles both
simulator architectures at once).
"""
from __future__ import annotations

import os
import plistlib
import shutil
import subprocess
from pathlib import Path

ROOT = Path(os.environ["PROJECT_DIR"])
APP = Path(os.environ["CODESIGNING_FOLDER_PATH"])
SOURCE = ROOT / "build/Dependencies/python"
KIT = SOURCE / "Python.xcframework"
SIMULATOR = os.environ["EFFECTIVE_PLATFORM_NAME"] == "-iphonesimulator"
SLICE = KIT / ("ios-arm64_x86_64-simulator" if SIMULATOR else "ios-arm64")
# Tests, editors, installers and desktop toolkits.
UNUSED = {"test", "idlelib", "ensurepip", "tkinter", "turtledemo", "venv", "pydoc_data", "_pyrepl", "curses", "lib2to3", "__phello__", "__pycache__", "site-packages"}
UNUSED_NATIVE = ("_test", "_ctypes_test", "xx", "_xx", "_remote_debugging", "_lsprof", "_dbm", "termios", "resource", "_interp")


def architectures() -> list[str]:
    present = [name for name in os.environ.get("ARCHS", "arm64").split() if (SLICE / f"lib-{name}").is_dir()]
    return present or ["arm64"]


def add_module(name: str, sources: list[Path], placeholder: Path) -> None:
    folder = APP / "Frameworks" / f"{name}.framework"
    folder.mkdir(parents=True)
    binary = folder / name
    if len(sources) == 1:
        shutil.copy(sources[0], binary)
    else:
        subprocess.run(["lipo", "-create", *map(str, sources), "-output", str(binary)], check=True)
    information = plistlib.loads((KIT / "build/iOS-dylib-Info-template.plist").read_bytes())
    information["CFBundleExecutable"] = name
    information["CFBundleIdentifier"] = f"{os.environ.get('PRODUCT_BUNDLE_IDENTIFIER', 'app')}.python.{name}".replace("_", "-")
    information["CFBundlePackageType"] = "FMWK"
    information["CFBundleSupportedPlatforms"] = ["iPhoneSimulator" if SIMULATOR else "iPhoneOS"]
    (folder / "Info.plist").write_bytes(plistlib.dumps(information))
    placeholder.write_text(f"Frameworks/{name}.framework/{name}\n")
    (folder / f"{name}.origin").write_text(str(placeholder.relative_to(APP)) + "\n")
    identity = os.environ.get("EXPANDED_CODE_SIGN_IDENTITY")
    if identity:
        subprocess.run(["/usr/bin/codesign", "--force", "--sign", identity, "--timestamp=none", str(folder)], check=True)


def main() -> None:
    if not KIT.is_dir():
        raise SystemExit("error: run Extractor/scripts/prepare-python.py first")
    root = APP / "python"
    shutil.rmtree(root, ignore_errors=True)
    version = next(path.name for path in (KIT / "lib").iterdir() if path.name.startswith("python3."))
    library = root / "lib" / version
    shutil.copytree(KIT / "lib" / version, library, ignore=lambda _, names: [name for name in names if name in UNUSED])
    places = [SLICE / f"lib-{name}" / version for name in architectures()]
    for place in places:
        for file in place.iterdir():
            if file.is_file():
                shutil.copy(file, library)
    native = library / "lib-dynload"
    native.mkdir(exist_ok=True)
    for old in (APP / "Frameworks").glob("*.framework"):
        if next(old.glob("*.origin"), None):
            shutil.rmtree(old)
    for module in sorted((places[0] / "lib-dynload").glob("*.so")):
        name = module.name.split(".")[0]
        if name.startswith(UNUSED_NATIVE):
            continue
        add_module(name, [place / "lib-dynload" / module.name for place in places], native / (module.name.removesuffix(".so") + ".fwork"))
    shutil.copytree(SOURCE / "packages", root / "packages")
    (root / "app").mkdir()
    shutil.copy(ROOT / "Extractor/fm_extract.py", root / "app")


if __name__ == "__main__":
    main()
