"""Generate the ordinary folder app icon without downloaded assets or dependencies."""
from pathlib import Path
import json
import math
import struct
import zlib

ROOT = Path(__file__).resolve().parents[1] / "App/Resources/Assets.xcassets"
OUT = ROOT / "AppIcon.appiconset"
OUT.mkdir(parents=True, exist_ok=True)
(ROOT / "Contents.json").write_text(json.dumps({"info": {"author": "xcode", "version": 1}}))

def rounded(x, y, left, top, right, bottom, radius):
    cx = max(left + radius, min(x, right - radius))
    cy = max(top + radius, min(y, bottom - radius))
    return (x - cx) ** 2 + (y - cy) ** 2 <= radius ** 2

def pixel(x, y):
    bg = (244, 247, 253)
    # A restrained blue folder, with an ordinary document peeking above its front.
    back = rounded(x, y, 192, 290, 832, 748, 55) or rounded(x, y, 192, 247, 470, 422, 45)
    if back:
        bg = (83, 122, 239)
    if rounded(x, y, 266, 328, 754, 668, 28):
        bg = (237, 244, 255)
    if 320 <= x <= 645 and 384 <= y <= 399:
        bg = (191, 210, 249)
    if 320 <= x <= 580 and 430 <= y <= 445:
        bg = (191, 210, 249)
    if rounded(x, y, 174, 469, 850, 791, 55):
        t = (y - 469) / 322
        bg = (int(74 - t * 25), int(137 - t * 35), int(250 - t * 16))
    return bg

rows = bytearray()
for y in range(1024):
    rows.append(0)
    for x in range(1024):
        samples = [pixel(x + dx, y + dy) for dx, dy in ((0.25, .25), (.75, .25), (.25, .75), (.75, .75))]
        rows.extend(sum(p[c] for p in samples) // 4 for c in range(3))

def chunk(kind, data):
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xffffffff)

png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 1024, 1024, 8, 2, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(rows, 9)) + chunk(b"IEND", b"")
(OUT / "AppIcon.png").write_bytes(png)
(OUT / "Contents.json").write_text(json.dumps({"images": [{"filename": "AppIcon.png", "idiom": "universal", "platform": "ios", "size": "1024x1024"}], "info": {"author": "xcode", "version": 1}}, indent=2))
