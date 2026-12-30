"""Create and verify one isolated public screen-tour snapshot (normally use ui-tour.sh)."""
import argparse
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import struct
import subprocess
import sys
import zlib
import tarfile
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
PUBLIC = "diaayousef2-cyber/filemanager-ipad"
TOP = {"App", "Extractor", "Packages", "Tests", "WindowsRecovery", "scripts", ".github"}
FILES = {"project.yml", ".gitignore", ".gitattributes"}
NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9_-]{0,63}")
SELECTION = re.compile(r"(?:(?:FileManagerTests|FileManagerUITests)/)?[A-Za-z_]\w*(?:/[A-Za-z_]\w*)?")


sys.path.insert(0, str(ROOT / "scripts"))
import public_fixture_policy as policy
FIXTURE_INDEX = policy.validate_index(json.loads((ROOT / policy.MANIFEST).read_text(encoding="utf-8")))
FIXTURE_DIRS = {str(parent) for name in FIXTURE_INDEX for parent in PurePosixPath(name).parents}


def allowed(name):
    p = PurePosixPath(name)
    parts = name.split("/")
    return (bool(name) and all(part not in ("", ".", "..") and part.casefold() not in policy.PRIVATE_PARTS for part in parts)
            and name == str(p) and "\\" not in name and ":" not in name and not p.is_absolute()
            and not p.name.lower().endswith(((".md",) + policy.SENSITIVE_SUFFIX)) and p.name.casefold() != ".ds_store"
            and (not policy.protected(name) or name in FIXTURE_INDEX or name in FIXTURE_DIRS)
            and (parts[0] in TOP or name in FILES))


def git(root, *args):
    return subprocess.check_output(["git", *args], cwd=root)


def tracked(root):
    out = {}
    for row in git(root, "ls-files", "-s", "-z").split(b"\0"):
        if not row:
            continue
        record, raw = row.split(b"\t", 1)
        mode, _, stage = record.decode().split()
        name = os.fsdecode(raw)
        if allowed(name):
            if stage != "0":
                raise ValueError("unresolved merge: " + name)
            out[name] = mode
    return out


def scope_parts(scope):
    suites = {}
    for term in scope.split(","):
        term = term.strip()
        if not SELECTION.fullmatch(term):
            raise ValueError("invalid tour selector: " + term)
        if term.split("/")[0] not in ("FileManagerTests", "FileManagerUITests"):
            term = "FileManagerUITests/" + term
        label = "requested-ui" if term.startswith("FileManagerUITests/") else "requested-units"
        names = suites.setdefault(label, [])
        if term not in names:
            names.append(term)
    return [{"name": name, "run": ",".join(tests)} for name, tests in suites.items()]


def snapshot(root, dest, paths, parts, revision="HEAD"):
    # dest is a new, EMPTY temporary directory. No owner output is recursively deleted or followed.
    if any(dest.iterdir()):
        raise ValueError("tour staging must be empty")
    for p in paths:
        if not allowed(p):
            raise ValueError("not a public source path: " + p)
    baseline = set()
    # Only the reviewed synthetic fixture blobs can be published, even when other tracked
    # private media appear under a plausible fixture folder. Do not decode or upload them.
    source_commit, tree_fixtures = policy.tree_rows(root, revision)
    for name,(mode,kind,_) in tree_fixtures.items():
        if allowed(name) and (mode not in ("100644","100755") or kind != "blob"):
            raise ValueError("refusing linked or non-file source: " + name)
    changed = {os.fsdecode(n) for n in git(root,"diff","--no-ext-diff","--name-only","-z",source_commit,"--",*paths).split(b"\0") if n}
    # One streaming subprocess, not one git command per file nor an IPA/source-sized memory buffer.
    top = {os.fsdecode(n) for n in git(root, "ls-tree", "-z", "--name-only", source_commit).split(b"\0") if n}
    include = sorted(top & (TOP | FILES))
    if not include:
        raise ValueError("no allowed source at HEAD")
    def overlay(name):
        return any(name == selection or name.startswith(selection + "/") for selection in paths)
    with subprocess.Popen(["git", "archive", "--format=tar", source_commit, "--", *include],
                          cwd=root, stdout=subprocess.PIPE) as proc:
        try:
            with tarfile.open(fileobj=proc.stdout, mode="r|") as archive:
                for member in archive:
                    if not member.isfile() or not allowed(member.name):
                        continue
                    pinned = policy.protected(member.name) and member.name not in policy.FIXTURE_CODE
                    if pinned and (tree_fixtures[member.name][2] != FIXTURE_INDEX.get(member.name) or overlay(member.name) and member.name in changed):
                        raise ValueError("fixture changed; review its content before publishing: " + member.name)
                    baseline.add(member.name)
                    if not pinned and overlay(member.name):
                        continue
                    target = dest / member.name
                    target.parent.mkdir(parents=True, exist_ok=True)
                    with archive.extractfile(member) as src, target.open("xb") as dst:
                        shutil.copyfileobj(src, dst, 1024 * 1024)
                    target.chmod(member.mode & 0o777)
        finally:
            proc.stdout.close()
        if proc.wait():
            raise RuntimeError("git archive failed; no publication")
    current = tracked(root)
    for p in paths:
        if not any(name == p or name.startswith(p + "/") for name in baseline | current.keys()):
            raise ValueError("no tracked source matches: " + p)
    for name in sorted(current):
        if not overlay(name):
            continue
        if policy.protected(name) and name not in policy.FIXTURE_CODE:
            if name not in baseline or name in changed:
                raise ValueError("cannot overlay unreviewed fixture contents: " + name)
            continue
        dst, src = dest / name, root / name
        mode = current.get(name)
        if not src.exists():
            continue
        if mode not in ("100644", "100755") or not src.is_file() or src.resolve() != root / name:
            raise ValueError("refusing linked or non-file source: " + name)
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(src, dst)
        dst.chmod(0o755 if mode == "100755" else 0o644)
    (dest / "scripts/tour-parts.json").write_text(json.dumps(parts, indent=2) + "\n", encoding="utf-8")


def selected_count(root, part):
    raw = subprocess.check_output([os.sys.executable, "scripts/simulator-matrix.py", part["run"]], cwd=root)
    rows = json.loads(raw)["include"]
    want = "FileManagerUITests" if part["name"] == "requested-ui" else "FileManagerTests"
    selected = []
    for row in rows:
        items = row["only"].split(",")
        if row["suite"] != want or not all(item.startswith(want + "/") for item in items) or len(items) != row["expected"]:
            raise ValueError("inconsistent simulator selection")
        selected.extend(items)
    if not selected or len(set(selected)) != len(selected):
        raise ValueError("empty or duplicated simulator selection")
    return len(selected)


def screen_png(path):
    # Validate the bounded container, not just the filename or 33-byte plausible header.
    # Chunk CRCs are streamed; screenshots never need to be decoded into a full RGBA canvas.
    size = path.stat().st_size
    if not 57 <= size <= 64 * 1024 * 1024:
        return False
    with path.open("rb") as f:
        head = f.read(33)
        if (head[:16] != b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR" or len(head) != 33
                or min(struct.unpack_from(">II", head, 16)) < 100 or max(struct.unpack_from(">II", head, 16)) > 16384
                or int.from_bytes(head[29:33],"big") != zlib.crc32(head[12:29])):
            return False
        image_data = False
        while f.tell() + 12 <= size:
            length, kind = struct.unpack(">I4s", f.read(8))
            if length + 4 > size - f.tell() or kind == b"IHDR":
                return False
            crc, remaining = zlib.crc32(kind), length
            while remaining:
                block = f.read(min(65536, remaining))
                if not block: return False
                crc = zlib.crc32(block, crc); remaining -= len(block)
            if f.read(4) != struct.pack(">I", crc):
                return False
            if kind == b"IDAT" and length: image_data = True
            if kind == b"IEND": return image_data and length == 0 and f.tell() == size
        return False


def verify(out, parts):
    for part in parts:
        base = out / part["name"]
        where = base / ("tour" if part["name"] == "requested-ui" else "units")
        summary = json.loads((where / "summary.json").read_text(encoding="utf-8"))
        expected = part["expected"]
        counts = [summary.get("passedTests"), summary.get("failedTests", 0), summary.get("skippedTests", 0)]
        if any(type(n) is not int or n < 0 for n in counts):
            raise ValueError("Invalid simulator result counts: " + str(where))
        passed, failed, skipped = counts
        total = summary.get("totalTestCount", sum(counts))
        if type(total) is not int or total != expected or passed != expected or failed or skipped:
            raise ValueError(f"{part['name']}: expected {expected}, passed {passed}, failed {failed}, skipped {skipped}, total {total}: {where}")
        if part["name"] == "requested-ui" and not any(screen_png(p) for p in where.rglob("*.png")):
            raise ValueError("UI tour reported no valid screen PNG; inspect diagnostic artifacts")
        print(f"{part['name']}: all {expected} selected methods passed, skipped 0")




def main(args):
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("area"); p.add_argument("scope"); p.add_argument("paths", nargs="*")
    ns = p.parse_args(args)
    if not NAME.fullmatch(ns.area):
        p.error("area must be a short plain name")
    parts = scope_parts(ns.scope)
    source = git(ROOT, "rev-parse", "HEAD").decode().strip()
    # Explicit target overrides for the harness itself only, from tracked files; never take .github as an untracked tree.
    paths = list(dict.fromkeys([*ns.paths, ".github/workflows/screens.yml", "scripts/tour.sh", "scripts/simulator-device.sh", "scripts/simulator-matrix.py"]))
    with tempfile.TemporaryDirectory(prefix="fm-audit-tour-") as folder:
        work = Path(folder).resolve()
        snapshot(ROOT, work, paths, parts, revision=source)
        for part in parts:
            part["expected"] = selected_count(work, part)
        (work / "scripts/tour-parts.json").write_text(json.dumps(parts, indent=2) + "\n", encoding="utf-8")
        git(work, "init", "-q")
        git(work, "add", "-A")
        git(work, "-c", "user.name=File Manager Reviewer", "-c", "user.email=reviewer@users.noreply.github.com",
            "commit", "-qm", f"Screen tour: {ns.area} (source {source})")
        sha = git(work, "rev-parse", "HEAD").decode().strip()
        if os.environ.get("DRY"):
            print(f"DRY: {sha} from {source}: {parts}")
            return 0
        outroot = ROOT / "build/tour"
        outroot.mkdir(parents=True, exist_ok=True)
        out = Path(tempfile.mkdtemp(prefix=ns.area + "-", dir=outroot))
        branch = "screens/" + ns.area
        git(work, "push", "-qf", f"https://github.com/{PUBLIC}.git", f"HEAD:refs/heads/{branch}")
        print(f"Requested {sha}; evidence: {out}", flush=True)
    # Require this exact branch + revision; an older green run is never accepted.
    run_id = None
    for attempt in range(24):
        j = json.loads(subprocess.check_output(["gh", "run", "list", "-R", PUBLIC, "--workflow", "Screen tour", "--branch", branch,
                                                "--commit", sha, "--limit", "1", "--json", "databaseId"]))
        if j:
            run_id = str(j[0]["databaseId"])
            break
        if attempt != 23:
            time.sleep(5)
    if not run_id:
        raise SystemExit("No matching workflow found; inspect Actions before retrying.")
    status = subprocess.run(["gh", "run", "watch", run_id, "-R", PUBLIC, "--exit-status", "--interval", "30"], timeout=4*3600).returncode
    subprocess.run(["gh", "run", "download", run_id, "-R", PUBLIC, "--dir", str(out)], check=True)
    if status:
        raise SystemExit(f"Workflow failed; diagnostic artifacts kept at {out}")
    verify(out, parts)
    print(f"Verified requested tour results: {out}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(os.sys.argv[1:]))
