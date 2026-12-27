"""Offline, read-only recovery for File Manager's private library.

Format v2 opens with the library's passcode (4 to 6 digits, up to 16 in older versions). Keep your passcode safe.
Format v1 (older backups) opens with its
passphrase. No device key, Apple service,
network request or original installation is needed. Secrets are prompted, never accepted
as command-line arguments or saved.
"""
from __future__ import annotations

import argparse
import base64
from contextlib import ExitStack
import getpass
import datetime
import hashlib
import hmac
import html
import json
import os
from pathlib import Path
import re
import shutil
import stat
import struct
import tempfile
import time
import unicodedata
import urllib.parse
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
# Web pages saved in the private browser are recovered here.
READING_FOLDER = "Reading List"
READING_LIMIT = 64 * CHUNK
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


def index_folder(chosen):
    """The library inside whatever was chosen: its own folder, a backup that holds it, or the newest backup in a folder."""
    chosen = Path(chosen)

    def holds(folder):
        return any((folder / name).exists() for name in CATALOG_NAMES)

    if holds(chosen):
        return chosen
    try:
        backups = sorted((path for path in chosen.iterdir() if path.name.startswith("Private Library")), key=lambda path: path.name, reverse=True)
    except OSError:
        return chosen
    for folder in [chosen / "Index", chosen / "Private", *(path / "Index" for path in backups)]:
        if holds(folder):
            return folder
    return chosen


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
    version = _catalog_json(index_folder(source)).get("version")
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


def read_catalogs_v2(directory):
    """Every catalog copy that reads and differs from the one before it; usually one."""
    found, failure = [], None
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
            if catalog not in found:
                found.append(catalog)
        except (RecoveryError, OSError) as error:
            failure = error
    if not found:
        raise failure or RecoveryError("No library catalog was found in this folder.")
    return found


def read_catalog_v2(directory):
    return read_catalogs_v2(directory)[0]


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
    digits, catalogs = normalize_passcode(digits), read_catalogs_v2(directory)
    if all(catalog["passcode"] is None for catalog in catalogs):
        raise RecoveryError("This library has no passcode.")
    # A copy damaged inside a key looks like a wrong passcode; the other one may still open.
    for catalog in catalogs:
        master = catalog["passcode"] and _try_passcode(catalog["passcode"], catalog["vault"].bytes, digits)
        if master:
            spares = [other["spare"] for other in [catalog] + catalogs if other["spare"] is not None]
            return master, dict(catalog, spares=spares)
    raise RecoveryError("Incorrect passcode.")


def open_spare(catalog, master):
    if not catalog["spares"]:
        return None
    for index, sealed in enumerate(catalog["spares"]):
        try:
            plain = unseal(master, sealed, b"FileManager/spare/v2" + catalog["vault"].bytes)
            break
        except InvalidTag:
            if index == len(catalog["spares"]) - 1:
                raise RecoveryError("The reference to the second library is damaged.")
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
    directory = index_folder(native_path(source))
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


def read_chunks(path, master, domain, limit, expected_id=None):
    """Decrypts a chunked file (header, HMAC, AES-GCM records) into memory: its ID and one entry per
    chunk, None for a damaged one. Raises when the header itself is damaged."""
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
            try:
                parts.append(cipher.decrypt(record[:12], record[12:], header[:32] + struct.pack("<Q", index)))
            except (InvalidTag, ValueError):
                parts.append(None)
    return blob_id, parts


def surviving_items(parts):
    """The records of a damaged snapshot that can still be read: those before the first damaged
    chunk and those after the last one. Records follow each other without a break, so the right
    place to start again is the one from which they reach the exact end."""
    items, head = [], b"".join(parts[:parts.index(None)] if None in parts else parts)
    reader = _Reader(head)
    try:
        if bytes(reader.take(4)) == b"FMI2" and reader.unpack("<I") == 1:
            for _ in range(min(reader.unpack("<Q"), MAX_ITEMS)):
                items.append(_decode_item(reader))
    except UnsupportedInventoryError:
        raise
    except RecoveryError:
        pass
    if None not in parts:
        return items
    tail = b"".join(parts[len(parts) - parts[::-1].index(None):])
    for start in range(min(len(tail), 512 + 16384)):
        reader, found = _Reader(tail), []
        reader.offset = start
        try:
            while reader.remaining:
                found.append(_decode_item(reader))
        except RecoveryError:
            continue
        return items + found
    return items


def _replay(data, journal_id, master, only_first=False):
    """The changes of a journal in order, as (change, exact). After a damaged record the later ones
    follow with exact False: each holds the complete new state of the items it names. Ends with
    (None, damaged). Bytes an interrupted append can leave at the end are not damage."""
    cipher = AESGCM(_hkdf(master, journal_id.bytes, b"FileManager/journal/v2"))
    offset, sequence, exact = 24, 0, True
    while offset < len(data):
        length = struct.unpack("<I", data[offset:offset + 4])[0] if len(data) - offset >= 4 else None
        if length is None or 28 <= length <= RECORD_LIMIT and length > len(data) - offset - 4:
            break
        if not 28 <= length <= RECORD_LIMIT:
            # The common valid record is never padding. Slicing the rest of the journal
            # on *every* record made a long, otherwise healthy journal quadratic.
            if length == 0 and not any(memoryview(data)[offset:]):
                break
            exact = False
            break
        sealed = data[offset + 4:offset + 4 + length]
        aad = b"FileManager/journal/v2" + journal_id.bytes + struct.pack("<Q", sequence)
        try:
            change = decode_change(cipher.decrypt(sealed[:12], sealed[12:], aad))
        except UnsupportedInventoryError:
            raise
        except (InvalidTag, RecoveryError):
            exact = False
        else:
            if (yield change, exact) is False:  # It does not fit the records it was made for.
                exact = False
        if only_first:
            break
        sequence += 1
        offset += 4 + length
    yield None, not exact


def load_inventory_v2(directory, master):
    """Snapshot plus journal replay, never refusing for damaged metadata.

    Returns (records, incomplete, hints, removed): the best surviving file list, whether
    anything was left out, the newest journal record per storage ID for naming files without
    a record, and the storage IDs whose deletion the journal records (never recovered).
    Every record that still authenticates is used, wherever it is, exactly like the app.
    """
    journal = None
    path = directory / "journal.dat"
    try:
        data = read_bounded(path, JOURNAL_LIMIT)
        if len(data) >= 24:
            journal = (data, uuid.UUID(bytes=data[8:24]))
    except (RecoveryError, OSError):
        pass
    sound = journal is not None and journal[0][:8] == b"FMJ2\x01\x00\x00\x00"

    def resolve(*known):
        """The journal with the snapshot it really follows. Nothing authenticates its header, but every
        record is bound to its snapshot: when the header is damaged, the first record tells."""
        nonlocal journal, sound
        for candidate in known:
            if journal is None or candidate is None:
                continue
            if candidate == journal[1]:
                return
            change, _state = next(_replay(journal[0], candidate, master, only_first=True))
            if change is not None:
                journal, sound = (journal[0], candidate), False
                return

    def snapshot(name):
        """(its ID or None, records, intact), or None when there is no file."""
        if not (directory / name).exists():
            return None
        try:
            snapshot_id, parts = read_chunks(directory / name, master, b"inventory", SNAPSHOT_LIMIT)
        except (RecoveryError, OSError):
            return None, [], False
        if None not in parts:
            try:
                items = decode_snapshot(b"".join(parts))
                if len({i["id"] for i in items}) == len(items):
                    return snapshot_id, items, True
            except UnsupportedInventoryError:
                raise
            except RecoveryError:
                pass
        return snapshot_id, surviving_items(parts), False

    by_id, hints, removed = {}, {}, set()

    def apply(change):
        upserts, removals = change
        for item_id in removals:
            # A repeated removal in one accepted record is idempotent, exactly as in the app.
            gone = by_id.pop(item_id, None)
            if gone is not None and not gone["folder"]:
                removed.add(gone["blob"])
        for item in upserts:
            old = by_id.get(item["id"])
            if old and not old["folder"] and old["blob"] != item["blob"]:
                removed.add(old["blob"])     # an edited note's previous version
            by_id[item["id"]] = item

    def follow():
        """Replays the journal over the records it follows; returns whether any was damaged."""
        changes, answer = _replay(*journal, master), None
        while True:
            change, state = changes.send(answer)
            if change is None:
                return state
            answer = True
            # Do not change anything until the whole list is known to refer to existing records.
            if state and any(item_id not in by_id for item_id in change[1]):
                answer = False
            else:
                apply(change)

    current, incomplete = snapshot("inventory.dat"), False
    if current and current[2]:
        resolve(current[0])
        by_id = {item["id"]: item for item in current[1]}
        if journal is None:
            incomplete = path.exists()
        elif journal[1] == current[0]:
            incomplete = follow() or not sound
        else:
            previous = snapshot("inventory-previous.dat")
            if not previous or previous[0] != journal[1]:
                # Not the journal a finished compaction leaves: it may name files this list lacks.
                named = {}
                for change, _exact in _replay(*journal, master):
                    if change is not None:
                        for item_id in change[1]:
                            named.pop(item_id, None)
                        named.update((item["id"], item) for item in change[0])
                hints = {item["blob"]: item for item in named.values() if not item["folder"]}
    else:
        previous = snapshot("inventory-previous.dat")
        resolve(current and current[0], previous and previous[0])
        if previous and previous[2] and journal and journal[1] == previous[0]:
            by_id = {item["id"]: item for item in previous[1]}
            incomplete = follow()   # An interrupted compaction: nothing is lost.
        else:
            incomplete = True
            for source in (previous, current):      # older records first
                by_id.update((item["id"], item) for item in (source[1] if source else []))
            for change, _exact in _replay(*journal, master) if journal else ():
                if change is not None:
                    apply(change)
    removed -= {item["blob"] for item in by_id.values()}
    return list(by_id.values()), incomplete, hints, removed


def _data_path(directory, blob):
    """A file's data, also when an interrupted deletion had set it aside."""
    for suffix in (".dat", ".deleted"):
        if (directory / (blob + suffix)).exists():
            return directory / (blob + suffix)
    return None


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


def arrange_items(records):
    """A usable tree from records that `validate_items` refuses, keeping every file: a missing folder
    returns at the top level, an impossible place becomes the top level. Two names that are equal only
    to this tool need nothing: the output gives every file a name of its own."""
    by_id, storage = {}, set()
    for item in sorted(records, key=lambda i: i["trashed"]):
        item = dict(item)
        try:
            valid_name(item["name"])
        except (RecoveryError, UnicodeError):
            item["name"] = "".join("_" if ord(c) < 32 or ord(c) == 127 or c in "/\\:" else c for c in item["name"]).rstrip(". ")[:80] or "Recovered Item"
        if not item["folder"]:
            if item["blob"] in storage:
                continue
            storage.add(item["blob"])
        by_id[item["id"]] = item
    for item in list(by_id.values()):
        parent = item["parent"]
        if parent is None:
            continue
        if parent == item["id"] or parent in by_id and not by_id[parent]["folder"]:
            item["parent"] = None
        elif parent not in by_id:
            by_id[parent] = dict(id=parent, parent=None, blob=parent, name="Recovered Folder", size=0, folder=True, trashed=False)
    for item in by_id.values():
        seen, cursor = {item["id"]}, item
        while cursor["parent"] is not None:
            if cursor["parent"] in seen or len(seen) > MAX_DEPTH:
                cursor["parent"] = None
                break
            cursor = by_id[cursor["parent"]]
            seen.add(cursor["id"])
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


# Backup-only, authenticated with this library's master. Never let data in a
# receipt become a path or arbitrary user-facing text, even after decoding.
_OMITTED_LISTS = {
    "playlists.dat": "albums", "groups.dat": "picture groups", "resume.dat": "playback positions",
    "order.dat": "manual item order", "downloads.dat": "unfinished downloads", "reading.dat": "reading list",
    "look.dat": "folder colors", "annotations.dat": "file descriptions", "browser-sessions.dat": "open browser tabs",
    "browser-history.dat": "browser history", "browser-library.dat": "bookmarks and browser settings",
    "browser-websiteData.dat": "website sign-ins",
}


def backup_omissions(directory, master, label):
    location = "Second library" if label == "second" else "Main library"
    try:
        sealed = read_bounded(directory / "backup-omissions.dat", 4096)
    except FileNotFoundError:
        return []  # An ordinary backup, including those from previous versions.
    except (RecoveryError, OSError):
        return [location + ": the record of lists omitted from this backup could not be read."]
    try:
        names = unseal(master, sealed, b"FileManager/backup-omissions/v1").decode("utf-8").split("\n")
        if len(names) != len(set(names)) or any(name not in _OMITTED_LISTS for name in names):
            raise RecoveryError("Invalid backup omission record.")
    except (RecoveryError, InvalidTag, UnicodeError):
        return [location + ": the record of lists omitted from this backup is damaged."]
    return [location + ": the owner chose to omit " + ", ".join(_OMITTED_LISTS[name] for name in names) + " when creating this backup."]


def libraries(source: Path, secret: str):
    """Every library in a backup: (label, directory, master, items by id, incomplete, hints, removed)."""
    regular(source, directory=True)
    if catalog_version(source) == 1:
        master, items = inventory(source, secret)
        return [("main", source, master, items, False, {}, set())], 1, []
    master, catalog = open_passcode_v2(source, secret)
    found, warnings = [], []

    def add(label, directory, key):
        warnings.extend(backup_omissions(directory, key, label))
        records, incomplete, hints, removed = load_inventory_v2(directory, key)
        if incomplete:
            # Records from different moments may name files deleted later: without data they are not files.
            records = [item for item in records if item["folder"] or _data_path(directory, item["blob"]) is not None]
        try:
            by_id = validate_items(records)
        except RecoveryError:
            by_id = arrange_items(records)
            incomplete = incomplete or list(by_id.values()) != sorted(records, key=lambda i: i["trashed"])
        found.append((label, directory, key, by_id, incomplete, hints, removed))

    add("main", source, master)
    try:
        spare = open_spare(catalog, master)
    except RecoveryError as error:
        # Nothing of the main library depends on it.
        spare = None
        warnings.append(str(error) + " Files from that library could not be recovered.")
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


def _blob_reader(stack, path, blob_id, size, header_key, cipher, name):
    try:
        regular(path)
        handle = stack.enter_context(path.open("rb"))
        header = handle.read(64)
    except OSError as error:
        raise RecoveryError("Could not read the original data for " + name + ": " + str(error)) from error
    if len(header) != 64 or header[:4] != b"FMV1" or header[16:32] != blob_id.bytes:
        raise RecoveryError("Invalid file header: " + name)
    chunk, declared = struct.unpack("<IQ", header[4:16])
    if chunk != CHUNK or declared > LIMIT or (size is not None and declared != size):
        raise RecoveryError("Invalid file header: " + name)
    if not hmac.compare_digest(hmac.digest(header_key, header[:32], "sha256"), header[32:]):
        raise RecoveryError("File header authentication failed: " + name)
    return handle, cipher, header[:32], declared


def _plain_record(reader, index, length):
    handle, cipher, aad, _ = reader
    try:
        record = handle.read(length + 28)
    except OSError as error:
        raise RecoveryError("Could not read the original file data: " + str(error)) from error
    if len(record) != length + 28:
        return None
    try:
        return cipher.decrypt(record[:12], record[12:], aad + struct.pack("<Q", index))
    except InvalidTag:
        return None


def _recoverable_copies(directory, master, item, cancelled):
    """Choose a complete copy over its damaged duplicate. If each copy holds real
    authenticated content the other lacks, keep both. Never merge chunks across
    versions or modify anything in the backup. Only a collision gets an extra scan."""
    blob_id, size = uuid.UUID(item["blob"]), item["size"]
    live, aside = (directory / (str(blob_id) + suffix) for suffix in (".dat", ".deleted"))
    def absent(path):
        try:
            path.lstat()
        except FileNotFoundError:
            return True
        except OSError:
            pass  # Not evidence that another original is absent.
        return False
    if absent(aside):
        return [(live, size)]
    if absent(live):
        return [(aside, size)]
    header_key, payload_key = _blob_keys(master, blob_id, b"blob")
    with ExitStack() as stack:
        readers, choices, errors, unreadable = [], [], [], []
        for path in (live, aside):
            try:
                reader = _blob_reader(stack, path, blob_id, None, header_key, AESGCM(payload_key), item["name"])
            except RecoveryError as error:
                errors.append(error)
                if isinstance(error.__cause__, OSError):
                    # Transport/permission failures are not proof the second original is
                    # redundant. Retry extraction and report it if it is still inaccessible.
                    unreadable.append((path, size))
            else:
                readers.append(reader)
                choices.append((path, reader[3]))
        if unreadable:
            return choices + unreadable
        if not choices:
            raise errors[0]
        if len(choices) == 1:
            return choices
        if choices[0][1] != choices[1][1]:
            # Both headers authenticate this storage ID but describe distinct generations.
            # Extract each at its own size. Only its actual payload records decide damage.
            # Prefer the inventory-compatible file for the familiar output name.
            return choices if choices[0][1] == size or choices[1][1] != size else choices[::-1]
        size = choices[0][1]
        unique, bad = [False, False], [0, 0]
        for index in range((size + CHUNK - 1) // CHUNK):
            if cancelled():
                raise RecoveryError("Recovery cancelled.")
            length = min(CHUNK, size - index * CHUNK)
            try:
                a, b = (_plain_record(reader, index, length) for reader in readers)
            except RecoveryError as error:
                if not isinstance(error.__cause__, OSError):
                    raise
                # A failing source device cannot establish redundancy. Try each copy
                # independently, preserving whichever can still be exported.
                return choices
            if a is None:
                bad[0] += 1
            if b is None:
                bad[1] += 1
            if a != b:
                unique[0] |= a is not None
                unique[1] |= b is not None
        if all(unique):
            return choices if bad[0] <= bad[1] else choices[::-1]
        return [choices[1 if unique[1] else 0]]


def extract_blob(path, output, master, item, progress, cancelled):
    """Extract one candidate, mark missing records and keep every intact region.
    Source read errors are reported per file. Errors writing the destination are
    fatal: never publish an incomplete output because the destination disk filled."""
    blob_id, size = uuid.UUID(item["blob"]), item["size"]
    header_key, payload_key = _blob_keys(master, blob_id, b"blob")
    damaged = 0
    with ExitStack() as stack:
        reader = _blob_reader(stack, path, blob_id, size, header_key, AESGCM(payload_key), item["name"])
        created = None
        try:
            with output.open("xb") as target:
                created = os.fstat(target.fileno())
                for index in range((size + CHUNK - 1) // CHUNK):
                    if cancelled():
                        raise RecoveryError("Recovery cancelled.")
                    length = min(CHUNK, size - index * CHUNK)
                    plain = _plain_record(reader, index, length)
                    if plain is None:
                        plain = bytes(length)
                        damaged += 1
                    target.write(plain)
                    progress(length)
                target.flush()
                os.fsync(target.fileno())
        except RecoveryError:
            # Clean only an output actually created and still owned by this extraction.
            if created is not None:
                try:
                    if os.path.samestat(output.lstat(), created):
                        output.unlink()
                except FileNotFoundError:
                    pass
            raise
    return damaged


def _orphans(directory, items, master, removed=frozenset(), uncertain=False):
    """Authentic file data in `directory` that no record names and no recorded deletion
    covers: (storage id, size, first bytes). Data set aside for a deletion counts only when the
    records are `uncertain`; otherwise they say that it was deleted."""
    referenced = {item["blob"] for item in items.values() if not item["folder"]} | set(removed)
    found = []
    for path in sorted(directory.glob("*.dat")) + (sorted(directory.glob("*.deleted")) if uncertain else []):
        try:
            blob_id = uuid.UUID(path.stem)
        except ValueError:
            continue
        if str(blob_id) in referenced or path.stem != str(blob_id):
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
        referenced.add(str(blob_id))
        found.append((str(blob_id), size, head))
    return found


# ---------------------------------------------------------------------------
# The reading list of the private browser

class _ReadingPages:
    """The saved pages of one library: each a folder of sealed files, and the list that names them."""

    def __init__(self, directory, master):
        self.directory, self.master = directory, master
        self.listed, self.discarded, self.damaged_list = {}, set(), False
        path = directory / "reading.dat"
        if os.path.lexists(path):
            try:
                value = decode_json(unseal(master, read_bounded(path, 16 * CHUNK + 28), b"FileManager/reading/v1"))
                self.discarded = {str(name).lower() for name in value.get("discarded") or []}
                self.listed = {str(entry["id"]).lower(): entry for entry in value["entries"] if isinstance(entry, dict) and "id" in entry}
            except (RecoveryError, InvalidTag, OSError, AttributeError, KeyError, TypeError):
                self.damaged_list = True
        try:
            regular(directory / "reading", directory=True)
            names = [path.name for path in (directory / "reading").iterdir()]
        except (FileNotFoundError, RecoveryError):
            names = []
        self.folders = {name for name in names if self._identity(name)}
        # Deleted pages only wait for their files to go. The rest in the order of the list, then what it does not know.
        saved = [name for name, entry in self.listed.items() if entry.get("kind") and self._identity(name)]
        self.pages = [name for name in saved + sorted(self.folders - set(saved)) if name not in self.discarded]
        # Put on the list, but the page was never saved: only its address is there.
        present = set(self.pages)
        self.waiting = [entry for name, entry in self.listed.items() if name not in present and name not in self.discarded]

    @staticmethod
    def _identity(name):
        try:
            return str(uuid.UUID(name)) == name
        except ValueError:
            return False

    def file(self, page, name):
        """One file of a page. Raises when it is missing or damaged."""
        folder = self.directory / "reading" / page
        regular(folder, directory=True)
        return unseal(self.master, read_bounded(folder / name, READING_LIMIT + 28), f"FileManager/reading/v1/{page}/{name}".encode())

    def entry(self, page):
        """What is known of a page: its own record, or the line of the list."""
        try:
            value = decode_json(self.file(page, "entry"))
            if isinstance(value, dict):
                return value
        except (RecoveryError, InvalidTag, OSError):
            pass
        return self.listed.get(page)


def _text(entry, key):
    value = (entry or {}).get(key)
    return " ".join(value.split()) if isinstance(value, str) else ""


def _web_address(entry):
    address = _text(entry, "address")
    return address if address.lower().startswith(("http://", "https://")) else ""


def _page_name(title):
    """A title as a filename that reads well; the exact title is in the page and in the contents."""
    name = " ".join("".join(" " if ord(c) < 32 or ord(c) == 127 or c in '<>"|?*/\\:' else c for c in title).split())
    # At most 120 UTF-16 units can survive. Never re-encode an entire long title
    # once per removed character, and never keep half of a supplementary character.
    name = name[:120].encode("utf-16-le")[:240].decode("utf-16-le", errors="ignore")
    name = name.strip(". ") or "Page"
    # Names such as CON that Windows keeps for itself.
    return "_" + name if windows_name(name.replace("%", "")).startswith("%") else name


_PAGE_STYLE = ("body{font:18px/1.6 Georgia,serif;max-width:42em;margin:2em auto;padding:0 1em;color:#1c1c1e;overflow-wrap:break-word}"
               "h1{line-height:1.2}img{max-width:100%;height:auto}.about{color:#6e6e73;font-size:.8em}a{color:#4f46e5}"
               "pre{overflow-x:auto}table{border-collapse:collapse}td,th{border:1px solid #ccc;padding:.4em .6em;text-align:left}")


def _html_page(title, about, body, language="", right_to_left=False):
    """A page that loads nothing and runs nothing, whatever is in it."""
    language = f' lang="{html.escape(language)}"' if re.fullmatch(r"[A-Za-z0-9-]{1,35}", language) else ""
    return (f'<!doctype html><html{language} dir="{"rtl" if right_to_left else "ltr"}"><head><meta charset="utf-8">'
            '<meta http-equiv="Content-Security-Policy" content="default-src \'none\'; img-src data:; style-src \'unsafe-inline\'">'
            f"<title>{html.escape(title)}</title><style>{_PAGE_STYLE}</style></head><body><h1>{html.escape(title)}</h1>{about}{body}</body></html>")


def _link(address, text=None):
    return f'<a href="{html.escape(address)}">{html.escape(text or address)}</a>' if address else html.escape(text or "")


def _article(pages, page, entry, title, body):
    """The article as one file: its pictures inside it. Returns the page and the numbers of the pictures that are damaged."""
    types, lost = entry.get("pictures") if isinstance(entry.get("pictures"), list) else [], []

    def picture(match):
        number = int(match[1])
        try:
            data = pages.file(page, f"p{number}")
        except (RecoveryError, InvalidTag, OSError):
            if number not in lost:
                lost.append(number)
            return "data:,"
        kind = types[number] if number < len(types) and re.fullmatch(r"image/[\w.+-]{1,60}", str(types[number])) else "image/" + sniff_extension(data[:512])
        return f"data:{kind};base64," + base64.b64encode(data).decode()

    text = re.sub("fm-saved://" + page + r"/(\d{1,4})\b", picture, body.decode("utf-8", "replace"))
    about = " · ".join(part for part in (html.escape(_text(entry, "byline")), _link(_web_address(entry))) if part)
    return _html_page(title, f'<p class="about">{about}</p>', text, _text(entry, "language"), entry.get("rightToLeft") is True).encode("utf-8"), lost


def recover_reading(pages, staging, base, label, cancelled, progress):
    """Writes every saved page as a file that opens in any browser (or a PDF viewer), and a page of contents with
    titles and addresses. A damaged page is named and left out. Returns the entries for the map and the problems."""
    mapping, problems, rows, used = [], [], [], {"contents.html"}
    folder = base / READING_FOLDER
    (staging / folder).mkdir(parents=True)
    for page in pages.pages:
        if cancelled():
            raise RecoveryError("Recovery cancelled.")
        progress()
        known = pages.entry(page)
        entry = known or {}
        address, body, error = _web_address(entry), None, None
        title = _text(entry, "title")
        if not title:
            try:
                title = urllib.parse.urlsplit(address).netloc
            except ValueError:
                # An unusable saved address must not prevent restoring unrelated files.
                pass
            title = title or "Page " + page[:8]
        try:
            body = pages.file(page, "body")
        except FileNotFoundError:
            error = "The saved page is missing."
        except (RecoveryError, InvalidTag, OSError) as reason:
            error = "The saved page is damaged." if not str(reason) or isinstance(reason, InvalidTag) else str(reason)
        record = dict(id=page, parent=None, originalName=title, address=address, recoveredPath=(folder / title).as_posix(), deleted=False, library=label, readingList=True)
        if body is None:
            record["error"] = error
            problems.append(record["recoveredPath"])
            rows.append((entry, html.escape(title), error))
        else:
            pdf, lost = body.startswith(b"%PDF-"), []
            if not pdf:
                body, lost = _article(pages, page, entry, title, body)
            stem, extension, counter = _page_name(title), ".pdf" if pdf else ".html", 1
            name = stem + extension
            while name.casefold() in used:
                counter += 1
                name = f"{stem} ({counter}){extension}"
            used.add(name.casefold())
            with (staging / folder / name).open("xb") as target:
                target.write(body)
                target.flush()
                os.fsync(target.fileno())
            record["recoveredPath"] = (folder / name).as_posix()
            if lost:
                record["damagedPictures"] = len(lost)
            if known is None:
                record["error"] = "Its title and address are damaged."
            if lost or known is None:
                problems.append(record["recoveredPath"])
            rows.append((entry, _link(urllib.parse.quote(name), title), record.get("error") or (f"{len(lost)} picture(s) damaged" if lost else "")))
        mapping.append(record)
    for entry in pages.waiting:
        rows.append((entry, html.escape(_text(entry, "title") or _web_address(entry)), "Was not saved yet; only its address is known"))

    def line(row):
        entry, name, note = row
        added = entry.get("added")
        try:
            day = (datetime.date(2001, 1, 1) + datetime.timedelta(seconds=added)).isoformat() if type(added) in (int, float) and _finite(added) else ""
        except OverflowError:
            day = ""
        return f"<tr><td>{name}</td><td>{_link(_web_address(entry))}</td><td>{day}</td><td>{html.escape(note)}</td></tr>"

    table = "<table><tr><th>Page</th><th>Address</th><th>Added</th><th></th></tr>" + "".join(map(line, rows)) + "</table>"
    with (staging / folder / "Contents.html").open("x", encoding="utf-8") as target:
        target.write(_html_page("Reading List", "", table))
    return mapping, problems


def rename_patiently(path, target, patience=15.0):
    """Rename, waiting out programs such as virus scanners and the search index that briefly
    hold new files open: Windows refuses the rename meanwhile. Never replaces anything."""
    deadline, pause = time.monotonic() + patience, 0.02
    while True:
        try:
            return path.rename(target)
        except PermissionError:
            if time.monotonic() >= deadline or target.exists():
                raise
        time.sleep(pause)
        pause = min(pause * 2, 0.5)


def recover(source, output, secret, progress=lambda _text, _done, _total: None, cancelled=lambda: False):
    """Publish a new complete output tree. Nothing is ever skipped silently: a file that
    cannot be read is listed in recovery-map.json, a damaged one is saved with its intact
    parts, and file data without a record is recovered into "Recovered Without Names".

    `secret` is the passcode for format v2 backups or the passphrase for v1.
    """
    chosen_output = Path(output).absolute()
    source, output = index_folder(native_path(source)), native_path(output)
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
    stage_id = regular(staging, directory=True)
    used, mapping, problems = {}, [], []

    def still_our_stage():
        try:
            return os.path.samestat(regular(staging, directory=True), stage_id)
        except (OSError, RecoveryError):
            return False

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
            reading = _ReadingPages(directory, master) if version == 2 else None
            if reading and (reading.pages or reading.waiting):
                used[(str(base).casefold(), READING_FOLDER.casefold())] = "reading"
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

            def write_copy(path, rel, item, entry):
                destination = staging / rel
                destination.parent.mkdir(parents=True, exist_ok=True)
                try:
                    damaged = extract_blob(path, destination, master, item, moved, cancelled)
                except (RecoveryError, InvalidTag) as error:
                    if "cancelled" in str(error):
                        raise
                    entry["error"] = str(error) or "The file's data could not be read."
                    problems.append(entry["recoveredPath"])
                    return
                if damaged:
                    stem, dot, ext = destination.name.rpartition(".")
                    marked = (stem + " (damaged)." + ext) if dot and stem else destination.name + " (damaged)"
                    marked = free_name(rel.parent, marked, item["id"])
                    rename_patiently(destination, destination.with_name(marked))
                    entry["recoveredPath"] = (rel.parent / marked).as_posix()
                    entry["damagedChunks"] = damaged
                    problems.append(entry["recoveredPath"])

            def write_file(rel, item, entry):
                nonlocal total
                try:
                    choices = _recoverable_copies(directory, master, item, cancelled)
                except RecoveryError as error:
                    if "cancelled" in str(error):
                        raise
                    entry["error"] = str(error)
                    problems.append(entry["recoveredPath"])
                    return
                # The inventory initially budgeted one generation. Count the actual sizes
                # of the candidates; a collision need not contain equal-length versions.
                path, length = choices[0]
                total += length - item["size"] + (choices[1][1] if len(choices) > 1 else 0)
                write_copy(path, rel, item if length == item["size"] else dict(item, size=length), entry)
                if len(choices) > 1:
                    stem, suffix = os.path.splitext(rel.name)
                    name = free_name(rel.parent, windows_name(stem + " (alternate copy)" + suffix), item["id"])
                    alternate = rel.parent / name
                    extra = dict(id=item["id"], parent=item["parent"], originalName=item["name"],
                                 recoveredPath=alternate.as_posix(), alternateCopyOf=entry["recoveredPath"],
                                 deleted=entry["deleted"], library=label)
                    path, length = choices[1]
                    write_copy(path, alternate, dict(item, size=length), extra)
                    mapping.append(extra)
                    if "error" in entry or "error" in extra:
                        warnings.append("Two possible copies of " + rel.as_posix() + " were found. Check the report for the copy that could not be read.")
                    else:
                        warnings.append("Two different copies of " + rel.as_posix() + " were found. Both were kept separately.")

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
                for blob_id, size, head in _orphans(directory, items, master, removed, incomplete):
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
                if reading.damaged_list:
                    warnings.append("The reading list itself is damaged." + (" Its pages were found by their own records." if reading.pages else ""))
                if reading.pages or reading.waiting:
                    saved, broken = recover_reading(reading, staging, base, label, cancelled, lambda: progress("Recovering saved web pages", done, total))
                    mapping += saved
                    problems += broken
        report = dict(format=version, files=mapping)
        if version == 2:
            report["incomplete"] = bool(warnings) or any(library[4] for library in found)
            if warnings:
                report["warnings"] = warnings
            report["problems"] = problems
        with (staging / "recovery-map.json").open("x", encoding="utf-8") as handle:
            json.dump(report, handle, ensure_ascii=False, indent=2)
        if cancelled() or output.exists() or output.is_symlink() or not still_our_stage():
            raise RecoveryError("Cancelled, or the working/output folder changed; nothing was replaced.")
        # Windows rename refuses to replace an existing directory. No merge/overwrite.
        rename_patiently(staging, output)
        status = "Recovery complete." if not problems else f"Recovery finished with {len(problems)} file(s) to review. See recovery-map.json."
        progress(" ".join([status] + warnings), total, total)
        return chosen_output
    except InvalidTag as error:
        raise RecoveryError("Authentication failed. The backup is damaged.") from error
    finally:
        # Only the exact private directory created above is eligible for cleanup.
        if still_our_stage() and staging.parent == output.parent and staging.name.startswith(".FileManager-recovery-"):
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
