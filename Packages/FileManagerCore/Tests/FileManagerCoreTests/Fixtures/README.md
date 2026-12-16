Synthetic, public test material. RecoveryInterop is a vault format v2 Index written
independently from docs/VAULT-FORMAT.md by Tests/Recovery/recovery_v2_fixture.py, not by
CryptoReader or VaultStore. Its recovery key is `0024-H36H-2NCS-VRH6-DAQF-6DVV-QZ3R`.
It has a snapshot, a journal whose second record renames the item the first one added,
a poster time, an empty blob, a UTF-8 name, distinct item and content
IDs, and a second library with one file. Its passcode slot is bound to a device secret
that exists nowhere. It contains no user data or production key.

Regenerate: `.tools/winrecovery-venv/Scripts/python.exe Tests/Recovery/recovery_v2_fixture.py <dir>`
and copy `<dir>/Index` here (the output is deterministic).
