#!/usr/bin/env python3
"""Verify routing of two independent Mac bench slots without contacting GitHub."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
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

    def test_runner_attributes_results_to_the_checked_out_task_and_retries_transient_git_failures(self):
        # Run the real slot-1 polling loop through an end task, with no Git process,
        # network, simulator or project checkout. All writes stay in this temporary tree.
        command = r"""
        git() {
            case "$1" in
                ls-remote)
                    local poll=0; [ ! -f "$RUNNER_TEMP/poll" ] || read -r poll < "$RUNNER_TEMP/poll"
                    poll=$((poll + 1)); echo "$poll" > "$RUNNER_TEMP/poll"
                    case "$poll" in
                        1) echo "$STALE";; 2|3) echo "$A";; 4|5) echo "$B";; *) echo "$ESCAPE";;
                    esac;;
                fetch)
                    local poll; read -r poll < "$RUNNER_TEMP/poll"
                    echo "$poll" >> "$RUNNER_TEMP/fetches"
                    case "$poll" in
                        1) echo "$STALE";; 2) return 1;; 3|4|5) echo "$B";; *) echo "$ESCAPE";;
                    esac > "$RUNNER_TEMP/fetched";;
                rev-parse) cat "$RUNNER_TEMP/fetched";;
                log) if [ "$(cat "$RUNNER_TEMP/fetched")" = "$STALE" ]; then echo 1; else echo 101; fi;;
                checkout)
                    local poll; read -r poll < "$RUNNER_TEMP/poll"
                    echo "$poll ${!#}" >> "$RUNNER_TEMP/checkouts"
                    [ "$poll" != 4 ] || return 1
                    printf 'finish\nend\n' > bench-task.txt;;
                push) [ ! -f commit.txt ] || cat commit.txt >> "$RUNNER_TEMP/published";;
                *) :;;
            esac
        }
        # Don't wait or start a heartbeat; the escape revision terminates older broken loops.
        sleep() { [ "$1" != 120 ]; }
        export -f git sleep
        exec bash scripts/bench.sh
        """
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            workspace, runner = root / "workspace", root / "runner"
            workspace.mkdir(); runner.mkdir()
            a, b = "a" * 40, "b" * 40
            env = dict(os.environ, GITHUB_WORKSPACE=workspace.as_posix(), RUNNER_TEMP=runner.as_posix(),
                       GITHUB_REPOSITORY="unused/fixture", BENCH_TOKEN="fixture", BENCH_SINCE="100",
                       BENCH_PREFIX="bench", A=a, B=b, STALE="d" * 40, ESCAPE="e" * 40)
            run = subprocess.run([str(BASH), "-c", command], cwd=ROOT, env=env,
                                 capture_output=True, text=True, timeout=20)
            self.assertEqual(run.returncode, 0, run.stderr + run.stdout)
            self.assertEqual((runner / "fetches").read_text().splitlines(), ["1", "2", "3", "4", "5"])
            self.assertEqual((runner / "checkouts").read_text().splitlines(), [f"4 {b}", f"5 {b}"])
            self.assertEqual((runner / "published").read_text().splitlines(), ["start", b])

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
