"""Loopback-only WebKit/download fixtures. No external network or real media."""
import argparse
import gzip
import hashlib
import socket
import struct
import time
from datetime import datetime, timedelta, timezone
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from functools import partial
from pathlib import Path
from threading import Lock
from urllib.parse import parse_qs, urlsplit


class Handler(SimpleHTTPRequestHandler):
    live_requests = {}
    live_lock = Lock()

    def do_HEAD(self):
        if not self.fixture(head=True): super().do_HEAD()

    def do_GET(self):
        if not self.fixture(head=False): super().do_GET()

    def fixture(self, head):
        address = urlsplit(self.path)
        path = address.path
        if path.startswith("/native-range-matrix/"):
            from native_range_matrix import route
            return route(self, path.removeprefix("/native-range-matrix/"), head)
        if path.startswith("/native-long/"):
            return self.native_long(path.removeprefix("/native-long/"), address.query, head)
        if path.startswith("/native-interop/"):
            # Ordinary publisher declarations. Payload is our committed, synthetic video-only VP9 fixture.
            kind = path.removeprefix("/native-interop/")
            if kind == "players":
                return self.send_fixture(b'<!doctype html><title>Two peers</title><iframe name="first" src="/native-interop/peer-player"></iframe><iframe name="second" src="/native-interop/peer-player"></iframe>', "text/html", head)
            if kind == "peer-player":
                # Both frames load exactly the same page and each owns a first <video>. Their
                # labels/addresses differ; no script, manifest or network service outside this fixture.
                page = b"""<!doctype html><title>Peer</title><video preload="none" id="clip"></video>
                    <script>for (const h of (window.name==='first'?[360,720]:[480,1080])) {
                    const s=document.createElement('source'); s.type='video/webm';
                    s.setAttribute('data-quality', h+'p'); s.src='/native-interop/payload?peer='+window.name+'&height='+h;
                    document.getElementById('clip').appendChild(s); }</script>"""
                return self.send_fixture(page, "text/html", head)
            if kind == "live-enabled":
                import os
                return self.send_fixture(os.getenv("FM_NATIVE_DOWNLOAD_LIVE", "0").encode(), "text/plain", head)
            if kind == "hints":
                page = b"""<!doctype html><title>Native declarations</title><base href="/native-interop/">
                <link rel="enclosure" href="enclosed" type="video/webm">
                <a href="offered" download="Synthetic bars.webm">Download</a>
                <a href="opaque?MIME_TYPE=nope&amp;MIME_TYPE=video%2Fwebm">Other format</a>
                <link id="later" rel="enclosure" href="late">
                <a href="not-media" download="notes.pdf">PDF</a>
                <script>addEventListener('load',()=>setTimeout(()=>document.querySelector('#later').type='video/webm',500));</script>"""
                return self.send_fixture(page, "text/html", head)
            if kind == "player":
                return self.send_fixture(b'<!doctype html><title>Synthetic bars</title><video preload="none"><source src="payload" type="video/webm"></video>', "text/html", head)
            if kind == "missing.webm":
                return self.send_fixture(b"missing", "video/webm", head, status=404, allow_ranges=False)
            if kind == "page.webm":
                return self.send_fixture(b"<!doctype html><title>Information</title>", "text/html", head)
            if kind in ("enclosed","offered","opaque","late","payload","attachment"):
                data = (Path(self.directory) / "Streams" / "webm" / "video.webm").read_bytes()
                fields = {"Content-Disposition": "attachment; filename*=UTF-8''Test%20clip.webm"} if kind == "attachment" else {}
                return self.send_fixture(data, "application/octet-stream", head, extra=fields)
            self.send_error(404); return True
        if path == "/browser-media/packed-page":
            return self.send_fixture(b'<!doctype html><title>Packed page</title><iframe src="http://localhost:8765/browser-media/packed-player"></iframe>', "text/html", head)
        if path == "/browser-media/packed-player":
            page = """<!doctype html><title>Packed player</title><script type="text/plain">
            (function(){return false;}('0://1.2.3.4:5/6/7.8?9=a',36,11,'http|127|0|0|1|8765|browser-media|packed|m3u8|token|signed'.split('|')));
            </script>"""
            return self.send_fixture(page.encode(), "text/html", head)
        if path == "/browser-media/packed.m3u8":
            if parse_qs(address.query).get("token") != ["signed"] or self.headers.get("Referer") != "http://localhost:8765/":
                self.send_error(403)
                return True
            self.send_response(302)
            self.send_header("Location", "/Streams/clear/index.m3u8")
            self.end_headers()
            return True
        if path.startswith("/browser-media/"):
            return self.browser_media(path, parse_qs(address.query), head)
        if path.startswith("/browser-controls/"):
            return self.browser_controls(path, head)
        if path.startswith("/browser-shield/"):
            return self.browser_shield(path, head)
        if path.startswith("/browser-platform/"):
            return self.browser_platform(path, parse_qs(address.query), head)
        if path == "/dl/file":
            return self.download_file(parse_qs(address.query), head)
        if path == "/dl/requests":
            # How many requests /dl/file answered for `key` (tests check single-use links).
            key = parse_qs(address.query).get("key", ["default"])[0]
            with self.counter_lock: value = self.counters.get(key, 0)
            return self.send_fixture(str(value).encode(), "text/plain", head)
        if path.startswith("/dl/stream/"):
            return self.download_stream(path.removeprefix("/dl/stream/"), parse_qs(address.query), head)
        if path == "/dl/page":
            return self.send_fixture(b"<!doctype html><title>Sign in</title><p>Please sign in", "text/html", head)
        if not path.startswith("/hls/"): return False
        mime = "application/vnd.apple.mpegurl"
        if path == "/hls/master.m3u8":
            body = b'#EXTM3U\n#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",NAME="English",DEFAULT=YES,URI="audio.m3u8"\n#EXT-X-STREAM-INF:BANDWIDTH=200,AUDIO="a"\nvideo.m3u8\n'
        elif path == "/hls/video.m3u8":
            lines = ['#EXTM3U', '#EXT-X-VERSION:7', '#EXT-X-TARGETDURATION:2', '#EXT-X-KEY:METHOD=AES-128,URI="key.bin",IV=0x1', '#EXT-X-MAP:URI="bytes.bin",BYTERANGE="16@0"']
            for index in range(36): lines += ['#EXTINF:2,', f'#EXT-X-BYTERANGE:32@{16 + index * 32}', 'bytes.bin']
            body = ('\n'.join(lines) + '\n#EXT-X-ENDLIST\n').encode()
        elif path == "/hls/audio.m3u8":
            body = b'#EXTM3U\n#EXT-X-TARGETDURATION:2\n#EXTINF:2,\naudio.aac\n#EXT-X-ENDLIST\n'
        elif path == "/hls/key.bin": body, mime = bytes(range(16)), "application/octet-stream"
        elif path == "/hls/bytes.bin": body, mime = bytes(range(256)) * 16, "application/octet-stream"
        elif path == "/hls/audio.aac": body, mime = b'fictional audio bytes for HTTP graph test', "audio/aac"
        else: self.send_error(404); return True
        return self.send_fixture(body, mime, head)

    def native_long(self, name, query, head):
        """A real >32 MiB silent AVC movie without a checked-in large binary or an encoder dependency.
        Repeat the shipped independently decodable, two-second testsrc2 fragment with continuous
        decode time and sequence numbers. Only its small template is held in memory per request."""
        base = Path(self.directory) / "Streams/a10/dash"
        repeats, ticks = 1050, 30720  # 60 frames at 30 fps; track timescale 15360.
        if name == "publisher":
            return self.send_fixture(b'<!doctype html><title>Test bars</title><video preload="none"><source src="/native-long/renewed.m3u8?token=fresh" type="application/vnd.apple.mpegurl"></video>', "text/html", head)
        if name == "renewed.m3u8":
            if parse_qs(query).get("token") != ["fresh"]:
                return self.send_fixture(b"removed", "text/plain", head, status=404, allow_ranges=False)
            return self.send_fixture(b"#EXTM3U\n#EXT-X-TARGETDURATION:2\n#EXTINF:2,\n/Streams/a10/h264ts/s000.ts\n#EXT-X-ENDLIST\n", "application/vnd.apple.mpegurl", head)
        if name == "shifted.mp4":
            # A genuinely wrong byte-zero probe must still fail, with a stream-specific explanation.
            return self.send_fixture(b"x", "video/mp4", head, status=206, allow_ranges=False,
                                     extra={"Content-Range": "bytes 1-1/*"})
        if name in ("movie.mpd", "wrong-range.mpd"):
            media = "shifted.mp4" if name == "wrong-range.mpd" else "unknown-total.mp4"
            body = f'''<MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="static" mediaPresentationDuration="PT{2*repeats}S" minBufferTime="PT2S"><Period><AdaptationSet contentType="video" mimeType="video/mp4"><Representation id="bars" bandwidth="150000" codecs="avc1.64000c" width="160" height="90"><BaseURL>{media}</BaseURL></Representation></AdaptationSet></Period></MPD>'''
            return self.send_fixture(body.encode(), "application/dash+xml", head)
        if name not in ("movie.m3u8", "known.mp4", "unknown-total.mp4"):
            self.send_error(404); return True
        init = (base / "init-0.m4s").read_bytes()
        source = (base / "seg-0-001.m4s").read_bytes()
        # The supplied fixture starts with styp+sidx. Its moof uses default-base-is-moof.
        fragment = bytearray(source[source.index(b"moof") - 4:])
        seq, clock = fragment.index(b"mfhd") + 8, fragment.index(b"tfdt") + 8
        span = len(fragment)
        # One top-level index makes even the untouched direct fMP4 independently seekable.
        sidx = struct.pack(">I4sIIIIIHH", 32 + 12*repeats, b"sidx", 0, 1, 15360, 0, 0, 0, repeats)
        opening = init + sidx + struct.pack(">III", span, ticks, 0x90000000) * repeats
        total = len(opening) + repeats * span
        if name == "movie.m3u8":
            # Two ordinary fMP4 HLS byteranges, each >16 MiB (the reorder budget per piece).
            batch = repeats // 2
            lines = ["#EXTM3U", "#EXT-X-VERSION:7", f"#EXT-X-TARGETDURATION:{2*batch}",
                     f'#EXT-X-MAP:URI="known.mp4",BYTERANGE="{len(init)}@0"']
            for i in range(0, repeats, batch):
                lines += [f"#EXTINF:{2*batch},", f"#EXT-X-BYTERANGE:{span*batch}@{len(opening)+i*span}", "known.mp4"]
            return self.send_fixture(("\n".join(lines) + "\n#EXT-X-ENDLIST\n").encode(), "application/vnd.apple.mpegurl", head)
        start, end = 0, total
        region = self.headers.get("Range")
        if region:
            first, sep, last = region.removeprefix("bytes=").partition("-")
            if not region.startswith("bytes=") or not sep or not first.isdecimal() or (last and not last.isdecimal()):
                self.send_error(416); return True
            start = int(first); end = min(total, int(last) + 1) if last else total
            if not 0 <= start < end <= total:
                self.send_error(416); return True
        self.send_response(206 if region else 200)
        self.send_header("Content-Type", "video/mp4")
        self.send_header("Content-Length", str(end-start))
        self.send_header("ETag", '"native-bars-v1"')
        self.send_header("Accept-Ranges", "bytes")
        if region:
            denominator = "*" if name == "unknown-total.mp4" else str(total)
            self.send_header("Content-Range", f"bytes {start}-{end-1}/{denominator}")
        self.end_headers()
        if head: return True
        try:
            if start < len(opening):
                self.wfile.write(opening[start:min(end,len(opening))])
            start = max(start, len(opening))
            while start < end:
                i, at = divmod(start-len(opening), span)
                struct.pack_into(">I", fragment, seq, i+1)
                struct.pack_into(">Q", fragment, clock, i*ticks)
                n = min(end-start, span-at)
                self.wfile.write(memoryview(fragment)[at:at+n]); start += n
        except (BrokenPipeError, ConnectionResetError): pass
        return True

    def browser_media(self, path, query, head):
        name = path.removeprefix("/browser-media/")
        root = Path(self.directory) / "Streams"
        if name == "worker-page":
            # The stream is only ever requested from a worker, which page scripts cannot look into.
            return self.send_fixture(b"""<!doctype html><title>Worker player</title><p>Player</p><script>
            setTimeout(() => {
              const code = "fetch('" + location.origin + "/browser-media/worker' + '-stream').then(r => r.text())";
              new Worker(URL.createObjectURL(new Blob([code], {type: 'text/javascript'})));
            }, 200);</script>""", "text/html", head)
        if name == "worker-stream":
            text = (root / "clear" / "index.m3u8").read_text().replace("seg00", "/Streams/clear/seg00")
            return self.send_fixture(text.encode(), "application/vnd.apple.mpegurl", head)
        if name in ("gap.m3u8", "live-gap.m3u8"):
            # The same 404 has different meanings for an immutable VOD and a live window.
            # A live event ends after the initial read and the unchanged-manifest refresh;
            # each test has its own run id, so its clock is independent of other clients.
            live = name == "live-gap.m3u8"
            lines = ["#EXTM3U", "#EXT-X-TARGETDURATION:2", "#EXT-X-PLAYLIST-TYPE:" + ("EVENT" if live else "VOD")]
            for address in ["/Streams/clear/seg000.ts", "/browser-media/lost.ts", "/Streams/clear/seg001.ts"]: lines += ["#EXTINF:2.0,", address]
            if not live or self.count("live-gap:" + query.get("run", [""])[0]) >= 3:
                lines.append("#EXT-X-ENDLIST")
            return self.send_fixture(("\n".join(lines) + "\n").encode(), "application/vnd.apple.mpegurl", head)
        if name == "page":
            return self.send_fixture(b'<title>Media sandbox</title><iframe src="player"></iframe>', "text/html", head)
        if name == "player":
            return self.send_fixture(b"""<title>Embedded player</title>
            <meta property="og:video:url" content="authorize">
            <script type="application/ld+json">{"@type":"VideoObject","contentUrl":"/browser-media/authorize",
            "name":"Cookie-backed clip"}</script>
            <script>
            setTimeout(async () => {
              await (await fetch("opaque-hls")).text();
              const xhr = new XMLHttpRequest();
              xhr.open("GET", "opaque-dash");
              xhr.send();
              const real = await (await fetch("/Streams/reference.mp4")).blob();
              const clip = document.createElement("video");
              clip.title = "Temporary clip"; clip.src = URL.createObjectURL(new Blob([real], {type:"video/mp4"}));
              document.body.append(clip);
            }, 150);
            </script>""", "text/html", head, extra={
                "Set-Cookie": "test_session=media_allowed; Path=/browser-media/; SameSite=Lax; HttpOnly"
            })
        if name == "opaque-hls":
            text = (root / "clear" / "index.m3u8").read_text().replace("seg00", "/Streams/clear/seg00")
            return self.send_fixture(text.encode(), "application/octet-stream", head)
        if name in ("opaque-dash", "opaque-dash-live"):
            text = (root / "dash" / "manifest.mpd").read_text().replace(
                '<Period id="0" start="PT0.0S">', '<Period id="0" start="PT0.0S"><BaseURL>/Streams/dash/</BaseURL>'
            )
            if name.endswith("live"):
                availability = (datetime.now(timezone.utc) - timedelta(seconds=5)).isoformat()
                text = text.replace('type="static"', f'type="dynamic" availabilityStartTime="{availability}" timeShiftBufferDepth="PT15S"')
                text = text.replace('mediaPresentationDuration="PT4.0S"', '')
            return self.send_fixture(text.encode(), "text/plain", head)
        if name == "authorize":
            if "test_session=media_allowed" not in self.headers.get("Cookie", "") or not self.headers.get("Referer", "").endswith("/browser-media/player"):
                self.send_error(403)
                return True
            if head:
                self.send_error(405)
                return True
            return self.send_fixture((root / "reference.mp4").read_bytes(), "video/mp4", head, extra={
                "Content-Disposition": 'attachment; filename="signed-video.mp4"'
            })
        if name == "live.m3u8":
            key, = query.get("run", ["default"])
            with self.live_lock:
                requested = self.live_requests.get(key, 0)
                self.live_requests[key] = requested + 1
            lines = ["#EXTM3U", "#EXT-X-TARGETDURATION:2", "#EXT-X-MEDIA-SEQUENCE:100",
                     "#EXT-X-SERVER-CONTROL:CAN-BLOCK-RELOAD=YES", "#EXTINF:2.0,", "/Streams/clear/seg000.ts"]
            if requested > 0:
                lines += ["#EXTINF:2.0,", "/Streams/clear/seg001.ts"]
            lines += ['#EXT-X-PRELOAD-HINT:TYPE=PART,URI="future.ts"']
            return self.send_fixture(("\n".join(lines) + "\n").encode(), "application/vnd.apple.mpegurl", head)
        if name == "fragment":
            body = (root / "reference.mp4").read_bytes()
            return self.send_fixture(body[200:799], "video/mp4", head, status=206, extra={
                "Content-Range": f"bytes 200-798/{len(body)}"
            }, allow_ranges=False)
        self.send_error(404)
        return True

    def browser_controls(self, path, head):
        name = path.removeprefix("/browser-controls/")
        if name in ("first", "second", "third"):
            title = name.capitalize() + " browser fixture"
            page = f"""<!doctype html><html><head><meta name="color-scheme" content="light dark">
            <title>{title}</title></head><body><h1>{title}</h1>
            <ins class="adsbygoogle" id="ad" data-ad-client="ca-pub-0000000000000000" data-ad-slot="1">Test advertisement</ins>
            <a href="/browser-controls/second">Second page</a>
            <a href="/browser-controls/popup" target="_blank">Open a new tab</a>
            <a href="/browser-shield/first-hop?nonce=one" target="_blank" rel="opener">Open redirected fixture</a>
            <a href="/browser-shield/first-hop?nonce=two" target="_blank" rel="opener">Try redirected fixture again</a>
            </body></html>"""
        elif name == "popup-test":
            page = """<!doctype html><title>Popup test</title><body><p>Checking pop-ups</p>
            <script>setTimeout(() => {
                const child = window.open('/browser-controls/popup');
                document.body.dataset.result = child ? 'opened' : 'blocked';
            }, 150);</script></body>"""
        elif name == "popup":
            page = """<!doctype html><title>Popup child</title><body><script>
            document.body.dataset.opener = window.opener !== null ? 'yes' : 'no';
            </script></body>"""
        else:
            self.send_error(404)
            return True
        return self.send_fixture(page.encode(), "text/html; charset=utf-8", head)

    SHIELD_PAGE = """<!doctype html><html><head><meta name="viewport" content="width=device-width, initial-scale=1">
<title>Shield fixture</title><style>
body{font:18px -apple-system,sans-serif;margin:24px} button{font-size:22px;padding:16px 30px}
.player{position:relative;width:520px;height:292px;background:#222;margin:12px 0}
.player video{width:100%;height:100%} .player button{position:absolute;left:190px;top:110px}
</style></head><body>
<h1>Shield fixture</h1>
<p id="loads"></p>
<div class="shield-ad" id="cosmetic">Advertisement</div>
<ins class="adsbygoogle" id="generic" data-ad-client="ca-pub-0000000000000000">Generic ad</ins>
<div class="story" id="sponsored">Sponsored story</div>
<div class="story" id="normal">Normal story</div>
<div class="banner-box" id="zap">Zap target</div>
<div class="lazy-ad" id="lazy">Generic class ad</div>
<div id="wall" hidden>Please disable your ad blocker</div>
<div class="player"><video id="main" playsinline muted></video><button id="play">Play</button></div>
<p><button id="flood">Open offers</button> <a id="link" href="/browser-shield/child" target="_blank">Open child</a></p>
<script>
sessionStorage.loads = String((+sessionStorage.loads || 0) + 1);
document.getElementById('loads').textContent = 'Loads: ' + sessionStorage.loads;
document.body.dataset.loads = sessionStorage.loads;
window.adblockDetected = true;
if (window.adblockDetected) document.getElementById('wall').hidden = false;
</script>
<script src="/browser-shield/ad-script.js"></script>
<img id="tracker" src="/browser-shield/tracker.gif" width="1" height="1" alt="">
<script>
const mode = new URLSearchParams(location.search).get('mode') || '';
const cross = 'http://localhost:8765/browser-shield/';
const play = document.getElementById('play');
setTimeout(() => { const late = document.createElement('div'); late.id = 'late'; late.className = 'late-ad'; late.textContent = 'Late ad'; document.body.appendChild(late); }, 300);
play.addEventListener('click', () => { play.textContent = 'Clicked'; document.body.dataset.played = 'yes'; });
if (mode === 'popunder') document.addEventListener('click', () => { window.open(cross + 'ad'); location.href = cross + 'landing'; });
if (mode === 'flood') document.getElementById('flood').addEventListener('click', () => { for (let i = 0; i < 10; i++) window.open(cross + 'ad?n=' + i); });
if (mode === 'auto') setTimeout(() => { document.body.dataset.popup = window.open(cross + 'ad') ? 'opened' : 'blocked'; }, 250);
if (mode === 'reload') setTimeout(() => { window.open(cross + 'ad'); location.reload(); }, 250);
if (mode === 'overlay') {
  const layer = document.createElement('a');
  layer.id = 'overlay'; layer.href = cross + 'ad'; layer.target = '_blank';
  layer.style.cssText = 'position:fixed;left:0;top:0;width:100vw;height:100vh;z-index:2147483647';
  document.body.appendChild(layer);
}
if (mode === 'iframe') {
  const frame = document.createElement('iframe');
  frame.src = cross + 'frame'; frame.width = 300; frame.height = 120;
  document.body.appendChild(frame);
}
if (mode === 'autoplay') {
  const clip = document.createElement('video');
  clip.id = 'tiny'; clip.src = '/Streams/reference.mp4'; clip.autoplay = true; clip.loop = true;
  clip.setAttribute('playsinline', ''); clip.width = 80; clip.height = 45;
  document.body.appendChild(clip);
}
</script></body></html>"""

    def browser_shield(self, path, head):
        name = path.removeprefix("/browser-shield/")
        if name in {"first-hop", "second-hop"}:
            # Two real redirects so WKWebView.url cannot substitute for the initial popup address.
            return self.send_fixture(b"", "text/plain", head, extra={"Location": "/browser-shield/" +
                                     ("second-hop" if name == "first-hop" else "landing")}, status=302)
        pages = {
            "child": "<!doctype html><title>Shield child</title><h1>Child</h1>",
            "ad": "<!doctype html><title>Ad page</title><h1>Ad</h1>",
            "landing": "<!doctype html><title>Ad landing</title><h1>Landing</h1>",
            "malware": "<!doctype html><title>Malware page</title><h1>Malware</h1>",
            "frame": "<!doctype html><title>Ad frame</title><p>Frame</p><script>setTimeout(() => { top.location.href = 'http://localhost:8765/browser-shield/landing'; }, 300);</script>",
        }
        if name == "page":
            return self.send_fixture(self.SHIELD_PAGE.encode(), "text/html; charset=utf-8", head)
        if name in pages:
            return self.send_fixture(pages[name].encode(), "text/html; charset=utf-8", head)
        if name == "ad-script.js":
            return self.send_fixture(b"window.adScriptLoaded = true;", "text/javascript", head)
        if name == "tracker.gif":
            return self.send_fixture(bytes.fromhex("47494638396101000100800000000000ffffff21f90401000000002c00000000010001000002024401003b"), "image/gif", head)
        self.send_error(404)
        return True

    ARTICLE = """<!doctype html><html lang="en"><head><title>Reader fixture</title>
<meta property="og:site_name" content="Fixture Daily"><meta name="author" content="Ada Writer"></head><body>
<nav class="menu"><a href="/a">Home</a> <a href="/b">World</a> <a href="/c">Sports</a></nav>
<div class="ad-banner advert">Advertisement: buy things</div>
<main><article class="post-content"><h1>The quiet harbour</h1>
""" + "\n".join(f"<p>Paragraph {i}: the harbour was quiet that morning, with boats resting on still water, gulls circling, and the town waking slowly, one shutter at a time, as fishermen counted nets.</p>" for i in range(40)) + """
<figure><img src="/browser-platform/pixel.png" alt="A harbour"><figcaption>The harbour at dawn</figcaption></figure>
<p onclick="alert(1)">Final words <script>window.bad=1</script><a href="javascript:alert(1)">unsafe</a> <a href="/next">next</a>.</p>
</article><aside class="sidebar related">Related: ten other stories</aside></main>
<div class="cookie-consent">We use cookies</div><footer>Footer links</footer></body></html>"""

    def browser_platform(self, path, query, head):
        name = path.removeprefix("/browser-platform/")
        html = "text/html; charset=utf-8"
        if name == "dialogs":
            page = """<!doctype html><title>Dialogs</title><body><script>
            setTimeout(() => {
              document.body.dataset.confirm = String(confirm('Proceed?'));
              document.body.dataset.prompt = String(prompt('Name?', 'Ada'));
              alert('Done');
              document.body.dataset.done = 'yes';
            }, 100);</script></body>"""
        elif name == "flood":
            page = """<!doctype html><title>Flood</title><body><script>
            setTimeout(() => { let n = 0; for (let i = 0; i < 5; i++) { alert('Again ' + i); n++; } document.body.dataset.count = String(n); }, 100);
            </script></body>"""
        elif name == "auth":
            import base64
            expected = "Basic " + base64.b64encode(b"user:secret").decode()
            if self.headers.get("Authorization") != expected:
                body = b"<!doctype html><title>Unauthorized</title><h1>Sign in required</h1>"
                self.send_response(401)
                self.send_header("WWW-Authenticate", 'Basic realm="Fixture realm"')
                self.send_header("Content-Type", html)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                if not head: self.wfile.write(body)
                return True
            page = "<!doctype html><title>Signed in</title><h1>Welcome</h1>"
        elif name == "links":
            auto = query.get("auto", [""])[0]
            script = ""
            if auto == "app": script = "<script>setTimeout(() => { location.href = 'zoommtg://zoom.us/join?x=1'; document.body.dataset.tried = 'yes'; }, 150);</script>"
            if auto == "bad": script = "<script>setTimeout(() => { location.href = 'fmunknown:nowhere'; document.body.dataset.tried = 'yes'; }, 150);</script>"
            page = f"""<!doctype html><title>Links</title><body><a id="mail" href="mailto:someone@example.com">Mail</a>
            <a id="tel" href="tel:+15551234567">Call</a> <a id="intent" href="intent://x#Intent;S.browser_fallback_url=http%3A%2F%2F127.0.0.1%3A8765%2Fbrowser-platform%2Fimage;end">App</a>{script}</body>"""
        elif name == "paging":
            second = query.get("p") == ["2"]
            long = query.get("long") == ["1"]
            link = '<link rel="next" href="paging?p=2">' if not second else '<link rel="next" href="paging">'
            probe = """<style>body{margin:0} main{min-height:2700px}</style>
            <output id="progress" style="position:fixed;top:140px;left:30px">Continuation pending</output>
            <script>new MutationObserver(() => {
              if (document.querySelector('main section')) {
                const early = scrollY + innerHeight < 2600;
                document.querySelector('#progress').textContent = early ? 'Continuation loaded early' : 'Continuation loaded at the bottom';
              }
            }).observe(document.querySelector('main'), {childList:true});</script>""" if long and not second else ""
            page = f"""<!doctype html><title>Paged results</title>{link}<main>
            <article><h1>{'Next page result' if second else 'First page result'}</h1></article>
            </main>{probe}"""
        elif name == "appearance":
            page = """<!doctype html><meta charset="utf-8"><title>Appearance timing</title>
            <script>window.firstCanvas = getComputedStyle(document.documentElement).backgroundColor;
            window.firstTheme = matchMedia('(prefers-color-scheme: dark)').matches;</script>
            <style>body{background:white;color:black}</style><h1>Appearance timing</h1>"""
        elif name == "article":
            page = self.ARTICLE
        elif name == "overscroll":
            page = "<!doctype html><title>Overscroll</title><style>html,body{overscroll-behavior:none}</style><body><h1>Map</h1></body>"
        elif name == "image":
            page = """<!doctype html><title>Image page</title><body><p>Picture</p><img id="pic" src="/browser-platform/pixel.png" width="200" height="200"></body>"""
        elif name in {"pixel.png", "delayed-image.png"}:
            if name == "delayed-image.png": time.sleep(0.4)
            return self.send_fixture(bytes.fromhex("89504e470d0a1a0a0000000d49484452000000010000000108060000001f15c4890000000d49444154789c63f0777bfa1f0004dc027accce058e0000000049454e44ae426082"), "image/png", head)
        else:
            self.send_error(404)
            return True
        return self.send_fixture(page.encode(), html, head)

    # A10 download fixtures ------------------------------------------------------------------
    counters = {}
    counter_lock = Lock()
    contents = {}
    stream_tokens = {}

    @classmethod
    def count(cls, key):
        with cls.counter_lock:
            cls.counters[key] = cls.counters.get(key, 0) + 1
            return cls.counters[key]

    @classmethod
    def content(cls, size, seed):
        key = (size, seed)
        if key not in cls.contents:
            chunks = [hashlib.sha256(f"{seed}:{k}".encode()).digest() * 128 for k in range((size + 4095) // 4096)]
            cls.contents[key] = b"".join(chunks)[:size]
            if len(cls.contents) > 6: cls.contents.pop(next(iter(cls.contents)))
        return cls.contents[key]

    def download_file(self, query, head):
        """Deterministic file. size, seed, ranges=0|1, etag=strong|weak|none|flap, drop=bytes and drops=n
        (the first n requests of `key` cut the connection after `drop` bytes), busy=n (every nth
        request answers 503), throttle=n (every nth answers 429), slow=bytes per second, ctype,
        name (Content-Disposition), nolength=1, changeafter=n (the content changes after n requests), norange=1 (403 for any
        Range request), gzip=1 (the whole body gzip-compressed)."""
        get = lambda name, default=None: query.get(name, [default])[0]
        key = get("key", "default")
        number = self.count(key)
        size, seed = int(get("size", "1048576")), int(get("seed", "1"))
        if get("changeafter") and number > int(get("changeafter")): seed += 1
        body = self.content(size, seed)
        if get("busy") and number % int(get("busy")) == 0:
            self.send_response(503); self.send_header("Retry-After", "1"); self.send_header("Content-Length", "0"); self.end_headers(); return True
        if get("throttle") and number % int(get("throttle")) == 0:
            self.send_response(429); self.send_header("Retry-After", "1"); self.send_header("Content-Length", "0"); self.end_headers(); return True
        mode = get("etag", "strong")
        etag = {"strong": '"' + hashlib.sha256(body[:65536] + str(size).encode()).hexdigest()[:24] + '"', "weak": 'W/"w' + str(seed) + '"',
                "flap": '"flap-' + str(number) + '"', "none": None}[mode]
        ranges = get("ranges", "1") == "1" and get("nolength") != "1"
        status, start, end = 200, 0, size - 1
        value = self.headers.get("Range")
        condition = self.headers.get("If-Range")
        if value and get("norange") == "1":
            # Some hosts forbid range requests outright (download managers then ask plainly).
            self.send_response(403); self.send_header("Content-Length", "0"); self.end_headers(); return True
        if get("gzip") == "1":
            # A host that compresses whatever it sends, even when asked for identity.
            packed = gzip.compress(body)
            self.send_response(200)
            self.send_header("Content-Type", get("ctype", "application/octet-stream"))
            self.send_header("Content-Encoding", "gzip"); self.send_header("Content-Length", str(len(packed)))
            if get("name"): self.send_header("Content-Disposition", f'attachment; filename="{get("name")}"')
            self.end_headers()
            if not head: self.wfile.write(packed)
            return True
        if value and ranges and (condition is None or condition == etag):
            try:
                first, last = value.removeprefix("bytes=").split("-")
                start = int(first); end = min(int(last), size - 1) if last else size - 1
                if not value.startswith("bytes=") or start >= size or end < start: raise ValueError()
                status = 206
            except ValueError:
                self.send_response(416); self.send_header("Content-Range", f"bytes */{size}"); self.send_header("Content-Length", "0"); self.end_headers(); return True
        payload = body[start:end + 1]
        self.send_response(status)
        self.send_header("Content-Type", get("ctype", "application/octet-stream"))
        if get("nolength") != "1": self.send_header("Content-Length", str(len(payload)))
        if etag: self.send_header("ETag", etag)
        self.send_header("Last-Modified", "Fri, 04 Dec 2026 09:00:00 GMT")
        self.send_header("Date", "Fri, 11 Dec 2026 09:00:00 GMT")
        if ranges: self.send_header("Accept-Ranges", "bytes")
        if status == 206: self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
        if get("name"): self.send_header("Content-Disposition", f'attachment; filename="{get("name")}"')
        if get("nolength") == "1": self.send_header("Connection", "close")
        self.end_headers()
        if head: return True
        drop = int(get("drop", "0"))
        cut = drop > 0 and number <= int(get("drops", "1000000"))
        if get("chaos"):
            # chaos=p: p percent of answers stop at a pseudo-random point.
            mix = int(hashlib.sha256(f"{key}:{number}".encode()).hexdigest()[:8], 16)
            if mix % 100 < int(get("chaos")):
                cut, drop = True, 1 + mix % max(1, len(payload))
        rate = int(get("slow", "0"))
        try:
            sent, step = 0, 65536
            while sent < len(payload):
                piece = payload[sent:sent + step]
                if cut and sent + len(piece) >= drop:
                    self.wfile.write(piece[:max(0, drop - sent)]); self.wfile.flush()
                    self.connection.shutdown(socket.SHUT_RDWR); self.close_connection = True
                    return True
                self.wfile.write(piece); sent += len(piece)
                if rate: time.sleep(len(piece) / rate)
            if get("nolength") == "1": self.close_connection = True
        except (BrokenPipeError, ConnectionResetError, OSError): pass
        return True

    def download_stream(self, name, query, head):
        """The a10 fixtures. Playlists sign their addresses with a fresh token that allows `expire`
        segment requests; `disguise=1` puts a PNG header in front of every TS segment."""
        get = lambda field, default=None: query.get(field, [default])[0]
        root = Path(self.directory) / "Streams" / "a10"
        target = (root / name).resolve()
        if root.resolve() not in target.parents or not target.is_file(): self.send_error(404); return True
        expire, run = get("expire"), get("run", "default")
        if name.endswith(".m3u8"):
            token = str(self.count("token:" + run))
            with self.counter_lock: self.stream_tokens[run] = (token, 0)
            lines = []
            for line in target.read_text().splitlines():
                if line and not line.startswith("#") and not line.endswith(".m3u8"):
                    extra = [f"run={run}"] + ([f"token={token}"] if expire else []) + (["disguise=1"] if get("disguise") else []) + ([f"expire={expire}"] if expire else [])
                    line += "?" + "&".join(extra)
                elif line.endswith(".m3u8"):
                    line += "?" + "&".join([f"run={run}"] + ([f"expire={expire}"] if expire else []) + (["disguise=1"] if get("disguise") else []))
                lines.append(line)
            return self.send_fixture(("\n".join(lines) + "\n").encode(), "application/vnd.apple.mpegurl", head)
        if expire and not name.endswith((".bin", ".key")):
            with self.counter_lock:
                token, used = self.stream_tokens.get(run, ("", 0))
                if get("token") != token or used >= int(expire):
                    valid = False
                else:
                    self.stream_tokens[run] = (token, used + 1); valid = True
            if not valid: self.send_error(403); return True
        body = target.read_bytes()
        if get("disguise") and name.endswith(".ts"):
            body = bytes.fromhex("89504e470d0a1a0a0000000d49484452") + b"\x00" * 200 + body
            return self.send_fixture(body, "image/png", head)
        mime = {".ts": "video/mp2t", ".m4s": "video/iso.segment", ".mp4": "video/mp4", ".vtt": "text/vtt", ".mpd": "application/dash+xml"}.get(target.suffix, "application/octet-stream")
        return self.send_fixture(body, mime, head)

    def send_fixture(self, body, mime, head, *, extra=None, status=200, allow_ranges=True):
        etag = hashlib.sha256(body).hexdigest()
        total, span = len(body), None
        value = self.headers.get("Range")
        if value and allow_ranges:
            try:
                first, last = value.removeprefix("bytes=").split("-")
                start = int(first); end = int(last) if last else total - 1
                if not value.startswith("bytes=") or not 0 <= start < total or end < start: raise ValueError()
                end = min(end, total - 1)
                span, body, status = (start, end), body[start:end + 1], 206
            except ValueError: self.send_error(416); return True
        self.send_response(status)
        self.send_header("Content-Type", mime)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("ETag", '"' + etag + '"')
        if allow_ranges: self.send_header("Accept-Ranges", "bytes")
        if span: self.send_header("Content-Range", f'bytes {span[0]}-{span[1]}/{total}')
        for field, setting in (extra or {}).items():
            self.send_header(field, setting)
        self.end_headers()
        if not head:
            try: self.wfile.write(body)
            except (BrokenPipeError, ConnectionResetError): pass
        return True


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--directory", default="Tests/Fixtures")
    parser.add_argument("--bind", default="127.0.0.1", choices=["127.0.0.1"])
    parser.add_argument("--port", default=8765, type=int)
    args = parser.parse_args()
    ThreadingHTTPServer.request_queue_size = 64
    server = ThreadingHTTPServer((args.bind, args.port), partial(Handler, directory=args.directory))
    server.serve_forever()
