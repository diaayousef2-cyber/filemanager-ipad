#!/usr/bin/env python3
"""Moves Extractor/versions.json to the newest releases on PyPI (and, with --python, the newest build
of the same Python version). yt-dlp-ejs always follows the version yt-dlp asks for.

    python Extractor/scripts/update-versions.py [--python]
"""
import json
import re
import sys
import urllib.request
from pathlib import Path

FILE = Path(__file__).resolve().parents[1] / "versions.json"


def fetch(url):
    with urllib.request.urlopen(urllib.request.Request(url, headers={"User-Agent": "versions"}), timeout=60) as response:
        return json.load(response)


def main():
    wanted = json.loads(FILE.read_text(encoding="utf-8"))
    solver = None
    for name, item in wanted["packages"].items():
        exact = solver if name == "yt-dlp-ejs" else None
        info = fetch(f"https://pypi.org/pypi/{name}/{exact + '/' if exact else ''}json")
        if name == "yt-dlp":
            solver = next((found[1] for need in info["info"]["requires_dist"] if (found := re.match(r"yt-dlp-ejs==([\d.]+)", need))), None)
        wheel = next(file for file in info["urls"] if file["filename"].endswith("-none-any.whl"))
        print(f"{name:20} {item['version']} -> {info['info']['version']}")
        item.update(version=info["info"]["version"], file=wheel["filename"], sha256=wheel["digests"]["sha256"])
    if "--python" in sys.argv[1:]:
        line = wanted["python"]["tag"].split("-")[0]
        releases = fetch("https://api.github.com/repos/beeware/Python-Apple-support/releases?per_page=100")
        release = next(item for item in releases if item["tag_name"].startswith(line + "-") and not item["prerelease"])
        asset = next(item for item in release["assets"] if "-iOS-support" in item["name"])
        print(f"{'python':20} {wanted['python']['tag']} -> {release['tag_name']}")
        wanted["python"] = {"tag": release["tag_name"], "file": asset["name"], "sha256": asset["digest"].removeprefix("sha256:")}
    FILE.write_text(json.dumps(wanted, indent=2) + "\n", encoding="utf-8", newline="\n")


if __name__ == "__main__":
    main()
