"""Create a portable source handoff, excluding caches and local build state."""
from pathlib import Path
import zipfile

root = Path(__file__).resolve().parents[1]
output = root / "build/FileManager-source.zip"
output.parent.mkdir(exist_ok=True)
pending = output.with_suffix(".zip.pending")
entries = [root / "project.yml", root / ".gitignore"]
for optional in ("README.md", ".gitattributes"):
    if (root / optional).is_file():
        entries.append(root / optional)
# project.yml consumes both Extractor/App and Extractor/scripts at build time.
for directory in ("App", "Extractor", "Packages", "Tests", "scripts", "docs", "WindowsRecovery", ".github"):
    entries.extend(p for p in (root / directory).rglob("*")
                   if p.is_file() and not p.is_symlink()
                   and not any(part in (".build", "__pycache__") for part in p.relative_to(root).parts))
try:
    with zipfile.ZipFile(pending, "w", zipfile.ZIP_DEFLATED, compresslevel=6) as archive:
        for path in sorted(entries):
            archive.write(path, "FileManager/" + path.relative_to(root).as_posix())
    pending.replace(output)
finally:
    pending.unlink(missing_ok=True)
print(output)
