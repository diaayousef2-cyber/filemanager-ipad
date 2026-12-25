#!/usr/bin/env python3
"""Short clips repeat without a cut: real encoders, real decoders.

Makes clips the way phones, sites and editors do (sound longer or shorter than the picture, reordered
pictures, odd frame rates, WebM/MKV, 0.5-10 s), builds the app's repeated file from each with the real
Swift source, and checks with FFmpeg that every pass has the same pictures at exactly the next times.
Where VLC is installed, libVLC then plays them and the pictures it shows are timed: no gap at a turn, no
lost video output. That is desktop libVLC with software decoding, not the iPad's VLCKit and hardware.

    python Tests/Host/check-short-loops.py [--no-vlc] [--keep FOLDER]
"""
import ctypes as C, os, subprocess, sys, tempfile, time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent
CORE = ROOT / "Packages/FileManagerCore/Sources/FileManagerCore"
PASSES = 6
SOURCES = ["RepeatMovie.swift", "RepeatMovie+Matroska.swift", "RepeatMovie+Remux.swift", "MP4Muxer.swift", "MP4Extras.swift", "Subtitles.swift", "TimeText.swift", "TSDemuxer.swift", "FragmentedMP4.swift", "MediaBytes.swift", "CodecConfig.swift"]
H264 = "-c:v libx264 -pix_fmt yuv420p -preset veryfast".split()

def lavfi(video, sound=None, tone=44100):
    args = ["-f", "lavfi", "-i", video]
    return args + (["-f", "lavfi", "-i", f"sine=frequency=330:sample_rate={tone}:duration={sound}"] if sound else [])
def test(rate="30", length=1.7, size="180x320"): return f"testsrc2=s={size}:r={rate}:d={length}"

CLIPS = {
    "equal.mp4": lavfi(test(), 1.7) + H264 + ["-bf", "3", "-c:a", "aac"],
    "sound-longer.mp4": lavfi(test(), 1.75) + H264 + ["-bf", "3", "-c:a", "aac"],
    "sound-shorter.mp4": lavfi(test(), 1.6) + H264 + ["-bf", "2", "-c:a", "aac"],
    "sound-much-longer.mp4": lavfi(test(), 2.4) + H264 + ["-c:a", "aac"],
    "sound-late.mp4": lavfi(test())[:4] + ["-itsoffset", "0.05"] + lavfi(test(), 1.6)[4:] + H264 + ["-c:a", "aac"],
    "no-edit-list.mp4": lavfi(test(), 1.7) + H264 + ["-bf", "3", "-c:a", "aac", "-use_editlist", "0"],
    "silent.mp4": lavfi(test()) + H264 + ["-bf", "3"],
    "half-second.mp4": lavfi(test(length=0.5), 0.5) + H264 + ["-c:a", "aac"],
    "six-seconds.mp4": lavfi(test(length=6), 6) + H264 + ["-c:a", "aac"],
    "ten-seconds.mp4": lavfi(test(length=10), 10.05) + H264 + ["-bf", "3", "-c:a", "aac"],
    "ntsc.mp4": lavfi(test("30000/1001"), 1.7) + H264 + ["-c:a", "aac"],
    "film.mp4": lavfi(test("24000/1001", 2.2), 2.2) + H264 + ["-c:a", "aac"],
    "sixty.mp4": lavfi(test("60", 1.3), 1.3, 48000) + H264 + ["-bf", "2", "-c:a", "aac"],
    "odd-rate.mov": lavfi(test("30.7003", 1.987), 2.0, 48000) + H264 + ["-c:a", "aac", "-timecode", "01:00:00:00"],
    "hevc.mov": lavfi(test(), 1.7) + "-c:v libx265 -tag:v hvc1 -pix_fmt yuv420p -x265-params log-level=none:bframes=3 -c:a aac".split(),
    "vp9.webm": lavfi(test(), 1.7) + "-c:v libvpx-vp9 -deadline realtime -b:v 300k -c:a libopus".split(),
    "vp9-silent.webm": lavfi(test()) + "-c:v libvpx-vp9 -deadline realtime -b:v 300k".split(),
    "transport.ts": lavfi(test(), 1.7) + H264 + ["-bf", "2", "-c:a", "aac"],
    "fragmented.mp4": lavfi(test(length=3), 3) + H264 + ["-g", "30", "-bf", "2", "-c:a", "aac", "-movflags", "frag_keyframe+empty_moov+default_base_moof"],
    "matroska.mkv": lavfi(test(), 1.7) + H264 + ["-bf", "3", "-c:a", "aac"],
}

def run(*args): return subprocess.run([str(a) for a in args], check=True, capture_output=True, text=True).stdout

def frames(path):
    out = run("ffmpeg", "-v", "error", "-i", path, "-map", "0:v:0", "-fps_mode", "passthrough", "-f", "framemd5", "-")
    return [line.split(",")[-1].strip() for line in out.splitlines() if not line.startswith("#")]

def times(path):
    out = run("ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries", "frame=best_effort_timestamp_time", "-of", "csv=p=0", path)
    return [float(line.split(",")[0]) for line in out.splitlines() if line.strip()]

def verify(name, clips, repeated, period):
    source, output = frames(clips / name), frames(repeated / name)
    assert output == source * PASSES, f"{name}: {len(source)} pictures, {len(output)} after {PASSES} passes"
    shown = times(repeated / name)
    first, tolerance = shown[:len(source)], 0.0011 if name.endswith(("webm", "mkv")) else 0.0001
    for index, at in enumerate(shown):
        expected = first[index % len(source)] + period * (index // len(source))
        assert abs(at - expected) < tolerance, f"{name}: picture {index} at {at}, expected {expected}"
    steps = [b - a for a, b in zip(shown, shown[1:])]
    turns = [steps[len(source) * n - 1] for n in range(1, PASSES)]
    # Only where the sound goes on much longer does the last picture stay for it.
    assert name == "sound-much-longer.mp4" or max(turns) <= max(steps[:len(source) - 1]) + 0.0015, f"{name}: {max(turns)} s at a turn"
    note = ""
    if not name.endswith(("webm", "mkv")) and "silent" not in name:
        pcm = subprocess.run(["ffmpeg", "-v", "error", "-i", str(repeated / name), "-map", "0:a:0", "-f", "s16le", "-"], check=True, capture_output=True).stdout
        assert abs(len(pcm) / 2 / 48000 - period * PASSES) < 0.001, f"{name}: {len(pcm) / 96000} s of sound"
        note = ", sound exactly as long"
    return f"{name}: {len(source)} pictures x{PASSES} identical, pass {period:.4f} s, step at a turn {max(turns) * 1000:.1f} ms (longest inside {max(steps[:len(source) - 1]) * 1000:.1f} ms){note}"

def vlc(path, period):
    """Child process: the moments libVLC shows a picture."""
    folder = Path(os.environ["ProgramFiles"]) / "VideoLAN/VLC"
    keep = os.add_dll_directory(str(folder)); os.environ["VLC_PLUGIN_PATH"] = str(folder / "plugins")
    lib = C.CDLL(str(folder / "libvlc.dll")); P, S = C.c_void_p, C.c_char_p
    def api(name, out, *args):
        f = getattr(lib, name); f.restype = out; f.argtypes = list(args); return f
    options = [b"--intf=dummy", b"--no-osd", b"--avcodec-hw=none", b"--aout=dummy", b"--quiet", b"--no-video-title-show"]
    instance = api("libvlc_new", P, C.c_int, C.POINTER(S))(len(options), (S * len(options))(*options))
    media = api("libvlc_media_new_path", P, P, S)(instance, str(path).encode())
    player = api("libvlc_media_player_new_from_media", P, P)(media)
    LOCK, UNLOCK, SHOW = C.CFUNCTYPE(P, P, C.POINTER(P)), C.CFUNCTYPE(None, P, P, C.POINTER(P)), C.CFUNCTYPE(None, P, P)
    side = 32; buffer = (C.c_ubyte * (side * side * 4))(); seen = []
    lock = LOCK(lambda _, planes: planes.__setitem__(0, C.addressof(buffer))); unlock = UNLOCK(lambda *_: None)
    show = SHOW(lambda *_: seen.append((time.perf_counter(), max(buffer))))
    api("libvlc_video_set_callbacks", None, P, LOCK, UNLOCK, SHOW, P)(player, lock, unlock, show, None)
    api("libvlc_video_set_format", None, P, S, C.c_uint, C.c_uint, C.c_uint)(player, b"RV32", side, side, side * 4)
    outputs, state = api("libvlc_media_player_has_vout", C.c_uint, P), api("libvlc_media_player_get_state", C.c_int, P)
    api("libvlc_media_player_play", C.c_int, P)(player)
    begun = time.perf_counter()
    while not seen and time.perf_counter() - begun < 8: time.sleep(0.005)
    lost, end = 0, time.perf_counter() + min(12, period * (PASSES - 0.5))
    while time.perf_counter() < end:
        if outputs(player) == 0 or state(player) != 3: lost += 1
        time.sleep(0.004)
    api("libvlc_media_player_stop", None, P)(player)
    gaps = sorted(((b[0] - a[0]) * 1000 for a, b in zip(seen, seen[1:])), reverse=True)
    black = sum(1 for _, level in seen if level < 24)
    print(f"{len(seen)} {gaps[0]:.0f} {gaps[len(gaps) // 2]:.0f} {lost} {black}")

def main():
    if "--vlc-child" in sys.argv: return vlc(Path(sys.argv[2]), float(sys.argv[3]))
    keep = Path(sys.argv[sys.argv.index("--keep") + 1]) if "--keep" in sys.argv else None
    with tempfile.TemporaryDirectory(prefix="fm-short-loops-") as scratch:
        work = keep or Path(scratch)
        clips, lengths, sound, repeated = (work / n for n in ("clips", "lengths", "sound", "repeated"))
        for folder in (clips, lengths, sound, repeated): folder.mkdir(parents=True, exist_ok=True)
        probe = work / "probe.exe"
        def make(item):
            name, args = item
            run("ffmpeg", "-y", "-v", "error", *args, clips / name)
            (lengths / (name + ".txt")).write_text(run("ffprobe", "-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", clips / name))
            # The decoded sound of the whole file with its edits, as AVAssetReader gives it in the app.
            subprocess.run(["ffmpeg", "-y", "-v", "quiet", "-i", str(clips / name), "-map", "0:a:0", "-ac", "1", "-ar", "48000",
                            "-af", "aresample=async=1:first_pts=0", "-f", "s16le", str(sound / (name + ".pcm"))])
        with ThreadPoolExecutor(6) as pool:
            build = pool.submit(run, "swiftc", "-parse-as-library", "-O", "-D", "SHORT_LOOP_PROBE", *(CORE / name for name in SOURCES),
                                ROOT / "Tests/Host/ShortLoopProbe.swift", "-o", probe)
            list(pool.map(make, CLIPS.items())); build.result()
            report = run(probe, clips, lengths, sound, repeated, PASSES)
            periods = {line.split()[1]: float(line.split()[5]) for line in report.splitlines() if line.startswith("OK")}
            missing = set(CLIPS) - set(periods)
            assert not missing, f"refused: {sorted(missing)}\n{report}"
            fuzz = pool.submit(run, probe, "--fuzz", clips, 1500)
            for line in pool.map(lambda name: verify(name, clips, repeated, periods[name]), CLIPS): print(line)
            print(fuzz.result().strip())
        if "--no-vlc" in sys.argv or os.name != "nt" or not (Path(os.environ["ProgramFiles"]) / "VideoLAN/VLC/libvlc.dll").exists():
            print("libVLC not checked here."); return
        def play(name): return name, run(sys.executable, __file__, "--vlc-child", repeated / name, periods[name]).split()
        with ThreadPoolExecutor(5) as pool: results = list(pool.map(play, [n for n in CLIPS]))
        failed = []
        for name, (count, longest, usual, lost, black) in results:
            print(f"libVLC {name}: {count} pictures, longest gap {longest} ms (usually {usual} ms), output lost {lost}, black {black}")
            # A turn must not stand out: at most one late picture of this desktop's own scheduling.
            if float(longest) > float(usual) * 2 + 45 or int(lost) or int(black): failed.append(name)
        assert not failed, failed
        print(f"SHORT_LOOPS {len(CLIPS)} clips, {PASSES} passes each: one continuous timeline, no gap, no lost output, no black picture.")

if __name__ == "__main__": main()
