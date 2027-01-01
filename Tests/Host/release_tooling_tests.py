"""Release artifact isolation and portability; synthetic Mach-O container metadata, never owner IPA/data."""
import concurrent.futures
import importlib.util
import io
import os
from pathlib import Path
import plistlib
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
import zipfile

ROOT = Path(__file__).resolve().parents[2]
BASH = Path("C:/Program Files/Git/bin/bash.exe") if os.name == "nt" else Path(shutil.which("bash") or "")
def load(filename):
    s = importlib.util.spec_from_file_location(filename[:-3].replace("-", "_"), ROOT/"scripts"/filename)
    m = importlib.util.module_from_spec(s); s.loader.exec_module(m); return m
ENT = load("ipa-entitlements.py")
SRC = load("package-source.py")


def macho(wanted, pad=0):
    plist = plistlib.dumps(dict.fromkeys(ENT.WANTED, wanted))
    bl = struct.pack(">II", 0xFADE7171, len(plist) + 8) + plist
    sig = struct.pack(">IIIII", 0xFADE0CC0, len(bl) + 20, 1, 5, 20) + bl
    header = b"\xcf\xfa\xed\xfe" + bytes(12) + struct.pack("<II", 1, 16) + bytes(8)
    return header + struct.pack("<IIII", 0x1D, 16, 48 + pad, len(sig)) + bytes(pad) + sig


class ReleaseFixtures(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()

    def test_cancel_preview_preserves_reserved_and_newer_runs_even_if_force_is_needed(self):
        import json
        from unittest.mock import Mock
        clear = load("github-clear.py")
        calls = []
        generations = [0]
        def api(*args):
            calls.append(args)
            if "POST" in args:
                return ""
            if "status=queued&" not in args[-1]:
                return "[{\"workflow_runs\":[]}]"
            generations[0] += 1
            num = generations[0]
            jobs = [{"id": 10, "name": "Test bench", "head_branch": "bench/slot2/start"},
                    {"id": 11, "name": "CI", "head_branch": "work"}]
            if num <= 4: jobs.append({"id": 12, "name": "Selected", "head_branch": "source"})
            if num >= 2: jobs.append({"id": 13, "name": "New", "head_branch": "source"})
            return json.dumps([{"workflow_runs": jobs}])
        self.assertEqual(clear.main(["11"],api,lambda _: None),0)
        self.assertFalse([x for x in calls if "POST" in x])
        calls.clear(); generations[0] = 0
        self.assertEqual(clear.main(["--apply","11"],api,lambda _:None),0)
        writes = [x[-1] for x in calls if "POST" in x]
        self.assertEqual(writes,[f"repos/{clear.REPO}/actions/runs/12/cancel", f"repos/{clear.REPO}/actions/runs/12/force-cancel"])
        with self.assertRaises(RuntimeError):
            clear.main([],Mock(side_effect=RuntimeError("not authorized")),lambda _:None)

    def test_header_reader_is_bounded_and_rejects_bad_ranges(self):
        class Bounded(io.BytesIO):
            def read(self, n=-1):
                if not 0 <= n <= 4096:
                    raise AssertionError(n)
                return super().read(n)
        image = macho(True, 8*1024*1024)
        self.assertEqual(ENT.entitlements(Bounded(image), len(image)), dict.fromkeys(ENT.WANTED, True))
        for start, value in [(20, 0xFFFFFFF0), (36, 0), (40, len(image)+1), (44, 11)]:
            bad = bytearray(image); struct.pack_into("<I", bad, start, value)
            with self.subTest(start=start), self.assertRaises(ValueError):
                ENT.entitlements(Bounded(bad), len(bad))

    def test_wsl_binary_comparison_reads_headers_not_framework_and_rejects_partial_commands(self):
        from types import SimpleNamespace
        ws = load("wsl-ipa.py")
        build = struct.pack("<IIIIII", 0x32, 24, 2, 0x1B0002, 0x1B0101, 0)
        data = struct.pack("<4I",0xFEEDFACF,0x0100000C,0,2) + struct.pack("<II",1,len(build)) + bytes(8) + build
        class Strict(io.BytesIO):
            def read(self, n=-1):
                if n not in (32,24): raise AssertionError(n)
                return super().read(n)
        class Archive:
            def getinfo(self,_): return SimpleNamespace(file_size=500*1024*1024)
            def open(self,_): return Strict(data)
        info=ws.program_entry(Archive(), "FileManager")
        self.assertEqual((info["minimum"],info["sdk"],info["room"]),("27.0.2","27.1.1",500*1024*1024-len(data)))
        for wide, code in ((False, 0xCAFEBABE),(True, 0xCAFEBABF)):
            for endian in ("<", ">"):
                row = struct.pack(endian+("IIQQII" if wide else "IIIII"),0x0100000C,0,256,len(data),0,*([0] if wide else []))
                fat=(struct.pack(endian+"II",code,1)+row).ljust(256,b"\x00")+data
                class Fat:
                    def getinfo(self,_): return SimpleNamespace(file_size=len(fat))
                    def open(self,_): return io.BytesIO(fat)
                with self.subTest(wide=wide,endian=endian):
                    self.assertEqual(ws.program_entry(Fat(),"universal")["sdk"], "27.1.1")
        for offset, val in ((20,0xFFFFFFF0),(36,0),(36,100),(16,4),(32,0x19)):
            bad=bytearray(data);struct.pack_into("<I",bad,offset,val)
            with self.subTest(offset=offset,val=val), self.assertRaises(ValueError):
                ws.program(bad)
        with zipfile.ZipFile(self.root/"bundle.zip","w") as z:
            z.writestr("META-INF/unused",b"outside")
            z.writestr(ws.INSIDE,b""); z.writestr(ws.INSIDE+"FileManager",b"binary")
            self.assertEqual(ws.bundle_files(z),{"FileManager"})
            import warnings
            with warnings.catch_warnings():
                warnings.simplefilter("ignore"); z.writestr(ws.INSIDE+"FileManager",b"other")
            with self.assertRaises(ValueError): ws.bundle_files(z)

    def test_broken_new_ipa_never_replaces_existing_release(self):
        scripts = self.root/"scripts"; scripts.mkdir()
        for name in ["package-ipa.py", "ipa-entitlements.py"]:
            shutil.copy(ROOT/"scripts"/name,scripts/name)
        derived = self.root/"build/DerivedData"
        app = derived/"Build/Products/Release-iphoneos/FileManager.app"
        app.mkdir(parents=True)
        (app/"Info.plist").write_bytes(plistlib.dumps({"CFBundleExecutable":"FileManager"}))
        (app/"FileManager").write_bytes(macho(True))
        for checkout in ["vlckit", "libarchive-swift"]:
            p = derived/"SourcePackages/checkouts"/checkout
            p.mkdir(parents=True); (p/"LICENSE").write_text("fixture")
        out = self.root/"target/custom.ipa"
        command = [sys.executable,str(scripts/"package-ipa.py")]
        env = dict(os.environ, FM_DERIVED_DATA=str(derived), FM_IPA_OUTPUT=str(out))
        ok = subprocess.run(command, capture_output=True, env=env)
        self.assertEqual(ok.returncode, 0, ok.stderr)
        good = out.read_bytes()
        (app/"FileManager").write_bytes(macho(False))
        bad = subprocess.run(command, capture_output=True, env=env)
        self.assertNotEqual(bad.returncode, 0)
        self.assertEqual(out.read_bytes(), good)
        self.assertEqual(list(out.parent.glob("*.pending")), [])
        with zipfile.ZipFile(out) as z: self.assertIsNone(z.testzip())

    def test_source_archive_ignores_untracked_private_output_and_stale_pending(self):
        (self.root/"App").mkdir(); (self.root/"App/main.swift").write_text("tracked")
        (self.root/"project.yml").write_text("manifest")
        subprocess.run(["git", "init","-q"],cwd=self.root,check=True)
        subprocess.run(["git","add","App/main.swift","project.yml"],cwd=self.root,check=True)
        (self.root/"App/private-output.txt").write_text("not authorized")
        (self.root/"App/main.swift").write_text("updated")
        (self.root/"build").mkdir()
        marker = self.root/"build/FileManager-source.zip.pending"
        marker.write_text("not ours")
        result = SRC.package(self.root)
        with zipfile.ZipFile(result) as z:
            self.assertEqual(set(z.namelist()), {"FileManager/project.yml","FileManager/App/main.swift"})
            self.assertEqual(z.read("FileManager/App/main.swift"), b"updated")
        self.assertEqual(marker.read_text(), "not ours")

    def test_swift_syntax_preflight_cannot_pass_zero_or_double_count_inputs(self):
        try:
            import tree_sitter, tree_sitter_swift
        except ImportError:
            self.skipTest("tree-sitter Swift is unavailable")
        def check(*items):
            return subprocess.run([sys.executable, str(ROOT/"scripts/validate-swift-syntax.py"), *map(str,items)],capture_output=True)
        self.assertEqual(check(self.root/"missing.swift").returncode, 2)
        self.assertEqual(check(self.root).returncode, 2)
        f=self.root/"one.swift"; f.write_text("let n = 1")
        success = check(self.root, f)
        self.assertEqual(success.returncode, 0, success.stderr)
        self.assertIn(b"1/1",success.stdout)
        f.write_text("func {")
        bad=check(f)
        self.assertEqual(bad.returncode,1)
        self.assertIn(b"FAIL ",bad.stdout)

    @unittest.skipUnless(os.name == "nt", "scripts/wsl-compile.sh starts from Windows")
    def test_simultaneous_windows_snapshot_calls_are_distinct_and_cleaned_after_wsl_error(self):
        if not BASH.is_file():
            self.skipTest("bash unavailable")
        scripts = self.root/"scripts"; scripts.mkdir()
        paths = ["App","Extractor/App","Extractor/Tests","Packages/FileManagerCore/Sources","Packages/FileManagerCore/Tests","Tests/App"]
        for p in paths: (self.root/p).mkdir(parents=True)
        shutil.copy(ROOT/"scripts/wsl-compile.sh",scripts)
        # Substitute uname/pwd/wsl.exe: the tar is real synthetic input; no WSL, Swift, or emulator starts.
        script = '''
        uname() { echo MINGW64_NT; }; pwd() { if [ "${1:-}" = -W ]; then echo C:/scratch; else builtin pwd "$@"; fi; }
        wsl.exe() { local p; for p in "$@"; do case "$p" in *.tar) p=${p##*/}; [ -s "build/$p" ] || return 99;
          echo "$p"; sleep .4; [ -s "build/$p" ] || return 98; return 18;; esac; done; return 97; }
        export -f uname pwd wsl.exe; bash scripts/wsl-compile.sh
        '''
        def go():
            return subprocess.run([str(BASH),"-c",script],cwd=self.root,capture_output=True,text=True)
        with concurrent.futures.ThreadPoolExecutor(2) as pool:
            a, b = [future.result() for future in [pool.submit(go), pool.submit(go)]]
        self.assertEqual([a.returncode,b.returncode],[18,18],(a.stderr,b.stderr))
        self.assertNotEqual(a.stdout.strip(),b.stdout.strip())
        self.assertFalse(list((self.root/"build").glob("*.tar")))


if __name__ == "__main__":
    unittest.main()
