#!/usr/bin/env python3
"""Download the filter lists and Public Suffix List bundled with the browser shield.

    python3 scripts/update-shield-lists.py            # refresh every list into App/Resources/Shield
    python3 scripts/update-shield-lists.py --check    # verify the bundled files against the manifest

Each list is fetched over HTTPS, bounded in size, checked to look like an Adblock Plus list, and written
with a manifest entry (version, size, SHA-256). The Public Suffix List is converted to ASCII
(internationalized suffixes in punycode, as URL hosts are) and stripped of comments.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import re
import sys
import urllib.parse
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
OUT = ROOT / "App/Resources/Shield"
LIMIT = 16 * 1024 * 1024

# id, title, summary, category, default, url
LISTS = [
    ("easylist", "EasyList", "Ads on international sites", "ads", True, "https://easylist.to/easylist/easylist.txt"),
    ("easyprivacy", "EasyPrivacy", "Trackers and analytics", "privacy", True, "https://easylist.to/easylist/easyprivacy.txt"),
    ("peterlowe", "Peter Lowe’s Ad and Tracking Servers", "Known ad and tracking hosts", "ads", True,
     "https://pgl.yoyo.org/adservers/serverlist.php?hostformat=adblockplus&showintro=1&mimetype=plaintext"),
    ("ublock-filters", "uBlock Filters", "Pop-unders, anti-adblock walls and hard-to-block ads", "ads", True,
     "https://ublockorigin.github.io/uAssets/filters/filters.txt"),
    ("ublock-badware", "uBlock Badware Risks", "Scam, malware and fake-download sites", "security", True,
     "https://ublockorigin.github.io/uAssets/filters/badware.txt"),
    ("ublock-privacy", "uBlock Privacy", "Extra tracker and fingerprinting protection", "privacy", True,
     "https://ublockorigin.github.io/uAssets/filters/privacy.txt"),
    ("ublock-unbreak", "uBlock Unbreak", "Fixes for sites the other lists break", "unbreak", True,
     "https://ublockorigin.github.io/uAssets/filters/unbreak.txt"),
    ("ublock-quick-fixes", "uBlock Quick Fixes", "Fast fixes for new anti-adblock walls and ad tricks", "unbreak", True,
     "https://ublockorigin.github.io/uAssets/filters/quick-fixes.txt"),
    ("antiadblock", "Adblock Warning Removal", "Messages asking to turn off the ad blocker", "ads", True,
     "https://easylist-downloads.adblockplus.org/antiadblockfilters.txt"),
    ("adguard-antiadblock", "AdGuard Anti-Adblock", "Fixes for websites that look for ad blockers", "ads", True,
     "https://raw.githubusercontent.com/AdguardTeam/AdguardFilters/master/BaseFilter/sections/antiadblock.txt"),
    ("liste-ar", "Liste AR", "Ads on Arabic-language sites", "regional", True,
     "https://easylist-downloads.adblockplus.org/Liste_AR.txt"),
    ("ublock-annoyances", "uBlock Annoyances", "Newsletter prompts, overlays and other nuisances", "annoyances", False,
     "https://ublockorigin.github.io/uAssets/filters/annoyances-others.txt"),
    ("easylist-cookie", "EasyList Cookie", "Cookie and consent banners", "annoyances", False,
     "https://secure.fanboy.co.nz/fanboy-cookiemonster.txt"),
]
PSL_URL = "https://publicsuffix.org/list/public_suffix_list.dat"


def fetch(url: str) -> bytes:
    request = urllib.request.Request(url, headers={"User-Agent": "FileManager-shield-update/1"})
    with urllib.request.urlopen(request, timeout=60) as response:
        data = response.read(LIMIT + 1)
    if len(data) > LIMIT:
        raise SystemExit(f"{url}: larger than {LIMIT} bytes")
    return data


INCLUDE = re.compile(r"^!#include[ \t]+([A-Za-z0-9._-]+)[ \t]*$", re.M)


def inline_includes(url: str, text: str, depth: int = 0) -> str:
    """Inline `!#include name` sublists (same server and folder) the way the app does (ShieldListIncludes)."""
    if depth >= 3 or "!#include " not in text:
        return text
    output = []
    for line in text.split("\n"):
        match = INCLUDE.match(line)
        if match and ".." not in match.group(1) and not match.group(1).startswith("."):
            name = match.group(1)
            sublist = urllib.parse.urljoin(url, name)
            if urllib.parse.urlparse(sublist).netloc == urllib.parse.urlparse(url).netloc:
                body = fetch(sublist).decode("utf-8", errors="replace").replace("\r\n", "\n")
                output.append(f"! >>> {name}\n{inline_includes(sublist, body, depth + 1)}\n! <<< {name}")
                print(f"  included {name}: {len(body):,} bytes")
                continue
        output.append(line)
    return "\n".join(output)


def validate_list(name: str, text: str) -> str:
    lines = [line.strip() for line in text.splitlines()]
    rules = [line for line in lines if line and not line.startswith("!") and not line.startswith("[")]
    if len(rules) < 50:
        raise SystemExit(f"{name}: only {len(rules)} rules; not a filter list")
    if text.lstrip().lower().startswith(("<!doctype", "<html")):
        raise SystemExit(f"{name}: received a web page")
    for header in ("! Version:", "! Last modified:", "!Last modified:", "! Updated:"):
        for line in lines[:60]:
            if line.startswith(header):
                return line.split(":", 1)[1].strip()
    return datetime.now(timezone.utc).strftime("%Y-%m-%d")


def suffix_list(text: str) -> str:
    rules, skipped = [], 0
    for raw in text.splitlines():
        line = raw.strip().split()[0] if raw.strip() else ""
        if not line or line.startswith("//"):
            continue
        prefix = ""
        if line.startswith("!") or line.startswith("*."):
            prefix, line = (line[0], line[1:]) if line.startswith("!") else ("*.", line[2:])
        try:
            ascii_rule = ".".join(label.encode("idna").decode("ascii") if not label.isascii() else label for label in line.split("."))
        except UnicodeError:
            skipped += 1
            continue
        rules.append(prefix + ascii_rule.lower())
    if len(rules) < 5000:
        raise SystemExit("public suffix list: too few rules")
    print(f"public suffix list: {len(rules)} rules, {skipped} skipped")
    return "\n".join(rules) + "\n"


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    manifest_path = OUT / "manifest.json"
    if args.check:
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        for entry in manifest["lists"] + [manifest["suffixes"]]:
            if not entry["file"]:  # Not bundled yet: the app downloads it on first use.
                continue
            data = (OUT / entry["file"]).read_bytes()
            if hashlib.sha256(data).hexdigest() != entry["sha256"]:
                print(f"{entry['file']}: checksum mismatch")
                return 1
        print("bundled shield data matches the manifest")
        return 0
    OUT.mkdir(parents=True, exist_ok=True)
    entries = []
    for identifier, title, summary, category, default, url in LISTS:
        data = fetch(url)
        text = data.decode("utf-8", errors="replace").replace("\r\n", "\n")
        version = validate_list(identifier, text)
        text = inline_includes(url, text)
        encoded = text.encode("utf-8")
        (OUT / f"{identifier}.txt").write_bytes(encoded)
        entries.append({"id": identifier, "title": title, "summary": summary, "category": category, "default": default,
                        "url": url, "file": f"{identifier}.txt", "version": version, "bytes": len(encoded),
                        "sha256": hashlib.sha256(encoded).hexdigest()})
        print(f"{identifier}: {len(encoded):,} bytes, version {version}")
    suffixes = suffix_list(fetch(PSL_URL).decode("utf-8")).encode("utf-8")
    (OUT / "public_suffix_list.txt").write_bytes(suffixes)
    manifest = {"generated": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"), "lists": entries,
                "suffixes": {"file": "public_suffix_list.txt", "bytes": len(suffixes), "sha256": hashlib.sha256(suffixes).hexdigest()}}
    manifest_path.write_text(json.dumps(manifest, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    return 0


if __name__ == "__main__":
    sys.exit(main())
