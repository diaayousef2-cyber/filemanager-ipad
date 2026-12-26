#!/usr/bin/env python3
"""Loops VLC cannot play as one endless file: a second player waits at the loop's start and takes over.

Runs the app's own plan (PlaybackController+VLCLoops.swift) on real libVLC: the next player is opened at
the loop's start with :start-time and :start-paused, started a moment before the turn, and shown in the
instant the last picture of the front one is over. Every picture either player shows is timed; what a
person would see is the front player's pictures up to the turn, then the next one's. Beside it, as the
comparison: one player that seeks back, which is what the app did before.

This is desktop libVLC 3 with software decoding. It shows that the plan leaves no gap, not how the iPad's
VLCKit 4 and its hardware decoders keep it. Three defects of libVLC 3 that the sources of VLC 4 do not have limit
what can be tried here:
- paused, it has its output ready but draws only when it runs, and opened paused at a file's start it prepares
  little (AVI) or nothing (MP4, MKV: 0.14 s until the first picture); VLC 4 buffers before it pauses;
- a speed other than 1 meets a start time badly: slow, it waits start * (1 / speed - 1) seconds; fast, it shows
  pictures from before the start. Everything here runs at normal speed;
- a transport stream opened paused plays its first second in slow motion. Not tried; short ones are repeated as
  one file anyway (check-short-loops.py).

    python Tests/Host/check-loop-handoff.py [name...]
"""
if not __debug__:
    raise SystemExit("This test requires Python assertions. Disable -O/PYTHONOPTIMIZE.")
from vlc_frame_evidence import RV32Frames, rgb_only
import ctypes as C, os, subprocess, sys, tempfile, threading, time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

VIDEO = "testsrc2=s=640x360:r=30:d={}"
X264 = "-c:v libx264 -pix_fmt yuv420p -preset veryfast".split()
def make(length, video, *rest): return ["-f", "lavfi", "-i", VIDEO.format(length), "-f", "lavfi", "-i", f"sine=frequency=330:duration={length}", *video, *rest]
# name: how the file is made, the loop's start and end, speed.
CASES = {
    "long-ab.mp4": (make(40, X264, "-g", "250", "-bf", "3", "-c:a", "aac"), 7.3, 10.3, 1),
    "long-ab-short.mp4": (make(40, X264, "-g", "250", "-c:a", "aac"), 11.1, 12.1, 1),
    "whole.avi": (make(4, ["-c:v", "mpeg4", "-q:v", "5"], "-c:a", "mp3"), 0, 4, 1),
    "ab.mkv": (make(20, X264, "-g", "120", "-c:a", "aac"), 5.2, 7.7, 1),
    "ab-vp9.webm": (make(12, "-c:v libvpx-vp9 -deadline realtime -cpu-used 8 -b:v 500k -g 128".split(), "-c:a", "libopus"), 4.4, 6.4, 1),
}

class VLC:
    def __init__(self):
        folder = Path(os.environ["ProgramFiles"]) / "VideoLAN/VLC"
        self.keep = os.add_dll_directory(str(folder)); os.environ["VLC_PLUGIN_PATH"] = str(folder / "plugins")
        self.lib = C.CDLL(str(folder / "libvlc.dll")); P, S = C.c_void_p, C.c_char_p
        def api(name, out, *args):
            f = getattr(self.lib, name); f.restype = out; f.argtypes = list(args); setattr(self, name.replace("libvlc_", ""), f)
        api("libvlc_new", P, C.c_int, C.POINTER(S)); api("libvlc_media_new_path", P, P, S); api("libvlc_media_add_option", None, P, S)
        api("libvlc_media_player_new_from_media", P, P); api("libvlc_media_player_play", C.c_int, P); api("libvlc_media_player_stop", None, P)
        api("libvlc_media_player_set_pause", None, P, C.c_int); api("libvlc_media_player_get_time", C.c_int64, P); api("libvlc_media_player_set_time", None, P, C.c_int64)
        api("libvlc_media_player_get_state", C.c_int, P); api("libvlc_media_player_set_rate", C.c_int, P, C.c_float); api("libvlc_media_player_has_vout", C.c_uint, P)
        api("libvlc_media_release", None, P); api("libvlc_media_player_release", None, P); api("libvlc_release", None, P)
        self.LOCK, self.UNLOCK, self.SHOW = C.CFUNCTYPE(P, P, C.POINTER(P)), C.CFUNCTYPE(None, P, P, C.POINTER(P)), C.CFUNCTYPE(None, P, P)
        api("libvlc_video_set_callbacks", None, P, self.LOCK, self.UNLOCK, self.SHOW, P); api("libvlc_video_set_format", None, P, S, C.c_uint, C.c_uint, C.c_uint)
        options = [b"--intf=dummy", b"--no-osd", b"--avcodec-hw=none", b"--aout=dummy", b"--quiet", b"--no-video-title-show"]
        self.instance = self.new(len(options), (S * len(options))(*options))
        if not self.instance: raise RuntimeError("libVLC instance creation failed")

class Player:
    SIDE = 48
    alive = []   # VLC's threads go on calling a player's functions for a moment after it is let go
    def __init__(self, vlc, path, start, paused, rate):
        self.vlc, self.seen, self.begun = vlc, [], time.perf_counter(); self.alive.append(self)
        media = vlc.media_new_path(vlc.instance, str(path).encode())
        if not media: raise RuntimeError("libVLC could not open the test fixture")
        if start: vlc.media_add_option(media, f":start-time={start:.3f}".encode())
        if paused: vlc.media_add_option(media, b":start-paused")
        self.player = vlc.media_player_new_from_media(media)
        vlc.media_release(media)
        if not self.player: raise RuntimeError("libVLC player creation failed")
        self.closed = None
        self.frames = RV32Frames(self.SIDE * self.SIDE, rgb_only, lambda when, bgr: self.seen.append((when, bgr)))
        self.calls = self.frames.bind(vlc.LOCK, vlc.UNLOCK, vlc.SHOW)
        vlc.video_set_callbacks(self.player, *self.calls, None); vlc.video_set_format(self.player, b"RV32", self.SIDE, self.SIDE, self.SIDE * 4)
        if vlc.media_player_set_rate(self.player, rate) != 0 or vlc.media_player_play(self.player) != 0:
            raise RuntimeError("libVLC rejected the requested playback")
    def ready(self):
        """Paused with its output there. Some containers prepare none in libVLC 3 until they run: they get going later."""
        return self.vlc.media_player_get_state(self.player) == 4 and (self.vlc.media_player_has_vout(self.player) > 0 or time.perf_counter() - self.begun > 0.6)
    def pause(self, value): self.vlc.media_player_set_pause(self.player, 1 if value else 0)
    def close(self):
        if self.closed is None:
            def finish():
                self.vlc.media_player_stop(self.player)
                self.vlc.media_player_release(self.player)
            self.closed = threading.Thread(target=finish, daemon=True)
            self.closed.start()
    def finish(self):
        self.close()
        self.closed.join(8)
        if self.closed.is_alive(): raise RuntimeError("libVLC player did not stop")
        self.frames.check()

def wait(done, limit):
    end = time.perf_counter() + limit
    while not done() and time.perf_counter() < end: time.sleep(0.001)
    return done()
def until(at):
    while (left := at - time.perf_counter()) > 0: time.sleep(max(0, left - 0.001) if left > 0.003 else 0)

def handoff(vlc, path, known, start, end, rate, turns=5):
    """The app's plan, with its way of learning how long a file takes to get going (LoopTiming.restart). Returns the pictures a person sees and the moments of the turns."""
    pass_, latency, cost = (end - start) / rate, 0.045, []
    front = Player(vlc, path, start, True, rate)
    assert wait(front.ready, 8), "did not open"
    def spare():
        p = Player(vlc, path, start, True, rate); return p
    shown, cuts, held = [], [], 0
    def place(player, at):
        """Where in the file `player` is at `at`, by the picture it shows (the app asks VLC's clock)."""
        last = [s for s in player.seen if s[0] <= at][-1]
        return nearest(last[1], known, round((start + (at - go) * rate) * 30), 60) / 30 + (at - last[0]) * rate
    def learn(known_, measured):
        if not -0.2 <= measured <= 1.5: return known_
        measured = max(0, measured); return measured if measured > known_ + 0.1 else known_ + (measured - known_) * 0.25
    front.pause(False); go = time.perf_counter()
    waiting = spare(); front.begun = go
    for _ in range(turns):
        # Timed from where the player in front is, well into its pass.
        until(front.begun + min(1, pass_ * 0.5)); now = time.perf_counter(); go = front.begun; at = place(front, now)
        latency = learn(latency, now - go - (at - start) / rate)
        due = now + (end - at) / rate - 0.5 / 30 / max(rate, 1)
        lead = min(latency, pass_ * (0.8 if latency > 0.2 else 0.25))
        opened = wait(waiting.ready, max(0, due - time.perf_counter()))
        if not opened:
            front.pause(True); held += 1
            assert wait(waiting.ready, 8), "never ready"
        else:
            until(due - lead)
        go = time.perf_counter(); waiting.pause(False)
        if opened: until(due)
        cut = time.perf_counter()
        shown += [s for s in front.seen if s[0] < cut]; cuts.append(cut)
        old, front = front, waiting; front.begun = go
        # Drawn behind the front one before the turn: what one sees in the instant of the turn.
        early = [s for s in front.seen if s[0] < cut]
        if early: shown.append((cut, early[-1][1]))
        front.seen = [s for s in front.seen if s[0] >= cut]
        old.pause(True); time.sleep(min(0.15, pass_ * 0.08)); old.close()
        waiting = spare()
    time.sleep(min(0.4, pass_ / 3)); shown += front.seen
    front.close(); waiting.close()
    return shown, cuts, held

def rewind(vlc, path, start, end, rate, turns=4):
    """One player that goes back by a seek at the loop's end."""
    p = Player(vlc, path, start, True, rate); assert wait(p.ready, 8)
    p.pause(False); cuts, pass_ = [], (end - start) / rate
    lost, due = 0, time.perf_counter() + pass_ - 0.02
    for _ in range(turns):
        until(due); cuts.append(time.perf_counter())
        if vlc.media_player_get_state(p.player) == 6:   # it had reached its end: opened again
            lost += 1; vlc.media_player_stop(p.player); vlc.media_player_play(p.player)
        else: vlc.media_player_set_time(p.player, int(start * 1000) if start else 0)
        n = len(p.seen); wait(lambda: len(p.seen) > n + 1, 3)
        due = time.perf_counter() + pass_ - 0.05
    time.sleep(0.3); p.close()
    return p.seen, cuts, lost

def gaps(shown, cuts):
    """The longest time without a new picture, at the turns and elsewhere."""
    cuts = cuts[1:]
    # Two equal pictures after each other are one picture shown longer.
    fresh = [shown[0]] + [b for a, b in zip(shown, shown[1:]) if b[1] != a[1]]
    steps = [(b[0] - a[0], a[0], b[0]) for a, b in zip(fresh, fresh[1:])]
    near = lambda a, b: any(a <= c + 0.6 and b >= c - 0.05 for c in cuts)   # a decoder may stall a little after it was sent back
    turn = [s for s, a, b in steps if near(a, b)]
    rest = sorted(s for s, a, b in steps if not near(a, b))
    assert len(rest) > 5 and len(turn) >= len(cuts), f"only {len(shown)} pictures"
    return max(turn) * 1000, rest[len(rest) // 2] * 1000, rest[int(len(rest) * 0.98)] * 1000

def frames(path):
    """The file's own pictures at the size compared here."""
    side = Player.SIDE
    raw = subprocess.run(["ffmpeg", "-v", "error", "-i", str(path), "-map", "0:v:0", "-vf", f"scale={side}:{side}:flags=area", "-pix_fmt", "bgr24", "-f", "rawvideo", "-"], check=True, capture_output=True).stdout
    size = side * side * 3
    return [raw[i:i + size] for i in range(0, len(raw), size)]

def nearest(picture, known, around, reach=12):
    """Which of the file's pictures this is, looked for near `around`."""
    def off(n): return sum(abs(a - b) for a, b in zip(picture[::7], known[n][::7]))
    return min(range(max(0, min(len(known) - 1, around) - reach), min(len(known), around + reach + 1)), key=off)

def child(path, start, end, rate):
    vlc = VLC(); known = frames(path)
    for name, plan in (("handoff", handoff), ("seek", rewind)):
        shown, cuts, extra = plan(vlc, path, known, start, end, rate) if plan is handoff else plan(vlc, path, start, end, rate)
        for player in Player.alive: player.finish()
        Player.alive.clear()
        turn, usual, late = gaps(shown, cuts)
        # The picture before a turn is the loop's last one, the one after it its first.
        missed = 0
        if name == "handoff":
            # (The first turn of a file that is slow to get going comes before that is known.)
            for cut in cuts[1:]:
                before, after = [p for t, p in shown if t < cut][-1], next(p for t, p in shown if t >= cut)
                missed = max(missed, abs(nearest(before, known, round(end * 30) - 1) - (round(end * 30) - 1)), abs(nearest(after, known, round(start * 30)) - round(start * 30)))
        print(name, f"{turn:.0f}", f"{usual:.0f}", f"{late:.0f}", extra, sum(1 for _, p in shown if max(p) < 24), missed)
    vlc.release(vlc.instance)

def main():
    if sys.argv[1:2] == ["--child"]: return child(Path(sys.argv[2]), *map(float, sys.argv[3:6]))
    if os.name != "nt" or not (Path(os.environ["ProgramFiles"]) / "VideoLAN/VLC/libvlc.dll").exists():
        print("libVLC is not installed here: nothing checked."); return
    chosen = {n: CASES[n] for n in (sys.argv[1:] or CASES)}
    with tempfile.TemporaryDirectory(prefix="fm-loop-handoff-") as scratch:
        work = Path(scratch)
        with ThreadPoolExecutor(6) as pool:
            list(pool.map(lambda i: subprocess.run(["ffmpeg", "-y", "-v", "error", *i[1][0], str(work / i[0])], check=True), chosen.items()))
        def one(item):
            name, (_, start, end, rate) = item
            r = subprocess.run([sys.executable, __file__, "--child", str(work / name), str(start), str(end), str(rate)], capture_output=True, text=True, timeout=180)
            return name, rate, r.returncode, r.stdout.splitlines(), r.stderr[-300:]
        failed = []
        with ThreadPoolExecutor(2) as pool:
            for name, rate, status, lines, error in pool.map(one, chosen.items()):
                if status or len(lines) != 2 or {l.split()[0] for l in lines if l.strip()} != {"handoff", "seek"}: failed.append(name); print(f"{name}: no result. {error}"); continue
                for line in lines:
                    plan, turn, usual, late, extra, black, missed = line.split()
                    note = f"held {extra} of 5 turns, at most {missed} pictures off A or B" if plan == "handoff" else f"output lost {extra}x"
                    print(f"{name:18} {plan:8} longest without a new picture at a turn {turn:>4} ms (usually {usual} ms, 98% under {late} ms), {note}, black {black}")
                    # A turn may cost one picture of the clip's own rhythm plus this desktop's timer.
                    if plan == "handoff" and (float(turn) > max(2 * float(usual), float(late)) + 25 or int(black) or int(extra) or int(missed) > max(2, rate * 2)): failed.append(name)
        if failed: sys.exit(f"FAILED {failed}")
        print(f"LOOP_HANDOFF {len(chosen)} loops: no gap at a turn, no lost output, no black picture.")

if __name__ == "__main__": main()
