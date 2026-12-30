#!/usr/bin/env python3
"""Parse every Swift file with tree-sitter-swift and report syntax errors.

This is a parse check only: it catches unbalanced braces, broken expressions and
malformed declarations, not type errors. Run it after every edit batch:

    PYTHONPATH=.tools/python python scripts/validate-swift-syntax.py [paths...]

Exit status is 1 when any file has an ERROR or MISSING node.
"""
from __future__ import annotations

import sys
from pathlib import Path

try:
    import tree_sitter
    import tree_sitter_swift
except ImportError:  # pragma: no cover - depends on the local tool folder
    sys.exit("tree-sitter is missing. Run with PYTHONPATH=.tools/python.")

ROOT = Path(__file__).resolve().parent.parent
DEFAULT_DIRS = ["App", "Extractor", "Packages", "Tests"]
# Third-party or generated sources that are not ours to fix.
SKIP_PARTS = {"build", ".build", ".tools", "DerivedData"}


def problems(tree, source: bytes, limit: int = 8):
    found = []
    lines = source.splitlines()  # at most once per failing file
    cursor = [tree.root_node]
    while cursor and len(found) < limit:
        node = cursor.pop()
        if node.is_error or node.is_missing:
            line = node.start_point[0] + 1
            column = node.start_point[1] + 1
            text = lines[line - 1].decode("utf-8", "replace").strip() if line - 1 < len(lines) else ""
            kind = "missing " + node.type if node.is_missing else "unexpected syntax"
            found.append(f"{line}:{column}: {kind}: {text[:140]}")
            continue
        if node.has_error:
            cursor.extend(reversed(node.children))
    return found


def main(argv: list[str]) -> int:
    parser = tree_sitter.Parser(tree_sitter.Language(tree_sitter_swift.language()))
    targets = [Path(a) for a in argv] or [ROOT / d for d in DEFAULT_DIRS]
    files: list[Path] = []
    for target in targets:
        target = target if target.is_absolute() else ROOT / target
        if target.is_file() and target.suffix == ".swift":
            files.append(target.resolve())
        elif target.is_dir():
            selected = [p.resolve() for p in target.rglob("*.swift") if not SKIP_PARTS.intersection(p.parts)]
            if not selected:
                print(f"No Swift sources in {target}", file=sys.stderr)
                return 2
            files.extend(selected)
        else:
            print(f"Missing or non-Swift input: {target}", file=sys.stderr)
            return 2
    files = sorted(set(files))
    if not files:
        print("No Swift sources selected", file=sys.stderr)
        return 2
    failures = 0
    for path in files:
        source = path.read_bytes()
        tree = parser.parse(source)
        issues = problems(tree, source) if tree.root_node.has_error else []
        if issues:
            failures += 1
            print(f"FAIL {path.relative_to(ROOT) if path.is_relative_to(ROOT) else path}")
            for issue in issues:
                print("    " + issue)
    print(f"{len(files) - failures}/{len(files)} Swift files parsed without errors")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
