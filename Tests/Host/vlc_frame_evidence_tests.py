"""Pure offline controls for the exact bytes libVLC feeds the host evidence probes."""
import ctypes as C
import unittest
from vlc_frame_evidence import RV32Frames, rgb_only, rgb_peak

class Frames(unittest.TestCase):
    def test_opaque_black_not_bright_alpha(self):
        self.assertEqual(rgb_only(bytes([0, 0, 0, 255] * 7)), bytes(21))
        self.assertEqual(rgb_peak(bytes([0, 0, 0, 255] * 7)), 0)
        self.assertEqual(rgb_peak(bytes([20, 1, 3, 0, 4, 211, 8, 255])), 211)
        self.assertEqual(rgb_only(bytes([3, 1, 2, 15])), rgb_only(bytes([3, 1, 2, 255])))
        for partial in (b"", b"xy", b"12345"):
            with self.assertRaises(ValueError): rgb_only(partial)

    def test_keep_each_picture_even_if_reordered_or_buffer_recycled(self):
        seen = []
        probe = RV32Frames(1, rgb_only, lambda t, v: seen.append((t, v)))
        P = C.c_void_p
        lock, unlock, show = probe.bind(C.CFUNCTYPE(P, P, C.POINTER(P)), C.CFUNCTYPE(None, P, P, C.POINTER(P)), C.CFUNCTYPE(None, P, P))
        def fill(data):
            plane=(P * 1)(); token=lock(None,plane)
            C.memmove(plane[0], bytes(data), 4)
            return token,plane
        a,pa=fill([0,0,0,255]); b,pb=fill([222,111,10,99])
        self.assertNotEqual(pa[0],pb[0])
        unlock(None,a,pa); c,pc=fill([26,34,42,0])
        self.assertEqual(pa[0], pc[0])
        unlock(None,b,pb); unlock(None,c,pc)
        for token in (b,a,c): show(None,token)
        probe.check()
        self.assertEqual([v for _,v in seen], [bytes((222,111,10)), bytes(3),bytes((26,34,42))])
        self.assertEqual([t for t,_ in seen], sorted(t for t,_ in seen))

    def test_no_conflation_after_eviction_or_duplicate_callbacks(self):
        p=RV32Frames(1,rgb_peak,lambda t,v:None,limit=1)
        plane=(C.c_void_p*1)()
        a=p.lock(None,plane); p.unlock(None,a,plane)
        b=p.lock(None,plane); p.unlock(None,b,plane)
        p.display(None,a)
        with self.assertRaisesRegex(RuntimeError,"without its decoded picture"): p.check()
        p=RV32Frames(1, rgb_peak, lambda t,v:None)
        p.unlock(None,999,plane)
        with self.assertRaisesRegex(RuntimeError,"unknown decode token"): p.check()

    def test_bad_sample_or_sink_fails_evidence(self):
        def no(*_): raise ValueError("failed to inspect")
        for fn,sink in ((no,no),(rgb_peak,no)):
            p=RV32Frames(1,fn,sink)
            plane=(C.c_void_p*1)()
            token=p.lock(None,plane); p.unlock(None,token,plane)
            if fn is rgb_peak: p.display(None,token)
            with self.assertRaisesRegex(RuntimeError,"failed to inspect"): p.check()

if __name__=="__main__": unittest.main()
