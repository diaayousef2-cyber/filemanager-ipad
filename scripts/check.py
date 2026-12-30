#!/usr/bin/env python3
"""Every check that runs without Apple tools, in one command.

    python scripts/check.py            # everything available on this machine
    python scripts/check.py --quick    # fewer fuzz cases, skips the slow v1 recovery suite
    python scripts/check.py --only syntax,host,recovery,cguard

Steps:
  syntax    tree-sitter parse of every Swift file (needs PYTHONPATH=.tools/python or pip tree-sitter)
  host      scripts/host-swift-check.py: pure core rules plus the real vault sources built
            against swift-crypto (needs a Swift toolchain)
  package   the core package's XCTest suites that need no Apple framework, on the same toolchain
  repeatmovie virtual short-video repeats checked by independent audio/video decode (needs swiftc and FFmpeg)
  recovery  Windows recovery tool suites, format v1 and v2 (needs the cryptography package)
  cguard    production C guards with AddressSanitizer and UBSan (needs clang or .tools/zig)
  shieldjs  seeded fuzz of the browser shield's JavaScript under jsdom (needs Node; installs jsdom once)
  extractor Extractor/fm_extract.py with the real yt-dlp and gallery-dl against a local server
  browserjs seeded fuzz of the browser's Reader and App/Browser/Scripts/*.js under jsdom (needs Node; installs jsdom once)
  tooling  test selection, public mirror failure and independent bench routing (Python, Git and Bash)

A step whose tool is missing is reported as skipped, not passed. Exit status is 1 when any
step that ran failed, 2 when nothing ran.
"""
from __future__ import annotations

import argparse
import os
import shutil
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def python_with(module: str) -> str | None:
    """A Python interpreter that can import `module`: the recovery venv, then this one."""
    venv = ROOT / ".tools/winrecovery-venv"
    candidates = [venv / "Scripts/python.exe"] if os.name == "nt" else [venv / "bin/python"]
    for candidate in candidates + [Path(sys.executable)]:
        try:
            if candidate.exists() and subprocess.run([str(candidate), "-c", f"import {module}"], capture_output=True).returncode == 0:
                return str(candidate)
        except OSError:  # a venv made on another system
            continue
    return None


def run(name: str, command: list[str], env: dict | None = None) -> tuple[str, float]:
    print(f"\n=== {name}: {' '.join(command[:3])} …", flush=True)
    start = time.time()
    result = subprocess.run(command, cwd=ROOT, env=env)
    return ("passed" if result.returncode == 0 else "FAILED"), time.time() - start


def syntax(_quick: bool):
    # This interpreter's own packages first, then the vendored ones in .tools/python
    # (built for the system that made them, so they may not load here).
    local = ROOT / ".tools/python"
    plain = dict(os.environ)
    vendored = dict(plain, PYTHONPATH=str(local) + os.pathsep + plain.get("PYTHONPATH", ""))
    for env in [plain] + ([vendored] if local.exists() else []):
        if subprocess.run([sys.executable, "-c", "import tree_sitter, tree_sitter_swift"], env=env, capture_output=True).returncode == 0:
            return run("Swift syntax", [sys.executable, "scripts/validate-swift-syntax.py"], env)
    return "skipped (pip install tree-sitter tree-sitter-swift)", 0


def host(quick: bool):
    if not shutil.which("swift") and os.name != "nt":
        return "skipped (no Swift toolchain)", 0
    return run("Host Swift and vault checks", [sys.executable, "scripts/host-swift-check.py", "--cases", "5000" if quick else "50000"])


def package(_quick: bool):
    if not shutil.which("swift") and os.name != "nt":
        return "skipped (no Swift toolchain)", 0
    return run("Core package tests", [sys.executable, "scripts/host-swift-check.py", "--only", "tests"])


def repeatmovie(_quick: bool):
    missing = [tool for tool in ("swiftc", "ffmpeg", "ffprobe") if not shutil.which(tool)]
    if missing:
        return "skipped (missing " + ", ".join(missing) + " on PATH)", 0
    return run("Short-video repeat media parity", [sys.executable, "scripts/check-repeat-movie.py"])


def recovery(quick: bool):
    python = python_with("cryptography")
    if not python:
        return "skipped (pip install -r WindowsRecovery/requirements.txt)", 0
    status, elapsed = run("Known-passcode recovery v2", [python, "scripts/recovery-release-tests.py"])
    if quick or status != "passed":
        return status + (" (v1 suite skipped)" if quick else ""), elapsed
    second, more = run("Recovery tool v1", [python, "Tests/Recovery/recovery_host_tests.py"])
    return second, elapsed + more


def cguard(_quick: bool):
    out = ROOT / ".test-results"
    out.mkdir(exist_ok=True)
    # zig on Windows (no clang there); a zig built for another system is never chosen.
    zig = next(iter(sorted((ROOT / ".tools/zig").glob("*/zig.exe" if os.name == "nt" else "*/zig"))), None)
    if zig and os.name != "nt" and shutil.which("clang"):
        zig = None
    compiler = [str(zig), "cc"] if zig else ([shutil.which("clang")] if shutil.which("clang") else None)
    if not compiler:
        return "skipped (no clang or zig)", 0
    binary = out / ("cguard-fuzz.exe" if os.name == "nt" else "cguard-fuzz")
    build = compiler + ["-std=c11", "-O1", "-g", "-Wall", "-Wextra", "-Werror", "-fsanitize=address,undefined",
                        "-I", "Packages/FileManagerCore/Sources/CGuard/include",
                        *sorted(str(p.relative_to(ROOT)) for p in (ROOT / "Packages/FileManagerCore/Sources/CGuard").glob("*.c")),
                        "Tests/CGuardFuzz.c", "-o", str(binary)]
    if zig:
        build.insert(2, "-fno-temp-file")
    status, elapsed = run("C guard build (ASan + UBSan)", build)
    if status != "passed":
        return status, elapsed
    env = dict(os.environ)
    if os.name == "nt" and not zig:
        # The sanitizer's library is not next to the program.
        folder = subprocess.run([*compiler, "--print-runtime-dir"], capture_output=True, text=True).stdout.strip()
        env["PATH"] = folder + os.pathsep + env.get("PATH", "")
    second, more = run("C guard fuzz", [str(binary)], env)
    return second, elapsed + more


def shieldjs(quick: bool):
    if not shutil.which("node"):
        return "skipped (no Node on PATH)", 0
    return run("Shield JavaScript fuzz", ["bash", "scripts/test-shield-js.sh", "0x5eed2026", "150" if quick else "600"])


def browserjs(quick: bool):
    if not shutil.which("node"):
        return "skipped (no Node on PATH)", 0
    return run("Browser JavaScript fuzz", ["bash", "scripts/test-browser-js.sh", "0x5eed2026", "150" if quick else "600"])


def extractor(_quick: bool):
    if sys.version_info < (3, 11):
        return "skipped (yt-dlp needs Python 3.11)", 0
    if subprocess.run([sys.executable, "Extractor/scripts/prepare-python.py", "--packages"], cwd=ROOT).returncode:
        return "skipped (the packages could not be downloaded)", 0
    return run("Advanced Detection", [sys.executable, "Extractor/Tests/extractor_tests.py"])


def tooling(_quick: bool):
    if not shutil.which("git") or not shutil.which("bash"):
        return "skipped (Git and Bash are required)", 0
    elapsed = 0.0
    for name in ("simulator_matrix_tests.py", "public_mirror_tests.py", "bench_slots_tests.py", "host_runner_tests.py", "ipad_deployment_tests.py", "ipad_tour_tests.py", "ui_tour_tests.py", "release_tooling_tests.py", "vlc_frame_evidence_tests.py", "download_fixture_tests.py"):
        status, duration = run(name, [sys.executable, "Tests/Host/" + name])
        elapsed += duration
        if status != "passed":
            return status, elapsed
    return "passed", elapsed


STEPS = {"extractor": extractor, "syntax": syntax, "host": host, "package": package, "repeatmovie": repeatmovie, "recovery": recovery, "cguard": cguard, "shieldjs": shieldjs, "browserjs": browserjs, "tooling": tooling}


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--quick", action="store_true")
    parser.add_argument("--require-all", action="store_true", help="fail if any requested test step is unavailable")
    parser.add_argument("--only", help="comma-separated steps: " + ",".join(STEPS))
    args = parser.parse_args()
    chosen = args.only.split(",") if args.only else list(STEPS)
    # "host-downloads-limits": one part of one host program.
    for name in chosen:
        if name.startswith("host-") and name.count("-") == 2:
            _, program, part = name.split("-")
            STEPS[name] = lambda _quick, program=program, part=part: run(f"Host {program} {part}", [sys.executable, "scripts/host-swift-check.py", "--only", program, "--part", part])
    unknown = [name for name in chosen if name not in STEPS]
    if unknown:
        parser.error("unknown step: " + ", ".join(unknown))
    results = [(name, *STEPS[name](args.quick)) for name in chosen]
    print("\n=== Summary")
    for name, status, elapsed in results:
        print(f"  {name:<9} {status:<60} {elapsed:6.1f} s")
    ran = [status for _, status, _ in results if not status.startswith("skipped")]
    if not ran:
        return 2
    if args.require_all and len(ran) != len(results):
        return 1
    return 0 if all(status.startswith("passed") for status in ran) else 1


if __name__ == "__main__":
    sys.exit(main())
