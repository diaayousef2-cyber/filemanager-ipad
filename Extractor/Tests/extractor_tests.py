"""Runs Extractor/fm_extract.py with the real yt-dlp and gallery-dl against a local server.

    python Extractor/scripts/prepare-python.py --packages && python Extractor/Tests/extractor_tests.py
"""
import http.server
import json
import os
import sys
import threading
import time
import unittest
from unittest import mock
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
os.environ["no_proxy"] = "*"
sys.path[:0] = [str(ROOT / "Extractor"), str(Path(__file__).parent), str(ROOT / "build/Dependencies/python/packages")]
import fake_host  # noqa: E402

sys.modules["_fmhost"] = fake_host
import fm_extract  # noqa: E402

MASTER = """#EXTM3U
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",NAME="English",LANGUAGE="en",DEFAULT=YES,URI="sound.m3u8"
#EXT-X-STREAM-INF:BANDWIDTH=900000,RESOLUTION=1280x720,CODECS="avc1.64001f,mp4a.40.2",AUDIO="a"
high.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=300000,RESOLUTION=640x360,CODECS="avc1.64001e,mp4a.40.2",AUDIO="a"
low.m3u8
"""


class Site(http.server.BaseHTTPRequestHandler):
    seen = []

    def log_message(self, *_):
        pass

    def do_GET(self):
        Site.seen.append((self.path, dict(self.headers)))
        path = self.path.split("?")[0]
        kind, status, extra, body = "text/html", 200, [], b""
        if path == "/video":
            body = b'<!doctype html><title>Clip</title><video src="/clip.mp4"></video>'
        elif path == "/stream":
            body = b'<!doctype html><title>Show</title><video><source src="/master.m3u8" type="application/x-mpegURL"></video>'
        elif path == "/master.m3u8":
            kind, body = "application/vnd.apple.mpegurl", MASTER.encode()
        elif path == "/clip.mp4":
            kind, body = "video/mp4", b"\0" * 3_000_000
        elif path == "/hop":
            status, extra = 302, [("Location", "/signed"), ("Set-Cookie", "pass=yes; Path=/; HttpOnly")]
        elif path == "/signed":
            ok = "pass=yes" in self.headers.get("Cookie", "") and "tab=1" in self.headers.get("Cookie", "")
            status, body = (200, b'<!doctype html><title>Signed</title><video src="/clip.mp4"></video>') if ok else (403, b"no")
        elif path == "/slow":
            time.sleep(1.5)
            body = b"<!doctype html><title>Slow</title>"
        elif path == "/plain":
            body = b"<!doctype html><title>Nothing</title><p>Text"
        else:
            status, body = 404, b"gone"
        self.send_response(status)
        for name, value in [("Content-Type", kind), ("Content-Length", str(len(body))), *extra]:
            self.send_header(name, value)
        self.end_headers()
        try:
            self.wfile.write(body)
        except OSError:
            pass  # Only the start of a file was wanted.


class ExtractorTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Site)
        threading.Thread(target=cls.server.serve_forever, daemon=True).start()
        cls.base = f"http://127.0.0.1:{cls.server.server_port}"

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()

    def call(self, name, path="", job=1, **options):
        answer = json.loads(fm_extract.call(name, job, json.dumps({"url": self.base + path, **options})))
        self.assertEqual(fake_host.open_handles(), 0, "no answer stays open")
        return answer

    def test_plain_video(self):
        video = self.call("extract", "/video", userAgent="Mozilla/5.0 (iPad) Mobile/15E148 Safari")["result"]["videos"][0]
        self.assertEqual(video["title"], "Clip")
        self.assertEqual(video["formats"][0]["url"], self.base + "/clip.mp4")
        self.assertTrue(all("Mobile" not in headers.get("User-Agent", "") for _, headers in Site.seen), "a desktop page is asked for")

    def test_separate_sound(self):
        formats = self.call("extract", "/stream")["result"]["videos"][0]["formats"]
        self.assertEqual([item.get("height") for item in formats if item.get("vcodec") != "none"], [720, 360], "best first")
        self.assertTrue(all(item["acodec"] == "none" for item in formats if item.get("height")))
        self.assertTrue(any(item["vcodec"] == "none" and item["url"].endswith("/sound.m3u8") for item in formats))

    def test_redirect_with_the_tabs_cookies(self):
        result = self.call("extract", "/hop", cookies=[{"domain": "127.0.0.1", "path": "/", "name": "tab", "value": "1"}])
        self.assertIn("result", result, result)
        self.assertEqual({item["name"] for item in result["result"]["cookies"]}, {"tab", "pass"}, "the download gets both cookies")

    def test_failures_are_told(self):
        self.assertTrue(self.call("extract", "/plain")["unsupported"])
        gone = self.call("extract", "/missing")
        self.assertIn("404", gone["error"])
        self.assertNotIn("--", gone["error"])
        self.assertIn("error", json.loads(fm_extract.call("extract", 1, "{")))
        self.assertIn("error", json.loads(fm_extract.call("nothing", 1, "{}")))

    def test_metadata_stream_budget_and_zero_read(self):
        fm_extract._local.job, fm_extract._local.bodies = 1, []
        try:
            with mock.patch.object(fm_extract, "MAX_RESPONSE_BYTES", 8):
                body, status, _, _ = fm_extract._open("GET", self.base + "/video", {}, None, 5)
                self.assertEqual(status, 200)
                with body:
                    self.assertEqual(body.readinto(bytearray()), 0)
                    self.assertEqual(len(body.read(8)), 8)
                    with self.assertRaisesRegex(OSError, "metadata size limit"):
                        body.read(1)
                self.assertEqual(fake_host.open_handles(), 0)
            with mock.patch.object(fm_extract, "MAX_REQUEST_BYTES", 8):
                with self.assertRaisesRegex(OSError, "request exceeds"):
                    fm_extract._open("POST", self.base + "/video", {}, b"x" * 9, 5)
        finally:
            fm_extract._local.job, fm_extract._local.bodies = 0, []

    def test_large_read_request_respects_actual_body_and_closes_bad_metadata(self):
        fm_extract._local.job, fm_extract._local.bodies = 1, []
        try:
            stream, _, _, _ = fm_extract._open("GET", self.base + "/video", {}, None, 5)
            with stream:
                # An impossible contiguous allocation. The small actual reply must still work.
                self.assertIn(b"<video", stream.read(1 << 62))
                self.assertEqual(stream.read(1), b"")
            self.assertEqual(fake_host.open_handles(), 0)
            real = fake_host.open
            def invalid(*args):
                handle, _ = real(*args)
                return handle, "not-json"
            with mock.patch.object(fake_host, "open", invalid):
                with self.assertRaises(ValueError):
                    fm_extract._open("GET", self.base + "/video", {}, None, 5)
            self.assertEqual(fake_host.open_handles(), 0)
        finally:
            fm_extract._local.job, fm_extract._local.bodies = 0, []

    def test_cancel(self):
        timer = threading.Timer(0.3, fake_host.cancelled_jobs.add, [9])
        timer.start()
        begun = time.monotonic()
        self.assertTrue(self.call("extract", "/slow", job=9).get("cancelled"))
        self.assertLess(time.monotonic() - begun, 6)
        fake_host.cancelled_jobs.clear()

    def test_parallel_jobs(self):
        answers = []
        threads = [threading.Thread(target=lambda job=job: answers.append(json.loads(fm_extract.call("extract", job, json.dumps({"url": self.base + "/video"}))))) for job in range(2, 8)]
        [thread.start() for thread in threads]
        [thread.join() for thread in threads]
        self.assertEqual([answer["result"]["videos"][0]["title"] for answer in answers], ["Clip"] * 6)

    def test_known_sites_and_galleries(self):
        self.assertEqual(json.loads(fm_extract.call("supports", 1, '{"url":"https://vimeo.com/76979871"}'))["result"]["site"], "vimeo")
        self.assertIsNone(self.call("gallery", "/plain")["result"]["site"])
        self.assertIn("gallery", self.call("version")["result"])


if __name__ == "__main__":
    unittest.main()
