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
            (app / name).write_bytes(github.read(INSIDE + name))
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


def program(data):
    """What the loader reads: minimum iOS, SDK, libraries (name: weak), search paths, sections, other commands, free header room."""
    count, size = struct.unpack_from("<II", data, 16)
    result = {"libraries": {}, "paths": [], "sections": {}, "commands": set(), "segments": []}
    at, first = 32, len(data)
    for _ in range(count):
        command, length = struct.unpack_from("<II", data, at)
        kind = command & 0x7FFFFFFF
        result["commands"].add(kind)
        text = lambda: data[at + struct.unpack_from("<I", data, at + 8)[0]:at + length].split(b"\0")[0].decode()
        if kind in (0xC, 0x18, 0x1F, 0x20, 0x23):
            result["libraries"][text()] = kind == 0x18
        elif kind == 0x1C:
            result["paths"].append(text())
        elif kind == 0x32:
            version = lambda n: f"{n >> 16}.{n >> 8 & 255}"
            platform, minimum, sdk = struct.unpack_from("<III", data, at + 8)
            result.update(platform=platform, minimum=version(minimum), sdk=version(sdk))
        elif kind == 0x19:
            result["segments"].append(data[at + 8:at + 24].rstrip(b"\0").decode())
            for index in range(struct.unpack_from("<I", data, at + 64)[0]):
                name, segment, _, bytes_, offset = struct.unpack_from("<16s16sQQI", data, at + 72 + index * 80)
                result["sections"][segment.rstrip(b"\0").decode() + "," + name.rstrip(b"\0").decode()] = bytes_
                if offset:
                    first = min(first, offset)
        at += length
    result["room"] = first - 32 - size
    return result


def check(new, old, sdk):
    bad = []
    with zipfile.ZipFile(new) as mine, zipfile.ZipFile(old) as github:
        names, theirs = ({n[len(INSIDE):] for n in z.namelist()} for z in (mine, github))
        print("files:", len(names), "GitHub:", len(theirs))
        for title, some in (("only in GitHub's", theirs - names), ("only here", names - theirs),
                            ("other content", {n for n in names & theirs if mine.getinfo(INSIDE + n).CRC != github.getinfo(INSIDE + n).CRC})):
            print(f"{title}:", ", ".join(sorted(some)[:30]) or "none", f"... {len(some)}" if len(some) > 30 else "")
        a, b = (plistlib.loads(z.read(INSIDE + "Info.plist")) for z in (mine, github))
        print("Info.plist:", {k: (b.get(k), a.get(k)) for k in sorted(set(a) | set(b)) if a.get(k) != b.get(k)}, "(GitHub's, here)")
        executables = [n for n in names if re.fullmatch(r"Frameworks/([^/]+)\.framework/\1", n)]
        p, q = program(mine.read(INSIDE + "FileManager")), program(github.read(INSIDE + "FileManager"))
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
            for library in program(mine.read(INSIDE + executable))["libraries"]:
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
