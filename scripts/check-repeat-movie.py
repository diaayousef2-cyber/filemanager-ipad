#!/usr/bin/env python3
"""Verify the real repeat source on Windows/macOS/Linux with Swift and FFmpeg."""
if not __debug__:
    raise SystemExit("This test requires Python assertions. Disable -O/PYTHONOPTIMIZE.")
from pathlib import Path
import json
import sys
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

def packet_parity(original, repeated, passes, selection=None):
    def read(path):
        command = ["ffprobe", "-v", "error", "-fflags", "+nofillin"]
        if selection is not None:
            command += ["-select_streams", selection]
        return json.loads(subprocess.check_output(command + [
            "-show_packets", "-show_streams", "-show_data_hash", "sha256", "-show_entries",
            "packet=stream_index,pts,dts,size,data_hash,flags:stream=index,codec_name,time_base,duration_ts",
            "-of", "json", str(path)]))
    a, b = read(original), read(repeated)
    assert len(a["streams"]) == len(b["streams"])
    for old, new in zip(a["streams"], b["streams"]):
        assert old["codec_name"] == new["codec_name"] and old["time_base"] == new["time_base"]
        period = old["duration_ts"]
        assert new["duration_ts"] == passes * period
        source = [p for p in a["packets"] if p["stream_index"] == old["index"]]
        output = [p for p in b["packets"] if p["stream_index"] == new["index"]]
        assert source and len(output) == len(source) * passes
        # Compare source PTS/DTS in integer track ticks. Some demuxers guess duration from
        # current nominal FPS for reordered VFR; the actual source sample clock is the oracle.
        for i, packet in enumerate(output):
            expected = source[i % len(source)]
            for key in ["size", "flags", "data_hash"]:
                assert packet[key] == expected[key], (old["codec_name"], i, key)
            for key in ["pts", "dts"]:
                assert packet[key] == expected[key] + period * (i // len(source)), (old["codec_name"], i, key)
        print(f'{len(output)} {old["codec_name"]} sample bytes, PTS and DTS match every pass')

def decoded_audio(path):
    return subprocess.check_output(["ffmpeg", "-v", "error", "-i", str(path), "-map", "0:a:0",
                                    "-f", "s16le", "-"])

with tempfile.TemporaryDirectory(prefix="fm-repeat-check-") as tmp:
    temp = Path(tmp)
    exe = temp / "check.exe"
    repeat, muted, hevc = temp / "repeat.mp4", temp / "muted.mp4", temp / "hevc.mp4"
    subprocess.run(["swiftc", "-O", "-D", "STANDALONE_REPEAT_CHECKS", str(SOURCE), str(SOURCE.with_name("RepeatMovie+MP4.swift")), str(PROBE), "-o", str(exe)], check=True)
    both, repeated_both = temp / "two-tracks.mov", temp / "repeated-two-tracks.mov"
    # Built-in MPEG-4 and PCM encoders keep the independent test free of optional codec builds.
    subprocess.run(["ffmpeg", "-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i", "testsrc2=s=96x64:r=24:d=2",
                    "-f", "lavfi", "-i", "sine=frequency=230:sample_rate=4000:duration=2", "-map", "0:v", "-map", "1:a",
                    "-c:v", "mpeg4", "-threads", "1", "-bf", "0", "-q:v", "5", "-c:a", "pcm_s16le", "-use_editlist", "0",
                    "-movflags", "+faststart", str(both)], check=True)
    short17 = FIXTURES / "clip-loop-hevc-17.mp4"
    pcm17, timed17 = temp / "one-pass.pcm", temp / "repeated-camera.mp4"
    # A camera-style 1.7 s HEVC sample with reordered frames, an AAC priming edit and timecode.
    # An independent decoder supplies presentation-trimmed PCM; AVAssetReader does that in-app.
    subprocess.run(["ffmpeg", "-v", "error", "-i", str(short17), "-map", "0:a:0", "-t", "1.7",
                    "-ac", "1", "-ar", "48000", "-f", "s16le", str(pcm17)], check=True)
    subprocess.run([str(exe), str(FIXTURES), str(repeat), str(muted), str(hevc), str(both), str(repeated_both),
                    str(pcm17), str(timed17)], check=True)
    if "--vlc-windows" in sys.argv:
        subprocess.run([sys.executable, str(ROOT / "scripts/check-vlc-frames.py"), str(timed17)], check=True)
    packet_parity(short17, timed17, 20, "v:0")
    check(short17, timed17, 30, 51)
    assert pcm17.stat().st_size == 81600 * 2
    assert decoded_audio(timed17) == pcm17.read_bytes() * 20
    print("1.7 s timecoded HEVC/AAC: 1020 frames and 1,632,000 decoded audio samples match across 20 passes.")
    packet_parity(both, repeated_both, 3)
    assert decoded(repeated_both) == decoded(both) * 3
    assert decoded_audio(repeated_both) == decoded_audio(both) * 3
    check(FIXTURES / "clip-loop-2s.mp4", repeat, 30, 60)
    check(FIXTURES / "clip-loop-fallback.mp4", muted, 12, 24)
    audio = subprocess.check_output(["ffprobe", "-v", "error", "-select_streams", "a",
                                     "-show_entries", "stream=index", "-of", "csv=p=0", str(muted)], text=True)
    assert not audio.strip()
    print("Muted repeat has no audio stream; original fixture remains untouched.")
    original = FIXTURES / "clip-loop-hevc-vfr.mp4"
    packet_parity(original, hevc, 20, "v:0")
    source, output = decoded(original), decoded(hevc)
    assert len(source) == 61 and output == source * 20
    p, q, period = timestamps(original), timestamps(hevc), 1.986953
    assert len(q) == len(p) * 20
    assert all(abs(t - (p[i % len(p)] + period * (i // len(p)))) < 0.000002 for i, t in enumerate(q))
    print("HEVC hvc1 400x720, 30.7003 fps VFR: 1220 identical frames and exact original presentation times.")
