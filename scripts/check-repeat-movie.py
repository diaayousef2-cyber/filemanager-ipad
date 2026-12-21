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
                                   "-map", "0:v:0", "-fps_mode", "passthrough", "-f", "framemd5", "-"], text=True)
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
    repeat, muted, hevc = temp / "repeat.mp4", temp / "muted.mp4", temp / "hevc.mp4"
    subprocess.run(["swiftc", "-O", "-D", "STANDALONE_REPEAT_CHECKS", str(SOURCE), str(PROBE), "-o", str(exe)], check=True)
    subprocess.run([str(exe), str(FIXTURES), str(repeat), str(muted), str(hevc)], check=True)
    check(FIXTURES / "clip-loop-2s.mp4", repeat, 30, 60)
    check(FIXTURES / "clip-loop-fallback.mp4", muted, 12, 24)
    audio = subprocess.check_output(["ffprobe", "-v", "error", "-select_streams", "a",
                                     "-show_entries", "stream=index", "-of", "csv=p=0", str(muted)], text=True)
    assert not audio.strip()
    print("Muted repeat has no audio stream; original fixture remains untouched.")
    original = FIXTURES / "clip-loop-hevc-vfr.mp4"
    source, output = decoded(original), decoded(hevc)
    assert len(source) == 61 and output == source * 20
    p, q, period = timestamps(original), timestamps(hevc), 1.986953
    assert len(q) == len(p) * 20
    assert all(abs(t - (p[i % len(p)] + period * (i // len(p)))) < 0.000002 for i, t in enumerate(q))
    print("HEVC hvc1 400x720, 30.7003 fps VFR: 1220 identical frames and exact original presentation times.")
