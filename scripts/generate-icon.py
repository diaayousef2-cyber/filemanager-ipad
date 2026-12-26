"""Draws the app icon (light, dark and tinted) without downloaded assets or dependencies.

A folder of frosted glass on the app's indigo, with a sheet of paper inside. Shapes are signed distances, so
every edge is smooth without oversampling. Takes about half a minute.
"""
from pathlib import Path
import json
import math
import struct
import zlib

ROOT = Path(__file__).resolve().parents[1] / "App/Resources/Assets.xcassets"
OUT = ROOT / "AppIcon.appiconset"
SIZE = 1024


def box(x, y, left, top, right, bottom, radius):
    """Distance to a rounded rectangle, negative inside."""
    qx = abs(x - (left + right) / 2) - (right - left) / 2 + radius
    qy = abs(y - (top + bottom) / 2) - (bottom - top) / 2 + radius
    return math.hypot(max(qx, 0), max(qy, 0)) + min(max(qx, qy), 0) - radius


def cover(distance):
    return min(1.0, max(0.0, 0.5 - distance))


def mix(a, b, t):
    return (a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t, a[2] + (b[2] - a[2]) * t)


THEMES = {
    # background top and bottom, back of the folder, paper, front glass top and bottom, front opacity, shadow
    "AppIcon": ((118, 112, 255), (62, 46, 196), (206, 208, 255), (255, 255, 255), (255, 255, 255), (214, 214, 255), 0.80, 0.30),
    "AppIcon-Dark": ((38, 36, 66), (16, 15, 30), (104, 98, 214), (226, 226, 255), (150, 144, 255), (104, 96, 236), 0.88, 0.45),
    "AppIcon-Tinted": ((0, 0, 0), (0, 0, 0), (120, 120, 120), (235, 235, 235), (214, 214, 214), (150, 150, 150), 0.88, 0.0),
}


def picture(theme):
    top, bottom, back, paper, glass_top, glass_bottom, opacity, shade = theme
    rows = bytearray()
    for py in range(SIZE):
        rows.append(0)
        y = py + 0.5
        sky = mix(top, bottom, y / SIZE)
        for px in range(SIZE):
            x = px + 0.5
            # A soft light from the upper left.
            glow = max(0.0, 1 - math.hypot(x - 250, y - 150) / 900) ** 2 * 0.22
            color = mix(sky, (255, 255, 255), glow) if shade else sky
            if 120 < y < 940 and 90 < x < 934:
                if shade:
                    fall = box(x, y - 26, 176, 300, 848, 800, 92)
                    if fall < 70:
                        color = mix(color, (12, 8, 48), shade * max(0.0, 1 - max(0.0, fall + 40) / 110) ** 2)
                # The back, with its tab.
                body = min(box(x, y, 176, 300, 848, 760, 84), box(x, y, 176, 236, 486, 460, 72))
                color = mix(color, back, cover(body))
                # Paper, leaning out of the folder.
                rx, ry = x - 540, y - 420
                turned = (rx * 0.9962 - ry * -0.0872 + 540, rx * -0.0872 + ry * 0.9962 + 420)
                sheet = box(turned[0], turned[1], 286, 268, 770, 700, 40)
                if sheet < 1:
                    ink = paper
                    for line, length in ((338, 640), (396, 560)):
                        ink = mix(ink, back, 0.75 * cover(box(turned[0], turned[1], 344, line, length, line + 22, 11)))
                    color = mix(color, ink, cover(sheet))
                # The front: glass, brighter along its upper edge.
                front = box(x, y, 152, 430, 872, 806, 96)
                if front < 1:
                    t = (y - 430) / 376
                    glass = mix(color, mix(glass_top, glass_bottom, t), opacity)
                    rim = max(0.0, 1 - abs(front + 5) / 6) * max(0.0, 1 - t * 1.5)
                    glass = mix(glass, (255, 255, 255), rim * 0.9)
                    color = mix(color, glass, cover(front))
            rows += bytes((int(color[0] + 0.5), int(color[1] + 0.5), int(color[2] + 0.5)))
    return bytes(rows)


def chunk(kind, data):
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF)


def write(name, theme):
    header = struct.pack(">IIBBBBB", SIZE, SIZE, 8, 2, 0, 0, 0)
    png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) + chunk(b"IDAT", zlib.compress(picture(theme), 9)) + chunk(b"IEND", b"")
    (OUT / f"{name}.png").write_bytes(png)


if __name__ == "__main__":
    OUT.mkdir(parents=True, exist_ok=True)
    (ROOT / "Contents.json").write_text(json.dumps({"info": {"author": "xcode", "version": 1}}))
    images = []
    for name, theme in THEMES.items():
        write(name, theme)
        image = {"filename": f"{name}.png", "idiom": "universal", "platform": "ios", "size": "1024x1024"}
        look = {"AppIcon-Dark": "dark", "AppIcon-Tinted": "tinted"}.get(name)
        if look:
            image["appearances"] = [{"appearance": "luminosity", "value": look}]
        images.append(image)
    (OUT / "Contents.json").write_text(json.dumps({"images": images, "info": {"author": "xcode", "version": 1}}, indent=2))
