"""Independent deterministic writer for the documented File Manager vault v1 format.

This module only writes fixtures. It does not import or call WindowsRecovery.recover.
"""
from __future__ import annotations

import base64
import hashlib
import hmac
import json
import struct
import unicodedata
import uuid
from pathlib import Path

from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

CHUNK = 1_048_576
LIMIT = 1 << 40
ITERATIONS = 600_000
MASTER = bytes(range(32))
SALT = bytes(range(16))
PASSWORD_NFC = unicodedata.normalize("NFC", "Cafe\u0301 Recovery 🔐")
TEST_DOMAIN = b"MediaPlayer/recovery-interop-fixture/v1/"


def fixed_nonce(label: str) -> bytes:
    """Deterministic test nonce, unique per artifact label."""
    return hashlib.sha256(TEST_DOMAIN + label.encode("utf-8")).digest()[:12]


def derive(master: bytes, salt: bytes, purpose: str) -> bytes:
    return HKDF(
        algorithm=hashes.SHA256(),
        length=32,
        salt=salt,
        info=f"FileManager/blob/{purpose}/v1".encode("utf-8"),
    ).derive(master)


def item(item_id: uuid.UUID, name: str, *, parent: uuid.UUID | None = None,
         folder: bool = False, size: int = 0, content_id: uuid.UUID | None = None,
         modified: float = 0.0, favorite: bool | None = None,
         thumbnail_time: float | None = None, trashed: float | None = None,
         tags: list[str] | None = None) -> dict:
    """Emit the synthesized LibraryItem Codable key names/types."""
    result = {
        "id": str(item_id).upper(),
        "name": name,
        "folder": folder,
        "size": size,
        # Foundation JSONEncoder's default Date strategy is seconds since 2001.
        "modified": modified,
    }
    if parent is not None:
        result["parent"] = str(parent).upper()
    if content_id is not None:
        result["contentID"] = str(content_id).upper()
    if favorite is not None:
        result["favorite"] = favorite
    if thumbnail_time is not None:
        result["thumbnailTime"] = thumbnail_time
    if trashed is not None:
        result["trashed"] = trashed
    if tags is not None:
        result["tags"] = tags
    return result


def _wire_json(value, *, escape_unicode=False) -> bytes:
    # ensure_ascii=True is used only for a malicious lone-surrogate test vector.
    text = json.dumps(value, ensure_ascii=escape_unicode, separators=(",", ":"), allow_nan=False)
    return text.encode("utf-8")


def write_backup(root: Path, items: list[dict], file_data: dict[str, bytes], *,
                 label: str, password: str = PASSWORD_NFC,
                 master: bytes = MASTER, salt: bytes = SALT,
                 escape_unicode: bool = False) -> Path:
    """Write catalog.dat, inventory.dat, and all referenced UUID .dat blobs."""
    root = Path(root)
    root.mkdir(parents=True, exist_ok=False)
    if len(master) != 32 or len(salt) != 16:
        raise ValueError("v1 fixtures require a 32-byte master and 16-byte salt")

    normalized_password = unicodedata.normalize("NFC", password).encode("utf-8")
    wrap_key = hashlib.pbkdf2_hmac("sha256", normalized_password, salt, ITERATIONS, 32)
    wrapped_nonce = fixed_nonce(label + ":wrapped-key")
    wrapped_key = wrapped_nonce + AESGCM(wrap_key).encrypt(
        wrapped_nonce, master, b"FileManager/master/v1"
    )
    catalog = {
        "version": 1,
        "iterations": ITERATIONS,
        "salt": base64.b64encode(salt).decode("ascii"),
        "wrappedKey": base64.b64encode(wrapped_key).decode("ascii"),
    }
    (root / "catalog.dat").write_bytes(_wire_json(catalog))

    inventory_plain = _wire_json(items, escape_unicode=escape_unicode)
    inventory_nonce = fixed_nonce(label + ":inventory")
    inventory = inventory_nonce + AESGCM(master).encrypt(
        inventory_nonce, inventory_plain, None
    )
    (root / "inventory.dat").write_bytes(inventory)

    for entry in items:
        if entry.get("folder") is True:
            continue
        if not file_data:
            continue
        storage_id = uuid.UUID(entry.get("contentID") or entry["id"])
        storage_key = str(storage_id)
        if storage_key not in file_data:
            continue
        plain = file_data[storage_key]
        if not isinstance(plain, bytes) or len(plain) > LIMIT:
            raise ValueError("blob plaintext must be bytes no larger than 2^40")
        if len(plain) != entry.get("size"):
            raise ValueError("blob size does not match inventory size")
        header = b"FMV1" + struct.pack("<IQ", CHUNK, len(plain)) + storage_id.bytes
        assert len(header) == 32
        header_mac = hmac.new(
            derive(master, storage_id.bytes, "header"), header, hashlib.sha256
        ).digest()
        payload_key = derive(master, storage_id.bytes, "payload")
        blob = bytearray(header + header_mac)
        chunks = (len(plain) + CHUNK - 1) // CHUNK
        for index in range(chunks):
            chunk = plain[index * CHUNK : (index + 1) * CHUNK]
            nonce = fixed_nonce(f"{label}:blob:{storage_id}:{index}")
            aad = header + struct.pack("<Q", index)
            blob.extend(nonce)
            blob.extend(AESGCM(payload_key).encrypt(nonce, chunk, aad))
        (root / f"{storage_id}.dat").write_bytes(blob)
    return root


def create_interop_fixture(destination: Path) -> dict:
    """Create a small deterministic Index fixture and expected plaintext/checksums."""
    destination = Path(destination)
    destination.mkdir(parents=True, exist_ok=True)
    root_id = uuid.UUID("10000000-0000-4000-8000-000000000001")
    text_id = uuid.UUID("20000000-0000-4000-8000-000000000001")
    text_content_id = uuid.UUID("30000000-0000-4000-8000-000000000001")
    empty_id = uuid.UUID("20000000-0000-4000-8000-000000000002")
    empty_folder_id = uuid.UUID("10000000-0000-4000-8000-000000000002")
    text = b"Independent v1 fixture for Swift interop.\n"
    items = [
        item(root_id, "Interop", folder=True),
        item(text_id, "hello-\u732b.txt", parent=root_id, size=len(text),
             content_id=text_content_id, modified=123456789.0),
        item(empty_id, "empty.bin", size=0, modified=123456790.0),
        item(empty_folder_id, "empty-folder", parent=root_id, folder=True,
             modified=123456791.0),
    ]
    files = {str(text_content_id): text, str(empty_id): b""}
    index_path = destination / "Index"
    if not index_path.exists():
        write_backup(index_path, items, files, label="interop-small-01")

    expected = destination / "expected"
    (expected / "Interop").mkdir(parents=True, exist_ok=True)
    (expected / "Interop" / "hello-\u732b.txt").write_bytes(text)
    (expected / "empty.bin").write_bytes(b"")
    expected_files = {
        "Interop/hello-\u732b.txt": text,
        "empty.bin": b"",
    }
    checksums = "".join(
        f"{hashlib.sha256(data).hexdigest()}  {name}\n"
        for name, data in expected_files.items()
    )
    (destination / "checksums.sha256").write_text(checksums, encoding="utf-8")
    info = {
        "format": "Private library format v1",
        "syntheticTestFixture": True,
        "passwordNFC": PASSWORD_NFC,
        "passwordEquivalentNFD": unicodedata.normalize("NFD", PASSWORD_NFC),
        "saltHex": SALT.hex(),
        "pbkdf2Iterations": ITERATIONS,
        "masterKeyHex": MASTER.hex(),
        "files": [
            {
                "path": name,
                "size": len(data),
                "sha256": hashlib.sha256(data).hexdigest(),
            }
            for name, data in expected_files.items()
        ],
        "contentIDItemID": str(text_id),
        "contentIDStorageID": str(text_content_id),
    }
    (destination / "fixture-info.json").write_text(
        json.dumps(info, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
    )
    (destination / "README.md").write_text(
        "# Independent recovery interoperability fixture\n\n"
        "Synthetic test-only v1 backup. Ciphertext was produced by "
        "recovery_v1_fixture.py with Python cryptography, directly from "
        "docs/VAULT-FORMAT.md; the Windows recovery reader was not used to "
        "create it. The NFC passphrase and its NFD-equivalent, deterministic "
        "test key material, UUIDs, expected plaintext, and SHA-256 values are "
        "in fixture-info.json and checksums.sha256.\n",
        encoding="utf-8",
    )
    return info


if __name__ == "__main__":
    import sys
    info = create_interop_fixture(Path(sys.argv[1]))
    print(json.dumps(info, ensure_ascii=True, sort_keys=True))
