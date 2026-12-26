#!/usr/bin/env python3
"""Verify routing of two independent Mac bench slots without contacting GitHub."""
import os
from pathlib import Path
import shutil
import subprocess
import unittest

ROOT = Path(__file__).resolve().parents[2]
BASH = (Path(os.environ.get("ProgramFiles", "C:/Program Files")) / "Git/bin/bash.exe"
        if os.name == "nt" else shutil.which("bash"))


class BenchSlotsTests(unittest.TestCase):
    def alive(self, slot, failing=False):
        # Exported shell function intercepts every git command: no network, no repo writes.
        command = r"""
        git() { printf 'MOCK GIT %s\n' "$*"; if [ "$1" = fetch ] && [ "$MOCK_FAIL" = 1 ]; then return 13; fi; }
        export -f git
        bash scripts/bench-send.sh alive
        """
        return subprocess.run([str(BASH), "-c", command], cwd=ROOT,
                              env=dict(os.environ, FM_BENCH_SLOT=str(slot), MOCK_FAIL=str(int(failing))),
                              capture_output=True, text=True)

    def test_slot_one_and_two_use_different_heartbeat_branches(self):
        one, two = self.alive(1), self.alive(2)
        self.assertEqual(one.returncode, 0, one.stderr)
        self.assertEqual(two.returncode, 0, two.stderr)
        self.assertIn(" bench/alive", one.stdout)
        self.assertIn(" bench/slot2/alive", two.stdout)
        self.assertNotIn(" bench/alive", two.stdout)

    def test_failed_heartbeat_is_not_reported_as_success(self):
        result = self.alive(2, failing=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn("FETCH_HEAD:alive.txt", result.stdout)

    def test_invalid_slot_has_no_git_access(self):
        result = self.alive(5)
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn("MOCK GIT", result.stdout)

    def test_workflow_boots_before_dependency_build(self):
        workflow = (ROOT / ".github/workflows/bench.yml").read_text()
        self.assertIn("'bench/start', 'bench/slot2/start', 'bench/slot3/start', 'bench/slot4/start'", workflow)
        self.assertIn("group: ${{ github.ref_name }}", workflow)
        self.assertLess(workflow.index("Boot simulator first"), workflow.index("name: Work"))
        self.assertIn("FM_BENCH_PREBOOTED: '1'", workflow)
        runner = (ROOT / "scripts/bench.sh").read_text()
        self.assertIn('"HEAD:refs/heads/$prefix/results"', runner)
        self.assertIn('"HEAD:refs/heads/$prefix/alive"', runner)
        self.assertIn('"refs/heads/$prefix/next"', runner)


if __name__ == "__main__":
    unittest.main()
