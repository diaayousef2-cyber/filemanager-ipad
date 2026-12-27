"""Decode and seek a movie actually published by DownloadCenter, independently of its muxer.

Run after building the host download executable:
    python Tests/Host/check_download_seeks.py --binary /path/to/DownloadChecks
Needs ffmpeg and ffprobe, local synthetic fixtures only. Never touches a user's library.
"""
if not __debug__:
    raise SystemExit("This test requires Python assertions. Disable -O/PYTHONOPTIMIZE.")

import argparse
from bisect import bisect_left
from decimal import Decimal
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory

HERE = Path(__file__).resolve().parent
STREAMS = HERE.parent / "Fixtures" / "Streams"


def checked(args, env=None):
    run = subprocess.run([str(x) for x in args], capture_output=True, env=env, timeout=90)
    if run.returncode:
        raise RuntimeError(f"{Path(args[0]).name} failed ({run.returncode}): {(run.stderr + run.stdout)[-3500:].decode('utf-8','replace')}")
    return run.stdout


def verify(movie, ffmpeg, ffprobe):
    def probe(*options):
        return json.loads(checked([ffprobe, "-v", "error", *options, "-of", "json", movie]))
    def decode(input_opts, output_opts):
        return checked([ffmpeg, "-nostdin", "-hide_banner", "-loglevel", "error", "-threads", "1",
                        *input_opts, "-i", movie, *output_opts, "pipe:1"])
    metadata = probe("-show_entries", "stream=index,codec_type,codec_name,width,height:format=start_time,duration")
    kinds = {s["codec_type"]: s for s in metadata["streams"]}
    assert {"audio", "video", "subtitle"} <= kinds.keys(), metadata
    origin = Decimal(metadata["format"].get("start_time", "0"))
    times = [Decimal(f["best_effort_timestamp_time"]) - origin for f in probe(
        "-select_streams", "v:0", "-show_frames", "-show_entries", "frame=best_effort_timestamp_time")["frames"]]
    # Both video renditions in generate-a10.sh's master fixture are 4 s at 30 fps.
    # Deriving the late seek only from a shortened output would validate its own truncation.
    assert len(times) == 120 and times == sorted(times), f"Expected all 120 fixture frames in order, got {len(times)}"
    def hashes(seek=None):
        opts = ["-map", "0:v:0", "-an", "-sn", "-threads", "1", "-fps_mode", "passthrough"]
        if seek is not None:
            opts += ["-frames:v", "1"]
        encoded = decode([] if seek is None else ["-ss", str(seek)], opts + ["-pix_fmt", "yuv420p", "-f", "framehash", "-hash", "sha256"])
        return [line.rsplit(",", 1)[-1].strip() for line in encoded.decode("ascii").splitlines() if line and not line.startswith("#")]
    full = hashes()
    assert len(full) == len(times) and len(set(full)) > 2
    text = decode([], ["-map", "0:s:0", "-f", "srt"]).decode("utf-8")
    assert "Line 0" in text and "Line 1" in text, text
    print(f"{movie.name}: SHA-256 {hashlib.sha256(movie.read_bytes()).hexdigest()}, {metadata['format']['duration']} s; "
          f"{kinds['video']['codec_name']} {kinds['video']['width']}x{kinds['video']['height']}, "
          f"{kinds['audio']['codec_name']}, {kinds['subtitle']['codec_name']}; {len(full)} decoded video frames, captions decoded")
    points = [Decimal(0)] + [(times[i-1] + times[i]) / 2 for i in (len(times)//2, len(times)-3)]
    for t in points:
        idx = bisect_left(times, t)
        actual = hashes(t)
        assert actual == [full[idx]], f"At {t}s sought {actual}; full sequential decode frame {idx}: {full[idx]}"
        audio = decode(["-ss", str(t)], ["-map", "0:a:0", "-vn", "-sn", "-t", "0.05", "-f", "s16le"])
        assert len(audio) >= 200, (t, len(audio))
        print(f"seek {t}s -> exact decoded frame {idx} SHA-256 {actual[0]}, {len(audio)} PCM bytes")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, required=True)
    args = parser.parse_args()
    binary = args.binary.resolve(strict=True)
    ffmpeg, ffprobe = shutil.which("ffmpeg"), shutil.which("ffprobe")
    if not ffmpeg or not ffprobe:
        raise RuntimeError("FFmpeg and FFprobe must be installed; no decode test was run.")
    # Restrict ‘streams’ to its one HLS multi-track case. The case also checks an external caption;
    # only the self-contained movie goes through the independent demux/decode/seek proof.
    with TemporaryDirectory(prefix="download-seek-") as dest:
        server = subprocess.Popen([sys.executable, str(HERE/"download_server.py"), "--streams", str(STREAMS)], stdout=subprocess.PIPE, text=True)
        try:
            port = int(server.stdout.readline())
            env = dict(os.environ, FM_SECTION="one file with subtitles", FM_KEEP_MOVIES=dest,
                       FM_STREAMS=str(STREAMS), FM_SERVER=f"http://127.0.0.1:{port}", PYTHONDONTWRITEBYTECODE="1")
            log = checked([binary, "0x5eed20261205", "1", "streams"], env).decode("utf-8", "replace")
            assert "DOWNLOAD_CHECKS passed" in log, log
            print(log.strip())
            verify(Path(dest)/"master.mp4", ffmpeg, ffprobe)
        finally:
            server.terminate()
            try:
                server.wait(timeout=5)
            except subprocess.TimeoutExpired:
                server.kill()
                server.wait()
            server.stdout.close()


if __name__ == "__main__":
    main()
