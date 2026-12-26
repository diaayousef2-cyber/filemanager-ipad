"""Public release guard: only reviewed fixture bytes and app artwork, never private media.

Use python scripts/public_fixture_policy.py <commit> before exporting the public source tree.
It compares Git object IDs in that committed tree with its own reviewed fixture manifest;
no fixture bytes are opened, no working files are modified and no network is used.
"""
import json
import os
from pathlib import Path, PurePosixPath
import re
import subprocess
import sys

MANIFEST = "scripts/public-test-fixtures.json"
TOP = {".github","App","Extractor","Packages","Tests","scripts","WindowsRecovery",
       ".gitattributes",".gitignore","project.yml"}
PRIVATE_PARTS = {".git",".github-local","audit","docs",".claude",".codex",".tools",".build",".swiftpm",
                 "build","deriveddata",".test-results","__pycache__",".env"}
SENSITIVE_SUFFIX = (".p12",".pfx",".mobileprovision",".keychain",".keychain-db",".pem")
MEDIA_SUFFIX = {".png",".jpg",".jpeg",".heic",".heif",".mov",".mp4",".m4v",".m4s",".mp2",".mp3",
               ".pdf",".zip",".ipa",".sqlite",".db",".dat",".bin",".mkv",".webm",".wav",".aac",
               ".adts",".gif",".webp",".tif",".tiff",".bmp",".dylib",".exe",".dll",".ipa",".tar",
               ".gz",".7z",".rar",".a",".so",".jar",".key"}
FIXTURE_CODE = {"Tests/Fixtures/server.py","Tests/Fixtures/generate-streams.ps1",
                "Tests/Fixtures/Streams/generate-webm.sh","Tests/Fixtures/Streams/generate-a10.sh"}


def excluded(name):
    p=PurePosixPath(name)
    return (p.suffix.casefold()==".md" or p.name.casefold()==".ds_store"
            or any(part.casefold() in PRIVATE_PARTS for part in p.parts))


def protected(name):
    p=PurePosixPath(name)
    return "fixtures" in [part.casefold() for part in p.parts] or p.suffix.casefold() in MEDIA_SUFFIX


def validate_index(data):
    if not isinstance(data,dict) or any(not isinstance(name,str) or not isinstance(oid,str)
            or not re.fullmatch(r"(?:[0-9a-f]{40}|[0-9a-f]{64})",oid) or not protected(name)
            or excluded(name) or name.startswith("/") or any(p in ("",".","..") for p in name.split("/"))
            or "\\" in name for name,oid in data.items()):
        raise ValueError("invalid public fixture manifest")
    return data


def tree_rows(root, revision):
    # Resolve options and moving branch names to a commit before reading its tree or manifest.
    commit=subprocess.check_output(["git","rev-parse","--verify","--end-of-options",revision+"^{commit}"],cwd=root).decode().strip()
    raw=subprocess.check_output(["git","ls-tree","-r","-z",commit,"--",*sorted(TOP)],cwd=root)
    rows={}
    for row in raw.split(b"\0"):
        if row:
            meta,path=row.split(b"\t",1)
            mode,kind,oid=meta.decode().split()
            name=os.fsdecode(path)
            rows[name]=(mode,kind,oid)
    return commit,rows


def verify_rows(rows, index):
    flagged=[]
    for name,(mode,kind,oid) in rows.items():
        if excluded(name): continue
        code=protected(name)
        if (mode not in ("100644","100755") or kind!="blob" or name.casefold().endswith(SENSITIVE_SUFFIX)
                or code and (name not in index or name not in FIXTURE_CODE and index[name]!=oid)):
            flagged.append(name)
    if flagged:
        raise ValueError("unreviewed or changed public fixture/artifact paths: " + ", ".join(sorted(flagged)))
    return sum(1 for name in rows if protected(name) and not excluded(name))


def verify_revision(root, revision, index=None):
    commit,rows=tree_rows(root,revision)
    if index is None:
        try: raw=subprocess.check_output(["git","show",commit+":"+MANIFEST],cwd=root,stderr=subprocess.DEVNULL)
        except subprocess.CalledProcessError as exc:
            if any((protected(name) or name.casefold().endswith(SENSITIVE_SUFFIX)) and not excluded(name) for name in rows):
                raise ValueError("public fixture manifest missing from selected commit") from exc
            return verify_rows(rows,{})  # A source-only tree may still contain links or submodules.
        index=validate_index(json.loads(raw))
    return verify_rows(rows,validate_index(index))


if __name__=="__main__":
    if len(sys.argv)!=2: raise SystemExit("usage: public_fixture_policy.py <commit>")
    try: count=verify_revision(Path.cwd(),sys.argv[1])
    except (ValueError,subprocess.CalledProcessError) as exc: raise SystemExit(str(exc))
    print(f"Verified {count} approved public fixture/artifact paths.",file=sys.stderr)
