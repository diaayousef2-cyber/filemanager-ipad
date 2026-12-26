from __future__ import annotations

import copy
import hashlib
import json
import os
from pathlib import Path
import random
import shutil
import subprocess
import sys
import tempfile
import unicodedata
import unittest
import uuid

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
RESULTS = REPO / ".test-results"
INTEROP = RESULTS / "recovery-interop"
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(REPO / "WindowsRecovery"))

from recovery_v1_fixture import (  # independent writer; never calls recover to encrypt
    CHUNK, LIMIT, MASTER, PASSWORD_NFC, item, write_backup, create_interop_fixture,
)
import recover

SEED = 0x51A7E20261204
PASSWORD_NFD = unicodedata.normalize("NFD", PASSWORD_NFC)
MULTI_ID = uuid.UUID("20000000-0000-4000-8000-000000000002")
MULTI_CONTENT_ID = uuid.UUID("30000000-0000-4000-8000-000000000001")


def uid(value: str) -> uuid.UUID:
    return uuid.UUID(value)


def sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def file_snapshot(root: Path) -> dict[str, str]:
    result = {}
    for path in sorted(Path(root).rglob("*")):
        if path.is_file() and not path.is_symlink():
            result[path.relative_to(root).as_posix()] = sha256(path.read_bytes())
    return result


def make_full_fixture():
    root = uid("10000000-0000-4000-8000-000000000001")
    sub = uid("10000000-0000-4000-8000-000000000002")
    empty_folder = uid("10000000-0000-4000-8000-000000000003")
    items = [
        item(root, "Library", folder=True),
        item(sub, "Café", parent=root, folder=True, modified=10.0),
        item(empty_folder, "empty-folder", parent=root, folder=True, modified=11.0),
    ]
    files: dict[str, bytes] = {}

    empty_id = uid("20000000-0000-4000-8000-000000000001")
    items.append(item(empty_id, "empty.bin", parent=root, size=0, modified=12.0))
    files[str(empty_id)] = b""

    multi_plain = bytes((i * 73 + 19) & 0xFF for i in range(CHUNK + 29))
    items.append(item(MULTI_ID, "multi.bin", parent=sub, size=len(multi_plain),
                      content_id=MULTI_CONTENT_ID, modified=13.0))
    files[str(MULTI_CONTENT_ID)] = multi_plain

    reserved = [
        ("40000000-0000-4000-8000-000000000001", "CON", b"reserved:CON\n"),
        ("40000000-0000-4000-8000-000000000002", "NUL.txt", b"reserved:NUL\n"),
        ("40000000-0000-4000-8000-000000000003", "CLOCK$", b"reserved:CLOCK$\n"),
        ("40000000-0000-4000-8000-000000000004", "LPT\u00b9.log", b"reserved:LPT1\n"),
        ("40000000-0000-4000-8000-000000000005", "<bad>|?*%name.txt", b"windows-illegal-name\n"),
    ]
    for raw_id, name, data in reserved:
        item_id = uid(raw_id)
        items.append(item(item_id, name, parent=root, size=len(data)))
        files[str(item_id)] = data

    long_id = uid("70000000-0000-4000-8000-000000000001")
    long_name = "L" * 220
    long_data = b"long component survives truncation\n"
    items.append(item(long_id, long_name, parent=root, size=len(long_data)))
    files[str(long_id)] = long_data

    map_collision_id = uid("50000000-0000-4000-8000-000000000001")
    map_attack_id = uid("50000000-0000-4000-8000-000000000002")
    map_blocker_id = uid("50000000-0000-4000-8000-000000000003")
    map_collision_data = b"original file named recovery-map.json\n"
    items.append(item(map_collision_id, "recovery-map.json", size=len(map_collision_data)))
    files[str(map_collision_id)] = map_collision_data
    map_attack_name = f"recovery-map.json-{map_collision_id}"
    map_blocker_name = f"{map_attack_name}-{map_attack_id}"
    blocker_data = b"literal name blocks the first generated collision suffix\n"
    attack_data = b"malicious literal collision still receives a free name\n"
    # Inventory order is intentional: the blocker owns the target's first
    # generated suffix before the target item reaches relative().
    items.append(item(map_blocker_id, map_blocker_name, size=len(blocker_data)))
    files[str(map_blocker_id)] = blocker_data
    items.append(item(map_attack_id, map_attack_name, size=len(attack_data)))
    files[str(map_attack_id)] = attack_data
    return items, files


def assert_no_staging(testcase: unittest.TestCase, parent: Path):
    testcase.assertEqual(
        sorted(p.name for p in parent.glob(".FileManager-recovery-*")),
        [],
        f"staging directory leaked under {parent}",
    )


def new_run_dir() -> Path:
    RESULTS.mkdir(parents=True, exist_ok=True)
    return Path(tempfile.mkdtemp(prefix="recovery-host-run-", dir=RESULTS))


class RecoveryHostTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not INTEROP.is_dir() or not (INTEROP / "Index").is_dir():
            create_interop_fixture(INTEROP)
        cls.run_dir = new_run_dir()
        cls.addClassCleanup(shutil.rmtree, cls.run_dir)
        cls.main_items, cls.main_files = make_full_fixture()
        cls.main_backup = write_backup(
            cls.run_dir / "main" / "Index", cls.main_items, cls.main_files,
            label="full-host-fixture-01",
        )
        cls.main_snapshot = file_snapshot(cls.main_backup)
        cls.interop_backup = INTEROP / "Index"
        cls.interop_snapshot = file_snapshot(cls.interop_backup)

    def case_dir(self, label: str) -> Path:
        path = self.run_dir / label
        path.mkdir(parents=True, exist_ok=False)
        return path

    def copy_main(self, label: str) -> tuple[Path, Path]:
        case = self.case_dir(label)
        backup = case / "Index"
        shutil.copytree(self.main_backup, backup)
        return backup, case / "out"

    def write_variant(self, label: str, items: list[dict], *, escape_unicode=False) -> tuple[Path, Path]:
        case = self.case_dir(label)
        backup = write_backup(
            case / "Index", items, {}, label=f"negative-{label}",
            escape_unicode=escape_unicode,
        )
        return backup, case / "out"

    def assert_rejected(self, backup: Path, output: Path, password: str = PASSWORD_NFC,
                        exception=(recover.RecoveryError, recover.InvalidTag)):
        with self.assertRaises(exception):
            recover.recover(backup, output, password)
        self.assertFalse(output.exists(), f"failed recovery published {output}")
        assert_no_staging(self, output.parent)

    def assert_restored_files(self, backup: Path, output: Path,
                              items: list[dict], files: dict[str, bytes]):
        mapping = json.loads((output / "recovery-map.json").read_text(encoding="utf-8"))
        by_id = {entry["id"]: entry for entry in mapping["files"]}
        self.assertEqual(len(by_id), len(items))
        for entry in mapping["files"]:
            relative = Path(entry["recoveredPath"])
            self.assertFalse(relative.is_absolute())
            self.assertNotIn("..", relative.parts)
            self.assertTrue(all(len(part.encode("utf-16-le")) // 2 <= 255 for part in relative.parts))
        for entry in items:
            restored = output / Path(by_id[str(uuid.UUID(entry["id"]))]["recoveredPath"])
            if entry["folder"]:
                self.assertTrue(restored.is_dir(), str(restored))
                continue
            storage_id = str(uuid.UUID(entry.get("contentID") or entry["id"]))
            expected = files[storage_id]
            actual = restored.read_bytes()
            self.assertEqual(actual, expected, entry["name"])
            self.assertEqual(sha256(actual), sha256(expected), entry["name"])

    def test_full_restore_names_contentid_chunks_and_password_normalization(self):
        output = self.run_dir / "outputs-full"
        output.parent.mkdir(parents=True, exist_ok=True)
        result = recover.recover(self.main_backup, output, PASSWORD_NFD)
        self.assertEqual(Path(result), output)
        self.assert_restored_files(self.main_backup, output, self.main_items, self.main_files)

        recovered = json.loads((output / "recovery-map.json").read_text(encoding="utf-8"))["files"]
        by_name = {entry["originalName"]: entry["recoveredPath"] for entry in recovered}
        self.assertEqual(by_name["CON"], "Library/%CON")
        self.assertEqual(by_name["NUL.txt"], "Library/%NUL.txt")
        self.assertEqual(by_name["CLOCK$"], "Library/%CLOCK$")
        self.assertEqual(by_name["LPT\u00b9.log"], "Library/%LPT\u00b9.log")
        self.assertEqual(
            by_name["<bad>|?*%name.txt"],
            "Library/%3Cbad%3E%7C%3F%2A%25name.txt",
        )
        map_id = "50000000-0000-4000-8000-000000000001"
        map_attack_id = "50000000-0000-4000-8000-000000000002"
        self.assertEqual(by_name["recovery-map.json"], f"recovery-map.json-{map_id}")
        literal_collision = f"recovery-map.json-{map_id}"
        blocker_name = f"{literal_collision}-{map_attack_id}"
        self.assertEqual(by_name[blocker_name], blocker_name)
        self.assertEqual(by_name[literal_collision], f"{blocker_name}-2")
        self.assertEqual(by_name["L" * 220], "Library/" + ("L" * 200))
        self.assertTrue((output / "Library" / "empty-folder").is_dir())
        self.assertEqual((self.main_backup / f"{MULTI_CONTENT_ID}.dat").exists(), True)
        self.assertEqual((self.main_backup / f"{MULTI_ID}.dat").exists(), False)
        self.assertEqual(file_snapshot(self.main_backup), self.main_snapshot)

    def test_small_independent_interop_fixture_restores_against_manifest(self):
        info = json.loads((INTEROP / "fixture-info.json").read_text(encoding="utf-8"))
        output = self.run_dir / "interop-output"
        output.parent.mkdir(parents=True, exist_ok=True)
        recover.recover(self.interop_backup, output, info["passwordEquivalentNFD"])
        expected_root = INTEROP / "expected"
        for record in info["files"]:
            relative = Path(record["path"])
            expected = (expected_root / relative).read_bytes()
            actual = (output / relative).read_bytes()
            self.assertEqual(actual, expected)
            self.assertEqual(len(actual), record["size"])
            self.assertEqual(sha256(actual), record["sha256"])
        self.assertTrue((output / "Interop" / "empty-folder").is_dir())
        self.assertEqual(file_snapshot(self.interop_backup), self.interop_snapshot)

    def test_wrong_password_does_not_publish_or_stage(self):
        self.assert_rejected(self.main_backup, self.run_dir / "wrong-password-out",
                             PASSWORD_NFD + "x")

    def report_entry(self, output, name):
        mapping = json.loads((output / "recovery-map.json").read_text(encoding="utf-8"))
        return next(entry for entry in mapping["files"] if entry["originalName"] == name)

    def assert_other_files_intact(self, output):
        self.assertEqual((output / "Library" / "empty.bin").read_bytes(), b"")
        self.assertEqual((output / "Library" / "%CON").read_bytes(), b"reserved:CON\n")
        self.assertTrue((output / "Library" / "empty-folder").is_dir())

    def test_damaged_blobs_are_salvaged_and_inventory_damage_fails_closed(self):
        multi = bytes((i * 73 + 19) & 0xFF for i in range(CHUNK + 29))
        # A damaged inventory cannot be read at all: nothing is published.
        backup, output = self.copy_main("inventory-bitflip")
        data = bytearray((backup / "inventory.dat").read_bytes()); data[12] ^= 1
        (backup / "inventory.dat").write_bytes(data)
        self.assert_rejected(backup, output)
        # A damaged file never stops the recovery of the others.
        for label, mutation in [("header-mac-bitflip", "header"), ("payload-bitflip", "payload"),
                                ("blob-truncated", "truncate"), ("blob-trailing", "trailing")]:
            with self.subTest(case=label):
                backup, output = self.copy_main(label)
                blob = backup / f"{MULTI_CONTENT_ID}.dat"
                data = bytearray(blob.read_bytes())
                if mutation == "header":
                    data[32] ^= 1
                elif mutation == "payload":
                    data[64 + 12 + 7] ^= 1
                elif mutation == "truncate":
                    del data[-1:]
                else:
                    data += b"\x91trailing"
                blob.write_bytes(bytes(data))
                recover.recover(backup, output, PASSWORD_NFC)
                self.assert_other_files_intact(output)
                entry = self.report_entry(output, "multi.bin")
                folder = output / "Library" / "Caf\u00e9"
                if mutation == "header":
                    self.assertIn("error", entry)
                    self.assertFalse((folder / "multi.bin").exists())
                elif mutation == "trailing":
                    self.assertEqual((folder / "multi.bin").read_bytes(), multi, "trailing bytes are ignored")
                else:
                    saved = (folder / "multi (damaged).bin").read_bytes()
                    self.assertEqual(entry["damagedChunks"], 1)
                    damaged = 0 if mutation == "payload" else 1
                    for index in range(2):
                        part = slice(index * CHUNK, (index + 1) * CHUNK)
                        expected = bytes(len(multi[part])) if index == damaged else multi[part]
                        self.assertEqual(saved[part], expected, f"chunk {index}")
                assert_no_staging(self, output.parent)

    def test_illegal_inventory_filenames_are_rejected(self):
        names = [
            "", ".", "..", "../outside", "folder/name", "back\\slash", "drive:name",
            "trailing.", "trailing ", "control\x01name", "delete\x7fname", "\u00e9" * 128,
        ]
        for index, name in enumerate(names):
            with self.subTest(name=repr(name)):
                case, output = self.case_dir(f"illegal-name-{index:02d}"), None
                backup = write_backup(
                    case / "Index", [item(uid("60000000-0000-4000-8000-000000000001"), name)],
                    {}, label=f"illegal-name-{index:02d}",
                )
                output = case / "out"
                self.assert_rejected(backup, output)

    def test_lone_surrogate_name_is_rejected_without_staging(self):
        case = self.case_dir("lone-surrogate")
        backup = write_backup(
            case / "Index",
            [item(uid("60000000-0000-4000-8000-000000000002"), "bad\ud800name")],
            {}, label="lone-surrogate", escape_unicode=True,
        )
        output = case / "out"
        self.assert_rejected(backup, output, exception=UnicodeEncodeError)
        print("OBSERVATION lone-surrogate inventory rejected with UnicodeEncodeError before staging")

    def test_duplicate_ids_parents_cycles_sibling_collisions_and_content_ids(self):
        a = uid("61000000-0000-4000-8000-000000000001")
        b = uid("61000000-0000-4000-8000-000000000002")
        c = uid("61000000-0000-4000-8000-000000000003")
        cases = {
            "duplicate-id": [
                item(a, "one.txt"), item(a, "two.txt"),
            ],
            "missing-parent": [
                item(a, "child.txt", parent=c),
            ],
            "parent-is-file": [
                item(a, "parent.txt"),
                item(b, "child.txt", parent=a),
            ],
            "cycle": [
                item(a, "folder-a", parent=b, folder=True),
                item(b, "folder-b", parent=a, folder=True),
            ],
            "normalized-sibling-collision": [
                item(a, "Caf\u00e9.txt"),
                item(b, "Cafe\u0301.txt"),
            ],
            "duplicate-content-id": [
                item(a, "one.txt", content_id=c),
                item(b, "two.txt", content_id=c),
            ],
        }
        for label, items in cases.items():
            with self.subTest(case=label):
                backup, output = self.write_variant(f"structure-{label}", items)
                self.assert_rejected(backup, output)

    def test_size_boundaries_and_types(self):
        valid_sizes = [0, CHUNK, LIMIT]
        for index, size in enumerate(valid_sizes):
            with self.subTest(valid_size=size):
                case = self.case_dir(f"valid-size-{index}")
                backup = write_backup(
                    case / "Index",
                    [item(uid(f"62000000-0000-4000-8000-{index + 1:012d}"),
                          "sized.bin", size=size)],
                    {}, label=f"valid-size-{index}",
                )
                master, records = recover.inventory(backup, PASSWORD_NFC)
                self.assertEqual(master, MASTER)
                self.assertEqual(records[next(iter(records))]["size"], size)

        invalid_sizes = [LIMIT + 1, -1, True, 1.0]
        for index, size in enumerate(invalid_sizes):
            with self.subTest(invalid_size=repr(size)):
                case = self.case_dir(f"invalid-size-{index}")
                backup = write_backup(
                    case / "Index",
                    [item(uid(f"63000000-0000-4000-8000-{index + 1:012d}"),
                          "sized.bin", size=size)],
                    {}, label=f"invalid-size-{index}",
                )
                with self.assertRaises(recover.RecoveryError):
                    recover.inventory(backup, PASSWORD_NFC)

    def test_existing_output_is_preserved(self):
        case = self.case_dir("existing-output")
        output = case / "out"
        output.mkdir()
        sentinel = output / "keep.txt"
        sentinel.write_bytes(b"do not replace")
        before = file_snapshot(output)
        with self.assertRaises(recover.RecoveryError):
            recover.recover(self.main_backup, output, PASSWORD_NFC)
        self.assertEqual(file_snapshot(output), before)
        self.assertEqual(sentinel.read_bytes(), b"do not replace")
        assert_no_staging(self, case)

    def test_cancellation_after_first_chunk_cleans_staging(self):
        case = self.case_dir("cancel-after-chunk")
        output = case / "out"
        progress_bytes = [0]
        progress_saw_stage = [False]

        def progress(_text, done, _total):
            progress_bytes[0] = done
            if list(case.glob(".FileManager-recovery-*")):
                progress_saw_stage[0] = True

        def cancelled():
            return progress_bytes[0] >= CHUNK

        with self.assertRaisesRegex(recover.RecoveryError, "cancel"):
            recover.recover(self.main_backup, output, PASSWORD_NFC, progress, cancelled)
        self.assertGreaterEqual(progress_bytes[0], CHUNK)
        self.assertTrue(progress_saw_stage[0])
        self.assertFalse(output.exists())
        assert_no_staging(self, case)

    def test_seeded_inventory_structure_fuzz(self):
        rng = random.Random(SEED)
        accepted = rejected = 0
        labels = ["valid", "duplicate", "missing-parent", "cycle", "traversal",
                  "invalid-size", "sibling-collision", "parent-file"]
        safe_names = ["plain.txt", "Caf\u00e9.txt", "emoji-\U0001f9ed.bin", "data_2"]
        for iteration in range(96):
            ids = [uuid.UUID(int=0x70000000000040008000000000000000 + iteration * 16 + i + 1)
                   for i in range(4)]
            items = [item(ids[0], "root", folder=True)]
            child_count = 1 + rng.randrange(3)
            for child in range(child_count):
                folder = rng.random() < 0.35
                items.append(item(ids[child + 1], rng.choice(safe_names), parent=ids[0],
                                  folder=folder, size=rng.choice([0, 1, CHUNK, LIMIT])))
            mode = iteration % len(labels)
            if mode == 1:
                items[1]["id"] = items[0]["id"]
            elif mode == 2:
                items[1]["parent"] = str(uuid.UUID(int=0x7FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF))
            elif mode == 3:
                items[0]["parent"] = items[1]["id"]
                items[1]["folder"] = True
                items[1]["parent"] = items[0]["id"]
            elif mode == 4:
                items[1]["name"] = "../escape"
            elif mode == 5:
                items[1]["size"] = rng.choice([LIMIT + 1, -1, True, 1.25])
            elif mode == 6:
                if len(items) < 3:
                    items.append(item(ids[2], "Cafe\u0301.txt", parent=ids[0]))
                items[1]["name"] = "Caf\u00e9.txt"
                items[2]["name"] = "Cafe\u0301.txt"
                items[1]["parent"] = items[0]["id"]
                items[2]["parent"] = items[0]["id"]
            elif mode == 7:
                if len(items) < 3:
                    items.append(item(ids[2], "child-2", parent=ids[0]))
                items[1]["folder"] = False
                items[2]["parent"] = items[1]["id"]

            case = self.run_dir / f"structure-fuzz-{iteration:03d}"
            backup = write_backup(case / "Index", items, {}, label=f"structure-fuzz-{iteration:03d}")
            try:
                _master, by_id = recover.inventory(backup, PASSWORD_NFC)
            except recover.RecoveryError:
                rejected += 1
            else:
                accepted += 1
                self.assertEqual(len(by_id), len(items))
                for record in by_id.values():
                    parent = record["parent"]
                    if parent is not None:
                        self.assertIn(parent, by_id)
                        self.assertTrue(by_id[parent]["folder"])
        print(f"STRUCTURE_FUZZ seed=0x{SEED:X} cases=96 accepted={accepted} rejected={rejected}")

    def test_seeded_chunk_corruption_fuzz(self):
        rng = random.Random(SEED ^ 0xC8A4)
        counts = {"header": 0, "record": 0, "truncate": 0, "trailing": 0}
        outcomes = {"intact": 0, "damaged": 0, "unreadable": 0}
        for iteration in range(64):
            label = f"chunk-fuzz-{iteration:03d}"
            backup, output = self.copy_main(label)
            blob = backup / f"{MULTI_CONTENT_ID}.dat"
            data = bytearray(blob.read_bytes())
            mode = iteration % 4
            if mode == 0:
                offset = rng.randrange(64)
                data[offset] ^= 1 << rng.randrange(8)
                counts["header"] += 1
            elif mode == 1:
                offset = rng.randrange(64, len(data))
                data[offset] ^= 1 << rng.randrange(8)
                counts["record"] += 1
            elif mode == 2:
                amount = rng.randrange(1, min(256, len(data) - 64))
                del data[-amount:]
                counts["truncate"] += 1
            else:
                data += rng.randbytes(1 + rng.randrange(24))
                counts["trailing"] += 1
            blob.write_bytes(bytes(data))
            recover.recover(backup, output, PASSWORD_NFC)
            self.assert_other_files_intact(output)
            entry = self.report_entry(output, "multi.bin")
            outcome = "unreadable" if "error" in entry else ("damaged" if entry.get("damagedChunks") else "intact")
            outcomes[outcome] += 1
            if mode in (1, 2):
                self.assertNotEqual(outcome, "intact", "a changed record is never passed off as intact")
            assert_no_staging(self, output.parent)
        print(f"CHUNK_FUZZ seed=0x{SEED ^ 0xC8A4:X} cases=64 modes={counts} outcomes={outcomes}")

    def test_symlink_or_junction_source_is_rejected_when_supported(self):
        case = self.case_dir("reparse-test")
        link = case / "Index-link"
        output = case / "out"
        reason = None
        try:
            os.symlink(str(self.main_backup), str(link), target_is_directory=True)
        except (OSError, NotImplementedError) as error:
            reason = f"symlink unavailable: {type(error).__name__} winerror={getattr(error, 'winerror', None)} {error}"
        else:
            self.assert_rejected(link, output)
            print("REPARSE_TEST directory symlink: PASS")
            return

        powershell = shutil.which("powershell") or shutil.which("pwsh")
        if powershell:
            junction = case / "Index-junction"
            # PowerShell single-quoted path literals double embedded apostrophes.
            junction_arg = str(junction).replace("'", "''")
            backup_arg = str(self.main_backup).replace("'", "''")
            command = (
                "$ErrorActionPreference='Stop'; "
                f"New-Item -ItemType Junction -Path '{junction_arg}' "
                f"-Target '{backup_arg}' | Out-Null"
            )
            result = subprocess.run(
                [powershell, "-NoProfile", "-NonInteractive", "-Command", command],
                capture_output=True, text=True,
            )
            if result.returncode == 0 and junction.exists():
                self.assert_rejected(junction, output)
                print("REPARSE_TEST directory junction: PASS")
                return
            reason += f"; junction unavailable rc={result.returncode}: {result.stderr.strip()}"
        self.skipTest(reason or "no symlink/junction support detected")

    def test_recently_deleted_items_recover_beside_library(self):
        live_folder = uid("62000000-0000-4000-8000-000000000001")
        deleted_folder = uid("62000000-0000-4000-8000-000000000002")
        inside = uid("62000000-0000-4000-8000-000000000003")
        live_note = uid("62000000-0000-4000-8000-000000000004")
        deleted_note = uid("62000000-0000-4000-8000-000000000005")
        named_like_trash = uid("62000000-0000-4000-8000-000000000006")
        files = {
            str(inside): b"inside a deleted folder",
            str(live_note): b"live note",
            str(deleted_note): b"deleted note with the same name",
        }
        items = [
            item(live_folder, "Work", folder=True),
            item(deleted_folder, "Old", folder=True, trashed=86_400.5),
            item(inside, "plan.txt", parent=deleted_folder, size=len(files[str(inside)])),
            item(live_note, "note.txt", parent=live_folder, size=len(files[str(live_note)]), tags=["red", "custom"]),
            # A deleted item may share its name with a visible sibling.
            item(deleted_note, "Note.TXT", parent=live_folder, size=len(files[str(deleted_note)]), trashed=90_000),
            item(named_like_trash, "Recently Deleted", folder=True),
        ]
        case = self.case_dir("recently-deleted")
        backup = write_backup(case / "Index", items, files, label="recently-deleted")
        output = case / "out"
        recover.recover(backup, output, PASSWORD_NFC)
        self.assert_restored_files(backup, output, items, files)
        mapping = {entry["id"]: entry for entry in json.loads((output / "recovery-map.json").read_text(encoding="utf-8"))["files"]}
        self.assertEqual(mapping[str(live_note)]["recoveredPath"], "Work/note.txt")
        self.assertFalse(mapping[str(live_note)]["deleted"])
        self.assertEqual(mapping[str(deleted_note)]["recoveredPath"], "Recently Deleted/Note.TXT")
        self.assertTrue(mapping[str(deleted_note)]["deleted"])
        self.assertEqual(mapping[str(inside)]["recoveredPath"], "Recently Deleted/Old/plan.txt")
        # The user's own top-level folder keeps a distinct, deterministic name.
        self.assertEqual(mapping[str(named_like_trash)]["recoveredPath"], f"Recently Deleted-{named_like_trash}")

    def test_recently_deleted_metadata_types_fail_closed(self):
        a = uid("63000000-0000-4000-8000-000000000001")
        b = uid("63000000-0000-4000-8000-000000000002")
        for label, value in {"string": "yesterday", "bool": True, "list": [1], "object": {"t": 1}}.items():
            with self.subTest(trashed=label):
                record = item(a, "x.txt")
                record["trashed"] = value
                backup, output = self.write_variant(f"trashed-type-{label}", [record])
                self.assert_rejected(backup, output)
        with self.subTest(case="visible-collision-still-rejected"):
            backup, output = self.write_variant("trashed-visible-collision", [
                item(a, "same.txt"), item(b, "SAME.txt"),
            ])
            self.assert_rejected(backup, output)

    def test_seeded_recently_deleted_fuzz(self):
        rng = random.Random(SEED ^ 0x7A54)
        names = ["a.txt", "A.TXT", "Café", "Café", "Recently Deleted", "folder"]
        accepted = rejected = 0
        for iteration in range(120):
            count = 2 + rng.randrange(6)
            ids = [uuid.UUID(int=0x64000000000040008000000000000000 + iteration * 16 + i + 1) for i in range(count)]
            items, folders = [], []
            for index, item_id in enumerate(ids):
                folder = True  # blobs are not needed for folder trees
                parent = rng.choice(folders) if folders and rng.random() < 0.6 else None
                trashed = rng.choice([None, None, 1.0, 600_000_000.25])
                items.append(item(item_id, rng.choice(names), parent=parent, folder=folder, trashed=trashed))
                if folder:
                    folders.append(item_id)
            visible = {}
            for record in items:
                if "trashed" in record:
                    continue
                key = (record.get("parent"), "".join(c for c in unicodedata.normalize("NFD", record["name"]).casefold() if not unicodedata.combining(c)))
                visible[key] = visible.get(key, 0) + 1
            expect_valid = all(value == 1 for value in visible.values())
            case = self.case_dir(f"trash-fuzz-{iteration:03d}")
            backup = write_backup(case / "Index", items, {}, label=f"trash-fuzz-{iteration:03d}")
            try:
                _master, by_id = recover.inventory(backup, PASSWORD_NFC)
            except recover.RecoveryError:
                rejected += 1
                self.assertFalse(expect_valid, f"iteration {iteration} rejected a valid tree")
                continue
            accepted += 1
            self.assertTrue(expect_valid, f"iteration {iteration} accepted a visible collision")
            self.assertEqual(sum(1 for r in by_id.values() if r["trashed"]), sum(1 for r in items if "trashed" in r))
            # Folder-only trees recover without blobs; every path stays inside the output.
            output = case / "out"
            recover.recover(backup, output, PASSWORD_NFC)
            mapping = json.loads((output / "recovery-map.json").read_text(encoding="utf-8"))["files"]
            paths = [entry["recoveredPath"].casefold() for entry in mapping]
            self.assertEqual(len(paths), len(set(paths)), f"iteration {iteration} produced duplicate paths")
            for entry in mapping:
                self.assertNotIn("..", Path(entry["recoveredPath"]).parts)
                self.assertTrue((output / entry["recoveredPath"]).is_dir())
        self.assertGreater(accepted, 0); self.assertGreater(rejected, 0)
        print(f"TRASH_FUZZ cases=120 accepted={accepted} rejected={rejected}")

    def test_z_original_backups_remain_byte_identical(self):
        self.assertEqual(file_snapshot(self.main_backup), self.main_snapshot)
        self.assertEqual(file_snapshot(self.interop_backup), self.interop_snapshot)


if __name__ == "__main__":
    unittest.main(verbosity=2)
