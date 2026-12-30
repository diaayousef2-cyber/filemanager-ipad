"""Static and mock-only validation of a physical test tour; no device dependencies are imported."""
import importlib.util
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
loader = importlib.util.spec_from_file_location("ipad_batch", ROOT / "scripts/ipad-batch.py")
batch = importlib.util.module_from_spec(loader)
loader.loader.exec_module(batch)


class TourGuards(unittest.TestCase):
    def test_checked_in_tours_validate_without_device_libraries(self):
        files = sorted((ROOT / "scripts/ipad-tours").glob("*.txt"))
        self.assertGreaterEqual(len(files), 5)
        for file in files:
            steps = [word for line in file.read_text(encoding="utf-8-sig").splitlines() for word in line.partition("#")[0].split()]
            with self.subTest(file=file.name):
                self.assertTrue(batch.parse_steps(steps)[1])

    def test_bad_late_steps_cannot_act_or_start_recording(self):
        for step in ["tap:90000,0", "tap:-1,5", "tap:2,,3", "tap:2,3,4", "wait:nan", "wait:inf",
                     "wait:-2", "wait:700", "pinch:1,2", "foo", "shot:", "tap:2,4,", "hold:8", "drag:1,2,3,inf"]:
            with self.subTest(step=step), tempfile.TemporaryDirectory() as d, mock.patch.object(batch, "run") as run:
                out = Path(d) / "untouched"
                with self.assertRaises(ValueError):
                    batch.main([str(out), "tap:1,1", step])
                self.assertFalse(out.exists())
                run.assert_not_called()

    def test_existing_output_preserved_even_when_empty(self):
        with tempfile.TemporaryDirectory() as d:
            out = Path(d) / "evidence"
            out.mkdir()
            existing = out / "1.png"
            existing.write_bytes(b"prior")
            with mock.patch.object(batch, "run") as run, self.assertRaises(FileExistsError):
                batch.main([str(out), "shot"])
            self.assertEqual(existing.read_bytes(), b"prior")
            run.assert_not_called()

    def test_syntax_only_no_folder_or_device(self):
        with mock.patch.object(batch, "run") as run:
            batch.main(["--validate", "upright", "pinch:0,0,834,1210,0,0,834,1210", "wait:0", "shot"])
            run.assert_not_called()
        for plan in [[], ["upright"], ["upright", "upright", "shot"], ["upright", "tap:835,10"], ["shot"] * 1501]:
            with self.subTest(count=len(plan)), self.assertRaises(ValueError):
                batch.parse_steps(plan)
        self.assertEqual(batch.native(0, 834, False), (0.0, 0.0))
        self.assertEqual(batch.native(834, 1210, True), (1.0, 1.0))

    def test_validation_fails_under_optimized_python(self):
        rv = subprocess.run([sys.executable, "-O", str(ROOT/"scripts/ipad-batch.py"), "--validate", "shot", "tap:nan,0"],
                            capture_output=True)
        self.assertNotEqual(rv.returncode, 0)
        self.assertIn(b"finite", rv.stderr)

    def test_shell_simulated_success_and_child_failure_never_masquerades_as_success(self):
        bash = (Path("C:/Program Files/Git/bin/bash.exe") if sys.platform.startswith("win") else Path(shutil.which("bash") or ""))
        if not bash.is_file():
            self.skipTest("bash not available")
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            (root/"scripts/ipad-tours").mkdir(parents=True)
            (root/".tools/ipad/Scripts").mkdir(parents=True)
            shutil.copyfile(ROOT/"scripts/ipad-tour.sh", root/"scripts/ipad-tour.sh")
            (root/"scripts/ipad-tours/synthetic.txt").write_bytes(b"shot\n")
            py = root/".tools/ipad/Scripts/python.exe"
            def run(*args):
                return subprocess.run([str(bash), "scripts/ipad-tour.sh", *args], cwd=root, capture_output=True)
            def fake(contents):
                py.write_bytes(("#!/bin/bash\n" + contents).encode())
                py.chmod(0o755)
            fake('if [[ $2 == --validate ]]; then exit 0; fi\nexit 19\n')
            rv = run("synthetic", "0")
            self.assertEqual(rv.returncode, 19, rv.stderr)
            evidence = root/"build/ipad/synthetic"
            (evidence/"1.png").write_bytes(b"earlier")
            self.assertNotEqual(run("synthetic", "0").returncode, 0)
            self.assertEqual((evidence/"1.png").read_bytes(), b"earlier")
            self.assertNotEqual(run("../synthetic", "0").returncode, 0)
            (root/"scripts/ipad-tours/new.txt").write_bytes(b"shot\n")
            self.assertNotEqual(run("new", "1+1").returncode, 0)
            fake('if [[ $2 == --validate ]]; then exit 0; fi\nmkdir "$2" && echo fake > "$2/1.png"\n')
            good = run("new", "0")
            self.assertEqual(good.returncode, 0, good.stderr)
            self.assertEqual((root/"build/ipad/new/1.png").read_bytes().strip(), b"fake")


if __name__ == "__main__":
    unittest.main()
