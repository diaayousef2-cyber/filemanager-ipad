"""Inspect the declared memory entitlements in one unsigned-development IPA or thin arm64 Mach-O.

This verifies the packaged metadata, not the signing identity or what a sideloading host will grant.
"""
import os
import plistlib
import struct
import sys
import zipfile

WANTED = ("com.apple.developer.kernel.increased-memory-limit", "com.apple.developer.kernel.extended-virtual-addressing")
MAX_METADATA = 2 * 1024 * 1024


def need(condition, message):
    if not condition:
        raise ValueError(message)


def read_n(f, n):
    data = f.read(n)
    need(len(data) == n, "truncated executable")
    return data


def entitlements(f, length):
    header = read_n(f, 32)
    need(header[:4] == b"\xcf\xfa\xed\xfe", "expected a thin 64-bit Mach-O")
    count, size = struct.unpack_from("<II", header, 16)
    need(count <= size // 8 and size <= min(length - 32, 16 * 1024 * 1024), "invalid Mach-O load command table")
    cmds = read_n(f, size)
    at = 0
    sig = None
    for _ in range(count):
        need(at + 8 <= size, "truncated Mach-O load command")
        cmd, n = struct.unpack_from("<II", cmds, at)
        need(n >= 8 and at + n <= size, "invalid Mach-O load command length")
        if cmd == 0x1D:  # LC_CODE_SIGNATURE
            need(n == 16 and sig is None, "ambiguous Mach-O signature command")
            sig = struct.unpack_from("<II", cmds, at+8)
        at += n
    need(at == size, "unaccounted load command data")
    if not sig:
        return None
    start, length_sig = sig
    need(start >= 32 + size and length_sig >= 12 and start + length_sig <= length, "invalid signature location")
    f.seek(start)
    magic, blob_size, entries = struct.unpack(">III", read_n(f, 12))
    need(magic == 0xFADE0CC0 and 12 <= blob_size <= length_sig and entries <= min(4096, (blob_size - 12) // 8),
         "invalid signature index")
    index = read_n(f, entries * 8)
    offsets = [offset for kind, offset in struct.iter_unpack(">II", index) if kind == 5]
    if not offsets:
        return {}
    need(len(offsets) == 1 and 12 + entries * 8 <= offsets[0] <= blob_size - 8, "invalid entitlements slot")
    f.seek(start + offsets[0])
    magic, n = struct.unpack(">II", read_n(f, 8))
    need(magic == 0xFADE7171 and 8 <= n <= min(MAX_METADATA, blob_size - offsets[0]), "invalid entitlements blob")
    result = plistlib.loads(read_n(f, n-8))
    need(isinstance(result, dict), "invalid entitlements plist")
    return result


def get(path):
    if not zipfile.is_zipfile(path):
        with open(path, "rb") as f:
            return entitlements(f, os.fstat(f.fileno()).st_size)
    with zipfile.ZipFile(path) as archive:
        names = [e for e in archive.infolist() if len(e.filename.split("/")) == 3 and
                 e.filename.startswith("Payload/") and e.filename.endswith(".app/Info.plist")]
        need(len(names) == 1 and 0 < names[0].file_size <= MAX_METADATA, "expected exactly one app Info.plist")
        plist = plistlib.loads(archive.read(names[0]))
        name = plist.get("CFBundleExecutable")
        need(isinstance(name, str) and name not in ("", ".", "..") and "/" not in name and "\\" not in name, "invalid executable name")
        target = names[0].filename.rsplit("/", 1)[0] + "/" + name
        programs = [e for e in archive.infolist() if e.filename == target]
        need(len(programs) == 1, "expected exactly one executable")
        with archive.open(programs[0]) as f:
            return entitlements(f, programs[0].file_size)


def missing(path):
    found = get(path)
    print(f"{path}: " + ("no signature" if found is None else "no entitlements" if not found else ""))
    for name, value in (found or {}).items():
        print(f"  {name} = {value}")
    return [name for name in WANTED if (found or {}).get(name) is not True]


if __name__ == "__main__":
    absent = missing(sys.argv[1])
    for name in absent:
        print(f"MISSING {name}")
    sys.exit(1 if absent else 0)
