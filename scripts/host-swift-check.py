#!/usr/bin/env python3
"""Compile the platform-neutral core sources with the host Swift toolchain and run checks.

The iPad app cannot be built on Windows, but most of the core is plain Swift and C. This script
copies the core sources verbatim into a SwiftPM package in build/host-swift and builds:

- HostChecks: every pure rule (names, explorer, playback, stage, browser, shield, export ...),
  from Tests/Host/*.swift.
- MediaChecks: the stream demuxers and the MP4 muxer on the recorded streams, then on damaged copies
  of them (Tests/Host/Media*.swift). `MediaChecks mux in.ts out.mp4 [offsets]` joins one file.
- VaultChecks: the private library and the public store themselves, built against Apple's swift-crypto
  (the open-source CryptoKit), with differential fuzzing and simulated crashes at every step
  (Tests/Host/Vault*.swift). Runs as several processes at once.
- DownloadChecks: the download center and its engines from App/Downloads (all but the views and
  `+System`), against a local server with faults (Tests/Host/Download*.swift, download_server.py).
- PackageTests (only with --only tests): the core package's own XCTest files, those that need no Apple
  framework. `--filter Name` runs some of them.

Files are picked up by themselves:
- core: every .swift file under the core package. HostChecks and MediaChecks use all of them except
  NEEDS_CRYPTO; VaultChecks uses all of them. Files that import a framework this system does not have
  (outside `#if canImport`) are left out and named; APPLE_ONLY lists the few that need saying so.
- checks: Tests/Host/Vault*.swift and Media*.swift belong to those two programs, everything else
  there to HostChecks. A new check file only has to be called from the program's main file.

Compiler messages point at the original files. Unchanged files keep their time stamps, so a second run
builds only what changed. A non-zero exit means a failed build or check. The first vault build fetches and
compiles swift-crypto (about two minutes); later builds reuse it. FM_HOST_OUT=<folder> lets independent
runs build side by side. FM_HOST_QUICK=1 builds the vault sources without optimization, for quick
rounds of edit and check (not for --bench).

    python scripts/host-swift-check.py [--seed N] [--cases N] [--only host|vault|media|downloads|tests] [--part NAME] [--bench]
"""
from __future__ import annotations

import argparse
import concurrent.futures
import os
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PACKAGE = ROOT / "Packages/FileManagerCore"
CORE = PACKAGE / "Sources/FileManagerCore"
HOST = ROOT / "Tests/Host"
OUT = Path(os.environ.get("FM_HOST_OUT") or ROOT / "build/host-swift").resolve()

# Never built here, whatever they import.
APPLE_ONLY: set[str] = set()
# Everything that seals data or stores files. Folders end with "/".
NEEDS_CRYPTO = {"Vault/", "Public/", "Storage/Checksum.swift", "DuplicateSafety.swift", "PublicDuplicateCleanup.swift", "PublicPlaylistStore.swift", "ThumbnailStore.swift"}
# Modules that exist everywhere this script runs.
PORTABLE = {"Foundation", "FoundationXML", "FoundationNetworking", "Dispatch", "CGuard", "Crypto", "Swift"}
# Check files with their own program (scripts/check-repeat-movie.py).
SEPARATE_CHECKS = {"RepeatMovieChecks.swift"}
DOWNLOADS = [ROOT / "App/Downloads/Engine", ROOT / "App/Downloads/Center"]
DOWNLOAD_FILES = [ROOT / "App/DownloadContext.swift", ROOT / "App/Support/Format.swift", ROOT / "Extractor/App/DownloadCenter+Extraction.swift", ROOT / "Extractor/App/StreamInspector+Extraction.swift"]

NETWORKING = "#if canImport(FoundationNetworking)\nimport FoundationNetworking\n#endif\n"


def foreign_imports(text: str) -> list[str]:
    """Modules imported outside any #if that this system does not have."""
    depth, found = 0, []
    for line in text.splitlines():
        line = line.strip()
        if line.startswith("#if"):
            depth += 1
        elif line.startswith("#endif"):
            depth -= 1
        elif depth == 0 and (match := re.match(r"(?:@\w+\s+)?import\s+(?:\w+\s+)?(\w+)", line)) and match[1] not in PORTABLE:
            found.append(match[1])
    return found


def core_files(crypto: bool) -> dict[str, str]:
    """Relative path and contents of the core files one program is built from."""
    files = {}
    for path in sorted(CORE.rglob("*.swift")):
        name = path.relative_to(CORE).as_posix()
        if name in APPLE_ONLY or (not crypto and any(name == e or (e.endswith("/") and name.startswith(e)) for e in NEEDS_CRYPTO)):
            continue
        text = path.read_text(encoding="utf-8")
        if foreign := foreign_imports(text):
            print(f"Left out {name}: imports {', '.join(foreign)}", flush=True)
            continue
        files[name] = located(path, text)
    return files


def located(path: Path, text: str, prefix: str = "") -> str:
    """The file with the imports other systems need, its messages still naming the original."""
    return NETWORKING + prefix + f'#sourceLocation(file: "{path.as_posix()}", line: 1)\n' + text


def package_tests(folder: Path) -> dict[str, str]:
    """The package's XCTest files that can be built here."""
    files = {}
    for path in sorted(folder.glob("*.swift")):
        # swift-crypto is CryptoKit under another name.
        text = re.sub(r"(?m)^import CryptoKit$", "import Crypto", path.read_text(encoding="utf-8")).replace("canImport(CryptoKit)", "canImport(Crypto)")
        if foreign := [name for name in foreign_imports(text) if name not in {"XCTest", "FileManagerCore"}]:
            print(f"Left out {path.name}: imports {', '.join(foreign)}", flush=True)
            continue
        files[path.name] = located(path, text)
    return files


def synchronize(folder: Path, files: dict[str, str]) -> None:
    """Makes `folder` hold exactly `files`, writing only what differs."""
    for old in [p for p in folder.rglob("*") if p.is_file()] if folder.exists() else []:
        if old.relative_to(folder).as_posix() not in files and "Fixtures" not in old.parts:
            old.unlink()
    for name, text in files.items():
        target = folder / name
        data = text.encode("utf-8")
        if not target.is_file() or target.read_bytes() != data:
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(data)


def manifest(programs: list[str]) -> str:
    downloads = "downloads" in programs
    vault, tests = "vault" in programs or downloads, "tests" in programs
    crypto = ('    dependencies: [.package(url: "https://github.com/apple/swift-crypto.git", "4.0.0"..<"5.0.0")],\n' if vault or tests else "")
    products = '"CGuard", .product(name: "Crypto", package: "swift-crypto"), .product(name: "_CryptoExtras", package: "swift-crypto")'
    # Unoptimized: the vault sources build in a fraction of the time and the checks run a little slower.
    plain = ', "-Onone"' if os.environ.get("FM_HOST_QUICK") else ""
    target = ""
    if vault or tests:
        target += f""",
        .target(name: "FileManagerCore", dependencies: [{products}],
                swiftSettings: [.define("FM_STORAGE_FAULTS"), .define("FM_HOST_CRYPTO"), .unsafeFlags(["-enable-testing"{plain}])])"""
    if downloads:
        target += f""",
        .executableTarget(name: "DownloadChecks", dependencies: ["FileManagerCore", {products}],
                          swiftSettings: [.unsafeFlags(["-parse-as-library"{plain}])])"""
    if "vault" in programs:
        target += f""",
        .executableTarget(name: "VaultChecks", dependencies: ["FileManagerCore", {products}],
                          swiftSettings: [.unsafeFlags(["-parse-as-library"{plain}])])"""
    if tests:
        target += f""",
        .testTarget(name: "PackageTests", dependencies: ["FileManagerCore", {products}], resources: [.copy("Fixtures")])"""
    return """// swift-tools-version: 5.9
import PackageDescription
let package = Package(
    name: "HostChecks",
    platforms: [.macOS("15.0")],  // ignored off Apple platforms
""" + crypto + """    targets: [
        .target(name: "CGuard", publicHeadersPath: "include"),
        .target(name: "Core", dependencies: ["CGuard"], swiftSettings: [.unsafeFlags(["-enable-testing"])]),
        .executableTarget(name: "HostChecks", dependencies: ["Core", "CGuard"], swiftSettings: [.unsafeFlags(["-parse-as-library"])]),
        .executableTarget(name: "MediaChecks", dependencies: ["Core", "CGuard"], swiftSettings: [.unsafeFlags(["-parse-as-library"])])""" + target + """
    ]
)
"""


def prepare(programs: list[str]) -> None:
    sources = OUT / "Sources"
    synchronize(sources / "CGuard", {p.relative_to(CORE.parent / "CGuard").as_posix(): p.read_text(encoding="utf-8")
                                     for p in sorted((CORE.parent / "CGuard").rglob("*")) if p.is_file()})
    checks = {p.name: p for p in sorted(HOST.glob("*.swift")) if p.name not in SEPARATE_CHECKS}
    own = {"vault": {n for n in checks if n.startswith("Vault")}, "media": {n for n in checks if n.startswith("Media")}, "downloads": {n for n in checks if n.startswith("Download")}}
    # HostChecks.swift knows the path rules by their former name.
    synchronize(sources / "Core", core_files(crypto=False) | {"PublicStoreHelpers.swift": "public typealias PublicStoreHelpers = PublicPath\n"})
    synchronize(sources / "HostChecks", {n: located(p, p.read_text(encoding="utf-8")) for n, p in checks.items()
                                         if n not in own["vault"] | own["media"] | own["downloads"]})
    media = [checks[n] for n in sorted(own["media"])] + [ROOT / "Extractor/Tests/ExtractionChecks.swift"]
    synchronize(sources / "MediaChecks", {p.name: located(p, p.read_text(encoding="utf-8"), "@testable import Core\n") for p in media})
    if "downloads" in programs:
        app = [p for folder in DOWNLOADS for p in sorted(folder.glob("*.swift")) if not p.name.endswith("+System.swift")] + DOWNLOAD_FILES
        synchronize(sources / "DownloadChecks", {p.name: located(p, p.read_text(encoding="utf-8"), "" if p in app else "@testable import FileManagerCore\n")
                                                 for p in app + [checks[n] for n in sorted(own["downloads"])]})
    if {"vault", "tests", "downloads"} & set(programs):
        synchronize(sources / "FileManagerCore", core_files(crypto=True))
    if "vault" in programs:
        vault = [checks[n] for n in sorted(own["vault"])] + [PACKAGE / "Tests/FileManagerCoreTests/CrossingFuzz.swift"]
        synchronize(sources / "VaultChecks", {p.name: located(p, p.read_text(encoding="utf-8"), "@testable import FileManagerCore\n") for p in vault})
    if "tests" in programs:
        folder = PACKAGE / "Tests/FileManagerCoreTests"
        synchronize(OUT / "Tests/PackageTests", package_tests(folder))
        shutil.copytree(folder / "Fixtures", OUT / "Tests/PackageTests/Fixtures", dirs_exist_ok=True)
    text = manifest(programs)
    if not (OUT / "Package.swift").is_file() or (OUT / "Package.swift").read_text(encoding="utf-8") != text:
        (OUT / "Package.swift").write_bytes(text.encode("utf-8"))


def find_swift() -> str:
    if os.name == "nt":
        # A shell opened before the toolchain was installed lacks its variables.
        import winreg
        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, "Environment") as key:
            for name in ("SDKROOT", "Path"):
                try:
                    value = winreg.QueryValueEx(key, name)[0]
                except OSError:
                    continue
                if name == "SDKROOT":
                    os.environ.setdefault("SDKROOT", value)
                else:
                    os.environ["PATH"] = os.environ.get("PATH", "") + os.pathsep + os.path.expandvars(value)
    return shutil.which("swift") or sys.exit("swift was not found. Install the Swift toolchain (winget install Swift.Toolchain).")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--seed", type=lambda v: int(v, 0), default=0x5EED_2026_1205)
    parser.add_argument("--cases", type=int, default=50_000)
    parser.add_argument("--only", choices=["host", "vault", "media", "downloads", "tests"])
    parser.add_argument("--part", help="one group of the vault or download checks (their `parts`), or the filter of --only tests")
    parser.add_argument("--jobs", type=int, default=max(2, (os.cpu_count() or 4) - 2), help="check processes at once")
    parser.add_argument("--bench", action="store_true", help="time the private library instead of checking it (with --only vault)")
    args = parser.parse_args()
    programs = [args.only] if args.only else ["host", "vault", "media", "downloads"]
    swift = find_swift()
    (OUT / "Sources").mkdir(parents=True, exist_ok=True)
    prepare(programs)
    if args.only == "tests":
        # One process: the tests share the staging area.
        jobs = ["--jobs", os.environ["FM_HOST_JOBS"]] if os.environ.get("FM_HOST_JOBS") else []
        return subprocess.run([swift, "test", "-c", "release", "--package-path", str(OUT), *jobs, *(["--filter", args.part] if args.part else [])],
                              cwd=OUT, env=dict(os.environ, FM_FAST_PASSCODES="1")).returncode
    base = [swift, "build", "-c", "release", "--package-path", str(OUT), *(["--jobs", os.environ["FM_HOST_JOBS"]] if os.environ.get("FM_HOST_JOBS") else [])]
    names = {"downloads": "DownloadChecks"}
    for product in [["--product", names.get(args.only, args.only.title() + "Checks")]] if args.only else [[]]:
        if code := subprocess.run([*base, *product], cwd=OUT).returncode:
            return code
    folder = Path(subprocess.run([*base, "--show-bin-path"], cwd=OUT, capture_output=True, text=True, check=True).stdout.strip().splitlines()[-1])
    env = dict(os.environ, FM_V2_FIXTURE=str(PACKAGE / "Tests/FileManagerCoreTests/Fixtures/RecoveryInterop"),
               FM_FIXTURES=str(ROOT / "Tests/Fixtures"), FM_SHIELD_LISTS=str(ROOT / "App/Resources/Shield"), FM_STREAMS=str(ROOT / "Tests/Fixtures/Streams"))

    def command(program: str, *extra: str) -> list[str]:
        binary = folder / (names.get(program, program.title() + "Checks") + (".exe" if os.name == "nt" else ""))
        return [str(binary), hex(args.seed), str(args.cases), *extra]

    if args.bench:
        return subprocess.run(command("vault", "bench"), env=env).returncode
    runs, server = [], None
    if "downloads" in programs:
        server = subprocess.Popen([sys.executable, str(HOST / "download_server.py"), "--streams", str(ROOT / "Tests/Fixtures/Streams")], stdout=subprocess.PIPE, text=True)
        env["FM_SERVER"] = "http://127.0.0.1:" + server.stdout.readline().strip()
    for program in programs:
        parts = subprocess.run(command(program, "parts"), env=env, capture_output=True, text=True, check=True).stdout.split() if program in ("vault", "downloads") else [""]
        parts = [p for p in parts if not args.part or p == args.part]
        runs += [(program + (" " + part if part else ""), command(program, *([part] if part else []))) for part in parts]

    def run(entry: tuple[str, list[str]]) -> tuple[str, int, float, str]:
        start = time.time()
        done = subprocess.run(entry[1], env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, encoding="utf-8", errors="replace")
        return entry[0], done.returncode, time.time() - start, done.stdout

    status = 0
    with concurrent.futures.ThreadPoolExecutor(max(1, args.jobs)) as pool:
        # The output of each process stays together, printed as soon as it ends.
        for future in concurrent.futures.as_completed([pool.submit(run, entry) for entry in runs]):
            name, code, seconds, output = future.result()
            print(f"--- {name}: {'passed' if code == 0 else 'FAILED'} in {seconds:.1f} s\n{output.rstrip()}", flush=True)
            status = status or code
    if server:
        server.kill()
    if "vault" in programs and not args.part and not status:
        status = recovery_check(command("vault", "write"), env)
    return status


def recovery_check(write: list[str], env: dict) -> int:
    """The Windows recovery tool on a library that the present code writes."""
    if subprocess.run([sys.executable, "-c", "import cryptography"], capture_output=True).returncode:
        print("--- recovery of a new library: skipped (pip install -r WindowsRecovery/requirements.txt)")
        return 0
    library = OUT / "written-library"
    shutil.rmtree(library, ignore_errors=True)
    code = subprocess.run([*write, str(library)], env=env).returncode \
        or subprocess.run([sys.executable, str(ROOT / "Tests/Recovery/app_library_tests.py"), str(library)]).returncode
    print(f"--- recovery of a new library: {'FAILED' if code else 'passed'}")
    return code


if __name__ == "__main__":
    sys.exit(main())
