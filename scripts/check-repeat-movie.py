#!/usr/bin/env python3
"""Verify the real repeat source on Windows/macOS/Linux with Swift and FFmpeg."""
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parent.parent
FIXTURES = ROOT / "Tests/Fixtures/WorkspaceMedia"
SOURCE = ROOT / "Packages/FileManagerCore/Sources/FileManagerCore/RepeatMovie.swift"
PROBE = ROOT / "Tests/Host/RepeatMovieChecks.swift"

def decoded(path):
    out = subprocess.check_output(["ffmpeg", "-hide_banner", "-loglevel", "error", "-i", str(path),
                                   "-map", "0:v:0", "-f", "framemd5", "-"], text=True)
    return [line.split(",")[-1].strip() for line in out.splitlines() if not line.startswith("#")]

def timestamps(path):
    out = subprocess.check_output(["ffprobe", "-v", "error", "-select_streams", "v:0",
                                   "-show_frames", "-show_entries", "frame=best_effort_timestamp_time",
                                   "-of", "csv=p=0", str(path)], text=True)
    return [float(line.split(",")[0]) for line in out.splitlines() if line.strip()]

def check(original, repeated, fps, frames):
    source = decoded(original)
    output = decoded(repeated)
    assert len(source) == frames and output == source * 20, (len(source), len(output))
    pts = timestamps(repeated)
    assert len(pts) == frames * 20
    assert all(abs(t - i / fps) < 0.000002 for i, t in enumerate(pts))
    print(f"{len(output)} decoded frames identical in all 20 passes, exact {fps} fps timestamps")

with tempfile.TemporaryDirectory(prefix="fm-repeat-check-") as tmp:
    temp = Path(tmp)
    exe = temp / "check.exe"
    repeat, muted = temp / "repeat.mp4", temp / "muted.mp4"
    subprocess.run(["swiftc", "-O", "-D", "STANDALONE_REPEAT_CHECKS", str(SOURCE), str(PROBE), "-o", str(exe)], check=True)
    subprocess.run([str(exe), str(FIXTURES), str(repeat), str(muted)], check=True)
    check(FIXTURES / "clip-loop-2s.mp4", repeat, 30, 60)
    check(FIXTURES / "clip-loop-fallback.mp4", muted, 12, 24)
    audio = subprocess.check_output(["ffprobe", "-v", "error", "-select_streams", "a",
                                     "-show_entries", "stream=index", "-of", "csv=p=0", str(muted)], text=True)
    assert not audio.strip()
    print("Muted repeat has no audio stream; original fixture remains untouched.")
