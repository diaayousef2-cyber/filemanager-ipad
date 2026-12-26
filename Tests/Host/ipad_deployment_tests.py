"""Smoke the iPad install guard offline. No physical device, pairing, owner applications or real IPA."""
import asyncio
import contextlib
import hashlib
import importlib.util
import io
import os
import plistlib
import subprocess
import sys
import tempfile
import unittest
import warnings
import zipfile
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts" / "ipad-test-app.py"
loader = importlib.util.spec_from_file_location("ipad_test_app", SCRIPT)
app = importlib.util.module_from_spec(loader)
loader.loader.exec_module(app)
INFO = "Payload/Example.app/Info.plist"
PROGRAM = "Payload/Example.app/Example"


def fixture(path, identifier=app.REAL, extra=()):
    plist = {"CFBundleIdentifier": identifier, "CFBundleExecutable": "Example", "CFBundleShortVersionString": "3.0",
             "CFBundleVersion": "11", "BGTaskSchedulerPermittedIdentifiers": [app.REAL + ".background", "other." + app.REAL]}
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as z:
        z.writestr(INFO, plistlib.dumps(plist))
        item = zipfile.ZipInfo(PROGRAM)
        item.external_attr = 0o100755 << 16
        item.compress_type = zipfile.ZIP_DEFLATED
        z.writestr(item, bytes(range(256)) * 9000)
        with warnings.catch_warnings():
            warnings.simplefilter("ignore", UserWarning)
            for name, data in extra:
                z.writestr(name, data)


class FakeBox:
    def __init__(self):
        self.dirs = {"/Documents", "/Documents/Applications"}
        self.files = {}
        self.writes = []
        self.handles = {}
        self.opens = 0

    def listdir(self, folder):
        if folder not in self.dirs:
            raise FileNotFoundError(folder)
        prefix = folder + "/"
        return [s[len(prefix):] for s in [*self.dirs, *self.files] if s.startswith(prefix) and "/" not in s[len(prefix):]]

    def makedirs(self, folder):
        if folder in self.dirs:
            raise FileExistsError(folder)
        self.dirs.add(folder)

    def fopen(self, path, mode):
        self.opens += 1
        handle = self.opens
        if mode == "w":
            self.files[path] = b""
            self.writes.append(path)
        elif path not in self.files:
            raise FileNotFoundError(path)
        self.handles[handle] = (path, 0)
        return handle

    def fwrite(self, fd, chunk):
        assert 0 < len(chunk) <= app.CHUNK
        self.files[self.handles[fd][0]] += chunk

    def fread(self, fd, count):
        assert 0 < count <= app.CHUNK
        path, n = self.handles[fd]
        data = self.files[path][n:n+count]
        self.handles[fd] = path, n + len(data)
        return data

    def fclose(self, fd):
        del self.handles[fd]

    def get_file_contents(self, path):
        return self.files[path]

    def stat(self, path):
        if path in self.dirs:
            return {"st_ifmt": "S_IFDIR"}
        return {"st_ifmt": "S_IFREG", "st_size": len(self.files[path]), "st_mtime": 42}

    def rm_single(self, path):
        if path in self.dirs:
            if self.listdir(path):
                raise OSError("not empty")
            self.dirs.remove(path)
        else:
            del self.files[path]


class SafeDeployment(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.src, self.dst = (Path(self.tmp.name) / n for n in ("real.ipa", "result.ipa"))
        fixture(self.src)

    def test_wrong_identity_fails_even_with_optimized_python(self):
        self.src.unlink()
        fixture(self.src, "other.app")
        result = subprocess.run([sys.executable, "-O", str(SCRIPT), "make", str(self.src), str(self.dst)], capture_output=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(b"not the File Manager source IPA", result.stderr)
        self.assertFalse(self.dst.exists())

    def test_no_replace_and_ambiguous_or_unsafe_input_never_published(self):
        self.dst.write_bytes(b"owner")
        with self.assertRaises(FileExistsError):
            app.make(self.src, self.dst)
        self.assertEqual(self.dst.read_bytes(), b"owner")
        self.dst.unlink()
        for name in [INFO, INFO.upper(), "Payload/Second.app/Info.plist", "Payload/Second.app/no-info",
                     "Payload/Example.app/../folder", "Payload/Example.app/not\\a-file"]:
            with self.subTest(name=name):
                fixture(self.src, extra=[(name.replace("\\", "|"), b"x")])
                if "\\" in name:  # Windows ZipInfo normalizes slashes on write; preserve a raw foreign member name.
                    self.src.write_bytes(self.src.read_bytes().replace(b"not|a-file", b"not\\a-file"))
                with self.assertRaises(ValueError):
                    app.make(self.src, self.dst)
                self.assertFalse(self.dst.exists())

    def test_partial_write_failure_removes_only_own_output(self):
        with mock.patch.object(app.shutil, "copyfileobj", side_effect=OSError("disk full")):
            with self.assertRaisesRegex(OSError, "disk full"):
                app.make(self.src, self.dst)
        self.assertFalse(self.dst.exists())
        with zipfile.ZipFile(self.src) as z:
            self.assertIsNone(z.testzip())

    def test_chunked_copy_preserves_data_modes_and_changes_only_identity(self):
        read = zipfile.ZipExtFile.read
        requests = []
        def checked(reader, n=-1):
            if reader.name == PROGRAM:
                self.assertGreater(n, 0)
                self.assertLessEqual(n, app.CHUNK)
                requests.append(n)
            return read(reader, n)
        with mock.patch.object(zipfile.ZipExtFile, "read", checked):
            result = app.make(self.src, self.dst)
        self.assertTrue(result[2] and len(requests) > 2)
        with zipfile.ZipFile(self.dst) as out, zipfile.ZipFile(self.src) as original:
            self.assertEqual(out.read(PROGRAM), original.read(PROGRAM))
            self.assertEqual(out.getinfo(PROGRAM).external_attr, original.getinfo(PROGRAM).external_attr)
            self.assertEqual(app.manifest(out)[1]["BGTaskSchedulerPermittedIdentifiers"], [app.TEST + ".background", "other." + app.REAL])
            self.assertEqual(app.manifest(original)[1]["CFBundleIdentifier"], app.REAL)
            self.assertEqual(app.require_test(app.manifest(out)[1]), result)

    def test_staging_never_sends_real_identity_and_never_truncates_existing(self):
        box = FakeBox()
        with self.assertRaises(ValueError):
            asyncio.run(app.stage(box, self.src))
        app.make(self.src, self.dst)
        uid = "0" * 32
        folder, path = app.staging_paths(uid)
        box.dirs.add(folder)
        box.files[path] = b"keep"
        with mock.patch.object(app.uuid, "uuid4", return_value=mock.Mock(hex=uid)):
            with self.assertRaises(ValueError):
                asyncio.run(app.stage(box, self.dst))
        self.assertEqual(box.files[path], b"keep")
        self.assertEqual(box.writes, [])

    def test_cleanup_rejects_filename_changed_and_unrelated_files(self):
        box = FakeBox()
        identity = app.make(self.src, self.dst)
        first, receipt = asyncio.run(app.stage(box, self.dst))
        self.assertEqual(first, identity)
        self.assertFalse(box.handles)
        token, digest = receipt.split(":")
        folder, path = app.staging_paths(token)
        actual = box.files[path]
        self.assertEqual(digest, hashlib.sha256(actual).hexdigest())
        for s in ["test.ipa", "x/../test.ipa", path, token + ":garbage"]:
            with self.assertRaises(ValueError):
                asyncio.run(app.clean(box, s))
        box.files[folder + "/owner"] = b"keep"
        with self.assertRaises(ValueError):
            asyncio.run(app.clean(box, receipt))
        del box.files[folder + "/owner"]
        box.files[path] = actual[::-1]
        with self.assertRaises(ValueError):
            asyncio.run(app.clean(box, receipt))
        self.assertEqual(box.files[path], actual[::-1])
        box.files[path] = actual
        asyncio.run(app.clean(box, receipt))
        self.assertNotIn(path, box.files)
        self.assertNotIn(folder, box.dirs)
        self.assertFalse(box.handles)

    def test_program_missing_unreadable_and_wrong_bundle_are_distinct(self):
        box = FakeBox()
        self.assertIsNone(asyncio.run(app.program(box, app.REAL)))
        folder = "/Documents/Applications/" + app.REAL + ".app"
        box.dirs.add(folder)
        with self.assertRaises(KeyError):
            asyncio.run(app.program(box, app.REAL))
        box.files[folder + "/Info.plist"] = plistlib.dumps({"CFBundleIdentifier": app.TEST})
        with self.assertRaisesRegex(ValueError, "does not match"):
            asyncio.run(app.program(box, app.REAL))

    def test_install_never_taps_or_confuses_existing_same_version_with_new_build(self):
        box = FakeBox()
        expected = ("3.0", "11", "b"*32)
        old = ("3.0", "11", "a"*32, 1, 100)
        new = (*expected, 1, 100)
        programs = mock.AsyncMock(side_effect=[old, None, old, old, new, new, None])
        cd = object()  # no available screenshot or HID tap even if an owner-style replacement prompt is visible
        link = mock.AsyncMock()
        stage = mock.AsyncMock(return_value=(expected, "a"*32 + ":" + "b"*64))
        cleanup = mock.AsyncMock()
        with mock.patch.object(app, "make"), mock.patch.object(app, "stage", stage), mock.patch.object(app, "clean", cleanup), \
             mock.patch.object(app, "link", link), mock.patch.object(app, "program", programs), mock.patch.object(app.asyncio, "sleep", mock.AsyncMock()):
            asyncio.run(app.install(cd, object(), box, "/private/container", self.src))
        self.assertEqual(programs.await_count, 7)
        link.assert_awaited_once()
        cleanup.assert_awaited_once()

    def test_real_change_blocks_open_and_never_suggests_unverified_success(self):
        box = FakeBox()
        expected = ("3.0", "11", "b"*32)
        state = (*expected, 1, 100)
        programs = mock.AsyncMock(side_effect=[None, ("real before",), state, state, ("real changed",)])
        out = io.StringIO()
        with contextlib.redirect_stdout(out), mock.patch.object(app, "make"), \
             mock.patch.object(app, "stage", mock.AsyncMock(return_value=(expected, "a"*32 + ":" + "b"*64))), \
             mock.patch.object(app, "program", programs), mock.patch.object(app, "link", mock.AsyncMock()), \
             mock.patch.object(app.asyncio, "sleep", mock.AsyncMock()):
            with self.assertRaisesRegex(ValueError, "metadata changed"):
                asyncio.run(app.install(object(), object(), box, "/private/container", self.src))
        self.assertNotIn("verified test installation", out.getvalue())


if __name__ == "__main__":
    unittest.main()
