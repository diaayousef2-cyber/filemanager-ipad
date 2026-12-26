#!/usr/bin/env python3
"""Release CI should select every requested XCTest, including inherited tours."""
from pathlib import Path
import runpy
import unittest

ROOT = Path(__file__).resolve().parents[2]
MODULE = runpy.run_path(str(ROOT / "scripts/simulator-matrix.py"))


class SimulatorMatrixTests(unittest.TestCase):
    def test_indirect_tour_classes_are_discovered(self):
        ui = MODULE["collect"]()["FileManagerUITests"]
        self.assertIn("FileManagerUITests/LookTour/testEarly", ui)
        self.assertIn("FileManagerUITests/ScreenTour/testBrowser", ui)
        self.assertFalse(any("/TourCase/" in method for method in ui))

    def test_requested_tours_have_exact_expected_count(self):
        scope = "FileManagerUITests/LookTour/testEarly,FileManagerUITests/ScreenTour/testBrowser"
        rows = MODULE["matrix"](scope)["include"]
        self.assertEqual(sum(row["expected"] for row in rows), 2)
        self.assertEqual({method for row in rows for method in row["only"].split(",")}, set(scope.split(",")))

    def test_mixed_scope_counts_only_target_under_test(self):
        app = next(t for t in MODULE["collect"]()["FileManagerTests"] if t not in MODULE["RELEASE_EXCLUDED"])
        scope = app + ",FileManagerUITests/LookTour/testEarly,FileManagerUITests/ScreenTour/testBrowser"
        self.assertEqual(MODULE["expected_count"](scope, "FileManagerTests"), 1)
        self.assertEqual(MODULE["expected_count"](scope, "FileManagerUITests"), 2)
        with self.assertRaisesRegex(SystemExit, "No selected methods"):
            MODULE["expected_count"](app, "FileManagerUITests")

    def test_unknown_scope_does_not_pass_zero_tests(self):
        with self.assertRaisesRegex(SystemExit, "Unknown test selection"):
            MODULE["matrix"]("FileManagerUITests/LookTour/testTypo")


if __name__ == "__main__":
    unittest.main()
