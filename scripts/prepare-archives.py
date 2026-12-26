"""Build the pinned current libarchive for the iPad and the simulator (arm64 and x86_64, so Intel Macs work).

Keep the reviewed Swift wrapper; replace its older bundled binary. Build outputs
and downloads stay under build/Dependencies and are never part of the source ZIP.

The backend fuzz uses Homebrew's llvm (or LLVM_PREFIX) when present. Otherwise it uses
Xcode's clang, which instruments but ships no libFuzzer runtime, with libFuzzer built once
from the pinned, checksum-verified LLVM compiler-rt source. --no-fuzz builds the libraries
and records them as not fuzzed; the next run without it fuzzes and records the result.
"""
from pathlib import Path, PurePosixPath
import hashlib
import binascii
import json
import os
import platform
import shutil
import subprocess
import sys
import tarfile
import tempfile
import urllib.request

ROOT = Path(__file__).resolve().parents[1]
DEPS = ROOT / "build/Dependencies"
WRAPPER = DEPS / "libarchive-swift"
WRAPPER_COMMIT = "69a947c0e5bf4e940a6ac998a8fab3165d5b97f6"
VERSION = "3.8.11"
SHA256 = "900fe9fc7237c2b04f090f3c3648de8fe597525771f5035016537ce2d667d12b"
# Intel Macs (including Hackintosh builds) run x86_64 simulators; Apple silicon runs arm64.
SIMULATOR_ARCHITECTURES = "arm64;x86_64"
HOST_ARCHITECTURE = "arm64" if platform.machine() == "arm64" else "x86_64"
LIBFUZZER_VERSION = "21.1.8"
LIBFUZZER_SHA256 = "dd54ae21aee1780fac59445b51ebff601ad016b31ac3a7de3b21126fd3ccb229"
PROVENANCE = {"libarchive": VERSION, "source_sha256": SHA256, "wrapper_commit": WRAPPER_COMMIT, "simulator_architectures": SIMULATOR_ARCHITECTURES,
              "fuzz_harness_sha256": hashlib.sha256((ROOT / "Tests/ArchiveFuzz.c").read_bytes()).hexdigest()}


def run(*arguments):
    subprocess.run([str(value) for value in arguments], check=True)


def extract_source(archive, destination):
    """Extract verified source without accepting links or escaping its root."""
    with tarfile.open(archive, "r:gz") as bundle:
        for member in bundle.getmembers():
            parts = PurePosixPath(member.name).parts
            if not parts or parts[0] != "libarchive-" + VERSION or any(p in ("..", "") for p in parts):
                raise RuntimeError("Unexpected source archive path")
            target = destination.joinpath(*parts[1:])
            if member.isdir():
                target.mkdir(parents=True, exist_ok=True)
            elif member.isfile():
                target.parent.mkdir(parents=True, exist_ok=True)
                with bundle.extractfile(member) as source, target.open("xb") as output:
                    shutil.copyfileobj(source, output)
            else:
                raise RuntimeError("Source archive contains a link or special file")


def llvm_prefix():
    """Homebrew's (or LLVM_PREFIX's) llvm, which includes libFuzzer, or None."""
    if os.environ.get("LLVM_PREFIX"):
        return Path(os.environ["LLVM_PREFIX"])
    try:
        prefix = Path(subprocess.check_output(["brew", "--prefix", "llvm"], text=True, stderr=subprocess.DEVNULL).strip())
    except (OSError, subprocess.CalledProcessError):
        return None
    return prefix if (prefix / "bin/clang").is_file() else None


def download(url, destination, sha256, limit):
    digest = hashlib.sha256()
    size = 0
    with urllib.request.urlopen(url, timeout=60) as response, destination.open("xb") as output:
        while data := response.read(1 << 20):
            size += len(data)
            if size > limit:
                raise RuntimeError("Unexpectedly large download: " + url)
            digest.update(data)
            output.write(data)
    if digest.hexdigest() != sha256:
        raise RuntimeError("SHA-256 mismatch: " + url)


def xcode_libfuzzer():
    """libFuzzer.a for Xcode's clang, built once from verified compiler-rt source."""
    output = DEPS / ("libfuzzer-" + LIBFUZZER_VERSION) / "libFuzzer.a"
    if output.is_file():
        return output
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="compiler-rt-", dir=DEPS) as temporary:
        work = Path(temporary)
        archive = work / "compiler-rt.tar.xz"
        name = "compiler-rt-" + LIBFUZZER_VERSION + ".src"
        download(f"https://github.com/llvm/llvm-project/releases/download/llvmorg-{LIBFUZZER_VERSION}/{name}.tar.xz",
                 archive, LIBFUZZER_SHA256, 16 << 20)
        sources = []
        with tarfile.open(archive, "r:xz") as bundle:
            for member in bundle.getmembers():
                parts = PurePosixPath(member.name).parts
                if len(parts) != 4 or parts[:3] != (name, "lib", "fuzzer") or not member.isfile():
                    continue
                if not (parts[3].endswith((".cpp", ".h", ".def")) and ".." not in parts[3]):
                    continue
                target = work / "fuzzer" / parts[3]
                target.parent.mkdir(exist_ok=True)
                with bundle.extractfile(member) as source, target.open("xb") as handle:
                    shutil.copyfileobj(source, handle)
                if parts[3].startswith("Fuzzer") and parts[3].endswith(".cpp"):
                    sources.append(target)
        if not sources:
            raise RuntimeError("compiler-rt source has no libFuzzer files")
        objects = []
        for source in sorted(sources):
            obj = work / (source.stem + ".o")
            run("xcrun", "clang++", "-std=c++17", "-O2", "-fno-omit-frame-pointer", "-arch", HOST_ARCHITECTURE, "-mmacosx-version-min=15.0", "-c", source, "-o", obj)
            objects.append(obj)
        staged = work / "libFuzzer.a"
        subprocess.run(["libtool", "-static", "-o", str(staged), *map(str, objects)], check=True, capture_output=True)
        shutil.move(str(staged), output)
    return output


def fetch_source(work):
    """Download the pinned release, check its SHA-256 and extract it safely."""
    archive = work / "source.tar.gz"
    download(f"https://github.com/libarchive/libarchive/releases/download/v{VERSION}/libarchive-{VERSION}.tar.gz", archive, SHA256, 64 << 20)
    source = work / "source"
    source.mkdir()
    extract_source(archive, source)
    return source


def build_options():
    options = ["-DBUILD_SHARED_LIBS=OFF", "-DCMAKE_BUILD_TYPE=Release"]
    disabled = ["INSTALL", "TEST", "TAR", "CPIO", "CAT", "UNZIP", "OPENSSL", "MBEDTLS", "NETTLE", "LIBB2", "LZ4", "LZO", "LZMA", "ZSTD", "BZip2", "LIBXML2", "EXPAT", "PCREPOSIX", "PCRE2POSIX", "ICONV", "ACL", "XATTR"]
    options += ["-DENABLE_" + name + "=OFF" for name in disabled]
    options += ["-DENABLE_ZLIB=ON", "-DHAVE_FORK=0", "-DHAVE_VFORK=0", "-DHAVE_POSIX_SPAWN=0", "-DHAVE_POSIX_SPAWNP=0"]
    return options


def write_stamp(stamp, fuzzed):
    stamp.write_text(json.dumps(dict(PROVENANCE, fuzzed=fuzzed), indent=2) + "\n")


def fuzz_backend(source, work, options):
    """Instrument the current parser, seed from upstream fixtures, then mutate."""
    sdk = subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True).strip()
    llvm = llvm_prefix()
    if llvm:
        compiler = llvm / "bin/clang"
        link = ["-fsanitize=fuzzer,address,undefined"]
    else:
        compiler = Path(subprocess.check_output(["xcrun", "--find", "clang"], text=True).strip())
        link = ["-fsanitize=fuzzer-no-link,address,undefined", xcode_libfuzzer(), "-lc++"]
    print("Archive fuzz compiler:", compiler, flush=True)
    build = work / "fuzz-build"
    run("cmake", "-S", source, "-B", build, "-G", "Ninja", "-DCMAKE_SYSTEM_NAME=Darwin", "-DCMAKE_OSX_SYSROOT=" + sdk,
        "-DCMAKE_C_COMPILER=" + str(compiler), "-DCMAKE_OSX_ARCHITECTURES=" + HOST_ARCHITECTURE, "-DCMAKE_OSX_DEPLOYMENT_TARGET=15.0", *options,
        "-DCMAKE_C_FLAGS=-fsanitize=fuzzer-no-link,address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer", "-DCMAKE_C_FLAGS_RELEASE=-O1 -g")
    run("cmake", "--build", build, "--target", "archive_static", "--parallel", "3")
    executable = build / "archive-fuzz"
    run(compiler, "-O1", "-g", "-arch", HOST_ARCHITECTURE, "-isysroot", sdk, "-mmacosx-version-min=15.0", "-fno-sanitize-recover=all", "-fno-omit-frame-pointer",
        "-I", source / "libarchive", ROOT / "Tests/ArchiveFuzz.c", build / "libarchive/libarchive.a", "-lz", *link, "-o", executable)
    corpus = build / "corpus"
    corpus.mkdir()
    seeds = 0
    counts = {name: 0 for name in ("7zip", "gzip", "rar", "zip", "tar")}
    for fixture in sorted((source / "libarchive/test").glob("*.uu")):
        family = next((name for name in counts if name in fixture.name), None)
        if family is None or counts[family] >= 16:
            continue
        try:
            lines = fixture.read_bytes().splitlines()
            start = next(i for i, line in enumerate(lines) if line.startswith(b"begin "))
            data = bytearray()
            for line in lines[start + 1:]:
                if line == b"end":
                    break
                data.extend(binascii.a2b_uu(line))
                if len(data) > 32768:
                    break
            if not data or len(data) > 32768:
                continue
        except (ValueError, StopIteration, binascii.Error):
            continue
        (corpus / ("seed-%03d" % seeds)).write_bytes(data)
        seeds += 1
        counts[family] += 1
        if seeds == 80:
            break
    if not seeds:
        raise RuntimeError("No archive fuzz seeds were prepared")
    result = subprocess.run([str(executable), str(corpus), "-runs=10000", "-seed=20261204", "-max_len=32768", "-timeout=5", "-rss_limit_mb=2048"], capture_output=True, text=True)
    log = ROOT / "build/archive-fuzz.log"
    log.write_text(result.stdout + result.stderr)
    print("Archive backend fuzz seeds:", seeds, counts, flush=True)
    print("\n".join((result.stdout + result.stderr).splitlines()[-20:]), flush=True)
    result.check_returncode()


def main():
    if sys.platform != "darwin":
        raise SystemExit("Native archive preparation requires macOS and Xcode.")
    fuzz = "--no-fuzz" not in sys.argv[1:]
    DEPS.mkdir(parents=True, exist_ok=True)
    stamp = WRAPPER / "FileManager-dependency.json"
    framework = WRAPPER / "Artifacts/CArchive.xcframework"
    recorded = json.loads(stamp.read_text()) if stamp.is_file() else None
    if recorded is not None and (framework / "Info.plist").is_file() and {k: v for k, v in recorded.items() if k != "fuzzed"} == PROVENANCE:
        if recorded.get("fuzzed", True) or not fuzz:
            print("Using verified libarchive " + VERSION + ("" if recorded.get("fuzzed", True) else " (backend fuzz still pending)"))
            return
        with tempfile.TemporaryDirectory(prefix="libarchive-fuzz-", dir=DEPS) as temporary:
            work = Path(temporary)
            fuzz_backend(fetch_source(work), work, build_options())
        write_stamp(stamp, True)
        print("Fuzzed the libarchive " + VERSION + " backend already built")
        return
    if not WRAPPER.exists():
        WRAPPER.mkdir()
        run("git", "-C", WRAPPER, "init", "--quiet")
        run("git", "-C", WRAPPER, "remote", "add", "origin", "https://github.com/kmworks/libarchive-swift.git")
        run("git", "-C", WRAPPER, "fetch", "--depth", "1", "origin", WRAPPER_COMMIT)
        run("git", "-C", WRAPPER, "checkout", "--detach", "FETCH_HEAD")
    actual = subprocess.check_output(["git", "-C", str(WRAPPER), "rev-parse", "HEAD"], text=True).strip()
    if actual != WRAPPER_COMMIT:
        raise RuntimeError("Archive wrapper checkout differs from the reviewed revision")
    # A failed preparation must not silently fall back to the old remote binary.
    (WRAPPER / "Package.swift").write_text('''// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "LibArchive", platforms: [.iOS(.v18)],
    products: [.library(name: "LibArchive", targets: ["LibArchive"])],
    targets: [
        .target(name: "LibArchive", dependencies: ["CArchive"], linkerSettings: [.linkedLibrary("z")]),
        .binaryTarget(name: "CArchive", path: "Artifacts/CArchive.xcframework")
    ])
''')
    if framework.exists():
        raise RuntimeError("Incomplete dependency output exists; remove only build/Dependencies and retry")
    with tempfile.TemporaryDirectory(prefix="libarchive-", dir=DEPS) as temporary:
        work = Path(temporary)
        source = fetch_source(work)
        options = build_options()
        if fuzz:
            fuzz_backend(source, work, options)
        framework_args = []
        for sdk in ("iphoneos", "iphonesimulator"):
            sdk_path = subprocess.check_output(["xcrun", "--sdk", sdk, "--show-sdk-path"], text=True).strip()
            build = work / sdk
            run("cmake", "-S", source, "-B", build, "-G", "Ninja", "-DCMAKE_SYSTEM_NAME=iOS", "-DCMAKE_OSX_SYSROOT=" + sdk_path, "-DCMAKE_OSX_ARCHITECTURES=" + ("arm64" if sdk == "iphoneos" else SIMULATOR_ARCHITECTURES), "-DCMAKE_OSX_DEPLOYMENT_TARGET=18.0", "-DZLIB_LIBRARY=" + sdk_path + "/usr/lib/libz.tbd", "-DZLIB_INCLUDE_DIR=" + sdk_path + "/usr/include", *options)
            run("cmake", "--build", build, "--target", "archive_static", "--parallel", "3")
            headers = build / "Headers"
            headers.mkdir()
            for name in ("archive.h", "archive_entry.h"):
                shutil.copy2(source / "libarchive" / name, headers / name)
            (headers / "module.modulemap").write_text('module CArchive { header "archive.h" header "archive_entry.h" export * }\n')
            framework_args += ["-library", build / "libarchive/libarchive.a", "-headers", headers]
        framework.parent.mkdir(exist_ok=True)
        run("xcodebuild", "-create-xcframework", *framework_args, "-output", framework)
        shutil.copy2(source / "COPYING", WRAPPER / "COPYING.libarchive")
    write_stamp(stamp, fuzz)
    print("Built libarchive " + VERSION + " from checksum-verified source" + ("" if fuzz else " (backend fuzz skipped: run again without --no-fuzz)"))


if __name__ == "__main__":
    main()
