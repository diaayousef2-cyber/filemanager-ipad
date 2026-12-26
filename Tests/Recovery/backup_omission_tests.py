"""Authorized Windows recovery of synthetic backups that the owner chose to make incomplete.
Run directly: python Tests/Recovery/backup_omission_tests.py
"""
import json
from pathlib import Path
import sys
import tempfile
import unittest

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[1] / "WindowsRecovery"))
import recovery_v2_fixture as fx
import recover


class BackupOmissionTests(unittest.TestCase):
    def test_ordinary_and_partial_backups_preserve_both_libraries(self):
        with tempfile.TemporaryDirectory() as temp:
            base = Path(temp)
            fx.create_interop_fixture(base)
            index = base / "Index"
            def verify(destination):
                recover.recover(index, base / destination, fx.PASSCODE)
                self.assertEqual((base / destination / "Second Library" / "groceries.txt").read_bytes(), b"second library\n")
                self.assertTrue((base / destination / "Interop" / "Later.txt").is_file())
                return json.loads((base / destination / "recovery-map.json").read_text(encoding="utf-8"))
            ordinary = verify("ordinary")
            self.assertFalse(ordinary["incomplete"])
            for directory, key, names in [(index, fx.MASTER, b"resume.dat\nreading.dat"),
                                          (index / str(fx.SPARE_FOLDER), fx.SPARE_MASTER, b"groups.dat")]:
                (directory / "backup-omissions.dat").write_bytes(
                    fx.seal(key, names, b"FileManager/backup-omissions/v1", str(directory.name)))
            partial = verify("partial")
            self.assertTrue(partial["incomplete"])
            self.assertEqual(len(partial["warnings"]), 2)
            self.assertIn("playback positions, reading list", partial["warnings"][0])
            self.assertIn("Second library", partial["warnings"][1])
            self.assertEqual(partial["problems"], [])
            # Invalid content is a problem with the receipt, not the intact media. No arbitrary
            # decoded name appears in the recovery report or is ever used as a path.
            (index / "backup-omissions.dat").write_bytes(
                fx.seal(fx.MASTER, b"../../arbitrary", b"FileManager/backup-omissions/v1", "bad-name"))
            damaged = verify("damaged")
            self.assertIn("damaged", damaged["warnings"][0])
            self.assertNotIn("arbitrary", str(damaged["warnings"]))

    def test_the_backup_or_the_folder_around_it_may_be_chosen(self):
        with tempfile.TemporaryDirectory() as temp:
            base = Path(temp)
            fx.create_interop_fixture(base)
            drive, name = base / "Drive", "Private Library Backup 2026-12-24 10.00"
            (drive / name).mkdir(parents=True)
            (drive / "Private Library Backup 2026-12-25 09.00").mkdir()  # Never finished: nothing in it.
            (base / "Index").rename(drive / name / "Index")
            for number, chosen in enumerate([drive / name / "Index", drive / name, drive]):
                self.assertEqual(recover.catalog_version(chosen), 2)
                recover.recover(chosen, base / str(number), fx.PASSCODE)
                self.assertTrue((base / str(number) / "Interop" / "Later.txt").is_file())
            with self.assertRaises(recover.RecoveryError):
                recover.recover(base / "0", base / "none", fx.PASSCODE)


if __name__ == "__main__":
    unittest.main()
