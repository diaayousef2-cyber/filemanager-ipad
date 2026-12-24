"""Puts a test build of the app on the connected iPad, beside the owner's real File Manager. See audit/TESTING-GUIDE.txt.

Run with PYTHONUTF8=1 .tools/ipad/Scripts/python.exe scripts/ipad-test-app.py ...
    install <in.ipa>          everything at once: make, send, install or replace the test copy, check, clean, open it
    open                      opens the installed test copy
    make <in.ipa> <out.ipa>   a copy named "FM 3.0 Test" with its own identifier, so LiveContainer keeps it apart
    send <out.ipa>            copies it into LiveContainer's folder; refuses the real app's identifier, never overwrites
    check                     which File Manager copies are installed, their versions and keychain groups (reads only)
    clean <name.ipa>          removes the copied IPA again; the installed app stays
"""
import asyncio, inspect, io, os, plistlib, sys, tempfile, time, zipfile

REAL, TEST = "local.personal.filemanager", "local.personal.fm3test"
HOST = "com.kdt.livecontainer.9SMT95SW5V"  # the normal LiveContainer; LiveContainer2 and 3 cannot install apps


def info(ipa):
    with zipfile.ZipFile(ipa) as z:
        name = next(n for n in z.namelist() if n.count("/") == 2 and n.endswith(".app/Info.plist"))
        return name, plistlib.loads(z.read(name))


def make(source, target):
    name, plist = info(source)
    assert plist["CFBundleIdentifier"] == REAL, "not a File Manager IPA"
    plist["CFBundleIdentifier"] = TEST
    plist["CFBundleDisplayName"] = plist["CFBundleName"] = "FM 3.0 Test"
    if "BGTaskSchedulerPermittedIdentifiers" in plist:
        plist["BGTaskSchedulerPermittedIdentifiers"] = [i.replace(REAL, TEST) for i in plist["BGTaskSchedulerPermittedIdentifiers"]]
    with zipfile.ZipFile(source) as a, zipfile.ZipFile(target, "x", zipfile.ZIP_DEFLATED) as b:
        for item in a.infolist():
            b.writestr(item, plistlib.dumps(plist, fmt=plistlib.FMT_BINARY) if item.filename == name else a.read(item))
    assert zipfile.ZipFile(target).testzip() is None
    print("made", target, plist["CFBundleShortVersionString"], plist["CFBundleVersion"])


async def wait(value):
    return await value if inspect.isawaitable(value) else value


async def device(command, path=None):
    from pymobiledevice3.lockdown import create_using_usbmux
    from pymobiledevice3.services.house_arrest import HouseArrestService
    lockdown = await wait(create_using_usbmux())
    box = await wait(HouseArrestService.create(lockdown, HOST, documents_only=True)) if hasattr(HouseArrestService, "create") \
        else HouseArrestService(lockdown, HOST, documents_only=True)
    if hasattr(box, "connect"):
        await wait(box.connect())
    if command == "send":
        assert info(path)[1]["CFBundleIdentifier"] == TEST, "only an IPA made with 'make' may be sent"
        name = os.path.basename(path)
        assert name not in await wait(box.listdir("/Documents")), name + " is already there"
        with open(path, "rb") as file:
            await wait(box.set_file_contents("/Documents/" + name, file.read()))
        size = (await wait(box.stat("/Documents/" + name)))["st_size"]
        assert size == os.path.getsize(path), "size differs on the iPad"
        print("sent", name, size)
    elif command == "clean":
        name = os.path.basename(path)
        assert name.lower().endswith(".ipa") and "test" in name.lower(), "removes only a test IPA"
        await wait(box.rm_single("/Documents/" + name))
        print("removed:", name not in await wait(box.listdir("/Documents")))
    elif command == "check":
        for app in (REAL, TEST):
            try:
                plist = plistlib.loads(await wait(box.get_file_contents(f"/Documents/Applications/{app}.app/Info.plist")))
                print(app, plist["CFBundleShortVersionString"], plist["CFBundleVersion"])
            except Exception as error:
                print(app, "not installed", type(error).__name__)
        root = "/Documents/Data/Application"
        for folder in await wait(box.listdir(root)):
            try:
                entry = plistlib.loads(await wait(box.get_file_contents(f"{root}/{folder}/LCContainerInfo.plist")))
            except Exception:
                continue
            if entry.get("appIdentifier") in (REAL, TEST):
                print("  data of", entry["appIdentifier"], "keychain group", entry.get("keychainGroupId"))


async def box_service():
    from pymobiledevice3.lockdown import create_using_usbmux
    from pymobiledevice3.services.house_arrest import HouseArrestService
    from pymobiledevice3.services.installation_proxy import InstallationProxyService
    lockdown = await wait(create_using_usbmux())
    apps = await wait(InstallationProxyService(lockdown=lockdown).get_apps(bundle_identifiers=[HOST]))
    return await wait(HouseArrestService.create(lockdown, HOST, documents_only=True)), apps[HOST]["Container"]


async def program(box, app):
    """What tells one installed version from another: when its program was written, and its size. None when it is not there."""
    folder = f"/Documents/Applications/{app}.app"
    try:
        plist = plistlib.loads(await wait(box.get_file_contents(folder + "/Info.plist")))
        stat = await wait(box.stat(f"{folder}/{plist['CFBundleExecutable']}"))
        return stat["st_mtime"], stat["st_size"]
    except Exception:
        return None


async def link(cd, provider, address, restart):
    """Opens an address in LiveContainer. pymobiledevice3 has no option for it; this is the form Apple's devicectl sends."""
    async with cd.AppServiceService(provider) as service:
        await service.invoke("com.apple.coredevice.feature.launchapplication", {
            "applicationSpecifier": {"bundleIdentifier": {"_0": HOST}},
            "options": {"arguments": [], "environmentVariables": {}, "standardIOUsesPseudoterminals": True, "startStopped": False,
                        "terminateExisting": restart, "user": {"shortName": "mobile"}, "platformSpecificOptions": plistlib.dumps({}),
                        "payloadURL": {"relative": address}},
            "standardIOIdentifiers": {}})


def replace_button(data):
    """The middle of the red "local.personal.fm3test.app" in LiveContainer's question, as parts of the screen, or None.
    It only ever lists apps with the identifier of the IPA, which is the test copy's."""
    from PIL import Image
    image = Image.open(io.BytesIO(data)).convert("RGB")
    if image.width < image.height:
        return None
    image = image.resize((1210, 834))
    red = [(x, y) for y in range(300, 640, 2) for x in range(470, 740, 2)
           if (c := image.getpixel((x, y)))[0] > 200 and 80 < c[1] < 150 and 80 < c[2] < 150]
    if len(red) < 60 or max(y for _, y in red) - min(y for _, y in red) > 24:
        return None
    return sum(x for x, _ in red) / len(red) / 1210, sum(y for _, y in red) / len(red) / 834


def on_device(source=None):
    """Opens the test copy; with an IPA installs it first."""
    from pymobiledevice3.cli.developer import core_device as cd
    opening = f"livecontainer://livecontainer-launch?bundle-name={TEST}.app"

    @cd.hid_cli.command("run")
    @cd.async_command
    async def run(service_provider: cd.RSDServiceProviderDep) -> None:
        if source:
            box, container = await box_service()
            before, real = await program(box, TEST), await program(box, REAL)
            name = f"FM-3.0-Test-{int(time.time())}.ipa"
            with tempfile.TemporaryDirectory() as folder:
                make(source, os.path.join(folder, name))
                with open(os.path.join(folder, name), "rb") as file:
                    await wait(box.set_file_contents("/Documents/" + name, file.read()))
            try:
                await link(cd, service_provider, f"livecontainer://install?url=file://{container}/Documents/{name}", True)
                await install(cd, service_provider, box, before)
            finally:
                if name in await wait(box.listdir("/Documents")):
                    await wait(box.rm_single("/Documents/" + name))
            assert await program(box, REAL) == real, "THE REAL APP CHANGED"
            print("installed; the real app is unchanged")
        await link(cd, service_provider, opening, bool(source))
        print("opened")

    async def install(cd, provider, box, before):
        asked, last, end = False, None, time.time() + 90
        async with cd.IndigoHIDService(provider) as hid, cd.ScreenCaptureService(provider) as screen:
            display = await screen.active_display_unique_id()
            while time.time() < end:
                await asyncio.sleep(1)
                now = await program(box, TEST)
                if now and now != before:
                    if now == last:
                        await asyncio.sleep(2)  # LiveContainer finishes its own notes about the app
                        return
                    last = now
                    continue
                if not asked:
                    picture = (await screen.capture_screenshot(display_unique_id=display))["image"]
                    if place := replace_button(picture):
                        x, y = place
                        await hid.tap(1 - y, x, 0.05, cd.DIGITIZER_TARGET_MAIN_SCREEN)
                        asked = True
        raise SystemExit("Not installed after 90 seconds. Look at the iPad: scripts/ipad-batch.py <folder> shot")

    sys.argv = ["ipad-test-app", "run"]
    cd.hid_cli()


command, arguments = (sys.argv[1:2] or [""])[0], sys.argv[2:]
if command == "make" and len(arguments) == 2:
    make(*arguments)
elif command == "install" and len(arguments) == 1:
    on_device(arguments[0])
elif command == "open" and not arguments:
    on_device()
elif (command in ("send", "clean") and len(arguments) == 1) or (command == "check" and not arguments):
    asyncio.run(device(command, *arguments))
else:
    sys.exit(__doc__)
