"""Public tour staging/selection/evidence checks. All files and git repos below are synthetic and offline."""
import importlib.util
import json
from pathlib import Path
import struct
import zlib
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
load = importlib.util.spec_from_file_location("ui_tour", ROOT/"scripts/ui-tour.py")
tour = importlib.util.module_from_spec(load)
load.loader.exec_module(tour)


class TourEvidence(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.base = Path(self.temp.name).resolve()
        self.root = self.base/"source"; self.root.mkdir()
        self.stage = self.base/"stage"; self.stage.mkdir()
        self.git("init", "-q")
        for filename in ["scripts/tour-parts.json", "App/File.swift", "App/Removed.swift", "App/notes.md", "docs/report.txt", "audit/notes.txt", "App/Keep.swift","App/docs/notes.txt","Tests/Fixtures/owner/secret.jpg","App/aUdIT/report.txt","App/Resources/Unreviewed.jpg","Tests/.tools/secrets.txt"]:
            self.write(filename, "old")
        self.git("add", "-A")
        self.git("-c", "user.name=Tester", "-c", "user.email=test@example.invalid", "commit", "-qm", "synthetic")
        self.parts = tour.scope_parts("One/testFlag,FileManagerTests/Core/testVisible,One/testFlag")

    def git(self, *a):
        subprocess.run(["git", *a], cwd=self.root, capture_output=True, check=True)

    def write(self, name, text):
        p = self.root/name; p.parent.mkdir(parents=True, exist_ok=True); p.write_text(text)

    def test_snapshot_preserves_only_explicit_tracked_changes_and_separates_suites(self):
        self.write("App/File.swift", "new")
        self.write("App/new-but-not-staged.swift", "untracked private")
        self.write("App/Keep.swift", "not requested")
        (self.root/"App/Removed.swift").unlink()
        tour.snapshot(self.root, self.stage, ["App/File.swift", "App/Removed.swift"], self.parts)
        self.assertEqual((self.stage/"App/File.swift").read_text(), "new")
        self.assertEqual((self.stage/"App/Keep.swift").read_text(), "old")
        for missing in ["App/new-but-not-staged.swift", "docs", "audit", "App/notes.md", "App/Removed.swift","App/docs","App/aUdIT","App/Resources/Unreviewed.jpg","Tests/Fixtures/owner","Tests/.tools"]:
            self.assertFalse((self.stage/missing).exists(), missing)
        parts = json.loads((self.stage/"scripts/tour-parts.json").read_text())
        self.assertEqual(parts, [{"name": "requested-ui", "run": "FileManagerUITests/One/testFlag"},
                                 {"name": "requested-units", "run": "FileManagerTests/Core/testVisible"}])

    def test_snapshot_rejects_untracked_private_and_ambiguous_paths(self):
        for name in ["../", ".", ".git", "docs", "App/notes.md", "App/..", "App\\Other.swift", "C:/outside", "App/typo.swift","Tests/Fixtures/owner/secret.jpg","App/audit/work.txt","App/Resources/unreviewed.mp4"]:
            with self.subTest(name=name), tempfile.TemporaryDirectory() as tmp, self.assertRaises(ValueError):
                tour.snapshot(self.root, Path(tmp), [name], self.parts)
        with self.assertRaises(ValueError):
            tour.scope_parts("One/testFlag,")
        sentinel = self.stage/"prior"; sentinel.write_text("still here")
        with self.assertRaises(ValueError):
            tour.snapshot(self.root, self.stage, ["App"], self.parts)
        self.assertEqual(sentinel.read_text(), "still here")

    def test_real_matrix_artifacts_and_ui_pictures_required(self):
        def evidence(group, name, data):
            p = self.base/group/name; p.parent.mkdir(parents=True, exist_ok=True); p.write_bytes(data)
        for part in self.parts: part["expected"] = 1
        for group, suite in [("requested-ui", "tour"), ("requested-units", "units")]:
            evidence(group, suite+"/summary.json", b'{"passedTests":1,"failedTests":0}')
        with self.assertRaisesRegex(ValueError, "no valid screen PNG"):
            tour.verify(self.base, self.parts)
        evidence("requested-ui", "tour/images/one.png", b"fake capture")
        with self.assertRaisesRegex(ValueError, "no valid screen PNG"):
            tour.verify(self.base, self.parts)
        def chunk(name,data):
            return struct.pack(">I",len(data))+name+data+struct.pack(">I",zlib.crc32(name+data))
        png=b"\x89PNG\r\n\x1a\n"+chunk(b"IHDR",struct.pack(">IIBBBBB",320,240,8,2,0,0,0))+chunk(b"IDAT",zlib.compress(bytes(240*(1+320*3))))+chunk(b"IEND",b"")
        evidence("requested-ui","tour/images/one.png",png)
        tour.verify(self.base, self.parts)
        for bad in (png[:33]+bytes(32), png[:-12], png[:-6]+b"x"+png[-5:], png+b"trailer"):
            evidence("requested-ui","tour/images/one.png",bad)
            with self.assertRaisesRegex(ValueError,"no valid screen PNG"): tour.verify(self.base,self.parts)
        evidence("requested-ui","tour/images/one.png",png)
        self.parts[1]["expected"]=2
        with self.assertRaisesRegex(ValueError,"expected 2, passed 1"):
            tour.verify(self.base,self.parts)
        self.parts[1]["expected"]=1
        evidence("requested-units", "units/summary.json", b'{"passedTests":0,"skippedTests":1}')
        with self.assertRaisesRegex(ValueError, "failed|skipped"):
            tour.verify(self.base, self.parts)
        evidence("requested-units", "units/summary.json", b'{"passedTests":4,"failedTests":1}')
        with self.assertRaisesRegex(ValueError, "failed|skipped"):
            tour.verify(self.base, self.parts)

    def test_public_fixture_gate_reads_only_git_metadata_rejects_wrong_bytes_and_unknown_media(self):
        from unittest.mock import patch
        f="Tests/Fixtures/WorkspaceMedia/demo.mp4"; self.write(f,"synthetic baseline")
        self.git("add", f); self.git("-c","user.name=Tester","-c","user.email=test@example.invalid","commit","-qm","known synthetic")
        oid=subprocess.check_output(["git","rev-parse","HEAD:"+f],cwd=self.root,text=True).strip()
        index={f:oid}
        with patch.object(tour,"FIXTURE_INDEX",index):
            tour.snapshot(self.root,self.stage,[f],self.parts)
            self.assertEqual((self.stage/f).read_text(),"synthetic baseline")
            self.write(f,"new unreviewed content")
            with tempfile.TemporaryDirectory() as tmp, self.assertRaisesRegex(ValueError,"fixture changed"):
                tour.snapshot(self.root,Path(tmp),[f],self.parts)
        known={f:("100644","blob",oid)}
        self.assertEqual(tour.policy.verify_rows(known,index),1)
        for rows in ({f:("100644","blob","f"*40)}, known|{"App/new-private.jpg":("100644","blob",oid)},
                     {"Tests/Fixtures/Real/a.dat":("100644","blob",oid)}, {"App/creds.p12":("100644","blob",oid)},
                     {"App/innocent.swift":("120000","blob",oid)}, {"Packages/Submodule":("160000","commit",oid)},
                     {"project.yml":("120000","blob",oid)}):
            with self.assertRaisesRegex(ValueError,"unreviewed"):
                tour.policy.verify_rows(rows,index)

    def test_public_gates_reject_committed_source_symlink_even_without_media_or_manifest(self):
        with tempfile.TemporaryDirectory() as tmp:
            src=Path(tmp); self.assertTrue(src.is_dir())
            def git(*args,input=None): return subprocess.check_output(["git",*args],cwd=src,input=input)
            git("init","-q")
            blob=git("hash-object","-w","--stdin",input=b"../secret").decode().strip()
            git("update-index","--add","--cacheinfo","120000,"+blob+",App/linked.swift")
            git("-c","user.name=Tester","-c","user.email=test@example.invalid","commit","-qm","synthetic link")
            with self.assertRaisesRegex(ValueError,"unreviewed"):
                tour.policy.verify_revision(src,"HEAD")
            with self.assertRaisesRegex(ValueError,"linked"):
                tour.snapshot(src,self.stage,[],self.parts)

    def test_expected_count_comes_from_individual_selected_methods_not_comma_count(self):
        from unittest.mock import patch
        import json
        part={"name":"requested-units","run":"FileManagerTests/Core"}
        good={"include":[{"suite":"FileManagerTests","expected":2,"only":"FileManagerTests/Core/testA,FileManagerTests/Core/testB"},
                         {"suite":"FileManagerTests","expected":1,"only":"FileManagerTests/Core/testC"}]}
        with patch.object(tour.subprocess,"check_output",return_value=json.dumps(good).encode()):
            self.assertEqual(tour.selected_count(self.root,part),3)
        for row in ({"suite":"FileManagerTests","expected":2,"only":"FileManagerTests/Core/testA"},
                    {"suite":"FileManagerTests","expected":2,"only":"FileManagerTests/Core/testA,FileManagerTests/Core/testA"},
                    {"suite":"FileManagerUITests","expected":1,"only":"FileManagerUITests/Tour/testA"}):
            with patch.object(tour.subprocess,"check_output",return_value=json.dumps({"include":[row]}).encode()), self.assertRaises(ValueError):
                tour.selected_count(self.root,part)

    def test_workflow_boots_then_builds_and_does_not_ignore_failed_units(self):
        s = (ROOT/".github/workflows/screens.yml").read_text()
        self.assertLess(s.index("run: bash scripts/tour.sh boot"), s.index("- name: Build"))
        self.assertNotIn("continue-on-error: true", s)
        self.assertIn("TOUR_SCOPE:", s)
        self.assertIn("if-no-files-found: error", s)
        self.assertIn("scripts/tour-parts.json", s)


if __name__ == "__main__":
    unittest.main()
