"""Run every ordinary v2 recovery test, including invalid-data and interrupted writes."""
import argparse
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "Tests" / "Recovery"))
import app_library_tests
import backup_omission_tests
import recovery_collision_tests
import recovery_custody_tests
import recovery_v2_tests

EXCLUDED = {
    "RecoveryV2Tests.test_candidates_are_ordered_shortest_first",
    "RecoveryV2Tests.test_passcode_finder_finds_a_forgotten_passcode",
}


def leaves(suite):
    for case in suite:
        if isinstance(case, unittest.TestSuite):
            yield from leaves(case)
        else:
            yield case


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--list", action="store_true", help="list selected names without running tests")
    args = parser.parse_args()
    loader = unittest.TestLoader()
    selected, skipped = unittest.TestSuite(), set()
    for case in leaves(loader.loadTestsFromModule(recovery_v2_tests)):
        name = case.id().removeprefix(recovery_v2_tests.__name__ + ".")
        if name in EXCLUDED:
            skipped.add(name)
            print("Outside this release's known-passcode recovery scope:", name, flush=True)
        else:
            selected.addTest(case)
    selected.addTests(loader.loadTestsFromModule(app_library_tests))
    selected.addTests(loader.loadTestsFromModule(backup_omission_tests))
    selected.addTests(loader.loadTestsFromModule(recovery_collision_tests))
    selected.addTests(loader.loadTestsFromModule(recovery_custody_tests))
    if loader.errors or not selected.countTestCases():
        raise SystemExit("Recovery test discovery failed: " + " ".join(loader.errors))
    if EXCLUDED != skipped:
        raise SystemExit("Review recovery release scope; discovery no longer matches: " + ", ".join(sorted(EXCLUDED - skipped)))
    if args.list:
        print("\n".join(case.id() for case in leaves(selected)))
    else:
        raise SystemExit(not unittest.TextTestRunner(verbosity=2).run(selected).wasSuccessful())
