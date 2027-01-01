#!/usr/bin/env python3
"""Verify routing of independent Mac bench slots without contacting GitHub."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from uuid import uuid4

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

    def test_simulator_slots_have_distinct_heartbeat_branches(self):
        for slot in (3, 4, 5, 6, 7, 8):
            with self.subTest(slot=slot):
                result = self.alive(slot)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn(f" bench/slot{slot}/alive", result.stdout)
                self.assertNotIn(" bench/alive", result.stdout)
                for other in {2, 3, 4, 5, 6, 7, 8} - {slot}:
                    self.assertNotIn(f" bench/slot{other}/alive", result.stdout)

    def test_invalid_slot_has_no_git_access(self):
        for slot in (0, 9, 15, 67, 88, "08", "invalid"):
            with self.subTest(slot=slot):
                result = self.alive(slot)
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertNotIn("MOCK GIT", result.stdout)

    def test_runner_rejects_invalid_prefix_before_any_work(self):
        command = r"""
        mkdir() { printf 'UNEXPECTED MKDIR %s\n' "$*" >&2; return 19; }
        git() { printf 'UNEXPECTED GIT %s\n' "$*" >&2; return 19; }
        export -f mkdir git
        bash scripts/bench.sh
        """
        with tempfile.TemporaryDirectory() as directory:
            for prefix in ("bench/slot1", "bench/slot9", "bench/slot55", "bench/slot67", "bench/slot08", "bench/slot88", "bench/other"):
                with self.subTest(prefix=prefix):
                    # Leave the token unset: even a regressed prefix validator
                    # cannot proceed to remote work in this synthetic run.
                    env = dict(os.environ, GITHUB_WORKSPACE=Path(directory).as_posix(), BENCH_PREFIX=prefix)
                    env.pop("BENCH_TOKEN", None)
                    result = subprocess.run([str(BASH), "-c", command], cwd=ROOT, env=env,
                                            capture_output=True, text=True, timeout=15)
                    self.assertEqual(result.returncode, 2, result.stderr)
                    self.assertIn("Invalid bench prefix", result.stderr)
                    self.assertNotIn("UNEXPECTED", result.stderr)

    def sender_route(self, slot, task, *steps):
        # Stop at the intended snapshot command, before any GitHub access or
        # result-directory creation. Never let the real sync script run.
        command = r"""
        bash() { printf 'MOCK BASH %s\n' "$*" >&2; return 19; }
        git() { printf 'UNEXPECTED GIT %s\n' "$*" >&2; return 19; }
        gh() { printf 'UNEXPECTED GH %s\n' "$*" >&2; return 19; }
        export -f bash git gh
        command bash scripts/bench-send.sh "$@"
        """
        return subprocess.run([str(BASH), "-c", command, "sender", task, *steps], cwd=ROOT,
                              env=dict(os.environ, FM_BENCH_SLOT=str(slot)),
                              capture_output=True, text=True, timeout=15)

    def test_independent_simulator_slots_start_ping_and_release_use_own_branches(self):
        for slot in (5, 6, 7, 8):
            for task, ref in (("start", "start"), ("ping", "next"), ("end", "next")):
                with self.subTest(slot=slot, task=task):
                    result = self.sender_route(slot, task)
                    # The stub deliberately refuses publication. Check the exact
                    # destination, not success in the absence of publication.
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn(f" bench/slot{slot}/{ref}", result.stderr)
                    self.assertNotIn(f" bench/{ref}", result.stderr)
                    for other in {2, 3, 4, 5, 6, 7, 8} - {slot}:
                        self.assertNotIn(f" bench/slot{other}/{ref}", result.stderr)
                    self.assertNotIn("UNEXPECTED", result.stderr)

    def test_slot_roles_accept_only_their_own_steps(self):
        for slot in (1, 2, 3, 4, 5, 6, 7, 8):
            for step in ("core", "checks cguard", "units FileManagerTests", "walk FileManagerUITests"):
                with self.subTest(slot=slot, step=step):
                    result = self.sender_route(slot, "routing-" + uuid4().hex, step)
                    allowed = step.startswith(("core", "checks")) if slot <= 2 else step.startswith(("units", "walk"))
                    if allowed:
                        prefix = "bench" if slot == 1 else f"bench/slot{slot}"
                        self.assertIn(f" {prefix}/next", result.stderr)
                    else:
                        self.assertEqual(result.returncode, 2, result.stderr)
                        self.assertNotIn("MOCK BASH", result.stderr)
                    self.assertNotIn("UNEXPECTED", result.stderr)

    def test_rolling_keepers_cannot_claim_independent_slots_or_wrong_role(self):
        command = r"""
        bash() { printf 'UNEXPECTED BASH %s\n' "$*" >&2; return 19; }
        gh() { printf 'UNEXPECTED GH %s\n' "$*" >&2; return 19; }
        mkdir() { printf 'UNEXPECTED MKDIR %s\n' "$*" >&2; return 19; }
        export -f bash gh mkdir
        command bash scripts/bench-keep.sh "$@"
        """
        for role, slot in (("screens", 5), ("screens", 6), ("screens", 7), ("screens", 8), ("screens", 2),
                           ("tests", 5), ("tests", 6), ("tests", 7), ("tests", 8), ("tests", 4)):
            with self.subTest(role=role, slot=slot):
                result = subprocess.run([str(BASH), "-c", command, "keeper", role], cwd=ROOT,
                                        env=dict(os.environ, FM_FIRST=str(slot)),
                                        capture_output=True, text=True, timeout=15)
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertNotIn("UNEXPECTED", result.stderr)

    def test_runner_attributes_results_to_the_checked_out_task_and_retries_transient_git_failures(self):
        self.assert_runner_routing("bench")

    def test_slot_five_runner_uses_its_own_branches_and_prebooted_simulator(self):
        self.assert_runner_routing("bench/slot5")

    def test_slots_six_to_eight_runners_use_distinct_branches_and_prebooted_simulators(self):
        for slot in (6, 7, 8):
            with self.subTest(slot=slot):
                self.assert_runner_routing(f"bench/slot{slot}")

    def assert_runner_routing(self, prefix):
        # Run the real polling loop through an end task, with no Git process,
        # network, simulator or project checkout. All writes stay in this temporary tree.
        command = r"""
        git() {
            case "$1" in
                ls-remote)
                    printf '%s\n' "${!#}" >> "$RUNNER_TEMP/route"
                    local poll=0; [ ! -f "$RUNNER_TEMP/poll" ] || read -r poll < "$RUNNER_TEMP/poll"
                    poll=$((poll + 1)); echo "$poll" > "$RUNNER_TEMP/poll"
                    case "$poll" in
                        1) echo "$STALE";; 2|3) echo "$A";; 4|5) echo "$B";; *) echo "$ESCAPE";;
                    esac;;
                fetch)
                    printf '%s\n' "${!#}" >> "$RUNNER_TEMP/fetch-route"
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
                push)
                    printf '%s\n' "${!#}" >> "$RUNNER_TEMP/push-route"
                    [ ! -f commit.txt ] || cat commit.txt >> "$RUNNER_TEMP/published";;
                *) :;;
            esac
        }
        # Don't wait or start a heartbeat; the escape revision terminates older broken loops.
        sleep() { [ "$1" != 120 ]; }
        # The workflow has already booted the simulator slot. Mock its readiness screenshot;
        # reject either an accidental core path or an accidental fresh boot.
        perl() { printf '%s\n' "$*" >> "$RUNNER_TEMP/ready-check"; }
        export -f git sleep perl
        exec bash scripts/bench.sh
        """
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            workspace, runner = root / "workspace", root / "runner"
            workspace.mkdir(); runner.mkdir()
            (workspace / "build/look/0-boot").mkdir(parents=True)
            (workspace / "build/device.txt").write_text("synthetic-simulator\n")
            # If the worker accidentally takes the non-sim/fresh-boot path,
            # record it instead of launching real Apple tools.
            (workspace / "scripts").mkdir()
            (workspace / "scripts/tour.sh").write_text('printf "%s\\n" "$*" >> "$RUNNER_TEMP/tour-calls"\n')
            a, b = "a" * 40, "b" * 40
            env = dict(os.environ, GITHUB_WORKSPACE=workspace.as_posix(), RUNNER_TEMP=runner.as_posix(),
                       GITHUB_REPOSITORY="unused/fixture", BENCH_TOKEN="fixture", BENCH_SINCE="100",
                       BENCH_PREFIX=prefix, FM_BENCH_PREBOOTED="1", A=a, B=b, STALE="d" * 40, ESCAPE="e" * 40)
            run = subprocess.run([str(BASH), "-c", command], cwd=ROOT, env=env,
                                 capture_output=True, text=True, timeout=20)
            self.assertEqual(run.returncode, 0, run.stderr + run.stdout)
            self.assertEqual((runner / "fetches").read_text().splitlines(), ["1", "2", "3", "4", "5"])
            self.assertEqual((runner / "checkouts").read_text().splitlines(), [f"4 {b}", f"5 {b}"])
            self.assertEqual((runner / "published").read_text().splitlines(), ["start", b])
            self.assertEqual((runner / "route").read_text().splitlines(), [f"refs/heads/{prefix}/next"] * 5)
            self.assertEqual((runner / "fetch-route").read_text().splitlines(), [f"{prefix}/next"] * 5)
            self.assertEqual((runner / "push-route").read_text().splitlines(), [f"HEAD:refs/heads/{prefix}/results"] * 2)
            if prefix == "bench":
                self.assertEqual((runner / "tour-calls").read_text().splitlines(), ["quiet"])
                self.assertFalse((runner / "ready-check").exists())
            else:
                self.assertFalse((runner / "tour-calls").exists())
                self.assertIn("xcrun simctl io synthetic-simulator screenshot build/look/0-boot/ready.png",
                              (runner / "ready-check").read_text())

    def test_workflow_boots_before_dependency_build(self):
        workflow = (ROOT / ".github/workflows/bench.yml").read_text()
        self.assertIn("'bench/start', 'bench/slot2/start', 'bench/slot3/start', 'bench/slot4/start', 'bench/slot5/start', 'bench/slot6/start', 'bench/slot7/start', 'bench/slot8/start'", workflow)
        # Tools, simulator boot and dependency preparation must all use the
        # same simulator slots; extra slots cannot skip the early startup gate.
        sim_condition = "if: contains(github.ref_name, 'slot3') || contains(github.ref_name, 'slot4') || contains(github.ref_name, 'slot5') || contains(github.ref_name, 'slot6') || contains(github.ref_name, 'slot7') || contains(github.ref_name, 'slot8')"
        self.assertEqual(workflow.count(sim_condition), 3)
        self.assertIn("group: ${{ github.ref_name }}", workflow)
        self.assertLess(workflow.index("Boot simulator first"), workflow.index("name: Work"))
        self.assertIn("FM_BENCH_PREBOOTED: '1'", workflow)
        runner = (ROOT / "scripts/bench.sh").read_text()
        self.assertIn('"HEAD:refs/heads/$prefix/results"', runner)
        self.assertIn('"HEAD:refs/heads/$prefix/alive"', runner)
        self.assertIn('"refs/heads/$prefix/next"', runner)


if __name__ == "__main__":
    unittest.main()
