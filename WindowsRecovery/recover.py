"""Offline, read-only recovery for File Manager's private library.

Format v2 opens with the library's 4-16 digit passcode. Keep your passcode safe.
Format v1 (older backups) opens with its
passphrase. No device key, Apple service,
network request or original installation is needed. Secrets are prompted, never accepted
as command-line arguments or saved.
"""
from __future__ import annotations

import argparse
import base64
import getpass
import hashlib
import hmac
import json
import os
from pathlib import Path
import shutil
import stat
import struct
import tempfile
import unicodedata
import uuid

from cryptography.exceptions import InvalidTag
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

CHUNK = 1_048_576
LIMIT = 1 << 40
META_LIMIT = 32 * CHUNK
# Items in the app's Recently Deleted are recovered here, beside the library tree.
TRASH_FOLDER = "Recently Deleted"
# The second library (opened on the iPad by the second passcode) is recovered here.
SECOND_FOLDER = "Second Library"
# File data without a record (an interrupted import, a damaged list) is recovered here.
UNNAMED_FOLDER = "Recovered Without Names"
MAX_ITEMS = 2_000_000
MAX_DEPTH = 128
SNAPSHOT_LIMIT = 768 * CHUNK
JOURNAL_LIMIT = 1 << 30
RECORD_LIMIT = 64 * CHUNK


class RecoveryError(Exception):
    pass


class UnsupportedInventoryError(RecoveryError):
    pass


def native_path(value):
    path = os.path.abspath(os.fspath(value))
    if os.name == "nt" and not path.startswith("\\\\?\\"):
        path = "\\\\?\\UNC\\" + path[2:] if path.startswith("\\\\") else "\\\\?\\" + path
    return Path(path)


def regular(path: Path, directory=False):
    """Reject links, junctions, devices and reparse points before opening."""
    info = path.lstat()
    if stat.S_ISLNK(info.st_mode) or getattr(info, "st_file_attributes", 0) & 0x400:
        raise RecoveryError("Links and reparse points are not accepted: " + path.name)
    if not (stat.S_ISDIR(info.st_mode) if directory else stat.S_ISREG(info.st_mode)):
        raise RecoveryError("Unexpected file type: " + path.name)
    return info


def read_bounded(path: Path, limit: int):
    if regular(path).st_size > limit:
        raise RecoveryError("Metadata exceeds the size limit.")
    with path.open("rb") as handle:
        data = handle.read(limit + 1)
    if len(data) > limit:
        raise RecoveryError("Metadata exceeds the size limit.")
    return data


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise RecoveryError("Duplicate metadata field.")
        result[key] = value
    return result


def decode_json(data):
    try:
        return json.loads(data, object_pairs_hook=unique_object,
                          parse_constant=lambda _: (_ for _ in ()).throw(RecoveryError("Invalid number.")))
    except (ValueError, UnicodeError, RecursionError) as error:
        raise RecoveryError("Invalid vault metadata.") from error


def unseal(key, sealed, aad=None):
    if len(sealed) < 28:
        raise RecoveryError("Truncated encrypted data.")
    return AESGCM(key).decrypt(sealed[:12], sealed[12:], aad)


def valid_name(name):
    if not isinstance(name, str) or not name or len(name.encode("utf-8")) > 255:
        raise RecoveryError("Invalid filename.")
    if name in (".", "..") or name[-1] in ". " or any(ord(c) < 32 or ord(c) == 127 or c in "/\\:" for c in name):
        raise RecoveryError("Unsafe filename in inventory.")


def windows_name(name):
    # Escape percent as well, so names are reversible; preserve Unicode.
    out = "".join("%%%02X" % ord(c) if c in '<>"|?*%' else c for c in name)
    # NTFS limits components to 255 UTF-16 units. Keep room for a collision suffix.
    while len(out.encode("utf-16-le")) > 400:
        out = out[:-1]
    # Truncation must not introduce Win32's trailing-dot/space normalization.
    if out and out[-1] in ". ":
        out = out[:-1] + ("%2E" if out[-1] == "." else "%20")
    stem = out.split(".")[0].rstrip(" ").upper()
    if stem in {"CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$", "CLOCK$", *("COM" + str(i) for i in range(1, 10)), *("LPT" + str(i) for i in range(1, 10)), "COM¹", "COM²", "COM³", "LPT¹", "LPT²", "LPT³"}:
        out = "%" + out
    return out or "recovered"


# ---------------------------------------------------------------------------
# Passcode (format v2)

PASSCODE_LENGTHS = range(4, 17)
TOTAL_PASSCODES = 10_000 + 100_000 + 1_000_000


def normalize_passcode(text):
    if not isinstance(text, str) or not text.isascii() or not text.isdigit() or len(text) not in PASSCODE_LENGTHS:
        raise RecoveryError("The passcode has 4 to 16 digits.")
    return text


def candidate(index):
    """The index-th passcode tried by the finder: every 4-digit one, then 5, then 6."""
    if index < 10_000:
        return str(index).zfill(4)
    index -= 10_000
    if index < 100_000:
        return str(index).zfill(5)
    return str(index - 100_000).zfill(6)


# ---------------------------------------------------------------------------
# Catalogs

CATALOG_NAMES = ("catalog.dat", ".catalog-copy.dat")


def _catalog_json(directory):
    """The first catalog copy that reads as JSON; the app writes two."""
    failure = None
    for name in CATALOG_NAMES:
        path = Path(directory) / name
        if not path.exists():
            continue
        try:
            raw = decode_json(read_bounded(path, 16_384))
            if isinstance(raw, dict):
                return raw
        except (RecoveryError, OSError) as error:
            failure = error
    raise failure or RecoveryError("No library catalog was found in this folder.")


def catalog_version(source):
    version = _catalog_json(source).get("version")
    if type(version) is not int or version not in (1, 2):
        raise RecoveryError("Unsupported vault format.")
    return version


def _b64(value, length=None):
    try:
        data = base64.b64decode(value, validate=True)
    except (TypeError, ValueError) as error:
        raise RecoveryError("Invalid key metadata.") from error
    if length is not None and len(data) != length:
        raise RecoveryError("Invalid key metadata.")
    return data


def _uuid(value):
    try:
        return uuid.UUID(value)
    except (TypeError, ValueError, AttributeError) as error:
        raise RecoveryError("Invalid key metadata.") from error


def read_catalog_v2(directory):
    failure = None
    for name in CATALOG_NAMES:
        path = Path(directory) / name
        if not path.exists():
            continue
        try:
            raw = decode_json(read_bounded(path, 16_384))
            if not isinstance(raw, dict) or raw.get("format") != "File Manager private library" or raw.get("version") != 2:
                raise RecoveryError("Unsupported vault format.")
            catalog = dict(vault=_uuid(raw.get("vaultID")), passcode=None, spare=None)
            slot = raw.get("passcode")
            if slot is not None:
                iterations = slot.get("iterations") if isinstance(slot, dict) else None
                if type(iterations) is not int or not 100_000 <= iterations <= 10_000_000:
                    raise RecoveryError("Invalid key metadata.")
                catalog["passcode"] = (_b64(slot.get("salt"), 16), iterations, _b64(slot.get("wrappedKey"), 60))
            if raw.get("spare") is not None:
                catalog["spare"] = _b64(raw["spare"], 92)
            return catalog
        except (RecoveryError, OSError) as error:
            failure = error
    raise failure or RecoveryError("No library catalog was found in this folder.")


def _hkdf(material, salt, info):
    return HKDF(algorithm=hashes.SHA256(), length=32, salt=salt, info=info).derive(material)


def _passcode_key(digits, salt, iterations, vault_bytes):
    stretched = hashlib.pbkdf2_hmac("sha256", digits.encode("ascii"), salt, iterations, 32)
    return _hkdf(stretched, vault_bytes, b"FileManager/passcode/v2")


def _try_passcode(slot, vault_bytes, digits):
    salt, iterations, wrapped = slot
    try:
        master = AESGCM(_passcode_key(digits, salt, iterations, vault_bytes)).decrypt(
            wrapped[:12], wrapped[12:], b"FileManager/master/passcode/v2" + vault_bytes)
    except InvalidTag:
        return None
    return master if len(master) == 32 else None


def open_passcode_v2(directory, digits):
    catalog = read_catalog_v2(directory)
    if catalog["passcode"] is None:
        raise RecoveryError("This library has no passcode.")
    master = _try_passcode(catalog["passcode"], catalog["vault"].bytes, normalize_passcode(digits))
    if master is None:
        raise RecoveryError("Incorrect passcode.")
    return master, catalog


def open_spare(catalog, master):
    if catalog["spare"] is None:
        return None
    plain = unseal(master, catalog["spare"], b"FileManager/spare/v2" + catalog["vault"].bytes)
    if len(plain) != 64:
        raise RecoveryError("Invalid second library reference.")
    return plain[:32], uuid.UUID(bytes=plain[32:48]), uuid.UUID(bytes=plain[48:64])


def _check_range(salt, iterations, wrapped, vault_bytes, start, count):
    """Worker: tries passcodes start..start+count; returns (passcode or None, count)."""
    slot = (salt, iterations, wrapped)
    for index in range(start, start + count):
        digits = candidate(index)
        if _try_passcode(slot, vault_bytes, digits) is not None:
            return digits, count
    return None, count


def find_passcode(source, progress=lambda _done, _total: None, cancelled=lambda: False, workers=None, limit=TOTAL_PASSCODES):
    """Tries every passcode, 4 digits first, on all processor cores. Returns the passcode,
    or None when none of the first `limit` candidates opens the library."""
    from concurrent.futures import FIRST_COMPLETED, ProcessPoolExecutor, wait
    directory = native_path(source)
    regular(directory, directory=True)
    catalog = read_catalog_v2(directory)
    if catalog["passcode"] is None:
        raise RecoveryError("This library has no passcode.")
    salt, iterations, wrapped = catalog["passcode"]
    workers = max(1, workers or os.cpu_count() or 1)
    chunk, done, next_index = 24, 0, 0
    with ProcessPoolExecutor(max_workers=workers) as pool:
        pending = set()
        try:
            while next_index < limit or pending:
                while next_index < limit and len(pending) < workers * 2:
                    count = min(chunk, limit - next_index)
                    pending.add(pool.submit(_check_range, salt, iterations, wrapped, catalog["vault"].bytes, next_index, count))
                    next_index += count
                finished, pending = wait(pending, return_when=FIRST_COMPLETED)
                for future in finished:
                    found, count = future.result()
                    done += count
                    if found is not None:
                        return found
                progress(done, limit)
                if cancelled():
                    raise RecoveryError("Search cancelled.")
            return None
        finally:
            for future in pending:
                future.cancel()


# ---------------------------------------------------------------------------
# Inventory v2: binary records, snapshot and journal

class _Reader:
    def __init__(self, data):
        self.data, self.offset = data, 0

    def take(self, count):
        if count < 0 or self.offset + count > len(self.data):
            raise RecoveryError("Invalid inventory record.")
        value = self.data[self.offset:self.offset + count]
        self.offset += count
        return value

    def unpack(self, fmt):
        return struct.unpack(fmt, self.take(struct.calcsize(fmt)))[0]

    @property
    def remaining(self):
        return len(self.data) - self.offset


def _finite(value):
    return value == value and value not in (float("inf"), float("-inf"))


def _decode_item(reader):
    flags = reader.unpack("<B")
    if flags & ~(0x01 | 0x02 | 0x04 | 0x08 | 0x10 | 0x20 | 0x40 | 0x80):
        raise UnsupportedInventoryError("This version cannot open the library's inventory format.")
    item_id = uuid.UUID(bytes=reader.take(16))
    parent = uuid.UUID(bytes=reader.take(16)) if flags & 0x04 else None
    content = uuid.UUID(bytes=reader.take(16)) if flags & 0x08 else None
    size = reader.unpack("<q")
    modified = reader.unpack("<d")
    poster = reader.unpack("<d") if flags & 0x10 else None
    trashed = reader.unpack("<d") if flags & 0x20 else None
    if not 0 <= size <= LIMIT or not _finite(modified) or (poster is not None and not (_finite(poster) and poster >= 0)) or (trashed is not None and not _finite(trashed)):
        raise RecoveryError("Invalid inventory record.")
    length = reader.unpack("<H")
    if not 1 <= length <= 255:
        raise RecoveryError("Invalid inventory record.")
    try:
        name = bytes(reader.take(length)).decode("utf-8")
    except UnicodeDecodeError as error:
        raise RecoveryError("Invalid inventory record.") from error
    if flags & 0x40:
        # The video's chosen thumbnail (37 or 69 bytes), not needed for recovery. Any other length
        # is the retired color tag list once stored here, refused as before.
        length = reader.unpack("<B")
        if length not in (37, 69):
            raise UnsupportedInventoryError("This version cannot open the library's inventory format.")
        reader.take(length)
    if flags & 0x80:
        # Added and created dates (format v2, A02): read and checked, not needed for recovery.
        added = reader.unpack("<d")
        created = reader.unpack("<d")
        if not (_finite(added) and _finite(created)):
            raise RecoveryError("Invalid inventory record.")
    if flags & 0x02:
        # Authenticated metadata attached to the file; Windows recovery
        # extracts original media even when these optional UI choices are present.
        if reader.remaining < 5 or bytes(reader.take(3)) != b"AN1":
            raise UnsupportedInventoryError("This version cannot open the library's inventory format.")
        length = reader.unpack("<H")
        if not 1 <= length <= 16384:
            raise RecoveryError("Invalid inventory annotation.")
        reader.take(length)
    folder = bool(flags & 0x01)
    if folder and content is not None:
        raise RecoveryError("Invalid inventory record.")
    return dict(id=str(item_id), parent=str(parent) if parent else None, blob=str(content or item_id), name=name,
                size=size, folder=folder, trashed=trashed is not None)


def decode_snapshot(data):
    reader = _Reader(data)
    if bytes(reader.take(4)) != b"FMI2" or reader.unpack("<I") != 1:
        raise RecoveryError("Invalid inventory snapshot.")
    count = reader.unpack("<Q")
    if count > MAX_ITEMS or count > reader.remaining // 35:
        raise RecoveryError("Invalid inventory snapshot.")
    items = [_decode_item(reader) for _ in range(count)]
    if reader.remaining:
        raise RecoveryError("Invalid inventory snapshot.")
    return items


def decode_change(data):
    reader = _Reader(data)
    count = reader.unpack("<I")
    if count > MAX_ITEMS or count > reader.remaining // 35:
        raise RecoveryError("Invalid journal record.")
    upserts = [_decode_item(reader) for _ in range(count)]
    removals = reader.unpack("<I")
    if removals > MAX_ITEMS or removals * 16 != reader.remaining:
        raise RecoveryError("Invalid journal record.")
    return upserts, [str(uuid.UUID(bytes=reader.take(16))) for _ in range(removals)]


def _blob_keys(master, blob_id, domain):
    def key(purpose):
        return HKDF(algorithm=hashes.SHA256(), length=32, salt=blob_id.bytes,
                    info=b"FileManager/" + domain + b"/" + purpose + b"/v1").derive(master)
    return key(b"header"), key(b"payload")


def read_chunked(path, master, domain, limit, expected_id=None):
    """Decrypts a whole chunked file (header, HMAC, AES-GCM records) into memory."""
    info = regular(path)
    with path.open("rb") as handle:
        header = handle.read(64)
        if len(header) != 64 or header[:4] != b"FMV1":
            raise RecoveryError("Invalid encrypted file header.")
        chunk, size = struct.unpack("<IQ", header[4:16])
        blob_id = uuid.UUID(bytes=header[16:32])
        chunks = (size + CHUNK - 1) // CHUNK
        if chunk != CHUNK or size > limit or info.st_size != 64 + size + chunks * 28 or (expected_id and blob_id != expected_id):
            raise RecoveryError("Invalid encrypted file header.")
        header_key, payload_key = _blob_keys(master, blob_id, domain)
        if not hmac.compare_digest(hmac.digest(header_key, header[:32], "sha256"), header[32:]):
            raise RecoveryError("Encrypted file header authentication failed.")
        cipher, parts = AESGCM(payload_key), []
        for index in range(chunks):
            length = min(CHUNK, size - index * CHUNK)
            record = handle.read(length + 28)
            if len(record) != length + 28:
                raise RecoveryError("Truncated encrypted file.")
            parts.append(cipher.decrypt(record[:12], record[12:], header[:32] + struct.pack("<Q", index)))
    return blob_id, b"".join(parts)


def _classify(data, offset, length, authentication_failed):
    """'tail' for bytes an interrupted append can leave, 'damage' otherwise."""
    if all(byte == 0 for byte in data[offset:]):
        return "tail"
    if length is None or length > len(data) - offset - 4:
        return "tail"
    if authentication_failed and offset + 4 + length == len(data):
        return "tail"
    return "damage"


def load_inventory_v2(directory, master):
    """Snapshot plus journal replay, never refusing for damaged metadata.

    Returns (records, incomplete, hints, removed): the best surviving file list, whether
    anything was left out, the newest journal record per storage ID for naming files without
    a record, and the storage IDs whose deletion the journal records (never recovered).
    Falls back to the previous snapshot, then to an empty list, exactly like the app.
    """
    journal = None
    path = directory / "journal.dat"
    try:
        data = read_bounded(path, JOURNAL_LIMIT)
        if len(data) >= 24 and data[:8] == b"FMJ2\x01\x00\x00\x00":
            journal = (data, uuid.UUID(bytes=data[8:24]))
    except (RecoveryError, OSError):
        pass
    journal_unreadable = journal is None and path.exists()

    def snapshot(name):
        try:
            snapshot_id, plain = read_chunked(directory / name, master, b"inventory", SNAPSHOT_LIMIT)
            items = decode_snapshot(plain)
        except UnsupportedInventoryError:
            raise
        except (RecoveryError, InvalidTag, OSError):
            return None
        return (items, snapshot_id) if len({i["id"] for i in items}) == len(items) else None

    base, rebuilt = snapshot("inventory.dat"), False
    if base is None:
        base = snapshot("inventory-previous.dat")
        if base is None or journal is None or journal[1] != base[1]:
            rebuilt = True
    items, snapshot_id = base if base else ([], None)
    by_id = {item["id"]: item for item in items}
    damaged, hints, removed = journal_unreadable, {}, set()

    def records(data, journal_id):
        key = _hkdf(master, journal_id.bytes, b"FileManager/journal/v2")
        cipher, offset, sequence = AESGCM(key), 24, 0
        while offset < len(data):
            if len(data) - offset < 4:
                yield None, _classify(data, offset, None, False)
                return
            length = struct.unpack("<I", data[offset:offset + 4])[0]
            if not 28 <= length <= RECORD_LIMIT or length > len(data) - offset - 4:
                yield None, _classify(data, offset, length, False)
                return
            sealed = data[offset + 4:offset + 4 + length]
            aad = b"FileManager/journal/v2" + journal_id.bytes + struct.pack("<Q", sequence)
            try:
                change = decode_change(cipher.decrypt(sealed[:12], sealed[12:], aad))
            except InvalidTag:
                yield None, _classify(data, offset, length, True)
                return
            except UnsupportedInventoryError:
                raise
            except RecoveryError:
                yield None, "damage"
                return
            yield change, None
            sequence += 1
            offset += 4 + length

    if journal is not None and snapshot_id is not None and journal[1] == snapshot_id:
        for change, stop in records(*journal):
            if change is None:
                damaged = damaged or stop == "damage"
                break
            upserts, removals = change
            if any(item_id not in by_id for item_id in removals):
                damaged = True
                break
            for item_id in removals:
                # A repeated removal in one accepted record is idempotent,
                # exactly as in the app. Do not mutate until the entire list
                # above is known to refer to the pre-record inventory.
                gone = by_id.pop(item_id, None)
                if gone is not None and not gone["folder"]:
                    removed.add(gone["blob"])
            for item in upserts:
                old = by_id.get(item["id"])
                if old and not old["folder"] and old["blob"] != item["blob"]:
                    removed.add(old["blob"])     # an edited note's previous version
                by_id[item["id"]] = item
    elif journal is not None and rebuilt:
        storage_of = {}
        for change, _stop in records(*journal):
            if change is None:
                break
            upserts, removals = change
            for item in upserts:
                if not item["folder"]:
                    if item["id"] in storage_of:
                        hints.pop(storage_of[item["id"]], None)
                    hints[item["blob"]] = item
                    storage_of[item["id"]] = item["blob"]
            for item_id in removals:
                blob = storage_of.pop(item_id, None)
                hints.pop(blob, None)
                # Deletions apply to the older base too: removed files stay removed.
                gone = by_id.pop(item_id, None)
                if gone and not gone["folder"]:
                    blob = blob or gone["blob"]
                if blob:
                    removed.add(blob)
    return list(by_id.values()), rebuilt or damaged, hints, removed


def sniff_extension(head: bytes):
    """File type from the first bytes, for files recovered without a name (as in the app)."""
    if head.startswith(b"\xff\xd8\xff"):
        return "jpg"
    if head.startswith(b"\x89PNG\r\n\x1a\n"):
        return "png"
    if head[:6] in (b"GIF87a", b"GIF89a"):
        return "gif"
    if head.startswith(b"%PDF-"):
        return "pdf"
    if head[4:8] == b"ftyp" and len(head) >= 12:
        brand = head[8:12]
        if brand in (b"heic", b"heix", b"hevc", b"heim", b"heis", b"mif1", b"msf1"):
            return "heic"
        return {b"avif": "avif", b"avis": "avif", b"qt  ": "mov", b"M4A ": "m4a", b"M4B ": "m4a", b"crx ": "cr3"}.get(brand, "mp4")
    if head.startswith(b"RIFF") and len(head) >= 12:
        kind = {b"WEBP": "webp", b"AVI ": "avi", b"WAVE": "wav"}.get(head[8:12])
        if kind:
            return kind
    if head.startswith(b"\x1aE\xdf\xa3"):
        return "webm" if b"webm" in head[:40] else "mkv"
    for magic, ext in ((b"fLaC", "flac"), (b"OggS", "ogg"), (b"ID3", "mp3"), (b"PK\x03\x04", "zip"), (b"PK\x05\x06", "zip"),
                       (b"Rar!", "rar"), (b"7z\xbc\xaf\x27\x1c", "7z"), (b"\x1f\x8b", "gz"), (b"II*\x00", "tif"), (b"MM\x00*", "tif")):
        if head.startswith(magic):
            return ext
    if head[257:262] == b"ustar":
        return "tar"
    if head and b"\x00" not in head:
        for cut in range(4):
            try:
                head[:len(head) - cut].decode("utf-8")
                return "txt"
            except UnicodeDecodeError:
                continue
    return "bin"



# ---------------------------------------------------------------------------
# Validation shared by both formats

def validate_items(records):
    if len(records) > MAX_ITEMS:
        raise RecoveryError("Invalid inventory size.")
    by_id, storage, siblings = {}, set(), set()
    for item in records:
        valid_name(item["name"])
        folded = "".join(c for c in unicodedata.normalize("NFD", item["name"]).casefold() if not unicodedata.combining(c))
        # Deleted items keep their original name and folder, so only visible
        # siblings must be distinct, exactly as the app validates.
        collides = not item["trashed"] and (item["parent"], folded) in siblings
        if type(item["size"]) is not int or not 0 <= item["size"] <= LIMIT or type(item["folder"]) is not bool or item["id"] in by_id or collides or (not item["folder"] and item["blob"] in storage):
            raise RecoveryError("Duplicate or invalid inventory record.")
        if not item["trashed"]:
            siblings.add((item["parent"], folded))
        if not item["folder"]:
            storage.add(item["blob"])
        by_id[item["id"]] = item
    for item in by_id.values():
        parent = item["parent"]
        if parent is not None and (parent == item["id"] or parent not in by_id or not by_id[parent]["folder"]):
            raise RecoveryError("Invalid folder tree.")
    depths = {}
    for item in by_id.values():
        chain, parent = [item["id"]], item["parent"]
        while parent is not None and parent not in depths:
            if len(chain) > MAX_DEPTH or parent in chain or parent not in by_id or not by_id[parent]["folder"]:
                raise RecoveryError("Invalid folder tree.")
            chain.append(parent)
            parent = by_id[parent]["parent"]
        base = 0 if parent is None else depths[parent] + 1
        for offset, member in enumerate(reversed(chain)):
            if base + offset > MAX_DEPTH:
                raise RecoveryError("Invalid folder tree.")
            depths[member] = base + offset
    return by_id


def inventory(source: Path, password: str):
    """Format v1: the passphrase opens the catalog."""
    regular(source, directory=True)
    raw = decode_json(read_bounded(source / "catalog.dat", 4096))
    if not isinstance(raw, dict) or type(raw.get("version")) is not int or raw["version"] != 1 or type(raw.get("iterations")) is not int or raw["iterations"] != 600_000:
        raise RecoveryError("Unsupported vault format.")
    try:
        salt = base64.b64decode(raw["salt"], validate=True)
        wrapped = base64.b64decode(raw["wrappedKey"], validate=True)
    except (KeyError, TypeError, ValueError) as error:
        raise RecoveryError("Invalid key metadata.") from error
    if len(salt) != 16 or len(wrapped) != 60 or not password or len(password.encode("utf-8")) > 1024:
        raise RecoveryError("Invalid passphrase or key metadata.")
    password_bytes = unicodedata.normalize("NFC", password).encode("utf-8")
    wrap_key = hashlib.pbkdf2_hmac("sha256", password_bytes, salt, 600_000, 32)
    master = unseal(wrap_key, wrapped, b"FileManager/master/v1")
    if len(master) != 32:
        raise RecoveryError("Invalid master key.")
    items = decode_json(unseal(master, read_bounded(source / "inventory.dat", META_LIMIT)))
    if not isinstance(items, list) or len(items) > 100_000:
        raise RecoveryError("Invalid inventory size.")
    records = []
    for item in items:
        if not isinstance(item, dict):
            raise RecoveryError("Invalid inventory record.")
        try:
            item_id = str(uuid.UUID(item["id"]))
            parent = str(uuid.UUID(item["parent"])) if item.get("parent") is not None else None
            blob_id = str(uuid.UUID(item.get("contentID") or item_id))
            name, size, folder = item["name"], item["size"], item["folder"]
            trashed = item.get("trashed")
        except (KeyError, ValueError, TypeError, AttributeError) as error:
            raise RecoveryError("Invalid inventory record.") from error
        if trashed is not None and (type(trashed) not in (int, float) or not _finite(trashed)):
            raise RecoveryError("Invalid inventory record.")
        records.append(dict(id=item_id, parent=parent, blob=blob_id, name=name, size=size, folder=folder, trashed=trashed is not None))
    return master, validate_items(records)


def libraries(source: Path, secret: str):
    """Every library in a backup: (label, directory, master, items by id, incomplete, hints, removed)."""
    regular(source, directory=True)
    if catalog_version(source) == 1:
        master, items = inventory(source, secret)
        return [("main", source, master, items, False, {}, set())], 1, []
    master, catalog = open_passcode_v2(source, secret)
    found, warnings = [], []

    def add(label, directory, key):
        records, incomplete, hints, removed = load_inventory_v2(directory, key)
        try:
            by_id = validate_items(records)
        except RecoveryError:
            # The list is unusable; every file is recovered from its data instead.
            by_id, incomplete = {}, True
        found.append((label, directory, key, by_id, incomplete, hints, removed))

    add("main", source, master)
    spare = open_spare(catalog, master)
    if spare is not None:
        spare_master, folder, _vault = spare
        directory = source / str(folder)
        try:
            regular(directory, directory=True)
        except FileNotFoundError:
            warnings.append("The backup refers to a second library, but its folder is missing. Files from that library could not be recovered.")
        else:
            add("second", directory, spare_master)
    return found, 2, warnings


def extract_blob(source, output, master, item, progress, cancelled):
    """Writes a file's plaintext. Chunks that fail authentication or are missing are
    written as zeros, so every intact part of a damaged file survives; returns how many
    chunks were damaged. A missing file or an unreadable header raises."""
    blob_id = uuid.UUID(item["blob"])
    path = source / (str(blob_id) + ".dat")
    size = item["size"]
    chunks = (size + CHUNK - 1) // CHUNK
    regular(path)
    header_key, payload_key = _blob_keys(master, blob_id, b"blob")
    damaged = 0
    with path.open("rb") as handle:
        header = handle.read(64)
        if len(header) != 64 or header[:4] != b"FMV1" or struct.unpack("<IQ", header[4:16]) != (CHUNK, size) or header[16:32] != blob_id.bytes:
            raise RecoveryError("Invalid file header: " + item["name"])
        if not hmac.compare_digest(hmac.digest(header_key, header[:32], "sha256"), header[32:]):
            raise RecoveryError("File header authentication failed: " + item["name"])
        cipher = AESGCM(payload_key)
        with output.open("xb") as target:
            for index in range(chunks):
                if cancelled():
                    raise RecoveryError("Recovery cancelled.")
                length = min(CHUNK, size - index * CHUNK)
                handle.seek(64 + index * (CHUNK + 28))
                record = handle.read(length + 28)
                try:
                    if len(record) != length + 28:
                        raise InvalidTag()
                    plain = cipher.decrypt(record[:12], record[12:], header[:32] + struct.pack("<Q", index))
                except InvalidTag:
                    plain = bytes(length)
                    damaged += 1
                target.write(plain)
                progress(len(plain))
            target.flush()
            os.fsync(target.fileno())
    return damaged


def _orphans(directory, items, master, removed=frozenset()):
    """Authentic file data in `directory` that no record names and no recorded deletion
    covers: (storage id, size, first bytes)."""
    referenced = {item["blob"] for item in items.values() if not item["folder"]} | set(removed)
    found = []
    for path in sorted(directory.glob("*.dat")):
        try:
            blob_id = uuid.UUID(path.stem)
        except ValueError:
            continue
        if str(blob_id) in referenced or path.name != str(blob_id) + ".dat":
            continue
        try:
            regular(path)
            with path.open("rb") as handle:
                header = handle.read(64)
                if len(header) != 64 or header[:4] != b"FMV1" or header[16:32] != blob_id.bytes:
                    continue
                chunk, size = struct.unpack("<IQ", header[4:16])
                header_key, payload_key = _blob_keys(master, blob_id, b"blob")
                if chunk != CHUNK or size > LIMIT or not hmac.compare_digest(hmac.digest(header_key, header[:32], "sha256"), header[32:]):
                    continue
                head = b""
                if size:
                    record = handle.read(min(CHUNK, size) + 28)
                    try:
                        head = AESGCM(payload_key).decrypt(record[:12], record[12:], header[:32] + struct.pack("<Q", 0))[:512]
                    except (InvalidTag, ValueError):
                        head = b""
        except (RecoveryError, OSError):
            continue
        found.append((str(blob_id), size, head))
    return found


def recover(source, output, secret, progress=lambda _text, _done, _total: None, cancelled=lambda: False):
    """Publish a new complete output tree. Nothing is ever skipped silently: a file that
    cannot be read is listed in recovery-map.json, a damaged one is saved with its intact
    parts, and file data without a record is recovered into "Recovered Without Names".

    `secret` is the 4-16 digit passcode for format v2 backups or the passphrase for v1.
    """
    chosen_output = Path(output).absolute()
    source, output = native_path(source), native_path(output)
    # Walk ancestor components, refusing junctions rather than following them silently.
    for value in (source, output.parent):
        for parent in (value, *value.parents):
            regular(parent, directory=True)
    canonical_source = source.resolve(strict=True)
    canonical_output = output.parent.resolve(strict=True) / output.name
    if output.exists() or output.is_symlink() or canonical_output == canonical_source or canonical_source in canonical_output.parents:
        raise RecoveryError("Choose a new output folder outside the backup.")
    try:
        found, version, warnings = libraries(source, secret)
    except InvalidTag as error:
        raise RecoveryError("Authentication failed. The passphrase is incorrect or the backup is damaged.") from error
    total = sum(i["size"] for library in found for i in library[3].values() if not i["folder"])
    done = 0
    staging = Path(tempfile.mkdtemp(prefix=".FileManager-recovery-", dir=output.parent))
    used, mapping, problems = {}, [], []

    def moved(amount):
        nonlocal done
        done += amount
        progress("Authenticating and recovering files", done, total)

    def free_name(parent, name, item_id):
        key = (str(parent).casefold(), name.casefold())
        stem, counter = name, 0
        while key in used:
            counter += 1
            name = stem + "-" + item_id + ("-" + str(counter) if counter > 1 else "")
            key = (str(parent).casefold(), name.casefold())
        used[key] = item_id
        return name

    try:
        # Reserve the report's name so an original file never collides with it.
        used[(".", "recovery-map.json")] = "report"
        if len(found) > 1:
            used[(".", SECOND_FOLDER.casefold())] = "second"
        for label, directory, master, items, incomplete, hints, removed in found:
            base = Path() if label == "main" else Path(SECOND_FOLDER)
            has_trash = any(i["trashed"] for i in items.values())
            if has_trash:
                # Keep deleted items apart from a top-level item with the same name.
                used[(str(base).casefold(), TRASH_FOLDER.casefold())] = "trash"
            if version == 2:
                used[(str(base).casefold(), UNNAMED_FOLDER.casefold())] = "unnamed"
            paths = {}

            def relative(item):
                if item["id"] in paths:
                    return paths[item["id"]]
                if item["trashed"]:
                    parent = base / TRASH_FOLDER
                else:
                    parent = relative(items[item["parent"]]) if item["parent"] else base
                result = parent / free_name(parent, windows_name(item["name"]), item["id"])
                paths[item["id"]] = result
                return result

            def write_file(rel, item, entry):
                destination = staging / rel
                destination.parent.mkdir(parents=True, exist_ok=True)
                try:
                    damaged = extract_blob(directory, destination, master, item, moved, cancelled)
                except (RecoveryError, InvalidTag, OSError) as error:
                    if "cancelled" in str(error):
                        raise
                    destination.unlink(missing_ok=True)
                    entry["error"] = str(error) or "The file's data could not be read."
                    problems.append(entry["recoveredPath"])
                    return
                if damaged:
                    stem, dot, ext = destination.name.rpartition(".")
                    marked = (stem + " (damaged)." + ext) if dot and stem else destination.name + " (damaged)"
                    marked = free_name(rel.parent, marked, item["id"])
                    destination.rename(destination.with_name(marked))
                    entry["recoveredPath"] = (rel.parent / marked).as_posix()
                    entry["damagedChunks"] = damaged
                    problems.append(entry["recoveredPath"])

            for item in items.values():
                if cancelled():
                    raise RecoveryError("Recovery cancelled.")
                rel = relative(item)
                deleted = has_trash and rel.relative_to(base).parts[:1] == (TRASH_FOLDER,)
                entry = dict(id=item["id"], parent=item["parent"], originalName=item["name"], recoveredPath=rel.as_posix(), deleted=deleted)
                if version == 2:
                    entry["library"] = label
                if item["folder"]:
                    (staging / rel).mkdir(parents=True, exist_ok=True)
                else:
                    write_file(rel, item, entry)
                mapping.append(entry)
            if version == 2:
                # File data without a record: from an interrupted import or a damaged list.
                for blob_id, size, head in _orphans(directory, items, master, removed):
                    if cancelled():
                        raise RecoveryError("Recovery cancelled.")
                    hint = hints.get(blob_id)
                    name = hint["name"] if hint and hint["size"] == size else "Recovered File." + sniff_extension(head)
                    parent = base / UNNAMED_FOLDER
                    rel = parent / free_name(parent, windows_name(name), blob_id)
                    item = dict(id=blob_id, parent=None, blob=blob_id, name=name, size=size, folder=False, trashed=False)
                    entry = dict(id=blob_id, parent=None, originalName=name, recoveredPath=rel.as_posix(), deleted=False, library=label, withoutRecord=True)
                    write_file(rel, item, entry)
                    mapping.append(entry)
        report = dict(format=version, files=mapping)
        if version == 2:
            report["incomplete"] = bool(warnings) or any(library[4] for library in found)
            if warnings:
                report["warnings"] = warnings
            report["problems"] = problems
        with (staging / "recovery-map.json").open("x", encoding="utf-8") as handle:
            json.dump(report, handle, ensure_ascii=False, indent=2)
        if cancelled() or output.exists() or output.is_symlink():
            raise RecoveryError("Cancelled or output folder appeared; nothing was replaced.")
        # Windows rename refuses to replace an existing directory. No merge/overwrite.
        staging.rename(output)
        progress("Recovery complete. " + " ".join(warnings) if warnings else "Recovery complete", total, total)
        return chosen_output
    except InvalidTag as error:
        raise RecoveryError("Authentication failed. The backup is damaged.") from error
    finally:
        # Only the exact private directory created above is eligible for cleanup.
        if staging.exists() and staging.parent == output.parent and staging.name.startswith(".FileManager-recovery-"):
            shutil.rmtree(staging)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path, help="Backed-up Index folder")
    parser.add_argument("output", type=Path, nargs="?", help="New unencrypted output folder (must not exist)")
    parser.add_argument("--find-passcode", action="store_true", help="Try every passcode (4 digits first) and print the one that opens the library")
    args = parser.parse_args()
    try:
        source = native_path(args.source)
        if args.find_passcode:
            found = find_passcode(source, lambda done, total: print(f"\rTried {done:,} of {total:,} passcodes", end="", flush=True))
            print("\nPasscode: " + found if found else "\nNo 4 to 6 digit passcode opens this library.")
            return
        if args.output is None:
            parser.error("Choose a new output folder.")
        version = catalog_version(source)
        secret = getpass.getpass("Passcode: " if version == 2 else "Original vault passphrase: ")
        recover(args.source, args.output, secret,
                lambda text, done, total: print(f"\r{text}: {done:,} / {total:,} bytes", end="", flush=True))
        print("\nSaved to", args.output)
    except (RecoveryError, InvalidTag, OSError, ValueError, UnicodeError) as error:
        parser.exit(1, "\nRecovery failed: " + (str(error) or "Incorrect passcode or damaged backup.") + "\n")


if __name__ == "__main__":
    import multiprocessing
    multiprocessing.freeze_support()
    main()
