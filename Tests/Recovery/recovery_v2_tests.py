"""Vault format v2 recovery: passcode, passcode finder, snapshot plus journal, salvage.

Backups are written by the independent recovery_v2_fixture.py, never by recover.py.
    .tools/winrecovery-venv/Scripts/python.exe Tests/Recovery/recovery_v2_tests.py
"""
from __future__ import annotations

import base64
import json
import hashlib
import random
import shutil
import struct
import sys
import tempfile
import unittest
import uuid
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[1]
RESULTS = REPO / ".test-results"
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(REPO / "WindowsRecovery"))

import recovery_v2_fixture as fx  # independent writer
import recover

PASSCODE = "4826"
FAST = 100_000          # PBKDF2 iterations for tests; the app uses 600,000
SEED = 0xA01_2026_1206
PHOTO = bytes(range(256)) * 9000   # 2.2 MB: three chunks


def uid(n: int) -> uuid.UUID:
    return uuid.UUID(int=0x50000000_0000_4000_8000_000000000000 + n)


def tree():
    folder, note, photo, gone, renamed = uid(1), uid(2), uid(3), uid(4), uid(5)
    files = {str(note): b"note body\n", str(photo): PHOTO, str(gone): b"deleted later\n", str(renamed): b"x"}
    snapshot = [
        fx.item(folder, "Trips", folder=True),
        fx.item(note, "note.txt", parent=folder, size=len(files[str(note)])),
        # Added and created dates (flag 0x80, A02) are read and checked, then ignored.
        fx.item(photo, "photo.heic", parent=folder, size=len(PHOTO), dates=(787_000_000.0, 700_000_000.0)),
        fx.item(gone, "gone.txt", size=len(files[str(gone)])),
    ]
    changes = [
        ([fx.item(renamed, "a.txt", parent=folder, size=1)], []),
        ([fx.item(renamed, "b.txt", parent=folder, size=1)], []),
        ([], [gone]),
    ]
    return snapshot, changes, files


def write(root, passcode=PASSCODE, **extra):
    snapshot, changes, files = tree()
    second = uid(100)
    return fx.write_backup(root, snapshot, changes, files, passcode=passcode, second_passcode="7391", iterations=FAST,
                           spare_entries=[fx.item(second, "groceries.txt", size=5)], spare_files={str(second): b"milk\n"}, **extra)


class BackupCase(unittest.TestCase):
    """A backup to work on, and what the tests share."""
    @classmethod
    def setUpClass(cls):
        RESULTS.mkdir(parents=True, exist_ok=True)
        cls.run_dir = Path(tempfile.mkdtemp(prefix="recovery-v2-", dir=RESULTS))
        cls.main = write(cls.run_dir / "main" / "Index")

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.run_dir, ignore_errors=True)

    def copy(self, label):
        case = self.run_dir / label
        shutil.copytree(self.main, case / "Index")
        return case / "Index", case / "out"

    def rejected(self, backup, output, secret=PASSCODE):
        with self.assertRaises(recover.RecoveryError):
            recover.recover(backup, output, secret)
        self.assertFalse(output.exists())
        self.assertEqual(list(output.parent.glob(".FileManager-recovery-*")), [])

    def report(self, output):
        return json.loads((output / "recovery-map.json").read_text(encoding="utf-8"))



class RecoveryV2Tests(BackupCase):
    def test_known_journal_removals_are_atomic_and_idempotent(self):
        gone, kept, folder, missing, old_blob, new_blob = (uid(n) for n in range(810, 816))
        before = [fx.item(gone, "old"), fx.item(kept, "saved", content=old_blob), fx.item(folder, "folder", folder=True)]
        edited = fx.item(kept, "renamed", content=new_blob)
        def replay(label, changes):
            directory = self.run_dir / label
            # Fixed synthetic, already-known fixture key: only inspect the journal
            # replay result, not catalog opening or file extraction.
            fx.write_library(directory, fx.MASTER, fx.SNAPSHOT_ID, before, changes, {},
                             label=label, catalog_bytes=None)
            return recover.load_inventory_v2(directory, fx.MASTER)
        rows, damaged, hints, retired = replay("repeat-removals", [([edited], [gone, folder, gone, folder])])
        self.assertFalse(damaged)
        self.assertEqual([(r["id"], r["name"], r["blob"]) for r in rows], [(str(kept), "renamed", str(new_blob))])
        self.assertEqual(hints, {})
        self.assertEqual(retired, {str(gone), str(old_blob)})
        # Validate the entire removal list before changing even its valid prefix.
        rows, damaged, hints, retired = replay("reject-entire-record", [([edited], [gone, gone, missing])])
        self.assertTrue(damaged)
        self.assertEqual([(r["id"], r["name"]) for r in rows],
                         [(str(gone), "old"), (str(kept), "saved"), (str(folder), "folder")])
        self.assertEqual(hints, {}); self.assertEqual(retired, set())

    def test_unsupported_inventory_flags_abort_recovery(self):
        backup, output = self.copy("unsupported-inventory")
        base = fx.snapshot_plain([fx.item(uid(1), "Old", folder=True)])
        # 0x02 was the favorite flag; 0x40 once carried a color tag list right after the name
        # (now the place of a thumbnail, which is 37 or 69 bytes long).
        for flag, tail in ((0x02, b""), (0x40, b"\x01\x03red")):
            with self.subTest(flag=flag):
                plain = bytearray(base) + tail
                plain[16] = 0x01 | flag
                snapshot = fx.chunked(fx.MASTER, fx.SNAPSHOT_ID, bytes(plain), b"inventory", f"unsupported-{flag}")
                (backup / "inventory.dat").write_bytes(snapshot)
                with self.assertRaises(recover.UnsupportedInventoryError):
                    recover.recover(backup, output, PASSCODE)
                self.assertEqual((backup / "inventory.dat").read_bytes(), snapshot)
                self.assertFalse(output.exists())

    def test_new_annotation_records_do_not_prevent_recovery(self):
        backup, output = self.copy("annotations")
        plain = bytearray(fx.snapshot_plain([fx.item(uid(1), "Clips", folder=True)]))
        plain[16] |= 0x02
        note = json.dumps({"note": "A description preserved in the encrypted record"}).encode()
        plain += b"AN1" + struct.pack("<H", len(note)) + note
        (backup / "inventory.dat").write_bytes(fx.chunked(fx.MASTER, fx.SNAPSHOT_ID, bytes(plain), b"inventory", "annotations"))
        recover.recover(backup, output, PASSCODE)
        self.assertTrue((output / "Clips").is_dir())

    def test_thumbnail_records_are_skipped(self):
        backup, output = self.copy("thumbnail")
        plain = bytearray(fx.snapshot_plain([fx.item(uid(1), "Clips", folder=True)]))
        plain[16] |= 0x40
        # A live choice: version 1, mode 2, no crop, revision, start 0, end 4, 5 frames.
        choice = bytes([1, 2, 0]) + uuid.uuid4().bytes + struct.pack("<ddH", 0.0, 4.0, 5)
        plain += bytes([len(choice)]) + choice
        (backup / "inventory.dat").write_bytes(fx.chunked(fx.MASTER, fx.SNAPSHOT_ID, bytes(plain), b"inventory", "thumbnail"))
        recover.recover(backup, output, PASSCODE)
        self.assertTrue((output / "Clips").is_dir())

    @staticmethod
    def tree_identity(root):
        # Primary and second libraries use the same basenames. Retain full relative paths.
        def digest(p):
            result = hashlib.sha256()
            with p.open("rb") as stream:
                for block in iter(lambda: stream.read(1024 * 1024), b""): result.update(block)
            return result.digest()
        return {p.relative_to(root).as_posix():digest(p) for p in root.rglob("*") if p.is_file()}

    def test_full_recovery_replays_journal_and_second_library(self):
        backup, output = self.copy("full")
        before = self.tree_identity(backup)
        recover.recover(backup, output, PASSCODE)
        self.assertEqual((output / "Trips" / "note.txt").read_bytes(), b"note body\n")
        self.assertEqual((output / "Trips" / "b.txt").read_bytes(), b"x")
        self.assertEqual((output / "Trips" / "photo.heic").read_bytes(), PHOTO)
        self.assertFalse((output / "Trips" / "a.txt").exists())
        self.assertFalse((output / "gone.txt").exists())
        self.assertEqual((output / "Second Library" / "groceries.txt").read_bytes(), b"milk\n")
        report = self.report(output)
        self.assertEqual(report["format"], 2)
        self.assertFalse(report["incomplete"])
        self.assertEqual(report["problems"], [])
        self.assertFalse((output / "Recovered Without Names").exists())
        after = self.tree_identity(backup)
        self.assertEqual(before, after, "the backup is never modified")

    def test_missing_declared_second_library_keeps_primary_and_warns(self):
        backup, output = self.copy("missing-declared-second")
        # Simulate an incomplete backup, using only this test's synthetic copy.
        secondary = next(p for p in backup.iterdir() if p.is_dir())
        secondary.rename(backup.parent / "omitted-secondary")
        before = {p.name: p.read_bytes() for p in backup.iterdir() if p.is_file()}
        progress = []
        recover.recover(backup, output, PASSCODE, lambda message, *_: progress.append(message))
        report = self.report(output)
        self.assertTrue(report["incomplete"])
        self.assertEqual(len(report["warnings"]), 1)
        self.assertIn("second library", report["warnings"][0])
        self.assertIn(report["warnings"][0], progress[-1])
        self.assertEqual(report["problems"], [])  # no damaged main files
        self.assertEqual((output / "Trips" / "note.txt").read_bytes(), b"note body\n")
        self.assertFalse((output / "Second Library").exists())
        self.assertEqual(before, {p.name: p.read_bytes() for p in backup.iterdir() if p.is_file()})

    def test_wrong_and_malformed_passcodes(self):
        backup, output = self.copy("wrong")
        for secret in ["1111", "48260", "12ab", "", "４８２６"]:
            with self.subTest(secret=secret):
                self.rejected(backup, output, secret)

    def test_candidates_are_ordered_shortest_first(self):
        self.assertEqual(recover.candidate(0), "0000")
        self.assertEqual(recover.candidate(9_999), "9999")
        self.assertEqual(recover.candidate(10_000), "00000")
        self.assertEqual(recover.candidate(109_999), "99999")
        self.assertEqual(recover.candidate(110_000), "000000")
        self.assertEqual(recover.candidate(recover.TOTAL_PASSCODES - 1), "999999")
        self.assertEqual(len({recover.candidate(i) for i in range(0, recover.TOTAL_PASSCODES, 997)}), len(range(0, recover.TOTAL_PASSCODES, 997)))

    def test_passcode_finder_finds_a_forgotten_passcode(self):
        case = self.run_dir / "finder"
        backup = write(case / "Index", passcode="0057")
        seen = []
        found = recover.find_passcode(backup, lambda done, total: seen.append(done), workers=2)
        self.assertEqual(found, "0057")
        self.assertTrue(seen and seen[-1] <= 200)
        self.assertIsNone(recover.find_passcode(backup, workers=2, limit=40), "a limit below the passcode finds nothing")
        recover.recover(backup, case / "out", found)
        self.assertTrue((case / "out" / "Trips" / "note.txt").exists())

    def test_catalog_copy_and_tampering(self):
        backup, output = self.copy("catalog-missing")
        (backup / "catalog.dat").unlink()
        recover.recover(backup, output, PASSCODE)
        self.assertTrue((output / "Trips" / "note.txt").exists())
        backup, output = self.copy("catalog-garbage")
        (backup / "catalog.dat").write_bytes(b"{ broken")
        recover.recover(backup, output, PASSCODE)
        self.assertTrue((output / "Trips" / "note.txt").exists())
        backup, output = self.copy("catalog-both")
        for name in ("catalog.dat", ".catalog-copy.dat"):
            (backup / name).write_bytes(b"{ broken")
        self.rejected(backup, output)
        for label, mutate in [
            ("wrapped", lambda c: c["passcode"].__setitem__("wrappedKey", c["passcode"]["wrappedKey"][:-4] + "AAAA")),
            ("vault", lambda c: c.__setitem__("vaultID", str(uid(999)).upper())),
            ("iterations", lambda c: c["passcode"].__setitem__("iterations", 5)),
            ("version", lambda c: c.__setitem__("version", 3)),
        ]:
            with self.subTest(label):
                backup, output = self.copy("catalog-" + label)
                for name in ("catalog.dat", ".catalog-copy.dat"):
                    catalog = json.loads((backup / name).read_text(encoding="utf-8"))
                    mutate(catalog)
                    (backup / name).write_text(json.dumps(catalog), encoding="utf-8")
                self.rejected(backup, output)

    def test_crash_tails_are_ignored(self):
        for label, tail in [("zeros", b"\0" * 500), ("partial-length", b"\x40\x00"), ("past-end", b"\xff\x00\x00\x00abc")]:
            with self.subTest(label):
                backup, output = self.copy("tail-" + label)
                with (backup / "journal.dat").open("ab") as handle:
                    handle.write(tail)
                recover.recover(backup, output, PASSCODE)
                self.assertTrue((output / "Trips" / "b.txt").exists())
                self.assertFalse(self.report(output)["incomplete"])

    def test_final_record_cut_loses_only_the_last_change(self):
        backup, output = self.copy("cut-final")
        data = (backup / "journal.dat").read_bytes()
        (backup / "journal.dat").write_bytes(data[:-3])
        recover.recover(backup, output, PASSCODE)
        self.assertTrue((output / "gone.txt").exists(), "the removal was the last change")
        self.assertTrue((output / "Trips" / "b.txt").exists())

    def test_middle_damage_costs_only_the_damaged_change(self):
        backup, output = self.copy("middle-damage")
        data = bytearray((backup / "journal.dat").read_bytes())
        data[24 + 4 + 20] ^= 1          # inside the first record
        (backup / "journal.dat").write_bytes(bytes(data))
        recover.recover(backup, output, PASSCODE)
        report = self.report(output)
        self.assertTrue(report["incomplete"])
        # The later records are complete by themselves: the renamed file and the deletion both count.
        self.assertEqual((output / "Trips" / "b.txt").read_bytes(), b"x")
        self.assertFalse((output / "gone.txt").exists())
        self.assertFalse((output / "Recovered Without Names").exists())

    def test_stale_journal_is_ignored(self):
        backup, output = self.copy("stale")
        (backup / "journal.dat").write_bytes(fx.journal(fx.MASTER, uid(77), tree()[1], "stale"))
        recover.recover(backup, output, PASSCODE)
        self.assertTrue((output / "gone.txt").exists(), "snapshot state only")
        self.assertFalse((output / "Trips" / "b.txt").exists())

    def test_a_damaged_journal_header_costs_nothing(self):
        for position in (1, 5, 8, 23):      # its mark, its version, the snapshot it follows
            with self.subTest(position):
                backup, output = self.copy(f"journal-header-{position}")
                data = bytearray((backup / "journal.dat").read_bytes())
                data[position] ^= 0x40
                (backup / "journal.dat").write_bytes(bytes(data))
                recover.recover(backup, output, PASSCODE)
                self.assertFalse((output / "gone.txt").exists())
                self.assertEqual((output / "Trips" / "b.txt").read_bytes(), b"x")

    def test_damaged_snapshot_falls_back_to_previous_then_rebuilds(self):
        # The previous snapshot with its own journal loses nothing (an interrupted compaction).
        backup, output = self.copy("previous")
        (backup / "inventory.dat").rename(backup / "inventory-previous.dat")
        recover.recover(backup, output, PASSCODE)
        self.assertTrue((output / "Trips" / "b.txt").exists())
        self.assertFalse(self.report(output)["incomplete"])
        # No usable snapshot: every file still comes back, those in the journal in their folder.
        backup, output = self.copy("rebuild")
        data = bytearray((backup / "inventory.dat").read_bytes())
        data[-5] ^= 0x20
        (backup / "inventory.dat").write_bytes(bytes(data))
        recover.recover(backup, output, PASSCODE)
        self.assertTrue(self.report(output)["incomplete"])
        self.assertEqual((output / "Recovered Folder" / "b.txt").read_bytes(), b"x", "named from the journal; its folder has lost its name")
        unnamed = {p.name: p.read_bytes() for p in (output / "Recovered Without Names").iterdir()}
        # No surviving snapshot can tie the deleted entry to a storage ID.
        # All four independently stored byte strings must survive exactly once.
        self.assertCountEqual(unnamed.values(), [b"note body\n", b"deleted later\n", PHOTO])
        self.assertTrue(any(name.endswith(".txt") for name in unnamed if unnamed[name] == b"note body\n"), "named by content")

    def test_damaged_files_keep_every_intact_part(self):
        photo = str(uid(3)) + ".dat"
        cases = {
            "payload": lambda data: data.__setitem__(64 + 12 + 5, data[64 + 12 + 5] ^ 1),
            "truncated": lambda data: data.__delitem__(slice(len(data) - 100, None)),
        }
        for label, mutate in cases.items():
            with self.subTest(label):
                backup, output = self.copy("salvage-" + label)
                data = bytearray((backup / photo).read_bytes())
                mutate(data)
                (backup / photo).write_bytes(bytes(data))
                recover.recover(backup, output, PASSCODE)
                saved = (output / "Trips" / "photo (damaged).heic").read_bytes()
                self.assertEqual(len(saved), len(PHOTO))
                damaged_chunk = 0 if label == "payload" else 2
                for index in range(3):
                    part = slice(index * recover.CHUNK, (index + 1) * recover.CHUNK)
                    if index == damaged_chunk:
                        self.assertEqual(saved[part], bytes(len(PHOTO[part])))
                    else:
                        self.assertEqual(saved[part], PHOTO[part], f"chunk {index} intact")
                report = self.report(output)
                self.assertEqual(report["problems"], ["Trips/photo (damaged).heic"])
                self.assertEqual((output / "Trips" / "note.txt").read_bytes(), b"note body\n")

    def test_unreadable_or_missing_files_are_listed(self):
        note = str(uid(2)) + ".dat"
        for label in ("header", "missing"):
            with self.subTest(label):
                backup, output = self.copy("unreadable-" + label)
                if label == "header":
                    data = bytearray((backup / note).read_bytes()); data[40] ^= 1; (backup / note).write_bytes(bytes(data))
                else:
                    (backup / note).unlink()
                recover.recover(backup, output, PASSCODE)
                entry = next(e for e in self.report(output)["files"] if e["originalName"] == "note.txt")
                self.assertIn("error", entry)
                self.assertFalse((output / "Trips" / "note.txt").exists())
                self.assertEqual((output / "Trips" / "photo.heic").read_bytes(), PHOTO)

    def test_files_without_a_record_are_recovered(self):
        backup, output = self.copy("orphans")
        orphan = uid(500)
        jpeg = b"\xff\xd8\xff\xe0" + bytes(300)
        (backup / f"{orphan}.dat").write_bytes(fx.chunked(fx.MASTER, orphan, jpeg, b"blob", "orphan"))
        foreign = uid(501)
        (backup / f"{foreign}.dat").write_bytes(fx.chunked(bytes(32), foreign, b"not ours", b"blob", "foreign"))
        recover.recover(backup, output, PASSCODE)
        unnamed = {p.name: p.read_bytes() for p in (output / "Recovered Without Names").iterdir()}
        self.assertEqual(unnamed, {"Recovered File.jpg": jpeg}, "authentic data recovered, foreign data ignored")
        self.assertFalse(self.report(output)["incomplete"])

    def test_inventory_from_a_file_blob_is_refused(self):
        # A blob encrypted under the same master key but the "blob" domain cannot pose as a snapshot.
        backup, output = self.copy("domain-swap")
        plain = fx.snapshot_plain([fx.item(uid(9), "planted.txt")])
        (backup / "inventory.dat").write_bytes(fx.chunked(fx.MASTER, uid(9), plain, b"blob", "planted"))
        recover.recover(backup, output, PASSCODE)
        self.assertFalse(any(p.name == "planted.txt" for p in output.rglob("*")))
        self.assertTrue(self.report(output)["incomplete"])

    def test_a_large_damaged_list_keeps_the_records_around_the_damage(self):
        folder = uid(1)
        entries = [fx.item(folder, "Trips", folder=True)]
        entries += [fx.item(uid(1000 + n), f"photo {n} {'x' * (n % 150)}.heic", parent=folder, size=0) for n in range(24_000)]
        files = {str(uid(1000 + n)): b"" for n in range(0, 24_000, 1500)}
        root = fx.write_backup(self.run_dir / "large" / "Index", entries, [], files, passcode=PASSCODE, iterations=FAST)
        data = bytearray((root / "inventory.dat").read_bytes())
        chunks = (len(data) - 64 + recover.CHUNK + 27) // (recover.CHUNK + 28)
        self.assertGreaterEqual(chunks, 3)
        data[64 + (recover.CHUNK + 28) + 500] ^= 1     # the second of three or more
        (root / "inventory.dat").write_bytes(bytes(data))
        recover.recover(root, self.run_dir / "large" / "out", PASSCODE)
        names = {p.name for p in (self.run_dir / "large" / "out" / "Trips").iterdir()}
        self.assertIn(entries[1]["name"], names)
        self.assertIn(entries[1 + 22_500]["name"], names)
        everywhere = [p for p in (self.run_dir / "large" / "out").rglob("*") if p.is_file() and p.name != "recovery-map.json"]
        self.assertEqual(len(everywhere), len(files))

    def test_names_and_folders_survive_records_that_do_not_fit_together(self):
        folder, a, b, c = uid(1), uid(2), uid(3), uid(4)
        entries = [fx.item(folder, "Trips", folder=True), fx.item(a, "stra\u00dfe.txt", parent=folder, size=1), fx.item(b, "strasse.txt", parent=folder, size=1),
                   fx.item(c, "lost.txt", parent=uid(99), size=1)]
        root = fx.write_backup(self.run_dir / "misfit" / "Index", entries, [], {str(a): b"a", str(b): b"b", str(c): b"c"}, passcode=PASSCODE, iterations=FAST)
        recover.recover(root, self.run_dir / "misfit" / "out", PASSCODE)
        out = self.run_dir / "misfit" / "out"
        self.assertCountEqual([p.read_bytes() for p in (out / "Trips").iterdir()], [b"a", b"b"])
        self.assertEqual((out / "Recovered Folder" / "lost.txt").read_bytes(), b"c")

    def test_one_catalog_copy_damaged_inside_its_key(self):
        backup, output = self.copy("catalog-key")
        catalog = json.loads((backup / "catalog.dat").read_text(encoding="utf-8"))
        key = catalog["passcode"]["wrappedKey"]
        catalog["passcode"]["wrappedKey"] = ("B" if key[0] == "A" else "A") + key[1:]
        (backup / "catalog.dat").write_text(json.dumps(catalog), encoding="utf-8")
        recover.recover(backup, output, PASSCODE)
        self.assertTrue((output / "Trips" / "note.txt").exists())

    def test_data_set_aside_by_an_interrupted_deletion(self):
        backup, output = self.copy("aside")
        note = str(uid(2))
        (backup / (note + ".dat")).rename(backup / (note + ".deleted"))
        recover.recover(backup, output, PASSCODE)
        self.assertEqual((output / "Trips" / "note.txt").read_bytes(), b"note body\n")

    def assert_recovered_content(self, output, report, target_name, original=None, changed=None):
        # These are never intentionally deleted. Journal damage may change their output *names*;
        # the unrelated second library must not change. Ignore no errors belonging to another ID.
        expected = {str(uid(2)):b"note body\n", str(uid(3)):PHOTO, str(uid(5)):b"x", str(uid(100)):b"milk\n"}
        for item_id, content in expected.items():
            rows = [e for e in report["files"] if e.get("id") == item_id]
            self.assertEqual(len(rows),1,"missing or duplicate file identity: "+item_id)
            e = rows[0]; file = output / e["recoveredPath"]
            hit = target_name == item_id + ".dat"
            if e.get("error"):
                self.assertTrue(hit and original is not None and changed[:64] != original[:64],
                                "an intact/partly recoverable file was lost: "+item_id)
                self.assertFalse(file.exists())
                continue
            self.assertTrue(file.is_file(),str(file))
            saved = file.read_bytes()
            self.assertEqual(len(saved),len(content))
            if not hit or saved == content:
                self.assertEqual(saved,content)
                continue
            self.assertGreater(e.get("damagedChunks",0),0,"lost bytes with no damage report: "+item_id)
            for i in range((len(content)+fx.CHUNK-1)//fx.CHUNK):
                at = 64 + i*(fx.CHUNK+28); part = slice(i*fx.CHUNK,(i+1)*fx.CHUNK)
                region = slice(at, at+len(content[part])+28)
                if original[:64] == changed[:64] and original[region] == changed[region]:
                    self.assertEqual(saved[part],content[part],"intact original chunk "+str(i))
                else:
                    self.assertIn(saved[part], (content[part],bytes(len(content[part]))), "unreported substitute bytes")

    def test_recovery_witness_cannot_substitute_an_unrelated_error_for_a_missing_file(self):
        backup, output = self.copy("reject-false-evidence")
        recover.recover(backup,output,PASSCODE)
        report=self.report(output)
        report["files"]=[r for r in report["files"] if r.get("id") != str(uid(3))]
        report["files"].append({"id":str(uid(999)),"error":"some other failure"})
        with self.assertRaisesRegex(AssertionError,"missing or duplicate file identity"):
            self.assert_recovered_content(output,report,"journal.dat")

    def test_seeded_corruption_fuzz_never_loses_the_snapshot_files(self):
        rng = random.Random(SEED)
        outcomes = {"recovered": 0, "rejected": 0}
        for iteration in range(40):
            backup, output = self.copy(f"fuzz-{iteration:02d}")
            target = backup / rng.choice(["journal.dat", "journal.dat", str(uid(1 + rng.randrange(4))) + ".dat"])
            if not target.exists():
                target = backup / "journal.dat"
            original = target.read_bytes()
            data = bytearray(original)
            mode = iteration % 4
            if mode == 0:
                position = rng.randrange(len(data)); data[position] ^= 1 << rng.randrange(8)
            elif mode == 1:
                del data[rng.randrange(1, len(data)):]
            elif mode == 2:
                data += bytes(rng.randrange(256) for _ in range(rng.randrange(1, 64)))
            else:
                position = rng.randrange(len(data)); data[position:position + 4] = rng.randbytes(4)
            target.write_bytes(bytes(data))
            try:
                recover.recover(backup, output, PASSCODE)
            except recover.RecoveryError:
                outcomes["rejected"] += 1
                self.assertFalse(output.exists())
                continue
            outcomes["recovered"] += 1
            self.assert_recovered_content(output,self.report(output),target.name,original,bytes(data))
        self.assertEqual(outcomes["rejected"], 0, "file damage never stops a recovery")
        print(f"V2_CORRUPTION_FUZZ seed=0x{SEED:X} cases=40 {outcomes}")


def page(n, title, address, body=b"<p>text</p>", kind="article", **more):
    entry = {"id": str(uid(200 + n)).upper(), "title": title, "address": address, "added": 780_000_000.0 + n, "pictures": more.pop("types", []), "byline": "Ana"}
    if body is None:
        return entry, {}
    return entry | {"kind": kind}, {"body": body, "text": b"text"} | more


class ReadingListTests(BackupCase):
    """The saved pages of the private browser."""
    PNG = b"\x89PNG\r\n\x1a\n" + bytes(range(40))

    def pages(self):
        picture = f'<img src="fm-saved://{uid(201)}/0" alt="">'.encode()
        return [page(1, "Why? <Sky> & sea", "https://example.com/sky?a=1&b=2", b"<h2>Light</h2>" + picture + picture.replace(b"/0", b"/7"), p0=self.PNG, types=["image/png"]),
                page(2, "Whole page", "https://example.com/whole", b"%PDF-1.4 whole", kind="page"),
                page(3, "Whole page", "https://example.com/other", b"%PDF-1.4 other", kind="page"),
                page(4, "CON", "javascript:alert(1)"),
                page(5, "Not yet", "https://example.com/later", None),
                page(6, "Deleted", "https://example.com/deleted")]

    def recovered(self, label, change=None, listed=True):
        backup, output = self.copy(label)
        fx.write_reading(backup, fx.MASTER, self.pages(), discarded=[uid(206)], listed=listed)
        fx.write_reading(backup / str(fx.SPARE_FOLDER), fx.SPARE_MASTER, [page(9, "Second", "https://example.com/second")])
        if change:
            change(backup)
        recover.recover(backup, output, PASSCODE)
        report = self.report(output)
        return output, report, {e["id"]: e for e in report["files"] if e.get("readingList")}

    def test_pages_become_files(self):
        output, report, pages = self.recovered("reading")
        self.assertFalse(report["incomplete"])
        article = output / pages[str(uid(201))]["recoveredPath"]
        self.assertEqual(article.name, "Why Sky & sea.html")
        text = article.read_text(encoding="utf-8")
        self.assertIn("<title>Why? &lt;Sky&gt; &amp; sea</title>", text)
        self.assertIn('href="https://example.com/sky?a=1&amp;b=2"', text)
        self.assertIn("data:image/png;base64," + base64.b64encode(self.PNG).decode(), text)
        self.assertNotIn("fm-saved", text)
        self.assertIn("default-src 'none'", text)
        # The article names a second picture that is not there: said, and the rest is saved.
        self.assertEqual(pages[str(uid(201))]["damagedPictures"], 1)
        self.assertEqual(report["problems"], ["Reading List/Why Sky & sea.html"])
        # The same title twice, and one Windows keeps for itself.
        self.assertEqual((output / "Reading List/Whole page.pdf").read_bytes(), b"%PDF-1.4 whole")
        self.assertEqual((output / "Reading List/Whole page (2).pdf").read_bytes(), b"%PDF-1.4 other")
        self.assertTrue((output / "Reading List/_CON.html").is_file())
        contents = (output / "Reading List/Contents.html").read_text(encoding="utf-8")
        for known in ("https://example.com/whole", "Whole%20page.pdf", "Not yet", "https://example.com/later", "2025-09-19"):
            self.assertIn(known, contents)
        for absent in ("javascript:", "Deleted"):
            self.assertNotIn(absent, contents)
        self.assertNotIn(str(uid(206)), pages)
        self.assertTrue((output / "Second Library/Reading List/Second.html").is_file())
        self.assertEqual((output / "Trips/note.txt").read_bytes(), b"note body\n")

    def test_untitled_malformed_address_and_long_title_preserve_pages_and_files(self):
        backup, output = self.copy("reading-display-metadata")
        long_title = "X" * 119 + "🌍" + "a" * 4096
        pages = [page(1, "", "https://[incomplete", b"%PDF-1.4 first"),
                 page(2, long_title, "https://example.com/second", b"%PDF-1.4 second")]
        fx.write_reading(backup, fx.MASTER, pages)
        recover.recover(backup, output, PASSCODE)
        recovered = {e["id"]: e for e in self.report(output)["files"] if e.get("readingList")}
        first, second = recovered[str(uid(201))], recovered[str(uid(202))]
        self.assertEqual(first["address"], "https://[incomplete")
        self.assertEqual(first["recoveredPath"], "Reading List/Page " + str(uid(201))[:8] + ".pdf")
        self.assertEqual(second["originalName"], long_title)
        self.assertEqual(second["recoveredPath"], "Reading List/" + "X" * 119 + ".pdf")
        self.assertEqual((output / first["recoveredPath"]).read_bytes(), b"%PDF-1.4 first")
        self.assertEqual((output / second["recoveredPath"]).read_bytes(), b"%PDF-1.4 second")
        self.assertEqual((output / "Trips/note.txt").read_bytes(), b"note body\n")

    def test_damaged_pages_are_named_and_the_rest_is_saved(self):
        def damage(backup):
            folder = backup / "reading"
            body = folder / str(uid(202)) / "body"
            body.write_bytes(body.read_bytes()[:-1] + b"\0")
            shutil.rmtree(folder / str(uid(203)))
            (folder / str(uid(204)) / "entry").write_bytes(b"short")
            # A file of one page is not accepted in another.
            shutil.copyfile(folder / str(uid(206)) / "body", folder / str(uid(201)) / "p0")
            (folder / ".x.new").mkdir()
        output, report, pages = self.recovered("reading-damaged", damage)
        self.assertEqual(pages[str(uid(202))]["error"], "The saved page is damaged.")
        self.assertEqual(pages[str(uid(203))]["error"], "The saved page is missing.")
        self.assertNotIn("error", pages[str(uid(204))], "the list knows its title")
        self.assertEqual(pages[str(uid(201))]["damagedPictures"], 2)
        self.assertEqual(sorted(p.name for p in (output / "Reading List").iterdir()), ["Contents.html", "Why Sky & sea.html", "_CON.html"])
        self.assertIn("The saved page is damaged.", (output / "Reading List/Contents.html").read_text(encoding="utf-8"))
        self.assertEqual((output / "Trips/note.txt").read_bytes(), b"note body\n")

    def test_pages_without_their_list(self):
        for label, listed, change in [("gone", False, None), ("broken", True, lambda backup: (backup / "reading.dat").write_bytes(b"x" * 60))]:
            with self.subTest(label):
                output, report, pages = self.recovered("reading-" + label, change, listed)
                self.assertEqual(report["incomplete"], label == "broken")
                self.assertTrue({"Whole page.pdf", "Why Sky & sea.html", "Deleted.html"} <= {p.name for p in (output / "Reading List").iterdir()})

    def test_a_folder_of_that_name_in_the_library_stays_apart(self):
        backup, output = self.run_dir / "reading-name" / "Index", self.run_dir / "reading-name" / "out"
        fx.write_backup(backup, [fx.item(uid(1), "Reading List", folder=True), fx.item(uid(2), "own.txt", parent=uid(1), size=1)], [], {str(uid(2)): b"x"}, passcode=PASSCODE, iterations=FAST)
        fx.write_reading(backup, fx.MASTER, self.pages()[1:2])
        recover.recover(backup, output, PASSCODE)
        self.assertTrue((output / "Reading List/Whole page.pdf").is_file())
        self.assertEqual(len(list(output.rglob("own.txt"))), 1); self.assertFalse((output / "Reading List/own.txt").exists())


if __name__ == "__main__":
    unittest.main(verbosity=2)
