"""Independent deterministic writer for vault format v2 (docs/VAULT-FORMAT.md).

It writes catalogs, inventory snapshots, journals, blobs and the second library from
the documented format only. It never imports WindowsRecovery.recover.
"""
from __future__ import annotations

import base64
import hashlib
import hmac
import json
import struct
import uuid
from pathlib import Path

from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

CHUNK = 1_048_576
ALPHABET = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"
DOMAIN = b"MediaPlayer/recovery-interop-fixture/v2/"
PASSCODE = "2468"
SECOND_PASSCODE = "8024"
ITERATIONS = 600_000
MASTER = bytes(range(32))
SPARE_MASTER = bytes(range(32, 64))
VAULT_ID = uuid.UUID("a0000000-0000-4000-8000-000000000001")
SPARE_VAULT_ID = uuid.UUID("a0000000-0000-4000-8000-000000000002")
SPARE_FOLDER = uuid.UUID("b0000000-0000-4000-8000-000000000001")
SNAPSHOT_ID = uuid.UUID("c0000000-0000-4000-8000-000000000001")
SPARE_SNAPSHOT_ID = uuid.UUID("c0000000-0000-4000-8000-000000000002")


def nonce(label: str) -> bytes:
    return hashlib.sha256(DOMAIN + label.encode("utf-8")).digest()[:12]


def hkdf(material: bytes, salt: bytes, info: bytes) -> bytes:
    return HKDF(algorithm=hashes.SHA256(), length=32, salt=salt, info=info).derive(material)


def seal(key: bytes, plain: bytes, aad: bytes, label: str) -> bytes:
    n = nonce(label)
    return n + AESGCM(key).encrypt(n, plain, aad)


def passcode_key(digits: str, salt: bytes, iterations: int, vault: uuid.UUID) -> bytes:
    """HKDF-SHA256(PBKDF2-HMAC-SHA256(digits, salt, iterations), salt: vault ID, info "FileManager/passcode/v2")."""
    stretched = hashlib.pbkdf2_hmac("sha256", digits.encode("ascii"), salt, iterations, 32)
    return hkdf(stretched, vault.bytes, b"FileManager/passcode/v2")


def item(item_id, name, *, parent=None, folder=False, size=0, content=None,
         poster=None, trashed=None, modified=0.0, dates=None):
    return dict(id=uuid.UUID(str(item_id)), parent=parent, name=name, folder=folder, size=size, content=content,
                poster=poster, trashed=trashed, modified=modified, dates=dates)


def encode_item(entry) -> bytes:
    flags = (0x01 if entry["folder"] else 0) | (0x04 if entry["parent"] else 0) \
        | (0x08 if entry["content"] else 0) | (0x10 if entry["poster"] is not None else 0) \
        | (0x20 if entry["trashed"] is not None else 0) | (0x80 if entry.get("dates") else 0)
    out = bytearray([flags]) + entry["id"].bytes
    if entry["parent"]:
        out += entry["parent"].bytes
    if entry["content"]:
        out += entry["content"].bytes
    out += struct.pack("<qd", entry["size"], entry["modified"])
    if entry["poster"] is not None:
        out += struct.pack("<d", entry["poster"])
    if entry["trashed"] is not None:
        out += struct.pack("<d", entry["trashed"])
    name = entry["name"].encode("utf-8")
    out += struct.pack("<H", len(name)) + name
    if entry.get("dates"):
        out += struct.pack("<dd", *entry["dates"])
    return bytes(out)


def snapshot_plain(entries) -> bytes:
    return b"FMI2" + struct.pack("<IQ", 1, len(entries)) + b"".join(encode_item(e) for e in entries)


def change_plain(upserts, removals) -> bytes:
    return struct.pack("<I", len(upserts)) + b"".join(encode_item(e) for e in upserts) \
        + struct.pack("<I", len(removals)) + b"".join(u.bytes for u in removals)


def chunked(master: bytes, file_id: uuid.UUID, plain: bytes, domain: bytes, label: str) -> bytes:
    header = b"FMV1" + struct.pack("<IQ", CHUNK, len(plain)) + file_id.bytes
    header_key = hkdf(master, file_id.bytes, b"FileManager/" + domain + b"/header/v1")
    payload_key = hkdf(master, file_id.bytes, b"FileManager/" + domain + b"/payload/v1")
    out = bytearray(header + hmac.new(header_key, header, hashlib.sha256).digest())
    for index in range((len(plain) + CHUNK - 1) // CHUNK):
        n = nonce(f"{label}:{index}")
        out += n + AESGCM(payload_key).encrypt(n, plain[index * CHUNK:(index + 1) * CHUNK], header + struct.pack("<Q", index))
    return bytes(out)


def journal(master: bytes, snapshot: uuid.UUID, changes, label: str) -> bytes:
    key = hkdf(master, snapshot.bytes, b"FileManager/journal/v2")
    out = bytearray(b"FMJ2" + struct.pack("<I", 1) + snapshot.bytes)
    for sequence, (upserts, removals) in enumerate(changes):
        aad = b"FileManager/journal/v2" + snapshot.bytes + struct.pack("<Q", sequence)
        record = seal(key, change_plain(upserts, removals), aad, f"{label}:journal:{sequence}")
        out += struct.pack("<I", len(record)) + record
    return bytes(out)


def catalog(vault: uuid.UUID, master: bytes, *, passcode: str | None, iterations: int, spare: tuple | None, label: str) -> bytes:
    value = {"format": "File Manager private library", "version": 2, "vaultID": str(vault).upper(), "created": 0.0}
    if passcode is not None:
        salt = nonce(label + ":psalt") + bytes(4)
        wrapped = seal(passcode_key(passcode, salt, iterations, vault), master, b"FileManager/master/passcode/v2" + vault.bytes, label + ":pwrap")
        value["passcode"] = {"salt": base64.b64encode(salt).decode(), "iterations": iterations, "wrappedKey": base64.b64encode(wrapped).decode()}
    if spare is not None:
        spare_master, folder, spare_vault = spare
        value["spare"] = base64.b64encode(seal(master, spare_master + folder.bytes + spare_vault.bytes,
                                               b"FileManager/spare/v2" + vault.bytes, label + ":spare")).decode()
    return json.dumps(value, sort_keys=True).encode("utf-8")


def write_library(root: Path, master: bytes, snapshot_id: uuid.UUID, snapshot_entries, changes, files, *, label: str,
                  catalog_bytes: bytes | None):
    root.mkdir(parents=True, exist_ok=False)
    if catalog_bytes is not None:
        # Written twice, like the app: the hidden copy is read when the main file is damaged.
        (root / "catalog.dat").write_bytes(catalog_bytes)
        (root / ".catalog-copy.dat").write_bytes(catalog_bytes)
    (root / "inventory.dat").write_bytes(chunked(master, snapshot_id, snapshot_plain(snapshot_entries), b"inventory", label + ":snapshot"))
    (root / "journal.dat").write_bytes(journal(master, snapshot_id, changes, label))
    for storage, data in files.items():
        storage_id = uuid.UUID(storage)
        (root / f"{storage_id}.dat").write_bytes(chunked(master, storage_id, data, b"blob", f"{label}:blob:{storage}"))


def write_reading(library: Path, master: bytes, pages, *, discarded=(), listed=True):
    """The private browser's reading list, from docs/VAULT-FORMAT.md. `pages`: (entry, {file name: bytes}); no files: not saved yet."""
    for entry, files in pages:
        page = entry["id"].lower()
        for name, data in ({"entry": json.dumps(entry).encode()} | files if files else {}).items():
            path = library / "reading" / page / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(seal(master, data, f"FileManager/reading/v1/{page}/{name}".encode(), f"reading:{page}:{name}"))
    if listed:
        value = {"entries": [entry for entry, _ in pages], "discarded": [str(d).upper() for d in discarded]}
        (library / "reading.dat").write_bytes(seal(master, json.dumps(value).encode(), b"FileManager/reading/v1", "reading:list"))


def write_backup(root: Path, snapshot_entries, changes, files, *, spare_entries=None, spare_changes=(), spare_files=None,
                 passcode: str = PASSCODE, second_passcode: str | None = SECOND_PASSCODE, iterations: int = ITERATIONS,
                 master: bytes = MASTER, label: str = "v2") -> Path:
    """Main library at `root`; the second library in its UUID-named subfolder."""
    spare = (SPARE_MASTER, SPARE_FOLDER, SPARE_VAULT_ID)
    write_library(root, master, SNAPSHOT_ID, snapshot_entries, changes, files, label=label,
                  catalog_bytes=catalog(VAULT_ID, master, passcode=passcode, iterations=iterations, spare=spare, label=label))
    write_library(root / str(SPARE_FOLDER), SPARE_MASTER, SPARE_SNAPSHOT_ID, spare_entries or [], list(spare_changes), spare_files or {},
                  label=label + ":spare", catalog_bytes=catalog(SPARE_VAULT_ID, SPARE_MASTER, passcode=second_passcode, iterations=iterations,
                                                                 spare=None, label=label + ":spare"))
    return root


def create_interop_fixture(destination: Path) -> dict:
    """Small v2 Index read by the Swift core tests (RecoveryInteropTests)."""
    destination = Path(destination)
    folder = uuid.UUID("10000000-0000-4000-8000-000000000001")
    text_id = uuid.UUID("20000000-0000-4000-8000-000000000001")
    text_content = uuid.UUID("30000000-0000-4000-8000-000000000001")
    empty_id = uuid.UUID("20000000-0000-4000-8000-000000000002")
    renamed = uuid.UUID("20000000-0000-4000-8000-000000000003")
    second_id = uuid.UUID("40000000-0000-4000-8000-000000000001")
    text = b"Independent v2 fixture for Swift interop.\n"
    later = b"added through the journal\n"
    second = b"second library\n"
    entries = [
        item(folder, "Interop", folder=True),
        item(text_id, "hello-猫.txt", parent=folder, size=len(text), content=text_content, modified=123456789.0),
        item(empty_id, "empty.bin", modified=123456790.0, poster=1.5),
    ]
    changes = [
        ([item(renamed, "later.txt", parent=folder, size=len(later), modified=123456791.0)], []),
        ([item(renamed, "Later.txt", parent=folder, size=len(later), modified=123456792.0)], []),
    ]
    files = {str(text_content): text, str(empty_id): b"", str(renamed): later}
    index = destination / "Index"
    if not index.exists():
        write_backup(index, entries, changes, files,
                     spare_entries=[item(second_id, "groceries.txt", size=len(second))], spare_files={str(second_id): second}, label="interop-v2")
    expected = {"Interop/hello-猫.txt": text, "Interop/Later.txt": later, "empty.bin": b"", "Second Library/groceries.txt": second}
    info = {"format": "Private library format v2", "syntheticTestFixture": True, "passcode": PASSCODE, "secondPasscode": SECOND_PASSCODE,
            "files": [{"path": k, "size": len(v), "sha256": hashlib.sha256(v).hexdigest()} for k, v in expected.items()]}
    (destination / "fixture-info.json").write_text(json.dumps(info, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    return info


if __name__ == "__main__":
    import sys
    print(json.dumps(create_interop_fixture(Path(sys.argv[1])), ensure_ascii=True, sort_keys=True))
