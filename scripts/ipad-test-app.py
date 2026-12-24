"""Puts a test build of the app on the connected iPad, beside the owner's real File Manager. See audit/TESTING-GUIDE.txt.

Run with PYTHONUTF8=1 .tools/ipad/Scripts/python.exe scripts/ipad-test-app.py ...
    make <in.ipa> <out.ipa>   a copy named "FM 3.0 Test" with its own identifier, so LiveContainer keeps it apart
    send <out.ipa>            copies it into LiveContainer's folder; refuses the real app's identifier, never overwrites
    check                     which File Manager copies are installed, their versions and keychain groups (reads only)
    clean <name.ipa>          removes the copied IPA again; the installed app stays
"""
import asyncio, inspect, os, plistlib, sys, zipfile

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


command, arguments = (sys.argv[1:2] or [""])[0], sys.argv[2:]
if command == "make" and len(arguments) == 2:
    make(*arguments)
elif (command in ("send", "clean") and len(arguments) == 1) or (command == "check" and not arguments):
    asyncio.run(device(command, *arguments))
else:
    sys.exit(__doc__)
