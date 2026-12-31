#!/usr/bin/env python3
"""Enumerate every XCTest method, then balance smaller independent simulator jobs.

The release covers the ordinary app and UI; third-party challenge solving is
outside its scope. Mistakes in an explicit scope fail instead of passing zero tests.
"""
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SUITES = {
    "FileManagerTests": (list((ROOT / "Tests/App").glob("*.swift")) +
                         [ROOT / "Extractor/Tests/DetectionTests.swift"], 4),
    "FileManagerUITests": (list((ROOT / "Tests/UI").glob("*.swift")), 3),
}
# The tour classes inherit XCTestCase indirectly through TourCase. Only top-level
# declarations can introduce a new test class; a nested helper must not steal
# attribution from the surrounding XCTestCase.
CLASS = re.compile(r"^(?:(?:@\w+|public|internal|private|fileprivate|open|final)\s+)*class\s+(\w+)\s*(?::\s*(\w+))?")
EXTENSION = re.compile(r"^(?:(?:@\w+|public|internal|private|fileprivate)\s+)*extension\s+(\w+)\b")
METHOD = re.compile(r"^\s*(?:@\w+\s+)?(?:public\s+|internal\s+|final\s+)?func\s+(test\w+)\s*\(")
RELEASE_EXCLUDED = {"FileManagerTests/DetectionTests/testChallengeScriptsRunInWebKit"}


def collect():
    result = {}
    for suite, (paths, _) in SUITES.items():
        sources = [(path, path.read_text(encoding="utf-8").splitlines()) for path in sorted(paths)]
        parents = {match[1]: match[2] for _, lines in sources for line in lines
                   if (match := CLASS.match(line))}
        test_classes = {"XCTestCase"}
        while True:
            derived = {name for name, parent in parents.items() if parent in test_classes}
            if derived <= test_classes:
                break
            test_classes.update(derived)
        tests = []
        for _, lines in sources:
            current = None
            for line in lines:
                if match := CLASS.match(line) or EXTENSION.match(line):
                    current = match[1] if match[1] in test_classes else None
                elif line == "}":
                    current = None
                if current and (match := METHOD.match(line)):
                    tests.append(f"{suite}/{current}/{match[1]}")
        if not tests or len(set(tests)) != len(tests):
            raise SystemExit(f"Missing or duplicated tests in {suite}")
        result[suite] = tests
    return result


def weight(test):
    """Long decoder, transfer, or UI tests deserve their own balanced slots."""
    if "FileManagerUITests/" in test:
        return 3 + (3 if "Download" in test or "Workflow" in test else 0)
    if "/MediaStageTests/" in test or "/PlaybackTests/" in test:
        return 8 if "VLC" in test or "Repeat" in test else 5
    if "/DetectionTests/" in test:
        return 4
    if "/DownloadTests/" in test or "/MediaExportTests/" in test:
        return 4
    if "/BrowserPlatformTests/" in test or "/BrowserShieldTests/" in test:
        return 3
    return 1


def matrix(scope):
    all_tests = collect()
    requested = [part.strip() for part in scope.split(",") if part.strip()]
    available = [test for tests in all_tests.values() for test in tests]
    missing = RELEASE_EXCLUDED.difference(available)
    if missing:
        raise SystemExit("Review simulator release scope; discovery no longer matches: " + ", ".join(sorted(missing)))
    for selection in requested:
        if not any(t == selection or t.startswith(selection + "/") for t in available):
            raise SystemExit(f"Unknown test selection: {selection}")
    rows = []
    for suite, tests in all_tests.items():
        selected = [t for t in tests if t not in RELEASE_EXCLUDED and
                    (not requested or any(t == s or t.startswith(s + "/") for s in requested))]
        if not selected:
            continue
        count = min(SUITES[suite][1], len(selected))
        shards = [[] for _ in range(count)]
        loads = [0] * count
        for test in sorted(selected, key=lambda t: (-weight(t), t)):
            slot = min(range(count), key=lambda i: loads[i])
            shards[slot].append(test)
            loads[slot] += weight(test)
        assert sorted(t for shard in shards for t in shard) == sorted(selected)
        for i, shard in enumerate(shards, 1):
            rows.append({"suite": suite, "shard": i, "only": ",".join(sorted(shard)), "expected": len(shard)})
    if not rows:
        raise SystemExit("No simulator tests selected")
    return {"include": rows}


def expected_count(scope, suite):
    count = sum(row["expected"] for row in matrix(scope)["include"] if row["suite"] == suite)
    if count == 0:
        raise SystemExit("No selected methods for " + suite)
    return count


if __name__ == "__main__":
    if len(sys.argv) == 4 and sys.argv[1] == "--expected":
        print(expected_count(sys.argv[3], sys.argv[2]))
        sys.exit(0)
    for test in sorted(RELEASE_EXCLUDED):
        print("Outside this release's ordinary browsing scope:", test, file=sys.stderr)
    scope = sys.argv[1] if len(sys.argv) > 1 else ""
    if not scope.strip():
        file = ROOT / "scripts/test-scope.txt"
        if file.exists():
            scope = ",".join(line.strip() for line in file.read_text().splitlines()
                             if line.strip() and not line.lstrip().startswith("#"))
    print(json.dumps(matrix(scope), separators=(",", ":")))
