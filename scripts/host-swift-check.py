#!/usr/bin/env python3
"""Compile the platform-neutral core sources with the host Swift toolchain and run checks.

The iPad app cannot be built on Windows, but most of the core is plain Swift and C.
This script copies core sources verbatim (cutting out the few Apple-only functions)
into a SwiftPM package in build/host-swift and builds two executables:

- HostChecks: naming, paths, sequence, time text, batch rename (Tests/Host/HostChecks.swift), and the browser
  shield: filter-list compiler on the bundled lists, WebKit regex subset, pattern/regex differential
  fuzzing, public suffixes, pop-up and redirect policy (Tests/Host/ShieldChecks.swift); the browser's
  address, link, failure, HTTPS, settings, bookmark and history rules (Tests/Host/BrowserChecks.swift); the media stage's
  windows, docks, snapping and resizing (Tests/Host/StageChecks.swift).
- VaultChecks: the private library itself - passcode and recovery-key rules, the
  inventory engine, the binary codec, the encrypted journal, catalog v2 and VaultStore -
  built against Apple's swift-crypto (the open-source CryptoKit) and exercised with
  differential fuzzing, crash simulation and end-to-end flows (Tests/Host/VaultChecks.swift).
- MediaChecks: the stream demuxers and the MP4 muxer on the recorded streams, then on damaged copies
  of them (Tests/Host/MediaChecks.swift). `MediaChecks mux in.ts out.mp4 [offsets]` joins one file.

A non-zero exit means a failed check. The first build fetches and compiles swift-crypto
(about two minutes); later builds reuse it.

    python scripts/host-swift-check.py [--seed N] [--cases N] [--only host|vault|media]
"""
from __future__ import annotations

import argparse
import os
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CORE = ROOT / "Packages/FileManagerCore/Sources"
# FM_HOST_OUT lets independent runs build side by side without replacing each other's sources.
OUT = Path(os.environ.get("FM_HOST_OUT") or ROOT / "build/host-swift").resolve()


def cut_function(source: str, signature: str) -> tuple[str, str]:
    """Removes the function that starts with `signature` (brace matched); returns (rest, function)."""
    start = source.index(signature)
    # Include preceding doc comments and attributes on their own lines.
    line_start = source.rfind("\n", 0, start) + 1
    while True:
        previous = source.rfind("\n", 0, line_start - 1) + 1
        text = source[previous:line_start].strip()
        if line_start > 0 and (text.startswith("///") or text.startswith("@")):
            line_start = previous
        else:
            break
    brace = source.index("{", start)
    depth, index = 0, brace
    while True:
        char = source[index]
        if char == "{":
            depth += 1
        elif char == "}":
            depth -= 1
            if depth == 0:
                break
        index += 1
    end = source.index("\n", index) + 1
    return source[:line_start] + source[end:], source[line_start:end]


def models_source() -> str:
    text = (CORE / "FileManagerCore/Models.swift").read_text(encoding="utf-8")
    text = text.replace("import Darwin\n", "")
    text, _ = cut_function(text, "public static func child(")  # lstat-based, Apple only
    return text


def public_store_helpers() -> str:
    text = (CORE / "FileManagerCore/PublicStore.swift").read_text(encoding="utf-8")
    _, top_level = cut_function(text, "public static func topLevel(")
    _, join = cut_function(text, "public static func join(")
    return "import Foundation\n\n/// Verbatim copies of PublicStore's static path helpers.\npublic enum PublicStoreHelpers {\n" + join + top_level + "}\n"


# Core files compiled into the vault checks, in addition to Models.swift.
VAULT_FILES = [
    "ItemAnnotation.swift", "ItemAttributes.swift", "DuplicateSafety.swift", "FolderOrdering.swift",
    "BrowserMediaKind.swift", "TimeText.swift", "WorkspacePolicies.swift", "PlaybackPolicies.swift", "MediaPlaylist.swift", "ExplorerArrangement.swift", "VaultKeys.swift", "InventoryCodec.swift",
    "Inventory.swift", "FileSniffer.swift", "CryptoSupport.swift", "CryptoFile.swift", "StagingArea.swift", "BoundedIO.swift",
    "DeviceKeyStore.swift", "VaultCatalog.swift", "VaultLedger.swift", "VaultStore.swift", "VaultStore+Transfers.swift", "VaultStore+DownloadPlans.swift", "VaultStore+Undo.swift", "VaultCrossing.swift", "TransferSpool.swift", "MediaBytes.swift",
    "BackgroundWork.swift", "Checksum.swift", "MediaStagePolicy.swift", "PictureGroups.swift", "Thumbnails.swift", "ThumbnailStore.swift",
]
# Pure files that need nothing beyond Foundation.
PURE_FILES = ["ItemAnnotation.swift", "TimeText.swift", "BrowserMediaKind.swift", "VaultKeys.swift", "InventoryCodec.swift", "Thumbnails.swift", "Inventory.swift", "FileSniffer.swift",
              "DuplicateSimilarity.swift", "ShieldRegex.swift", "PublicSuffix.swift", "ShieldFilters.swift", "ShieldPolicy.swift", "ShieldRules.swift",
              "WorkspacePolicies.swift", "PlaybackPolicies.swift", "MediaStagePolicy.swift", "PictureGroups.swift", "MediaPlaylist.swift", "ExportPlanning.swift", "PDFPageLayout.swift", "Subtitles.swift", "LoopbackHTTP.swift", "ExplorerArrangement.swift",
              "RenamePlanner.swift", "HTTPPolicy.swift", "BrowserSettings.swift", "BrowserInterface.swift", "BrowserInput.swift", "BrowserLibrary.swift"]


# The download engine's parsers, demuxers and muxer.
MEDIA_FILES = ["ItemAnnotation.swift", "MediaPlaylist.swift", "ExplorerArrangement.swift", "TimeText.swift", "BrowserMediaKind.swift", "InventoryCodec.swift", "Thumbnails.swift", "HTTPPolicy.swift", "FileSniffer.swift", "WorkspacePolicies.swift", "PlaybackPolicies.swift",
               "Subtitles.swift", "SubtitleMerge.swift", "FramedCaptions.swift", "DownloadPolicy.swift", "TransferBlocks.swift", "MediaBytes.swift", "CodecConfig.swift",
               "TSDemuxer.swift", "FragmentedMP4.swift", "MP4Muxer.swift", "HLSManifest.swift", "DASHManifest.swift", "StreamResource.swift",
               "StreamCatalog.swift", "ExtractedMedia.swift"]


def vault_models_source() -> str:
    """Models.swift with PathPolicy.child replaced by a portable version (no lstat on Windows)."""
    text = models_source()
    marker = "    public static func filename("
    portable = (
        "    /// Host build: Windows has no lstat; the Apple build keeps the symlink-refusing version.\n"
        "    public static func child(_ path: String, of root: URL) throws -> URL {\n"
        "        try validate(path)\n"
        "        return root.appendingPathComponent(path)\n"
        "    }\n"
    )
    return text.replace(marker, portable + marker, 1)


def write(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    # open(newline=) rather than write_text(newline=), which needs Python 3.10.
    with path.open("w", encoding="utf-8", newline="\n") as output:
        output.write(text)


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--seed", type=lambda v: int(v, 0), default=0x5EED_2026_1205)
    parser.add_argument("--cases", type=int, default=50_000)
    parser.add_argument("--only", choices=["host", "vault", "media"])
    args = parser.parse_args()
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
    swift = shutil.which("swift")
    if not swift:
        sys.exit("swift was not found. Install the Swift toolchain (winget install Swift.Toolchain).")
    # Sources are rewritten every run; the .build folder (with swift-crypto) is kept.
    if (OUT / "Sources").exists():
        shutil.rmtree(OUT / "Sources")
    write(OUT / "Package.swift", """// swift-tools-version: 5.9
import PackageDescription
let package = Package(
    name: "HostChecks",
    platforms: [.macOS("15.0")],  // ignored off Apple platforms
    dependencies: [.package(url: "https://github.com/apple/swift-crypto.git", "4.0.0"..<"5.0.0")],
    targets: [
        .target(name: "CGuard", publicHeadersPath: "include"),
        .target(name: "Core", dependencies: ["CGuard"]),
        .executableTarget(name: "HostChecks", dependencies: ["Core", "CGuard"], swiftSettings: [.unsafeFlags(["-parse-as-library"])]),
        .executableTarget(name: "VaultChecks", dependencies: [
            "CGuard", .product(name: "Crypto", package: "swift-crypto"), .product(name: "_CryptoExtras", package: "swift-crypto")
        ], swiftSettings: [.unsafeFlags(["-parse-as-library"])]),
        .executableTarget(name: "MediaChecks", dependencies: ["CGuard"], swiftSettings: [.unsafeFlags(["-parse-as-library"])])
    ]
)
""")
    shutil.copytree(CORE / "CGuard", OUT / "Sources/CGuard")
    write(OUT / "Sources/Core/Models.swift", models_source())
    write(OUT / "Sources/Core/PublicStoreHelpers.swift", public_store_helpers())
    for name in PURE_FILES:
        shutil.copy(CORE / "FileManagerCore" / name, OUT / "Sources/Core" / name)
    (OUT / "Sources/HostChecks").mkdir(parents=True)
    shutil.copy(ROOT / "Tests/Host/HostChecks.swift", OUT / "Sources/HostChecks/HostChecks.swift")
    shutil.copy(ROOT / "Tests/Host/ShieldChecks.swift", OUT / "Sources/HostChecks/ShieldChecks.swift")
    shutil.copy(ROOT / "Tests/Host/PlaybackChecks.swift", OUT / "Sources/HostChecks/PlaybackChecks.swift")
    shutil.copy(ROOT / "Tests/Host/StageChecks.swift", OUT / "Sources/HostChecks/StageChecks.swift")
    shutil.copy(ROOT / "Tests/Host/ExplorerChecks.swift", OUT / "Sources/HostChecks/ExplorerChecks.swift")
    shutil.copy(ROOT / "Tests/Host/BrowserChecks.swift", OUT / "Sources/HostChecks/BrowserChecks.swift")
    vault = OUT / "Sources/VaultChecks"
    write(vault / "Models.swift", vault_models_source())
    for name in VAULT_FILES:
        shutil.copy(CORE / "FileManagerCore" / name, vault / name)
    shutil.copy(ROOT / "Tests/Host/VaultChecks.swift", vault / "VaultChecks.swift")
    shutil.copy(CORE.parent / "Tests/FileManagerCoreTests/CrossingFuzz.swift", vault / "CrossingFuzz.swift")
    media = OUT / "Sources/MediaChecks"
    write(media / "Models.swift", vault_models_source())
    for name in MEDIA_FILES:
        text = (CORE / "FileManagerCore" / name).read_text(encoding="utf-8")
        # Off Apple platforms URLRequest and HTTPURLResponse live in their own module.
        write(media / name, "#if canImport(FoundationNetworking)\nimport FoundationNetworking\n#endif\n" + text)
    shutil.copy(ROOT / "Tests/Host/MediaChecks.swift", media / "MediaChecks.swift")
    shutil.copy(ROOT / "Extractor/Tests/ExtractionChecks.swift", media / "ExtractionChecks.swift")
    product = ["--product", args.only.title() + "Checks"] if args.only else []
    build = subprocess.run([swift, "build", "-c", "release", "--package-path", str(OUT), *product], cwd=OUT)
    if build.returncode:
        return build.returncode
    bin_path = subprocess.run([swift, "build", "-c", "release", "--package-path", str(OUT), "--show-bin-path"],
                              cwd=OUT, capture_output=True, text=True, check=True).stdout.strip().splitlines()[-1]
    suffix = ".exe" if os.name == "nt" else ""
    status = 0
    for name in ["HostChecks", "VaultChecks", "MediaChecks"]:
        if args.only and not name.lower().startswith(args.only):
            continue
        binary = Path(bin_path) / (name + suffix)
        env = dict(os.environ, FM_V2_FIXTURE=str(CORE.parent / "Tests/FileManagerCoreTests/Fixtures/RecoveryInterop"),
                   FM_SHIELD_LISTS=str(ROOT / "App/Resources/Shield"), FM_STREAMS=str(ROOT / "Tests/Fixtures/Streams"))
        result = subprocess.run([str(binary), hex(args.seed), str(args.cases)], env=env)
        status = status or result.returncode
    return status


if __name__ == "__main__":
    sys.exit(main())
