"""Shows the entitlements in an app's program file: python scripts/ipa-entitlements.py build/FileManager-unsigned.ipa

Takes an .ipa or a Mach-O file and needs no Mac. Reads the code signature itself, as signing tools do.
Exit 1 when one of the two memory entitlements is missing.
"""
import plistlib
import struct
import sys
import zipfile

WANTED = ("com.apple.developer.kernel.increased-memory-limit", "com.apple.developer.kernel.extended-virtual-addressing")


def entitlements(program):
    """The signature's entitlements ({} when signed without any), or None when the file has no signature."""
    if program[:4] != b"\xcf\xfa\xed\xfe":
        raise ValueError("not a 64-bit Mach-O file")
    commands, at = struct.unpack_from("<I", program, 16)[0], 32
    for _ in range(commands):
        command, size = struct.unpack_from("<II", program, at)
        if command == 0x1D:  # LC_CODE_SIGNATURE
            start = struct.unpack_from("<I", program, at + 8)[0]
            magic, _, count = struct.unpack_from(">III", program, start)
            if magic != 0xFADE0CC0:
                raise ValueError("damaged code signature")
            for index in range(count):
                kind, offset = struct.unpack_from(">II", program, start + 12 + index * 8)
                blob, length = struct.unpack_from(">II", program, start + offset)
                if kind == 5 and blob == 0xFADE7171:
                    return plistlib.loads(program[start + offset + 8:start + offset + length])
            return {}
        at += size
    return None


def program(path):
    if not zipfile.is_zipfile(path):
        return open(path, "rb").read()
    with zipfile.ZipFile(path) as archive:
        info = next(n for n in archive.namelist() if n.count("/") == 2 and n.endswith(".app/Info.plist"))
        name = plistlib.loads(archive.read(info))["CFBundleExecutable"]
        return archive.read(info.rsplit("/", 1)[0] + "/" + name)


def missing(path):
    """Prints what is there; the wanted names that are not."""
    found = entitlements(program(path))
    print(f"{path}: " + ("no signature" if found is None else "no entitlements" if not found else ""))
    for name, value in (found or {}).items():
        print(f"  {name} = {value}")
    return [name for name in WANTED if (found or {}).get(name) is not True]


if __name__ == "__main__":
    absent = missing(sys.argv[1])
    for name in absent:
        print(f"MISSING {name}")
    sys.exit(1 if absent else 0)
