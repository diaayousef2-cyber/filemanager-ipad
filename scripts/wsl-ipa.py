"""The parts of scripts/wsl-ipa.sh that are not compiling: `assemble` fills the app folder, `check` examines the finished IPA
and lists what differs from the IPA that GitHub built (`python3 scripts/wsl-ipa.py check NEW.ipa GITHUB.ipa SDK`)."""
import plistlib
import re
import shutil
import struct
import subprocess
import sys
import zipfile
from pathlib import Path

INSIDE = "Payload/FileManager.app/"
FROM_REFERENCE = ("Assets.car", "AppIcon60x60@2x.png", "AppIcon76x76@2x~ipad.png")  # what a Mac makes of the asset catalog


def information(tree, reference, sdk):
    """The app's Info.plist: XcodeGen's (from project.yml), variables filled in, and the keys Xcode adds."""
    import yaml
    project = yaml.safe_load((tree / "project.yml").read_text(encoding="utf-8"))
    target = project["targets"]["FileManager"]
    settings = dict(project["settings"]["base"], **target["settings"]["base"])
    text = (tree / "App/Info.plist").read_text(encoding="utf-8")
    written = plistlib.loads(text.encode())
    standard = {"CFBundleDevelopmentRegion", "CFBundleExecutable", "CFBundleIdentifier", "CFBundleInfoDictionaryVersion", "CFBundlePackageType"}
    wanted = target["info"]["properties"]
    if {k: v for k, v in written.items() if k not in standard} != {k: v for k, v in wanted.items() if k not in standard} or not standard <= set(written):
        raise SystemExit("App/Info.plist and project.yml differ: run xcodegen, or change App/Info.plist to the values of project.yml.")
    values = {"PRODUCT_BUNDLE_IDENTIFIER": settings["PRODUCT_BUNDLE_IDENTIFIER"], "DEVELOPMENT_LANGUAGE": "en", "EXECUTABLE_NAME": "FileManager",
              "PRODUCT_NAME": "FileManager", "PRODUCT_BUNDLE_PACKAGE_TYPE": "APPL"}
    result = plistlib.loads(re.sub(r"\$\((\w+)\)", lambda found: values[found[1]], text).encode())
    system = plistlib.loads((sdk / "System/Library/CoreServices/SystemVersion.plist").read_bytes())
    github = plistlib.loads(reference.read(INSIDE + "Info.plist"))
    if github["DTSDKBuild"] != system["ProductBuildVersion"]:
        raise SystemExit("GitHub's IPA was built with another SDK than the one installed here.")
    result.update(MinimumOSVersion=settings["IPHONEOS_DEPLOYMENT_TARGET"], UIDeviceFamily=[int(n) for n in settings["TARGETED_DEVICE_FAMILY"].split(",")])
    # Facts about the SDK (the same one) and the compiled icons.
    for name in ("CFBundleSupportedPlatforms", "UIRequiredDeviceCapabilities", "CFBundleIcons", "CFBundleIcons~ipad", "DTCompiler", "DTPlatformBuild",
                 "DTPlatformName", "DTPlatformVersion", "DTSDKBuild", "DTSDKName", "DTXcode", "DTXcodeBuild"):
        result[name] = github[name]
    return result


def assemble(tree, work, reference, sdk):
    app = tree / "build/DerivedData/Build/Products/Release-iphoneos/FileManager.app"
    shutil.rmtree(app, ignore_errors=True)
    (app / "Frameworks").mkdir(parents=True)
    with zipfile.ZipFile(reference) as github:
        (app / "Info.plist").write_bytes(plistlib.dumps(information(tree, github, sdk), fmt=plistlib.FMT_BINARY))
        for name in FROM_REFERENCE:
            with github.open(INSIDE + name) as src, (app / name).open("xb") as dst:
                shutil.copyfileobj(src, dst, length=1024 * 1024)
        # package-ipa.py takes the notices from the package checkouts.
        checkout = tree / "build/DerivedData/SourcePackages/checkouts/vlckit"
        checkout.mkdir(parents=True, exist_ok=True)
        (checkout / "COPYING").write_bytes(github.read(INSIDE + "ThirdPartyNotices/vlckit/COPYING"))
    (app / "PkgInfo").write_text("APPL????")
    for folder in (tree / "App", tree / "Extractor/App"):
        for file in folder.rglob("*"):
            inside = file.relative_to(folder)
            if not file.is_file() or any(part.endswith(".xcassets") for part in inside.parts) or file.suffix in (".swift", ".c", ".h") \
                    or str(inside) in ("Info.plist", "FileManager.entitlements"):
                continue
            if file.suffix not in (".js", ".txt", ".json", ".css", ".html"):
                raise SystemExit(f"{inside}: a kind of resource this script does not know; Xcode might compile it.")
            if (app / file.name).exists():
                raise SystemExit(f"{file.name}: two resources with this name.")
            shutil.copyfile(file, app / file.name)
    python = tree / "build/Dependencies/python/Python.xcframework/ios-arm64/Python.framework"
    for source in (python, work / "fw/VLCKit.framework"):
        shutil.copytree(source, app / "Frameworks" / source.name, ignore=lambda _, names: [n for n in names if n in ("Headers", "PrivateHeaders", "Modules")])
    subprocess.run([sys.executable, str(tree / "Extractor/scripts/install-python.py")], check=True, env={
        "PATH": "/usr/bin:/bin", "PROJECT_DIR": str(tree), "CODESIGNING_FOLDER_PATH": str(app), "EFFECTIVE_PLATFORM_NAME": "-iphoneos",
        "ARCHS": "arm64", "PRODUCT_BUNDLE_IDENTIFIER": "local.personal.filemanager", "PYTHONDONTWRITEBYTECODE": "1"})
    import runpy
    archives = runpy.run_path(str(tree / "scripts/prepare-archives.py"))
    wrapper = tree / "build/Dependencies/libarchive-swift"
    wrapper.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(Path.home() / "apple-build/deps/wrapper/LICENSE", wrapper / "LICENSE")
    shutil.copyfile(work / "la/COPYING", wrapper / "COPYING.libarchive")
    archives["write_stamp"](wrapper / "FileManager-dependency.json", False)


def program(data, file_size=None):
    """What the loader reads: minimum iOS, SDK, libraries (name: weak), search paths, sections, other commands, free header room."""
    if len(data) < 32 or data[:4] != b"\xcf\xfa\xed\xfe":
        raise ValueError("expected a 64-bit little-endian device Mach-O")
    count, size = struct.unpack_from("<II", data, 16)
    if size > 16 * 1024 * 1024 or 32 + size > len(data) or count > size // 8:
        raise ValueError("invalid Mach-O load command table")
    result = {"libraries": {}, "paths": [], "sections": {}, "commands": set(), "segments": []}
    at, first = 32, len(data) if file_size is None else file_size
    for _ in range(count):
        if at + 8 > 32 + size: raise ValueError("truncated Mach-O load command")
        command, length = struct.unpack_from("<II", data, at)
        if length < 8 or at + length > 32 + size: raise ValueError("invalid Mach-O load command size")
        kind = command & 0x7FFFFFFF
        result["commands"].add(kind)
        def text():
            if length < 12: raise ValueError("truncated Mach-O command string")
            offset = struct.unpack_from("<I", data, at + 8)[0]
            if not 12 <= offset < length: raise ValueError("invalid Mach-O command string offset")
            name = data[at + offset:at + length]
            if b"\0" not in name: raise ValueError("unterminated Mach-O command string")
            return name.split(b"\0", 1)[0].decode()
        if kind in (0xC, 0x18, 0x1F, 0x20, 0x23):
            result["libraries"][text()] = kind == 0x18
        elif kind == 0x1C:
            result["paths"].append(text())
        elif kind == 0x32:
            if length < 24: raise ValueError("truncated Mach-O build version")
            version = lambda n: f"{n >> 16}.{n >> 8 & 255}" + (f".{n & 255}" if n & 255 else "")
            platform, minimum, sdk = struct.unpack_from("<III", data, at + 8)
            result.update(platform=platform, minimum=version(minimum), sdk=version(sdk))
        elif kind == 0x19:
            if length < 72: raise ValueError("truncated Mach-O segment")
            sections = struct.unpack_from("<I", data, at + 64)[0]
            if sections > (length - 72) // 80: raise ValueError("truncated Mach-O sections")
            result["segments"].append(data[at + 8:at + 24].rstrip(b"\0").decode())
            for index in range(sections):
                name, segment, _, bytes_, offset = struct.unpack_from("<16s16sQQI", data, at + 72 + index * 80)
                result["sections"][segment.rstrip(b"\0").decode() + "," + name.rstrip(b"\0").decode()] = bytes_
                if offset:
                    first = min(first, offset)
        at += length
    if at != 32 + size: raise ValueError("trailing Mach-O load command bytes")
    result["room"] = first - 32 - size
    return result


def program_entry(archive, name):
    """Inspect only loader metadata; don't inflate an entire VLC/Python framework to compare it."""
    info = archive.getinfo(INSIDE + name)
    with archive.open(info) as stream:
        header = stream.read(32)
        fat = {b"\xca\xfe\xba\xbe": (">", False), b"\xbe\xba\xfe\xca": ("<", False),
               b"\xca\xfe\xba\xbf": (">", True), b"\xbf\xba\xfe\xca": ("<", True)}
        file_size = info.file_size
        if header[:4] in fat:
            endian, wide = fat[header[:4]]
            if len(header) < 8: raise ValueError("truncated universal binary: " + name)
            count = struct.unpack_from(endian + "I", header, 4)[0]
            entry_size = 32 if wide else 20
            if not 1 <= count <= 64 or 8 + count * entry_size > file_size:
                raise ValueError("invalid universal binary index: " + name)
            stream.seek(8)
            table = stream.read(count * entry_size)
            if len(table) != count * entry_size: raise ValueError("truncated universal binary index: " + name)
            candidates = []
            for i in range(count):
                cpu, subtype, offset, length = struct.unpack_from(endian + ("IIQQ" if wide else "IIII"), table, i * entry_size)
                if offset < 8 + len(table) or length < 32 or offset + length > file_size:
                    raise ValueError("invalid universal binary slice: " + name)
                if cpu == 0x0100000C:
                    candidates.append((subtype & 0x00ffffff, offset, length))
            if not candidates: raise ValueError("missing device arm64 slice: " + name)
            # The iPad app targets the ordinary arm64 ABI, not an optional specialized ABI.
            _, offset, file_size = min(candidates)
            stream.seek(offset)
            header = stream.read(32)
        if len(header) != 32 or header[:4] != b"\xcf\xfa\xed\xfe" or struct.unpack_from("<I",header,4)[0] != 0x0100000C:
            raise ValueError("invalid device arm64 Mach-O: " + name)
        size = struct.unpack_from("<I", header, 20)[0]
        if size > 16 * 1024 * 1024 or size > file_size - 32:
            raise ValueError("invalid Mach-O load command table: " + name)
        commands = stream.read(size)
    return program(header + commands, file_size)


def bundle_files(archive):
    files = [i.filename[len(INSIDE):] for i in archive.infolist() if i.filename.startswith(INSIDE) and not i.is_dir()]
    if len(set(files)) != len(files): raise ValueError("duplicate bundle member; artifact comparison is ambiguous")
    return set(files)


def check(new, old, sdk):
    bad = []
    with zipfile.ZipFile(new) as mine, zipfile.ZipFile(old) as github:
        names, theirs = (bundle_files(z) for z in (mine, github))
        print("files:", len(names), "GitHub:", len(theirs))
        for title, some in (("only in GitHub's", theirs - names), ("only here", names - theirs),
                            ("other content", {n for n in names & theirs if mine.getinfo(INSIDE + n).CRC != github.getinfo(INSIDE + n).CRC})):
            print(f"{title}:", ", ".join(sorted(some)[:30]) or "none", f"... {len(some)}" if len(some) > 30 else "")
        a, b = (plistlib.loads(z.read(INSIDE + "Info.plist")) for z in (mine, github))
        print("Info.plist:", {k: (b.get(k), a.get(k)) for k in sorted(set(a) | set(b)) if a.get(k) != b.get(k)}, "(GitHub's, here)")
        executables = [n for n in names if re.fullmatch(r"Frameworks/([^/]+)\.framework/\1", n)]
        p, q = program_entry(mine, "FileManager"), program_entry(github, "FileManager")
        print("program:", mine.getinfo(INSIDE + "FileManager").file_size, "bytes, GitHub:", github.getinfo(INSIDE + "FileManager").file_size)
        print("libraries only in GitHub's:", sorted(set(q["libraries"]) - set(p["libraries"])))
        print("libraries only here:", sorted(set(p["libraries"]) - set(q["libraries"])))
        print("required here, optional in GitHub's:", sorted(n for n, weak in p["libraries"].items() if not weak and q["libraries"].get(n)))
        print("sections only in GitHub's:", sorted(set(q["sections"]) - set(p["sections"])), "only here:", sorted(set(p["sections"]) - set(q["sections"])))
        print("load commands only in GitHub's:", sorted(map(hex, q["commands"] - p["commands"])), "only here:", sorted(map(hex, p["commands"] - q["commands"])))
        for key in ("platform", "minimum", "sdk", "paths"):
            if p[key] != q[key]:
                bad.append(f"{key}: {p[key]}, GitHub's {q[key]}")
        for name, size in q["sections"].items():
            if "swift5" in name or "objc_classlist" in name or "objc_protolist" in name or "objc_catlist" in name or "swift_as" in name:
                if name not in p["sections"]:
                    bad.append(f"section {name} is missing")
                elif p["sections"][name] < size * 0.8:
                    bad.append(f"section {name}: {p['sections'][name]} bytes, GitHub's {size}")
        if p["room"] < 4096:
            bad.append(f"only {p['room']} bytes free for the load commands that signing tools and LiveContainer add")
        for executable in ["FileManager", *executables]:
            for library in (p if executable == "FileManager" else program_entry(mine, executable))["libraries"]:
                if library.startswith("@rpath/"):
                    if "Frameworks/" + library[7:] not in names:
                        bad.append(f"{executable} needs {library}, which is not in the app")
                elif not any((sdk / library.lstrip("/")).with_suffix(end).exists() for end in (".tbd",)) and not Path(str(sdk) + library + ".tbd").exists():
                    bad.append(f"{executable} needs {library}, which iOS does not have")
        for name in FROM_REFERENCE + ("Info.plist", "PkgInfo", "python/app/fm_extract.py", "Frameworks/VLCKit.framework/VLCKit", "Frameworks/Python.framework/Python"):
            if name not in names:
                bad.append(name + " is missing")
    print("\n".join("BAD: " + line for line in bad) or "check: good")
    return bad


if __name__ == "__main__":
    if sys.argv[1] == "assemble":
        assemble(*map(Path, sys.argv[2:6]))
    else:
        sys.exit(1 if check(sys.argv[2], sys.argv[3], Path(sys.argv[4])) else 0)
