"""Run an owner-authorized UI tour using a single USB session. Validate every step before any tap.

ipad-batch.py <fresh folder> [upright] tap:x,y hold:x,y drag:x1,y1,x2,y2 pinch:x1,y1,x2,y2,x3,y3,x4,y4 wait:seconds shot
ipad-batch.py --validate <steps...>   local check only, no device libraries needed
Points: 1210x834 landscape or 834x1210 upright. Screenshots plus an index sheet per 12 images.
Use only the staged test copy on the layout specified by the tour (audit/TESTING-GUIDE.txt).
"""
import asyncio
import io
import math
import sys
import time
from pathlib import Path

ARITY = {"tap": 2, "hold": 2, "drag": 4, "pinch": 8, "wait": 1, "shot": 0}
PAGE = 12


def parse_steps(tokens):
    if not tokens or len(tokens) > 1500 or tokens.count("upright") > 1:
        raise ValueError("expected 1 to 1500 tour steps and at most one upright flag")
    upright = "upright" in tokens
    width, height = (834, 1210) if upright else (1210, 834)
    plan = []
    for step in tokens:
        if step == "upright":
            continue
        name, sep, arguments = step.partition(":")
        if name not in ARITY or bool(sep) != bool(ARITY[name]):
            raise ValueError("unknown or malformed step: " + step)
        numbers = [float(n) for n in arguments.split(",")] if sep else []
        if len(numbers) != ARITY[name] or not all(math.isfinite(x) for x in numbers):
            raise ValueError("wrong number of finite arguments: " + step)
        if name == "wait":
            if not 0 <= numbers[0] <= 600:
                raise ValueError("wait must be between 0 and 600 seconds")
        elif any(not (0 <= x <= width and 0 <= y <= height) for x, y in zip(numbers[::2], numbers[1::2])):
            raise ValueError("point outside selected orientation: " + step)
        plan.append((name, numbers))
    if not plan:
        raise ValueError("empty tour")
    return upright, plan


def native(x, y, upright):
    return (x / 834, y / 1210) if upright else (1 - y / 834, x / 1210)


def run(folder, upright, plan):
    from PIL import Image, ImageDraw
    from pymobiledevice3.cli.developer import core_device as cd
    # The physical-device CLI inspects this annotation when it registers the command.
    @cd.hid_cli.command("batch")
    @cd.async_command
    async def batch(service_provider: cd.RSDServiceProviderDep) -> None:
        total = sum(name == "shot" for name, _ in plan)
        count = 0
        sheet = None
        async with cd.IndigoHIDService(service_provider) as hid, cd.ScreenCaptureService(service_provider) as screen:
            display = await screen.active_display_unique_id()
            for name, values in plan:
                points = [native(x, y, upright) for x, y in zip(values[::2], values[1::2])]
                if name in ("tap", "hold"):
                    await hid.tap(*points[0], 0.05 if name == "tap" else 0.9, cd.DIGITIZER_TARGET_MAIN_SCREEN)
                    await asyncio.sleep(0.9)
                elif name in ("drag", "pinch"):
                    second = (*points[2], *points[3]) if name == "pinch" else None
                    await hid.drag(*points[0], *points[1], 50, 0.8, cd._DIGITIZER_EDGES[cd.DigitizerEdge.NONE],
                                   second, cd.DIGITIZER_TARGET_MAIN_SCREEN)
                    await asyncio.sleep(1)
                elif name == "wait":
                    await asyncio.sleep(values[0])
                else:
                    data = (await screen.capture_screenshot(display_unique_id=display))["image"]
                    with Image.open(io.BytesIO(data)) as raw:
                        if raw.width > raw.height:
                            image = raw.resize((1210, 834))
                        elif upright:
                            image = raw.resize((834, 1210))
                        else:
                            image = raw.crop((0, raw.height - raw.width, raw.width, raw.height)).resize((834, 834))
                    count += 1
                    with (folder / f"{count}.png").open("xb") as f:
                        image.save(f, format="PNG")
                    page_index, cell = divmod(count - 1, PAGE)
                    on_page = min(PAGE, total - page_index * PAGE)
                    cols = min(3, on_page)
                    if not cell:
                        sheet = Image.new("RGB", (cols * 640, ((on_page + cols - 1) // cols) * 640), "gray")
                    image.thumbnail((632, 632))
                    x, y = cell % cols * 640, cell // cols * 640
                    sheet.paste(image, (x + 4, y + 4))
                    ImageDraw.Draw(sheet).text((x + 550, y + 10), str(count), fill="yellow", font_size=40)
                    image.close()
                    if cell + 1 == on_page:
                        dest = "sheet.png" if page_index == 0 else f"sheet-{page_index + 1}.png"
                        with (folder / dest).open("xb") as f:
                            sheet.save(f, format="PNG")
                        sheet.close()
                        sheet = None

    sys.argv = ["ipad-batch", "batch"]
    cd.hid_cli()


def main(argv):
    if len(argv) < 2:
        raise SystemExit(__doc__)
    upright, plan = parse_steps(argv[1:])
    if argv[0] == "--validate":
        print("valid", len(plan), "steps")
        return
    folder = Path(argv[0])
    folder.mkdir(parents=True, exist_ok=False)
    started = time.monotonic()
    try:
        run(folder, upright, plan)
    finally:
        print(f"{time.monotonic() - started:.1f} s")


if __name__ == "__main__":
    main(sys.argv[1:])
