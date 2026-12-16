"""Create a portable source handoff, excluding tools, caches and local build state."""
from pathlib import Path
import zipfile

root = Path(__file__).resolve().parents[1]
output = root / "build/FileManager-source.zip"
output.parent.mkdir(exist_ok=True)
entries = [root / "README.md", root / "project.yml", root / ".gitignore"]
for directory in ("App", "Packages", "Tests", "scripts", "docs", "WindowsRecovery", ".github"):
    entries.extend(p for p in (root / directory).rglob("*") if p.is_file() and not any(part in (".build", "__pycache__") for part in p.parts))
with zipfile.ZipFile(output, "w", zipfile.ZIP_DEFLATED, compresslevel=9) as archive:
    for path in sorted(entries):
        archive.write(path, "FileManager/" + path.relative_to(root).as_posix())
print(output)
