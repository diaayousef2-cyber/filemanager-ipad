"""Ordinary known-passcode extraction using only generated, disposable libraries."""
import errno
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch
import uuid

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[1] / "WindowsRecovery"))
import recovery_v2_fixture as fx
import recover


class RecoveryCollisionTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.folder = Path(temp.name)
        self.backup, self.out = self.folder / "Private", self.folder / "Restored"
        self.id = uuid.UUID("11111111-2222-4333-8444-555555555555")
        self.content = b"a" * recover.CHUNK + b"sample"
        fx.write_backup(self.backup, [fx.item(self.id, "sample.bin", size=len(self.content))],
                        [], {str(self.id): self.content})
        self.live = self.backup / (str(self.id) + ".dat")
        self.aside = self.live.with_suffix(".deleted")

    def restore(self):
        recover.recover(self.backup, self.out, fx.PASSCODE)
        return json.loads((self.out / "recovery-map.json").read_text(encoding="utf-8"))

    def test_authenticated_alternate_saves_a_bad_late_record_without_a_duplicate(self):
        sound = self.live.read_bytes()
        self.aside.write_bytes(sound)
        broken = sound[:-1] + bytes([sound[-1] ^ 1])
        self.live.write_bytes(broken)
        report = self.restore()
        self.assertEqual((self.out / "sample.bin").read_bytes(), self.content)
        self.assertFalse(report["problems"])
        self.assertEqual(len([entry for entry in report["files"] if entry["id"] == str(self.id)]), 1)
        self.assertEqual(self.live.read_bytes(), broken)
        self.assertEqual(self.aside.read_bytes(), sound)

    def test_genuinely_different_authenticated_versions_are_both_kept(self):
        other = b"b" + self.content[1:]
        self.aside.write_bytes(fx.chunked(fx.MASTER, self.id, other, b"blob", "alternate"))
        report = self.restore()
        self.assertEqual((self.out / "sample.bin").read_bytes(), self.content)
        alt = next(entry for entry in report["files"] if "alternateCopyOf" in entry)
        self.assertEqual(alt["alternateCopyOf"], "sample.bin")
        self.assertEqual((self.out / alt["recoveredPath"]).read_bytes(), other)
        self.assertTrue(any("Both were kept" in note for note in report["warnings"]))

    def test_complementary_damaged_copies_are_not_falsely_merged_into_an_intact_file(self):
        left, right = bytearray(self.live.read_bytes()), bytearray(self.live.read_bytes())
        left[64 + 40] ^= 1
        right[-1] ^= 1
        self.live.write_bytes(left)
        self.aside.write_bytes(right)
        report = self.restore()
        entries = [entry for entry in report["files"] if entry["id"] == str(self.id)]
        self.assertEqual(len(entries), 2)
        self.assertEqual([entry["damagedChunks"] for entry in entries], [1, 1])
        self.assertTrue(all(not (self.out / entry["recoveredPath"]).read_bytes() == self.content for entry in entries))
        self.assertEqual(len(report["problems"]), 2)

    def test_destination_full_does_not_publish_a_partial_restore(self):
        original = self.live.read_bytes()
        with patch.object(recover.os, "fsync", side_effect=OSError(errno.ENOSPC, "synthetic full destination")):
            with self.assertRaisesRegex(OSError, "synthetic full destination"):
                self.restore()
        self.assertFalse(self.out.exists())
        self.assertEqual(list(self.folder.glob(".FileManager-recovery-*")), [])
        self.assertEqual(self.live.read_bytes(), original)

    def test_replay_does_not_copy_the_remaining_journal_at_each_record(self):
        class NoTailCopy(bytes):
            def __getitem__(self, part):
                if isinstance(part, slice) and part.stop is None:
                    raise AssertionError("replay copied the remaining journal")
                return super().__getitem__(part)
        records = [([], [])] * 500
        payload = fx.journal(fx.MASTER, fx.SNAPSHOT_ID, records, "many-entries")
        for tail, damaged in [(b"", False), (bytes(8192), False), (bytes(8191) + b"x", True)]:
            events = list(recover._replay(NoTailCopy(payload + tail), fx.SNAPSHOT_ID, fx.MASTER))
            self.assertEqual(len(events), len(records) + 1)
            self.assertEqual(events[-1], (None, damaged))


if __name__ == "__main__":
    unittest.main()
