#!/usr/bin/env python3
"""Focused verification of the host Swift test harness without compiling Swift."""
from pathlib import Path
import contextlib
import io
import os
import runpy
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
MODULE = runpy.run_path(str(ROOT / "scripts/host-swift-check.py"))


class HostRunnerTests(unittest.TestCase):
    def test_package_test_manifest_excludes_independent_executables(self):
        manifest = MODULE["manifest"](["tests"])
        self.assertIn('.testTarget(name: "PackageTests"', manifest)
        self.assertIn('.target(name: "FileManagerCore"', manifest)
        self.assertNotIn('.target(name: "Core"', manifest)
        self.assertNotIn('.executableTarget(name: "HostChecks"', manifest)
        self.assertNotIn('.executableTarget(name: "MediaChecks"', manifest)

    def test_combined_programs_can_exclude_already_verified_downloads(self):
        programs = MODULE["select_programs"]("host,vault,media")
        self.assertEqual(programs, ["host", "vault", "media"])
        manifest = MODULE["manifest"](programs)
        self.assertIn('.executableTarget(name: "HostChecks"', manifest)
        self.assertIn('.executableTarget(name: "MediaChecks"', manifest)
        self.assertIn('.executableTarget(name: "VaultChecks"', manifest)
        self.assertNotIn('.executableTarget(name: "DownloadChecks"', manifest)
        for bad in ("tests,host", "host,host", "host,typo", ""):
            with self.assertRaises(ValueError):
                MODULE["select_programs"](bad)

    def test_explicit_host_and_media_builds_only_include_requested_target(self):
        for target, absent in (("host", "MediaChecks"), ("media", "HostChecks")):
            manifest = MODULE["manifest"]([target])
            self.assertIn('.target(name: "Core"', manifest)
            self.assertIn(f'.executableTarget(name: "{target.title()}Checks"', manifest)
            self.assertNotIn(f'.executableTarget(name: "{absent}"', manifest)

    def test_zero_recorded_tests_is_failure_even_if_runner_exits_zero(self):
        run = MODULE["run_package_tests"]
        previous = run.__globals__["OUT"]
        with tempfile.TemporaryDirectory() as folder, contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            run.__globals__["OUT"] = Path(folder)
            try:
                for count, exit_code, expected in ((0, 0, 1), (2, 0, 0), (2, 3, 3)):
                    code = f'print("Executed {count} tests, with 0 failures"); raise SystemExit({exit_code})'
                    self.assertEqual(run([sys.executable, "-c", code], dict(os.environ)), expected)
            finally:
                run.__globals__["OUT"] = previous


    def test_independent_check_timeout_is_not_a_pass(self):
        run = MODULE["run_independent_check"]
        status, output = run([sys.executable, "-c", "import time; print('began', flush=True); time.sleep(30)"], dict(os.environ), 2)
        self.assertEqual(status, 124)
        self.assertIn("CHECK TIMEOUT", output)
        status, output = run([sys.executable, "-c", "print('ok')"], dict(os.environ), 10)
        self.assertEqual(status, 0)
        self.assertIn("ok", output)

    def test_non_utf8_redirect_cannot_abort_swift_output(self):
        run = MODULE["run_package_tests"]
        previous = run.__globals__["OUT"]
        with tempfile.TemporaryDirectory() as folder, io.TextIOWrapper(io.BytesIO(), encoding="cp1252") as console:
            run.__globals__["OUT"] = Path(folder)
            try:
                with contextlib.redirect_stdout(console):
                    code = 'import sys; sys.stdout.buffer.write("[1\\u2009/\\u20092]\\nExecuted 1 test, with 0 failures\\n".encode("utf-8"))'
                    self.assertEqual(run([sys.executable, "-c", code], dict(os.environ)), 0)
            finally:
                run.__globals__["OUT"] = previous


    def test_existing_non_harness_directory_and_outside_path_are_refused(self):
        validate = MODULE["validate_output"]
        previous = validate.__globals__["ROOT"]
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder).resolve() / "project"
            root.mkdir()
            (root / "build").mkdir()
            owner = root / "build" / "owner"
            owner.mkdir()
            (owner / "keep.txt").write_text("owner")
            validate.__globals__["ROOT"] = root
            try:
                with self.assertRaises(ValueError):
                    validate(owner)
                with self.assertRaises(ValueError):
                    validate(root.parent / "elsewhere")
                validate(root / "build" / "generated")
                self.assertEqual((owner / "keep.txt").read_text(), "owner")
            finally:
                validate.__globals__["ROOT"] = previous

    def test_fixture_copy_removes_stale_inputs_without_rewriting_same_bytes(self):
        sync = MODULE["synchronize_fixtures"]
        previous = sync.__globals__["OUT"]
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder).resolve()
            source, output = root / "source", root / "generated"
            source.mkdir(); output.mkdir()
            fixtures = output / "Fixtures"; fixtures.mkdir()
            (source / "current.dat").write_bytes(b"current")
            (fixtures / "current.dat").write_bytes(b"current")
            (fixtures / "removed.dat").write_bytes(b"obsolete")
            (output / "unrelated.txt").write_text("leave alone")
            before = (fixtures / "current.dat").stat().st_mtime_ns
            sync.__globals__["OUT"] = output
            try:
                sync(source, fixtures)
                self.assertFalse((fixtures / "removed.dat").exists())
                self.assertEqual((fixtures / "current.dat").stat().st_mtime_ns, before)
                self.assertEqual((output / "unrelated.txt").read_text(), "leave alone")
                (source / "current.dat").write_bytes(b"changed")
                sync(source, fixtures)
                self.assertEqual((fixtures / "current.dat").read_bytes(), b"changed")
            finally:
                sync.__globals__["OUT"] = previous


if __name__ == "__main__":
    unittest.main()
