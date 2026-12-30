"""Side-by-side File Manager test deployment. Physical-device commands require the owner's permission this session.

install <source.ipa>        relabel, stage and request installation; the owner confirms any replacement on the iPad
release <source.ipa>        the unchanged release over the real File Manager, never opened here: only when the owner asks for that version
open / check               open only the verified test copy / read the app bundle metadata
make <source.ipa> <out.ipa> create a new test IPA without touching the input or an existing output
send <out.ipa>             stage the test IPA under a fresh name; print its cleanup receipt
clean <receipt>            remove only the staged copy matching that exact receipt
See audit/TESTING-GUIDE.txt. Do not proceed if LiveContainer shows the owner's other running apps.
"""
import asyncio
import copy
import hashlib
import inspect
import os
import plistlib
import re
import shutil
import stat
import sys
import tempfile
import uuid
import zipfile
from pathlib import Path
from urllib.parse import quote

REAL, TEST = "local.personal.filemanager", "local.personal.fm3test"
HOST = "com.kdt.livecontainer.9SMT95SW5V"
TAG = "FMTestDeploymentID"
CHUNK = 1024 * 1024
PLIST_LIMIT = 2 * CHUNK


def require(condition, message):
    if not condition:
        raise ValueError(message)


def manifest(z):
    entries = z.infolist()
    names = set()
    roots = []
    for item in entries:
        name = item.filename
        parts = name.rstrip("/").split("/")
        require(name == item.orig_filename and "\\" not in name and all(p not in ("", ".", "..") for p in parts), "unsafe IPA entry")
        norm = name.rstrip("/").casefold()
        require(norm not in names, "ambiguous duplicate IPA entry")
        names.add(norm)
        if len(parts) == 3 and parts[0] == "Payload" and parts[1].endswith(".app") and parts[2] == "Info.plist":
            roots.append(item)
    require(len(roots) == 1, "expected exactly one top-level app Info.plist")
    item = roots[0]
    top = item.filename.split("/")[1]
    require(all(n.split("/")[1] == top for n in z.namelist() if n.startswith("Payload/") and n != "Payload/"),
            "unexpected additional Payload member")
    require(not item.is_dir() and 0 < item.file_size <= PLIST_LIMIT, "invalid size of app Info.plist")
    plist = plistlib.loads(z.read(item))
    require(isinstance(plist, dict), "malformed app Info.plist")
    executable = plist.get("CFBundleExecutable")
    require(isinstance(executable, str) and executable not in ("", ".", "..") and "/" not in executable and "\\" not in executable,
            "invalid app executable")
    program = z.getinfo(f"Payload/{top}/{executable}")
    require(not program.is_dir() and program.file_size > 0 and not stat.S_ISLNK(program.external_attr >> 16),
            "app executable missing or not a regular file")
    return item.filename, plist


def app_version(plist):
    keys = ("CFBundleShortVersionString", "CFBundleVersion")
    require(all(isinstance(plist.get(k), str) and plist[k].strip() for k in keys), "missing app version or build number")
    return tuple(plist[k] for k in keys)


def require_test(plist):
    require(plist.get("CFBundleIdentifier") == TEST and re.fullmatch("[0-9a-f]{32}", str(plist.get(TAG, ""))),
            "only a test IPA explicitly made by this tool may be deployed")
    return app_version(plist) + (plist[TAG],)


def make(source, target):
    target = Path(target)
    created = False
    try:
        with zipfile.ZipFile(source) as src:
            name, plist = manifest(src)
            require(plist.get("CFBundleIdentifier") == REAL, "not the File Manager source IPA")
            app_version(plist)
            plist["CFBundleIdentifier"] = TEST
            plist["CFBundleDisplayName"] = plist["CFBundleName"] = "FM 3.0 Test"
            plist[TAG] = uuid.uuid4().hex
            if "BGTaskSchedulerPermittedIdentifiers" in plist:
                identifiers = plist["BGTaskSchedulerPermittedIdentifiers"]
                require(isinstance(identifiers, list) and all(isinstance(i, str) for i in identifiers), "invalid task identifiers")
                plist["BGTaskSchedulerPermittedIdentifiers"] = [TEST + i[len(REAL):] if i == REAL or i.startswith(REAL + ".") else i for i in identifiers]
            with target.open("xb") as output:
                created = True
                with zipfile.ZipFile(output, "w") as dest:
                    for item in src.infolist():
                        dest_item = copy.copy(item)
                        if item.filename == name:
                            dest.writestr(dest_item, plistlib.dumps(plist, fmt=plistlib.FMT_BINARY))
                        else:
                            with src.open(item) as reader, dest.open(dest_item, "w") as writer:
                                shutil.copyfileobj(reader, writer, CHUNK)
        with zipfile.ZipFile(target) as result:
            require(require_test(manifest(result)[1]) == require_test(plist), "wrong output identity")
            damaged = result.testzip()
            require(damaged is None, f"failed IPA checksum: {damaged}")
    except BaseException:
        if created:
            target.unlink(missing_ok=True)
        raise
    print("made", target, *app_version(plist))
    return require_test(plist)


async def wait(value):
    return await value if inspect.isawaitable(value) else value


async def box_service():
    from pymobiledevice3.lockdown import create_using_usbmux
    from pymobiledevice3.services.house_arrest import HouseArrestService
    from pymobiledevice3.services.installation_proxy import InstallationProxyService
    lockdown = await wait(create_using_usbmux())
    apps = await wait(InstallationProxyService(lockdown=lockdown).get_apps(bundle_identifiers=[HOST]))
    return await wait(HouseArrestService.create(lockdown, HOST, documents_only=True)), apps[HOST]["Container"]


def staging_paths(token):
    require(isinstance(token, str) and re.fullmatch("[0-9a-f]{32}", token), "invalid staging token")
    folder = f"/Documents/FM-Audit-{token}"
    return folder, folder + "/Test.ipa"


def require_release(plist):
    require(plist.get("CFBundleIdentifier") == REAL and TAG not in plist, "not the unchanged File Manager release")
    return app_version(plist) + (None,)


async def stage(box, path, identify=require_test):
    # AFC has no exclusive file-open mode. Reserve a fresh UUID directory; never truncate a shared filename.
    with open(path, "rb") as file:
        with zipfile.ZipFile(file) as ipa:
            identity = identify(manifest(ipa)[1])
        size = os.fstat(file.fileno()).st_size
        file.seek(0)
        token = uuid.uuid4().hex
        folder, remote = staging_paths(token)
        require(folder.rsplit("/", 1)[1] not in await wait(box.listdir("/Documents")), "staging directory exists; nothing overwritten")
        await wait(box.makedirs(folder))
        require(not await wait(box.listdir(folder)), "staging directory not empty; nothing overwritten")
        digest, count = hashlib.sha256(), 0
        handle = await wait(box.fopen(remote, "w"))
        try:
            try:
                while chunk := file.read(CHUNK):
                    await wait(box.fwrite(handle, chunk))
                    digest.update(chunk)
                    count += len(chunk)
            finally:
                await wait(box.fclose(handle))
            result = await wait(box.stat(remote))
            require(result["st_ifmt"] == "S_IFREG" and result["st_size"] == size == count, "incomplete staged IPA")
        except BaseException as exc:
            exc.add_note(f"Staging incomplete in {folder}. No existing installation was changed.")
            raise
    return identity, token + ":" + digest.hexdigest()


async def clean(box, receipt):
    match = re.fullmatch(r"([0-9a-f]{32}):([0-9a-f]{64})", receipt)
    require(match is not None, "use the exact receipt printed by send; no filename is accepted")
    token, expected = match.groups()
    folder, remote = staging_paths(token)
    s = await wait(box.stat(folder))
    require(s["st_ifmt"] == "S_IFDIR" and set(await wait(box.listdir(folder))) == {"Test.ipa"}, "unexpected staging directory contents")
    before = await wait(box.stat(remote))
    require(before["st_ifmt"] == "S_IFREG" and before["st_size"] > 0, "not a staged regular file")
    digest, remaining = hashlib.sha256(), before["st_size"]
    handle = await wait(box.fopen(remote, "r"))
    try:
        while remaining:
            data = await wait(box.fread(handle, min(CHUNK, remaining)))
            require(0 < len(data) <= min(CHUNK, remaining), "incomplete staged file read")
            digest.update(data)
            remaining -= len(data)
    finally:
        await wait(box.fclose(handle))
    require(digest.hexdigest() == expected and await wait(box.stat(remote)) == before, "staged IPA changed; nothing removed")
    await wait(box.rm_single(remote))
    require(not await wait(box.listdir(folder)), "staging directory no longer empty; not removing directory")
    await wait(box.rm_single(folder))


async def program(box, app):
    """Missing bundle is distinct from unreadable metadata, invalid identity or an unfinished install."""
    require(app in (TEST, REAL), "not a managed app identifier")
    root = "/Documents/Applications"
    name = app + ".app"
    if name not in await wait(box.listdir(root)):
        return None
    folder = f"{root}/{name}"
    require((await wait(box.stat(folder)))["st_ifmt"] == "S_IFDIR", "bundle is not a directory")
    path = folder + "/Info.plist"
    s = await wait(box.stat(path))
    require(s["st_ifmt"] == "S_IFREG" and 0 < s["st_size"] <= PLIST_LIMIT, "invalid installed Info.plist")
    plist = plistlib.loads(await wait(box.get_file_contents(path)))
    require(plist.get("CFBundleIdentifier") == app, "installed bundle identifier does not match directory")
    exe = plist.get("CFBundleExecutable")
    require(isinstance(exe, str) and exe not in ("", ".", "..") and "/" not in exe and "\\" not in exe, "invalid installed executable")
    st = await wait(box.stat(folder + "/" + exe))
    require(st["st_ifmt"] == "S_IFREG" and st["st_size"] > 0, "installed executable is not a regular file")
    return app_version(plist) + (plist.get(TAG), st["st_mtime"], st["st_size"])


async def device(command, path=None):
    box, _ = await box_service()
    if command == "send":
        _, receipt = await stage(box, path)
        print("staged; cleanup receipt:", receipt)
    elif command == "clean":
        await clean(box, path)
        print("removed verified staged test IPA")
    elif command == "check":
        for app in (REAL, TEST):
            state = await program(box, app)
            print(app, *state[:2] if state else ("not installed",))
    else:
        raise ValueError("unknown device action")


async def link(cd, provider, address, restart):
    async with cd.AppServiceService(provider) as service:
        await service.invoke("com.apple.coredevice.feature.launchapplication", {
            "applicationSpecifier": {"bundleIdentifier": {"_0": HOST}},
            "options": {"arguments": [], "environmentVariables": {}, "standardIOUsesPseudoterminals": True, "startStopped": False,
                        "terminateExisting": restart, "user": {"shortName": "mobile"}, "platformSpecificOptions": plistlib.dumps({}),
                        "payloadURL": {"relative": address}},
            "standardIOIdentifiers": {}})


async def install(cd, provider, box, container, source, target=TEST):
    other = REAL if target == TEST else TEST
    before, untouched = await program(box, target), await program(box, other)
    if target == TEST:
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder) / "Test.ipa"
            make(source, path)
            expected, receipt = await stage(box, path)
    else:
        expected, receipt = await stage(box, source, require_release)
    _, remote = staging_paths(receipt.split(":")[0])
    print("staged; cleanup receipt:", receipt, flush=True)
    try:
        url = "file://" + quote(container + remote, safe="/")
        await link(cd, provider, "livecontainer://install?url=" + quote(url, safe=""), True)
        print("Confirm on the iPad only if the prompt names " + target + ".app. Otherwise cancel. No automatic taps.", flush=True)
        deadline = asyncio.get_running_loop().time() + 90
        last = None
        while asyncio.get_running_loop().time() < deadline:
            await asyncio.sleep(1)
            now = await program(box, target)
            if now and now[:3] == expected and now != before and now == last:
                break
            last = now
        else:
            raise TimeoutError("Installation not verified after 90 seconds; no app will be opened.")
        require(await program(box, other) == untouched, "the other app's observed metadata changed; will not open any app")
    except BaseException as exc:
        # A pending user confirmation might still need the staged file. Never force a decision or click anything.
        exc.add_note("No app was opened. To remove completed staging, use clean with the printed receipt after cancelling.")
        raise
    await clean(box, receipt)
    print("verified installation of", target, *expected[:2], "; the other app's observed metadata did not change")


def on_device(source=None, target=TEST):
    from pymobiledevice3.cli.developer import core_device as cd

    @cd.hid_cli.command("run")
    @cd.async_command
    async def run(service_provider: cd.RSDServiceProviderDep) -> None:
        box, container = await box_service()
        if source:
            await install(cd, service_provider, box, container, source, target)
        if target == REAL:
            return
        require(await program(box, TEST) is not None, "test copy absent; refusing to open")
        await link(cd, service_provider, f"livecontainer://livecontainer-launch?bundle-name={TEST}.app", bool(source))
        print("requested open of", TEST)

    sys.argv = ["ipad-test-app", "run"]
    cd.hid_cli()


def main(argv):
    cmd, args = (argv[:1] or [""])[0], argv[1:]
    if cmd == "make" and len(args) == 2:
        make(*args)
    elif cmd == "install" and len(args) == 1:
        on_device(args[0])
    elif cmd == "release" and len(args) == 1:
        with zipfile.ZipFile(args[0]) as ipa:
            require_release(manifest(ipa)[1])
        on_device(args[0], REAL)
    elif cmd == "open" and not args:
        on_device()
    elif (cmd in ("send", "clean") and len(args) == 1) or (cmd == "check" and not args):
        asyncio.run(device(cmd, *args))
    else:
        raise SystemExit(__doc__)


if __name__ == "__main__":
    main(sys.argv[1:])
