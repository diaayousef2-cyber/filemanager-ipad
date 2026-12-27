"""A local server with faults, for the host checks of the download engine (scripts/host-swift-check.py --only downloads).

GET /file?key=K&size=N&seed=S        a file whose bytes follow from size and seed: 32-bit words mix(seed, position)
  etag=strong|weak|none|flap         validator (flap: another one for every answer)
  modified=0                         no Last-Modified
  ranges=0|refuse|wrong|unknown|short  ignore Range; answer 403 to it; answer another part; "/*" for the length; at most 700 KB an answer
  limit=N  over=503|403|429|drop     at most N connections of this key at once
  rate=B                             bytes a second for each connection
  slow=I  slowrate=B                 the I-th answer of this key is that slow
  drop=B  drops=N                    the first N answers are cut after B bytes
  stall=B stalls=N                   the first N answers go silent after B bytes
  change=N  changeseed=S             after N answers the file is another one (its ETag and date too, unless hush=1)
  sign=S                             the bytes follow from S instead of seed (a link that differs in its signature only)
  once=1                             a second request of this key gets 403
  busy=N                             every N-th answer is 503
  fail=N                             the first N answers are 503
  name=, ctype=, digest=right|wrong, nolength=1, auth=basic (user "ann", password "se:cret"), page=1 (Content-Disposition left out)
GET /go?to=URL&uses=N                redirects; the target gets a token that works for N requests (403 after that)
GET /signed?...                      a /file that needs a token of /go
GET /page?key=K                      a page with a fresh link to the file of K (used to renew links)
GET /hls/<name>?...                  Tests/Fixtures/Streams, with token=1 (addresses change at every reading and older ones expire after `uses` requests)
GET /live.m3u8?key=K                  a broadcast that ends at its third reading; its middle piece is gone
GET /live.mpd?key=K                  a broadcast that shows its second piece from the third reading on and ends at the fifth
GET /stats?key=K                     {"requests", "peak", "bytes", "ranges"}
POST /reset
"""
import argparse, base64, hashlib, json, re, socket, struct, sys, threading, time
from collections import deque
from functools import lru_cache
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, quote, unquote, urlsplit

LOCK = threading.Lock()
KEYS, TOKENS = {}, {}
WORDS = 65536
BLOCK = WORDS * 4
BASE = int.from_bytes(struct.pack(f"<{WORDS}I", *(((i * 2654435761) ^ (i >> 5)) & 0xFFFFFFFF for i in range(WORDS))),"little")
WORD_ONES = ((1 << (32 * WORDS)) - 1) // 0xFFFFFFFF
MAX_FIXTURE = 1 << 40
MAX_DIGEST = 128 * 1024 * 1024


@lru_cache(maxsize=16)
def content_block(seed, step):
    # Same words as Tests/Host/DownloadChecks.swift. Random access is independent of absolute
    # offset or file size. The entire cache is at most 4 MiB, shared across all test requests.
    mix = ((seed * 0x9E3779B1) ^ (step * 0x85EBCA6B)) & 0xFFFFFFFF
    return (BASE ^ (WORD_ONES * mix)).to_bytes(BLOCK, "little")


def slice_bytes(start, count, seed):
    if start < 0 or not 0 <= count <= BLOCK: raise ValueError("invalid generated window")
    step, first = divmod(start, BLOCK)
    part = content_block(seed, step)[first:first + count]
    if len(part) < count:
        part += content_block(seed, step+1)[:count-len(part)]
    return part


@lru_cache(maxsize=16)
def digest(size, seed, right):
    h = hashlib.sha256()
    for start in range(0, size, BLOCK):
        h.update(memoryview(content_block(seed,start//BLOCK))[:min(BLOCK,size-start)])
    if not right: h.update(b"x")
    return h.digest()


def bounds(wanted, size):
    """One closed/open/suffix HTTP byte range with no allocation proportional to file size."""
    m = re.fullmatch(r"bytes=([0-9]*)-([0-9]*)",wanted)
    if not m or not size or not any(m.groups()): return None
    a,b=m.groups()
    if a:
        lo=int(a);hi=min(size-1,int(b)) if b else size-1
    else:
        n=int(b);lo,hi=max(0,size-n),size-1
    return (lo,hi) if 0 <= lo <= hi < size else None


class State:
    def __init__(self):
        self.requests = self.open = self.peak = self.bytes = 0
        self.ranges = deque(maxlen=64)


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    streams = Path("Tests/Fixtures/Streams")

    def log_message(self, *_): pass

    def reply(self, status, body=b"", headers=None, head=False):
        self.send_response(status)
        for name, value in (headers or {}).items(): self.send_header(name, value)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if not head and self.command != "HEAD": self.wfile.write(body)

    def do_HEAD(self): self.do_GET()
    def do_POST(self):
        if urlsplit(self.path).path != "/reset": return self.reply(404)
        with LOCK: KEYS.clear(); TOKENS.clear()
        self.reply(200, b"ok")

    def do_GET(self):
        try: self.route()
        except (BrokenPipeError, ConnectionResetError, ConnectionAbortedError, OSError): self.close_connection = True

    def route(self):
        parts = urlsplit(self.path)
        query = {name: values[0] for name, values in parse_qs(parts.query, keep_blank_values=True).items()}
        path = unquote(parts.path)
        if path == "/file": return self.file(query)
        # One ordinary VOD byte-range playlist using our generated opaque data only.
        # The second nonempty interval is deliberately inconsistent, to exercise
        # the DownloadCenter's actual refusal to publish an incomplete transfer.
        if path == "/native-midtransfer.m3u8":
            size, step = 33_900_000, 8 << 20
            lines = ["#EXTM3U", "#EXT-X-VERSION:4", "#EXT-X-TARGETDURATION:2", "#EXT-X-PLAYLIST-TYPE:VOD"]
            for offset in range(0, size, step):
                url = f"/file?key={query['key']}&size={size}&seed=83"
                if offset == step: url += "&ranges=wrong"
                lines += ["#EXTINF:2.0,", f"#EXT-X-BYTERANGE:{min(step, size-offset)}@{offset}", url]
            return self.reply(200, ("\n".join(lines + ["#EXT-X-ENDLIST"]) + "\n").encode(), {"Content-Type": "application/vnd.apple.mpegurl"})
        if path == "/signed":
            with LOCK:
                left = TOKENS.get(query.get("token"), 0)
                if left > 0: TOKENS[query["token"]] = left - 1
            return self.file(query) if left > 0 else self.reply(403)
        if path == "/go":
            token = hashlib.md5(str(time.time_ns()).encode()).hexdigest()
            with LOCK:
                TOKENS[token] = int(query.get("uses", 1000)); self.state(query.get("key", "go") + ":go").requests += 1
            return self.reply(302, headers={"Location": query["to"] + "&token=" + token})
        if path == "/page":
            token = hashlib.md5(str(time.time_ns()).encode()).hexdigest()
            with LOCK: TOKENS[token] = 1000
            target = f"/signed?{query['link']}&token={token}"
            return self.reply(200, f"<html><body><a href='/other'>Other</a> <a href=\"{target.replace('&', '&amp;')}\">The <b>file</b></a></body></html>".encode(), {"Content-Type": "text/html"})
        if path == "/stats":
            with LOCK:
                state = self.state(query["key"])
                body = json.dumps({"requests": state.requests, "peak": state.peak, "bytes": state.bytes, "ranges": list(state.ranges)}).encode()
            return self.reply(200, body, {"Content-Type": "application/json"})
        if path == "/picture":
            return self.reply(200, base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="), {"Content-Type": "image/png"})
        if path in ("/live.m3u8", "/live.mpd"):
            with LOCK: state = self.state(query["key"]); state.requests += 1; number = state.requests
            return self.live_dash(number) if path == "/live.mpd" else self.live_hls(number)
        if path.startswith("/hls/"):
            with LOCK: state = self.state(query.get("key", "hls")); state.open += 1; state.peak = max(state.peak, state.open)
            try: return self.stream(path[5:], query)
            finally:
                with LOCK: state.open -= 1
        # One segment many times over, each a part of its own.
        if path == "/many.m3u8":
            lines = ["#EXTM3U", "#EXT-X-TARGETDURATION:2"]
            for index in range(int(query.get("count", 40))):
                lines += ["#EXT-X-DISCONTINUITY", "#EXTINF:2.0,", f"/hls/clear/seg000.ts?key={query['key']}&n={index}" + (f"&rate={query['rate']}" if "rate" in query else "")]
            return self.reply(200, ("\n".join(lines + ["#EXT-X-ENDLIST"]) + "\n").encode(), {"Content-Type": "application/vnd.apple.mpegurl"})
        self.reply(404)

    def live_hls(self, number):
        lines = ["#EXTM3U", "#EXT-X-TARGETDURATION:2", "#EXT-X-PLAYLIST-TYPE:EVENT"]
        for address in ("/hls/clear/seg000.ts", "/hls/clear/lost.ts", "/hls/clear/seg001.ts"): lines += ["#EXTINF:2.0,", address]
        if number >= 3: lines.append("#EXT-X-ENDLIST")
        self.reply(200, ("\n".join(lines) + "\n").encode(), {"Content-Type": "application/vnd.apple.mpegurl"})

    def live_dash(self, number):
        text = (self.streams / "dash/manifest.mpd").read_text().replace('<Period id="0" start="PT0.0S">', '<Period id="0" start="PT0.0S"><BaseURL>/hls/dash/</BaseURL>')
        if number < 3: text = text.replace(' r="1"', "").replace('<S d="44168" />', "")
        if number < 5: text = text.replace('type="static"', 'type="dynamic" availabilityStartTime="%s" timeShiftBufferDepth="PT60S"' % time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(time.time() - 30))).replace('mediaPresentationDuration="PT4.0S"', "")
        self.reply(200, text.encode(), {"Content-Type": "application/dash+xml"})

    @staticmethod
    def state(key): return KEYS.setdefault(key, State())

    def file(self, query):
        key, size, seed = query.get("key", "default"), int(query.get("size", 1 << 20)), int(query.get("sign") or query.get("seed", 1))
        with LOCK:
            state = self.state(key)
            state.requests += 1; number = state.requests
            state.open += 1; state.peak = max(state.peak, state.open)
            state.ranges.append(self.headers.get("Range", "-"))
            crowded = "limit" in query and state.open > int(query["limit"])
        try:
            if crowded:
                over = query.get("over", "503")
                if over == "drop": self.close_connection = True; self.connection.shutdown(socket.SHUT_RDWR); return
                return self.reply(int(over), headers={"Retry-After": "1"} if over != "403" else {})
            if query.get("once") and number > 1: return self.reply(403)
            if number <= int(query.get("fail", 0)): return self.reply(503)
            if query.get("busy") and number % int(query["busy"]) == 0: return self.reply(503)
            if query.get("auth") == "basic" and self.headers.get("Authorization") != "Basic " + base64.b64encode(b"ann:se:cret").decode():
                return self.reply(401, headers={"WWW-Authenticate": 'Basic realm="files"'})
            self.send_file(query, state, number, size, seed)
        finally:
            with LOCK: state.open -= 1

    def send_file(self, query, state, number, size, seed):
        changed = query.get("change") and number > int(query["change"])
        if changed: seed = int(query.get("changeseed", seed + 1))
        marks = seed if not (changed and query.get("hush")) else int(query.get("sign") or query.get("seed", 1))
        if not 0 <= size <= MAX_FIXTURE: return self.reply(400, b"invalid synthetic size")
        if query.get("digest") and size > MAX_DIGEST: return self.reply(400,b"full-body synthetic digests are limited to 128 MiB")
        mode = query.get("etag", "strong")
        etag = {"strong": f'"s{marks}-{size}"', "weak": f'W/"w{marks}"', "flap": f'"f{number}"', "none": None}[mode]
        modified = None if query.get("modified") == "0" else f"Fri, 04 Dec 2026 09:00:{marks % 60:02d} GMT"
        wanted, condition, ranges = self.headers.get("Range"), self.headers.get("If-Range"), query.get("ranges", "1")
        start, end, status = 0, size - 1, 200
        if wanted and ranges == "refuse": return self.reply(403)
        if wanted and ranges not in ("0",) and (condition is None or condition in (etag, modified)):
            region = bounds(wanted,size)
            if region is None: return self.reply(416, headers={"Content-Range": f"bytes */{size}"})
            start,end = region
            status = 206
            if ranges == "wrong" and start > 0: start = max(0, start - 1000)
            if ranges == "short": end = min(end, start + 700_000 - 1)
        length = end-start+1
        self.send_response(status)
        self.send_header("Content-Type", query.get("ctype", "application/octet-stream"))
        if query.get("nolength"): self.send_header("Connection", "close"); self.close_connection = True
        else: self.send_header("Content-Length", str(length))
        if etag: self.send_header("ETag", etag)
        if modified: self.send_header("Last-Modified", modified)
        if status == 206: self.send_header("Content-Range", f"bytes {start}-{end}/{'*' if ranges == 'unknown' else size}")
        if query.get("digest"):
            actual = digest(size,seed,query["digest"]=="right")
            self.send_header("Repr-Digest", "sha-256=:" + base64.b64encode(actual).decode() + ":")
        if query.get("name"): self.send_header("Content-Disposition", "attachment; filename*=UTF-8''" + quote(query["name"]))
        self.end_headers()
        if self.command == "HEAD": return
        rate = float(query.get("rate", 0))
        if query.get("slow") and number == int(query["slow"]): rate = float(query.get("slowrate", 20_000))
        cut = int(query["drop"]) if "drop" in query and number <= int(query.get("drops", 1 << 30)) else None
        stall = int(query["stall"]) if "stall" in query and number <= int(query.get("stalls", 1)) else None
        sent, began, step = 0, time.monotonic(), 65536 if not rate else max(1024, min(65536, int(rate / 20)))
        while sent < length:
            upto = min(length, sent + step)
            for bound in (cut, stall):
                if bound is not None: upto = min(upto, bound)
            if upto > sent: self.wfile.write(slice_bytes(start + sent,upto - sent,seed))
            with LOCK: state.bytes += upto - sent
            sent = upto
            if cut is not None and sent >= cut:
                self.wfile.flush(); self.close_connection = True; self.connection.shutdown(socket.SHUT_RDWR); return
            if stall is not None and sent >= stall:
                self.close_connection = True
                self.connection.settimeout(90)
                try:
                    while self.connection.recv(1): pass
                except OSError: pass
                return
            if rate:
                ahead = sent / rate - (time.monotonic() - began)
                if ahead > 0: time.sleep(ahead)

    def stream(self, name, query):
        target = (self.streams / name).resolve()
        if self.streams.resolve() not in target.parents or not target.is_file(): return self.reply(404)
        key = query.get("key", "hls")
        with LOCK:
            state = self.state(key); state.requests += 1; state.ranges.append(name)
        if name.endswith((".m3u8", ".mpd")):
            text = target.read_text()
            if query.get("token") and name.endswith(".m3u8"):
                token = hashlib.md5(str(time.time_ns()).encode()).hexdigest()
                with LOCK: TOKENS[token] = int(query.get("uses", 1000))
                lines = []
                for line in text.splitlines():
                    if line and not line.startswith("#"):
                        extra = f"key={key}&token=1&uses={query.get('uses', 1000)}" if line.endswith(".m3u8") else f"key={key}&t={token}"
                        if query.get("rate"): extra += "&rate=" + query["rate"]
                        if query.get("alter"): extra += "&alter=1"
                        if query.get("gone"): extra += "&gone=" + query["gone"]
                        if query.get("empty"): extra += "&empty=" + query["empty"]
                        line += "?" + extra
                    lines.append(line)
                text = "\n".join(lines) + "\n"
            return self.reply(200, text.encode(), {"Content-Type": "application/dash+xml" if name.endswith(".mpd") else "application/vnd.apple.mpegurl"})
        if "t" in query:
            with LOCK:
                left = TOKENS.get(query["t"], 0)
                if left > 0: TOKENS[query["t"]] = left - 1
            if left <= 0: return self.reply(403)
        if query.get("gone") and name.endswith(query["gone"]): return self.reply(404)
        if query.get("empty") and name.endswith(query["empty"]): return self.reply(200, b"", {"Content-Type": "application/octet-stream"})
        body = target.read_bytes()
        if query.get("alter"): body = body[:300] + bytes([body[300] ^ 1]) + body[301:]
        if query.get("rate"): time.sleep(len(body) / float(query["rate"]))
        wanted = self.headers.get("Range")
        if wanted:
            region = bounds(wanted,len(body))
            if region is None: return self.reply(416,headers={"Content-Range": f"bytes */{len(body)}"})
            start,end = region
            return self.reply(206, body[start:end + 1], {"Content-Type": "application/octet-stream", "Content-Range": f"bytes {start}-{end}/{len(body)}"})
        self.reply(200, body, {"Content-Type": "application/octet-stream"})


class Server(ThreadingHTTPServer):
    daemon_threads = True
    request_queue_size = 128
    def handle_error(self, *_): pass


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, default=0)
    parser.add_argument("--streams", default="Tests/Fixtures/Streams")
    args = parser.parse_args()
    Handler.streams = Path(args.streams)
    server = Server(("127.0.0.1", args.port), Handler)
    print(server.server_address[1], flush=True)
    server.serve_forever()
