"""Portable tracked-source handoff, excluding untracked local data, working caches and device output.

Local docs can be included in this private handoff. This is not the source projection used for public CI.
"""
import os
from pathlib import Path
import subprocess
import tempfile
import zipfile


def package(root):
    root = root.resolve()
    output = root / "build/FileManager-source.zip"
    output.parent.mkdir(exist_ok=True)
    allowed = {"project.yml", ".gitignore", "README.md", ".gitattributes", "App", "Extractor", "Packages",
               "Tests", "scripts", "docs", "WindowsRecovery", ".github"}
    index = subprocess.check_output(["git", "ls-files", "-s", "-z"], cwd=root)
    with tempfile.NamedTemporaryFile(dir=output.parent, prefix="source-", suffix=".pending", delete=False) as tmp:
        pending = Path(tmp.name)
    try:
        with zipfile.ZipFile(pending, "w", zipfile.ZIP_DEFLATED, compresslevel=6) as archive:
            for entry in index.split(b"\0"):
                if not entry:
                    continue
                record, raw = entry.split(b"\t", 1)
                mode, _, stage = record.split()
                name = os.fsdecode(raw)
                path = Path(name)
                if path.parts[0] not in allowed or any(k in path.parts for k in (".build", "__pycache__")):
                    continue
                if stage != b"0":
                    raise ValueError("unresolved merge in " + name)
                f = root/path
                if mode not in (b"100644", b"100755") or not f.exists():
                    continue
                if not f.is_file() or f.resolve() != f:
                    raise ValueError("refusing local link or non-file: " + name)
                archive.write(f, "FileManager/" + path.as_posix())
            if "FileManager/project.yml" not in archive.namelist():
                raise ValueError("no tracked project manifest in source package")
        pending.replace(output)
    finally:
        pending.unlink(missing_ok=True)
    return output


if __name__ == "__main__":
    print(package(Path(__file__).resolve().parents[1]))
