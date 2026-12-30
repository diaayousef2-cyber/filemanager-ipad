"""Independent desktop libVLC RV32 witness: match displays with the bytes of that exact decoded picture."""
import ctypes
from collections import OrderedDict
import threading
import time


def rgb_only(rv32):
    """Emit three color channels per pixel; the opaque/padding byte is not a pixel's brightness."""
    raw = memoryview(rv32).cast("B")
    if not raw or len(raw) % 4:
        raise ValueError("expected complete RV32 pixels")
    rgb = bytearray(3 * (len(raw) // 4))
    for i in range(3):
        rgb[i::3] = raw[i::4]
    return bytes(rgb)


def rgb_peak(rv32):
    return max(rgb_only(rv32))


class RV32Frames:
    """The lock token uniquely identifies one decode. Unlock freezes its sample before memory reuse.

    VLC can drop a decoded picture. Retire old unshown *samples* with a bound, but never silently
    substitute the next buffer for a late callback. A callback without a sample fails the witness.
    """
    def __init__(self, pixels, sample, shown, limit=256):
        self.length, self.sample, self.shown, self.limit = pixels * 4, sample, shown, limit
        self.next_id = 0
        self.active, self.free, self.pending = {}, [], OrderedDict()
        self.mutex, self.failure = threading.Lock(), None

    def lock(self, _, planes):
        with self.mutex:
            self.next_id += 1
            token = self.next_id
            buf = self.free.pop() if self.free else ctypes.create_string_buffer(self.length)
            self.active[token] = buf
            planes[0] = ctypes.addressof(buf)
            return token

    def unlock(self, _, token, planes):
        with self.mutex:
            buf = self.active.pop(token, None)
            if buf is None:
                self.failure = "unlock with unknown decode token"
                return
            try:
                value = self.sample(buf)
            except Exception as exc:
                self.failure = str(exc)
            else:
                if len(self.pending) >= self.limit:
                    self.pending.popitem(last=False)
                self.pending[token] = value
            if len(self.free) < 8:
                self.free.append(buf)

    def display(self, _, token):
        stamp = time.perf_counter()
        with self.mutex:
            if token not in self.pending:
                self.failure = "display without its decoded picture"
                return
            value = self.pending.pop(token)
        try:
            self.shown(stamp, value)
        except Exception as exc:
            self.failure = str(exc)

    def bind(self, lock, unlock, show):
        # Keep these function pointers alive for as long as libVLC may call them.
        self.callbacks = (lock(self.lock), unlock(self.unlock), show(self.display))
        return self.callbacks

    def check(self):
        if self.failure is not None:
            raise RuntimeError("untrustworthy libVLC frame evidence: " + self.failure)
