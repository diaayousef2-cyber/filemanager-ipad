"""The recovery tool on libraries that the app's own code wrote (Tests/Host/VaultFixture.swift).

    python Tests/Recovery/app_library_tests.py [folder ...]

Without arguments: Tests/Fixtures/Library-2.3, written by the code of version 2.3. The host checks
(scripts/host-swift-check.py --only vault) also run it on one written by the present code.
"""
from __future__ import annotations

from collections import Counter
import hashlib
import json
import shutil
import sys
import tempfile
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[1] / "WindowsRecovery"))

import recover

FOLDERS = [Path(name).resolve() for name in sys.argv[1:]] or [HERE.parent / "Fixtures/Library-2.3"]


def digest(path):
    h = hashlib.sha256()
    with path.open("rb") as source:
        for block in iter(lambda: source.read(1024 * 1024), b""):
            h.update(block)
    return h.hexdigest()


class AppLibraryTests(unittest.TestCase):
    def check(self, folder: Path, damage=None):
        contents = json.loads((folder / "contents.json").read_text(encoding="utf-8"))
        with tempfile.TemporaryDirectory(prefix="app-library-") as scratch:
            source, output = Path(scratch) / "Index", Path(scratch) / "out"
            shutil.copytree(folder / "Library", source)
            if damage:
                damage(source)
            recover.recover(source, output, contents["passcode"])
            report = json.loads((output / "recovery-map.json").read_text(encoding="utf-8"))
            found = {p.relative_to(output).as_posix(): digest(p)
                     for p in output.rglob("*") if p.is_file() and p.name != "recovery-map.json"}
        return contents, report, found

    def wanted(self, contents):
        """Where the tool puts each file the app listed."""
        places = {}
        for label, entries in (("", contents["main"]), ("Second Library/", contents["second"])):
            for path, entry in entries.items():
                if entry.get("sha256"):
                    parts = path.split("/")
                    deleted = [i for i in range(len(parts)) if entries["/".join(parts[:i + 1])]["deleted"]]
                    places[label + ("Recently Deleted/" + "/".join(parts[deleted[0]:]) if deleted else path)] = entry["sha256"]
        return places

    def test_everything_comes_back_in_its_place(self):
        for folder in FOLDERS:
            with self.subTest(folder.name):
                contents, report, found = self.check(folder)
                for path, digest in self.wanted(contents).items():
                    self.assertEqual(found.get(path), digest, path)
                self.assertFalse(report["incomplete"])
                self.assertEqual(report["problems"], [])
                # Saved web pages, by title and address, as files that open on Windows.
                pages = {e["originalName"]: e for e in report["files"] if e.get("readingList")}
                self.assertEqual({title: e["address"] for title, e in pages.items()}, {title: value[0] for title, value in (contents.get("reading") or {}).items()})
                for title, (_address, kind) in (contents.get("reading") or {}).items():
                    self.assertTrue(pages[title]["recoveredPath"].endswith(".pdf" if kind == "page" else ".html"))
                    self.assertIn(pages[title]["recoveredPath"], found)
                # Files of an unfinished transfer may already be in the library without a record.
                extra = {path for path in set(found) - set(self.wanted(contents)) if not path.startswith("Reading List/")}
                self.assertTrue(all(path.startswith("Recovered Without Names/") for path in extra), extra)

    def test_no_file_is_lost_to_damaged_metadata(self):
        def flip(name, position):
            def damage(source):
                data = bytearray((source / name).read_bytes())
                data[position if position < len(data) else len(data) // 2] ^= 0x10
                (source / name).write_bytes(bytes(data))
            return damage
        cases = {f"{name} at {position}": flip(name, position) for name in ("journal.dat", "inventory.dat")
                 for position in (2, 5, 12, 26, 40, 90, 200, 400, 800)}
        cases["no journal"] = lambda source: (source / "journal.dat").unlink()
        cases["no inventory"] = lambda source: (source / "inventory.dat").unlink()
        for folder in FOLDERS:
            for label, damage in cases.items():
                with self.subTest(folder.name + ": " + label):
                    contents, _report, found = self.check(folder, damage)
                    # Two different originals can have identical bytes. One recovered copy is
                    # not proof that both survived a damaged journal.
                    missing = Counter(self.wanted(contents).values()) - Counter(found.values())
                    self.assertFalse(missing, missing)


if __name__ == "__main__":
    unittest.main(argv=sys.argv[:1], verbosity=1)
