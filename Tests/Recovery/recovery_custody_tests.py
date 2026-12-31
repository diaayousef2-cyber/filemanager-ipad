"""Known-passcode recovery of two real generations with different logical lengths."""
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch
import uuid

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "WindowsRecovery"))
import recovery_v2_fixture as fx
import recover


class FinalRecoveryCustodyTests(unittest.TestCase):
    def generations(self, directory, swapped):
        root, blob = directory / "Private", uuid.UUID("11111111-2222-4333-8444-555555555555")
        recorded, other = b"indexed generation", b"a much longer, individually authentic previous version"
        fx.write_backup(root, [fx.item(blob, "note.bin", size=len(recorded))], [], {str(blob): recorded})
        live = root / (str(blob) + ".dat")
        aside = live.with_suffix(".deleted")
        sealed_recorded, sealed_other = live.read_bytes(), fx.chunked(fx.MASTER, blob, other, b"blob", "different-size")
        before = (sealed_other, sealed_recorded) if swapped else (sealed_recorded, sealed_other)
        live.write_bytes(before[0])
        aside.write_bytes(before[1])
        return root, live, aside, before, recorded, other

    def different_lengths(self, swapped):
        with tempfile.TemporaryDirectory() as folder:
            directory = Path(folder)
            root, live, aside, before, indexed, other = self.generations(directory, swapped)
            out, observations = directory / "Restored", []
            recover.recover(root, out, fx.PASSCODE, lambda _, done, total: observations.append((done, total)))
            rows = json.loads((out / "recovery-map.json").read_text(encoding="utf-8"))
            self.assertFalse(rows["problems"])
            self.assertEqual((out / "note.bin").read_bytes(), indexed)
            alternates = [entry for entry in rows["files"] if "alternateCopyOf" in entry]
            self.assertEqual(len(alternates), 1)
            self.assertEqual((out / alternates[0]["recoveredPath"]).read_bytes(), other)
            self.assertEqual(alternates[0]["alternateCopyOf"], "note.bin")
            self.assertEqual(observations[-1], (len(indexed) + len(other),) * 2)
            self.assertEqual((live.read_bytes(), aside.read_bytes()), before)

    def test_longer_aside_is_reported_and_extracted_at_its_own_length(self):
        self.different_lengths(False)

    def test_indexed_aside_and_longer_live_are_both_extracted(self):
        self.different_lengths(True)

    def test_persistent_source_permission_failure_is_not_silently_treated_as_damaged(self):
        with tempfile.TemporaryDirectory() as folder:
            directory = Path(folder)
            root, live, aside, before, indexed, _ = self.generations(directory, False)
            out, real_open = directory / "Restored", Path.open
            def open_except_aside(path, *args, **kwargs):
                if path.name == aside.name and args and args[0] == "rb":
                    raise PermissionError("synthetic read denied")
                return real_open(path, *args, **kwargs)
            with patch.object(Path, "open", open_except_aside):
                recover.recover(root, out, fx.PASSCODE)
            report = json.loads((out / "recovery-map.json").read_text(encoding="utf-8"))
            self.assertEqual((out / "note.bin").read_bytes(), indexed)
            self.assertTrue(report["problems"], "An inaccessible alternate must not disappear from the report")
            self.assertEqual((live.read_bytes(), aside.read_bytes()), before)

    def test_complete_and_partly_readable_distinct_generation_preserve_both(self):
        with tempfile.TemporaryDirectory() as folder:
            directory = Path(folder)
            blob = uuid.UUID("11111111-2222-4333-8444-555555555555")
            indexed = b"a" * recover.CHUNK + b"tail"
            other = b"b" + indexed[1:]
            root = directory / "Base"
            fx.write_backup(root, [fx.item(blob, "note.bin", size=len(indexed))], [], {str(blob): indexed})
            live = root / (str(blob) + ".dat")
            aside = live.with_suffix(".deleted")
            encoded = bytearray(fx.chunked(fx.MASTER, blob, other, b"blob", "damaged-last"))
            encoded[-1] ^= 1
            aside.write_bytes(encoded)
            out = directory / "Out"
            recover.recover(root, out, fx.PASSCODE)
            report = json.loads((out / "recovery-map.json").read_text(encoding="utf-8"))
            alt = next(entry for entry in report["files"] if "alternateCopyOf" in entry)
            self.assertEqual((out / "note.bin").read_bytes(), indexed)
            self.assertEqual((out / alt["recoveredPath"]).read_bytes(), other[:recover.CHUNK] + bytes(4))
            self.assertEqual(alt["damagedChunks"], 1)
            self.assertEqual(aside.read_bytes(), encoded)


if __name__ == "__main__":
    unittest.main()
