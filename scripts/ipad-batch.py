"""Runs taps, drags and pictures on the connected iPad over one connection (much faster than one command each).

    PYTHONUTF8=1 .tools/ipad/Scripts/python.exe scripts/ipad-batch.py <folder> tap:32,32 wait:1 shot drag:400,700,400,200 shot

Points are those of the screen held in landscape (landscapeLeft, 1210 x 834). The iPad's screenshot command cuts landscape
pictures off: only the left 834 points are in the picture. pinch:x1,y1,x2,y2,x3,y3,x4,y4 moves two fingers. All pictures of
a run are also joined in <folder>/sheet.png. Only with the owner's go-ahead in this session; see audit/TESTING-GUIDE.txt.
"""
import asyncio, io, sys, time
from pathlib import Path
from PIL import Image, ImageDraw
from pymobiledevice3.cli.developer import core_device as cd

FOLDER, STEPS = Path(sys.argv[1]), sys.argv[2:]


def native(x, y):
    return min(1, max(0, 1 - y / 834)), min(1, max(0, x / 1210))


@cd.hid_cli.command("batch")
@cd.async_command
async def batch(service_provider: cd.RSDServiceProviderDep) -> None:
    FOLDER.mkdir(parents=True, exist_ok=True)
    pictures = []
    async with cd.IndigoHIDService(service_provider) as hid, cd.ScreenCaptureService(service_provider) as screen:
        display = await screen.active_display_unique_id()
        for step in STEPS:
            name, _, rest = step.partition(":")
            v = [float(n) for n in rest.split(",") if n]
            if name == "tap":
                await hid.tap(*native(v[0], v[1]), 0.05, cd.DIGITIZER_TARGET_MAIN_SCREEN)
                await asyncio.sleep(0.9)
            elif name == "hold":
                await hid.tap(*native(v[0], v[1]), 0.9, cd.DIGITIZER_TARGET_MAIN_SCREEN)
                await asyncio.sleep(0.9)
            elif name in ("drag", "pinch"):
                second = (*native(*v[4:6]), *native(*v[6:8])) if name == "pinch" else None
                await hid.drag(*native(*v[0:2]), *native(*v[2:4]), 50, 0.8, cd._DIGITIZER_EDGES[cd.DigitizerEdge.NONE], second,
                               cd.DIGITIZER_TARGET_MAIN_SCREEN)
                await asyncio.sleep(1)
            elif name == "wait":
                await asyncio.sleep(v[0])
            elif name == "shot":
                data = (await screen.capture_screenshot(display_unique_id=display))["image"]
                image = Image.open(io.BytesIO(data)).convert("RGB")
                image = image.crop((0, image.height - image.width, image.width, image.height)).resize((834, 834))
                pictures.append(image)
                image.save(FOLDER / f"{len(pictures)}.png")
            else:
                raise SystemExit("Unknown step: " + step)
    if pictures:
        columns = min(3, len(pictures))
        rows = -(-len(pictures) // columns)
        sheet = Image.new("RGB", (columns * 640, rows * 640), "gray")
        for i, image in enumerate(pictures):
            sheet.paste(image.resize((632, 632)), (i % columns * 640 + 4, i // columns * 640 + 4))
            ImageDraw.Draw(sheet).text((i % columns * 640 + 560, i // columns * 640 + 10), str(i + 1), fill="yellow", font_size=40)
        sheet.save(FOLDER / "sheet.png")


started = time.time()
sys.argv = ["ipad-batch", "batch"]
try:
    cd.hid_cli()
finally:
    print(f"{time.time() - started:.1f} s")
