"""yt-dlp and gallery-dl for the app's Advanced Detection.

The app starts this module only when the person asks for it. `call(name, job, text)` takes and
returns JSON. Everything outside Python goes through the `_fmhost` module the app provides:

    open(job, request_json, body) -> (handle, answer_json)   one HTTP request, no redirects followed
    read(handle, count) -> bytes                              b'' at the end
    close(handle)
    evaluate(job, code) -> str                                runs JavaScript, returns what it logged
    note(job, text)                                           a line for the status under the spinner
    cancelled(job) -> bool

So requests use the iPad's own network stack (its TLS looks like Safari's, VPNs and certificates
apply), and YouTube's JavaScript challenges run in WebKit. Nothing is downloaded here: the result
lists addresses, and the app's download engine fetches them.
"""
from __future__ import annotations

import contextlib
import hashlib
import http.cookiejar
import io
import json
import os
import operator
import re
import shutil
import sys
import threading
import time
import urllib.parse
import weakref
import zipfile

import _fmhost

_local = threading.local()
_setup_lock = threading.Lock()
_ready = _adapter_ready = False

MAX_ENTRIES = 500
MAX_FORMATS = 400
MAX_FILES = 2000
MAX_HOPS = 20
# Extractors read metadata, not video bodies; the app streams actual downloads.
MAX_RESPONSE_BYTES = 64 * (1 << 20)
MAX_REQUEST_BYTES = 16 * (1 << 20)
# Mobile addresses get mobile pages, which most extractors cannot read.
DESKTOP = 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15'


class Cancelled(BaseException):
    """Not an Exception: extractors catch those and carry on with the next attempt."""


def _job() -> int:
    return getattr(_local, 'job', 0)


def _check():
    if _fmhost.cancelled(_job()):
        raise Cancelled


def _agent(options) -> str:
    agent = options.get('userAgent') or DESKTOP
    return DESKTOP if 'Mobile' in agent else agent


# One request -----------------------------------------------------------------------------------

class HostBody(io.RawIOBase):
    """The body of a response, read from the app as it arrives."""

    def __init__(self, handle):
        super().__init__()
        self._handle = handle
        self._bytes_read = 0
        if len(_local.bodies) >= 512:
            _local.bodies = [ref for ref in _local.bodies if (value := ref()) and value._handle is not None]
        _local.bodies.append(weakref.ref(self))

    def readable(self):
        return True

    def readinto(self, buffer):
        if self._handle is None or not len(buffer):
            return 0
        data = self._read_chunk(min(len(buffer), 1 << 20))
        buffer[:len(data)] = data
        if not data:
            self._release()
        return len(data)

    def _read_chunk(self, count):
        _check()
        # Read at most one byte beyond the budget to distinguish an exact
        # boundary (valid EOF) from an unexpectedly huge media response.
        remaining = MAX_RESPONSE_BYTES - self._bytes_read
        data = _fmhost.read(self._handle, min(count, remaining + 1))
        if len(data) > remaining:
            self._release()
            raise OSError("The extractor response exceeds the metadata size limit.")
        self._bytes_read += len(data)
        return data

    def readall(self):
        pieces = []
        while self._handle is not None:
            data = self._read_chunk(1 << 20)
            if not data:
                self._release()
                break
            pieces.append(data)
        return b''.join(pieces)

    def read(self, size=-1):
        if size is None or (size := operator.index(size)) < 0:
            return self.readall()
        # RawIOBase.read(size) preallocates size even when the reply is only a few bytes.
        # Grow with actual transport bytes, and keep the same per-response budget as readall.
        if self._handle is None or size == 0:
            return b''
        first = self._read_chunk(min(size, 1 << 20))
        if not first:
            self._release()
        if not first or len(first) == size:
            return first
        result = io.BytesIO(first)
        result.seek(0, io.SEEK_END)
        while result.tell() < size:
            part = self._read_chunk(min(size - result.tell(), 1 << 20))
            if not part:
                self._release()
                break
            result.write(part)
        return result.getvalue()

    def _release(self):
        handle, self._handle = self._handle, None
        if handle is not None:
            _fmhost.close(handle)

    def close(self):
        self._release()
        super().close()

    def __del__(self):
        with contextlib.suppress(Exception):
            self._release()


def _open(method, url, headers, body, timeout):
    """Sends one request. Returns (body stream, status, reason, header list, cookies, final address)."""
    _check()
    if hasattr(body, 'read'):
        body = body.read(MAX_REQUEST_BYTES + 1)
    elif body is not None and not isinstance(body, (bytes, bytearray)):
        if isinstance(body, str):
            body = body.encode()
        else:
            chunks = bytearray()
            for chunk in body:
                _check()
                if len(chunk) > MAX_REQUEST_BYTES - len(chunks):
                    raise OSError("The extractor request exceeds the size limit.")
                chunks.extend(chunk)
            body = chunks
    if body is not None and len(body) > MAX_REQUEST_BYTES:
        raise OSError("The extractor request exceeds the size limit.")
    request = {'method': method, 'url': url, 'headers': headers, 'timeout': min(120, max(1, timeout or 20))}
    handle, answer = _fmhost.open(_job(), json.dumps(request), bytes(body or b''))
    stream = HostBody(handle)
    try:
        answer = json.loads(answer)
        # The system already unpacked the body: its length and packing no longer hold.
        packed = any(name.lower() == 'content-encoding' for name, _ in answer['headers'])
        headers = [(name, value) for name, value in answer['headers']
                   if name.lower() != 'set-cookie' and not (packed and name.lower() in ('content-encoding', 'content-length'))]
        return stream, answer['status'], headers, answer.get('cookies') or []
    except BaseException:
        stream.close()
        raise


def _cookie(item) -> http.cookiejar.Cookie:
    domain = item['domain']
    return http.cookiejar.Cookie(
        version=0, name=item['name'], value=item['value'], port=None, port_specified=False, domain=domain,
        domain_specified=domain.startswith('.'), domain_initial_dot=domain.startswith('.'), path=item.get('path') or '/',
        path_specified=True, secure=bool(item.get('secure')), expires=item.get('expires'), discard=item.get('expires') is None,
        comment=None, comment_url=None, rest={'HttpOnly': None} if item.get('httpOnly') else {})


def _same_origin(a, b):
    a, b = urllib.parse.urlsplit(a), urllib.parse.urlsplit(b)
    return (a.scheme, a.hostname, a.port) == (b.scheme, b.hostname, b.port)


# Updates ---------------------------------------------------------------------------------------

_PACKAGES = {'yt_dlp': 'yt-dlp', 'yt_dlp_ejs': 'yt-dlp-ejs', 'gallery_dl': 'gallery-dl'}


def _numbers(text):
    return tuple(int(part) for part in re.findall(r'\d+', text)[:6])


def _version_in(folder):
    """The yt-dlp version in a folder, without importing it."""
    with contextlib.suppress(OSError):
        with open(os.path.join(folder, 'yt_dlp', 'version.py'), encoding='utf-8') as file:
            if found := re.search(r"__version__ = '([\d.]+)'", file.read()):
                return _numbers(found[1])
    return ()


def _use_updates(folder):
    """Puts downloaded packages in front of the app's own while they are newer."""
    if not folder or folder in sys.path:
        return
    own = max((_version_in(path) for path in sys.path), default=())
    if _version_in(folder) > own:
        sys.path.insert(0, folder)
    elif os.path.isdir(folder):
        shutil.rmtree(folder, ignore_errors=True)


def _forget():
    """Unloads the packages, so the next job loads them again from the first folder."""
    global _ready, _adapter_ready
    for name in [name for name in sys.modules if name.split('.')[0] in _PACKAGES]:
        del sys.modules[name]
    _ready = _adapter_ready = False


def _fetch(url, limit=64 << 20):
    for _ in range(6):
        body, status, headers, _cookies = _open('GET', url, {'User-Agent': DESKTOP}, None, 30)
        location = next((value for name, value in headers if name.lower() == 'location'), None)
        if status in (301, 302, 303, 307, 308) and location:
            body.close()
            url = urllib.parse.urljoin(url, location)
            continue
        if status != 200:
            raise RuntimeError(f'The update server answered {status}.')
        data = io.BytesIO()
        while piece := body.read(1 << 20):
            data.write(piece)
            if data.tell() > limit:
                raise RuntimeError('The update is unexpectedly large.')
        return data.getvalue()
    raise RuntimeError('The update server keeps redirecting.')


def _wheel(project, version=None):
    """The newest (or a given) release of a package from PyPI, checked against its published hash."""
    info = json.loads(_fetch(f'https://pypi.org/pypi/{project}/{version + "/" if version else ""}json', 32 << 20))
    for item in info['urls']:
        if item['filename'].endswith('-none-any.whl') and not item.get('yanked'):
            _fmhost.note(_job(), f'Downloading {project} {info["info"]["version"]}')
            data = _fetch(item['url'])
            if hashlib.sha256(data).hexdigest() != item['digests']['sha256']:
                raise RuntimeError('The update arrived damaged. Try again.')
            return info['info'], data
    raise RuntimeError(f'No usable release of {project} was found.')


def update(options):
    """Fetches the newest yt-dlp (with the solver it needs) and gallery-dl into the updates folder."""
    folder = options['updates']
    _use_updates(folder)
    info, main = _wheel('yt-dlp')
    current = max((_version_in(path) for path in sys.path), default=())
    if _numbers(info['version']) <= current:
        return {'version': info['version'], 'changed': False}
    solver = next((found[1] for need in info['requires_dist'] or [] if (found := re.match(r'yt-dlp-ejs==([\d.]+)', need))), None)
    archives = [main, _wheel('yt-dlp-ejs', solver)[1], _wheel('gallery-dl')[1]]
    staged = folder + '.new'
    shutil.rmtree(staged, ignore_errors=True)
    for data in archives:
        with zipfile.ZipFile(io.BytesIO(data)) as archive:
            for name in archive.namelist():
                parts = name.split('/')
                if parts[0] in _PACKAGES and '..' not in parts and '\\' not in name and not name.endswith('/'):
                    archive.extract(name, staged)
    if _version_in(staged) != _numbers(info['version']):
        raise RuntimeError('The update is incomplete.')
    with _setup_lock:
        shutil.rmtree(folder, ignore_errors=True)
        os.replace(staged, folder)
        if folder in sys.path:
            sys.path.remove(folder)
        sys.path.insert(0, folder)
        sys.path_importer_cache.clear()
        _forget()
    try:
        _setup()
    except Exception as error:
        # A release that does not load here is taken back; the app's own copy works as before.
        with _setup_lock:
            sys.path.remove(folder)
            shutil.rmtree(folder, ignore_errors=True)
            _forget()
        raise RuntimeError('The new version does not work in this app yet. The current one is kept.') from error
    return {'version': info['version'], 'changed': True}


# yt-dlp ----------------------------------------------------------------------------------------

def _setup():
    """Loads yt-dlp once and adds the app's request handler and JavaScript runtime to it."""
    global _ready
    with _setup_lock:
        if _ready:
            return
        import yt_dlp  # noqa: F401
        from yt_dlp.extractor.youtube.jsc._builtin.ejs import EJSBaseJCP
        from yt_dlp.extractor.youtube.jsc.provider import JsChallengeProviderError
        from yt_dlp.extractor.youtube.jsc.provider import register_preference as prefer_runtime
        from yt_dlp.extractor.youtube.jsc.provider import register_provider
        from yt_dlp.networking import Response
        from yt_dlp.networking._helper import get_redirect_method
        from yt_dlp.networking.common import Features, register_preference, register_rh
        from yt_dlp.networking.exceptions import HTTPError, TransportError
        from yt_dlp.networking.impersonate import ImpersonateRequestHandler, ImpersonateTarget

        @register_rh
        class AppRH(ImpersonateRequestHandler):
            RH_NAME = 'app'
            _SUPPORTED_URL_SCHEMES = ('http', 'https')
            _SUPPORTED_PROXY_SCHEMES = None
            _SUPPORTED_FEATURES = (Features.NO_PROXY, Features.ALL_PROXY)
            # A site that wants "a browser" gets one: these requests leave through the system.
            _SUPPORTED_IMPERSONATE_TARGET_MAP = {
                ImpersonateTarget(client): client for client in ('safari', 'chrome', 'edge', 'firefox')}

            def _check_extensions(self, extensions):
                super()._check_extensions(extensions)
                for name in ('impersonate', 'cookiejar', 'timeout', 'legacy_ssl', 'keep_header_casing'):
                    extensions.pop(name, None)

            def _send(self, request):
                agent = self.headers.get('User-Agent')
                if self._get_request_target(request) is not None:
                    headers = dict(self._get_impersonate_headers(request))
                else:
                    headers = dict(self._get_headers(request))
                headers = {name: value for name, value in headers.items() if name.lower() not in ('accept-encoding', 'cookie', 'host', 'content-length')}
                if agent and not any(name.lower() == 'user-agent' for name in headers):
                    headers['User-Agent'] = agent
                jar, url, method, body = self._get_cookiejar(request), request.url, request.method, request.data
                timeout, seen = self._calculate_timeout(request), {}
                for hop in range(MAX_HOPS + 1):
                    sent = dict(headers)
                    if cookies := jar.get_cookie_header(url):
                        sent['Cookie'] = cookies
                    try:
                        stream, status, received, fresh = _open(method, url, sent, body, timeout)
                    except OSError as error:
                        raise TransportError(str(error), cause=error) from error
                    for item in fresh:
                        jar.set_cookie(_cookie(item))
                    location = next((value for name, value in received if name.lower() == 'location'), None)
                    if status in (301, 302, 303, 307, 308) and location:
                        target = urllib.parse.urljoin(url, location)
                        if urllib.parse.urlsplit(target).scheme in ('http', 'https'):
                            stream.close()
                            seen[target] = seen.get(target, 0) + 1
                            if hop == MAX_HOPS or seen[target] > 4:
                                raise HTTPError(Response(io.BytesIO(b''), url, dict(received), status), redirect_loop=True)
                            changed = get_redirect_method(method, status)
                            if changed != method:
                                method, body = changed, None
                                headers = {name: value for name, value in headers.items() if name.lower() != 'content-type'}
                            if not _same_origin(url, target):
                                headers = {name: value for name, value in headers.items() if name.lower() != 'authorization'}
                            url = target
                            continue
                    merged = {}
                    for name, value in received:
                        merged[name] = f'{merged[name]}, {value}' if name in merged else value
                    response = Response(stream, url, merged, status)
                    if not 200 <= status < 300:
                        raise HTTPError(response)
                    return response

        @register_preference(AppRH)
        def prefer_app(_handler, _request):
            return 10_000

        @register_provider
        class WebKitJCP(EJSBaseJCP):
            PROVIDER_NAME = JS_RUNTIME_NAME = 'webkit'

            def is_available(self, /):
                return self._available

            def _run_js_runtime(self, stdin, /):
                _check()
                try:
                    return _fmhost.evaluate(_job(), stdin)
                except OSError as error:
                    raise JsChallengeProviderError(str(error)) from error

        @prefer_runtime(WebKitJCP)
        def prefer_webkit(_provider, _requests):
            return 10_000

        _ready = True


class _Log:
    """yt-dlp's messages: the steps go to the status line, the last error is kept for the person."""

    def __init__(self):
        self.errors = []

    def debug(self, message):
        _check()
        if not message.startswith('[debug]') and message.startswith('['):
            _fmhost.note(_job(), message[:300])

    def info(self, message):
        self.debug(message)

    def warning(self, message):
        pass

    def error(self, message):
        self.errors.append(message)


def _downloader(options, log, flat):
    import yt_dlp
    languages = options.get('languages') or ['en']
    params = {
        'quiet': True, 'noprogress': True, 'no_color': True, 'logger': log, 'cachedir': options.get('cache') or False,
        'skip_download': True, 'format': 'bv*+ba/b', 'ignore_no_formats_error': True, 'check_formats': False,
        'writesubtitles': True, 'writeautomaticsub': True, 'subtitleslangs': languages, 'socket_timeout': 20, 'retries': 2, 'extractor_retries': 2,
        'noplaylist': True, 'extract_flat': 'in_playlist' if flat else False, 'lazy_playlist': False,
        'playlist_items': f'1:{MAX_ENTRIES}', 'js_runtimes': {}, 'color': {'stdout': 'never', 'stderr': 'never'},
        'enable_file_urls': False, 'usenetrc': False, 'proxy': '',
    }
    params['http_headers'] = {'User-Agent': _agent(options)}
    if options.get('referer'):
        params['http_headers']['Referer'] = options['referer']
    downloader = yt_dlp.YoutubeDL(params, auto_init=True)
    for item in options.get('cookies') or []:
        with contextlib.suppress(Exception):
            downloader.cookiejar.set_cookie(_cookie(item))
    return downloader


_TRACKED = ('url', 'ext', 'protocol', 'width', 'height', 'fps', 'vcodec', 'acodec', 'tbr', 'vbr', 'abr', 'filesize', 'filesize_approx',
            'dynamic_range', 'language', 'language_preference', 'format_note', 'manifest_url', 'has_drm', 'audio_channels', 'container', 'quality')
_PROTOCOLS = {'http', 'https', 'm3u8', 'm3u8_native', 'http_dash_segments'}


def _format(item):
    if str(item.get('protocol') or 'https').split('+')[0] not in _PROTOCOLS or not item.get('url'):
        return None
    result = {name: item[name] for name in _TRACKED if item.get(name) is not None and not isinstance(item[name], (dict, list))}
    result['id'] = str(item.get('format_id') or '')
    headers = {str(name): str(value) for name, value in (item.get('http_headers') or {}).items()}
    if headers:
        result['headers'] = headers
    if item.get('protocol') == 'http_dash_segments' and (fragments := item.get('fragments')):
        if callable(fragments):  # A live stream from its start: the newest pieces only.
            return None
        base, pieces = item.get('fragment_base_url') or '', []
        for fragment in fragments:
            url = fragment.get('url') or urllib.parse.urljoin(base, fragment.get('path') or '')
            if not url.startswith(('http://', 'https://')):
                return None
            pieces.append([url, fragment.get('duration')])
        result['fragments'] = pieces
    return result


def _subtitles(info, languages):
    """Written captions in every language; machine captions only in the person's and the video's own."""
    wanted = {language.split('-')[0].lower() for language in languages}
    if info.get('language'):
        wanted.add(str(info['language']).split('-')[0].lower())
    result, seen = [], set()

    def add(language, tracks, automatic):
        for kind in ('vtt', 'ttml', 'srt'):
            track = next((item for item in tracks if item.get('ext') == kind and str(item.get('url') or '').startswith('http')
                          and item.get('protocol') in (None, 'http', 'https')), None)
            if track:
                seen.update((language, language.removesuffix('-orig')))
                result.append({'language': language, 'name': track.get('name') or language, 'url': track['url'], 'ext': kind, 'automatic': automatic})
                return

    for language, tracks in (info.get('subtitles') or {}).items():
        if language not in ('live_chat', 'danmaku', 'comments', 'rechat'):
            add(language, tracks or [], False)
    for language, tracks in (info.get('automatic_captions') or {}).items():
        plain = language.removesuffix('-orig')
        if plain.split('-')[0].lower() in wanted and language not in seen and plain not in seen:
            add(language, tracks or [], True)
    return result[:80]


def _video(info, languages):
    formats = [made for item in (info.get('formats') or ([info] if info.get('url') else [])) if (made := _format(item))]
    # yt-dlp sorts worst first.
    formats = formats[::-1][:MAX_FORMATS]
    duration = info.get('duration')
    return {
        'kind': 'video', 'id': str(info.get('id') or ''), 'title': str(info.get('title') or 'Video')[:300],
        'author': str(info.get('channel') or info.get('uploader') or info.get('creator') or '')[:200] or None,
        'duration': float(duration) if isinstance(duration, (int, float)) and duration > 0 else None,
        'thumbnail': info.get('thumbnail'), 'page': info.get('webpage_url') or info.get('original_url'),
        'site': info.get('extractor_key') or info.get('extractor') or '', 'live': bool(info.get('is_live')),
        'formats': formats, 'subtitles': _subtitles(info, languages),
    }


def _unnumber(video):
    """The only player on a page: "Title (1)" is yt-dlp's numbering, not its name."""
    if video['site'] in ('Generic', 'HTML5MediaEmbed'):
        video['title'] = video['title'].removesuffix(' (1)')


def _entry(item):
    url = item.get('webpage_url') or item.get('url')
    if not url or not str(url).startswith(('http://', 'https://')):
        return None
    thumbnails = item.get('thumbnails') or []
    duration = item.get('duration')
    return {
        'title': str(item.get('title') or item.get('id') or urllib.parse.urlsplit(url).path)[:300], 'page': url,
        'duration': float(duration) if isinstance(duration, (int, float)) and duration > 0 else None,
        'thumbnail': item.get('thumbnail') or (thumbnails[0].get('url') if thumbnails else None),
    }


def _cookies_for(jar, videos):
    """Cookies the extraction left for the media hosts (the app adds them to the download)."""
    hosts, result, seen = set(), [], set()
    for video in videos:
        for item in video['formats']:
            address = item['fragments'][0][0] if item.get('fragments') else item['url']
            parts = urllib.parse.urlsplit(address)
            if (parts.scheme, parts.netloc) in hosts:
                continue
            hosts.add((parts.scheme, parts.netloc))
            for cookie in jar.get_cookies_for_url(address):
                key = (cookie.domain, cookie.path, cookie.name)
                if key not in seen and len(result) < 200:
                    seen.add(key)
                    result.append({'domain': cookie.domain, 'path': cookie.path, 'name': cookie.name, 'value': cookie.value or '',
                                   'secure': bool(cookie.secure), 'expires': cookie.expires})
    return result


def extract(options):
    """What yt-dlp finds at an address: videos with every format, or the entries of a playlist."""
    _setup()
    log = _Log()
    with _downloader(options, log, flat=True) as downloader:
        info = downloader.extract_info(options['url'], download=False)
        if info is None:
            raise RuntimeError(_readable(log.errors[-1]) if log.errors else 'Nothing to download was found on this page.')
        languages = options.get('languages') or ['en']
        if info.get('_type') in ('playlist', 'multi_video'):
            items = [item for item in info.get('entries') or [] if item]
            # A page whose entries are already complete (several embedded players) shows them all.
            videos = [_video(item, languages) for item in items if item.get('formats')]
            videos = [video for video in videos if video['formats']]
            entries = [made for item in items if not item.get('formats') and (made := _entry(item))]
            if len(entries) == 1 and not videos:
                single = downloader.extract_info(entries[0]['page'], download=False)
                if single and single.get('formats'):
                    videos, entries = [_video(single, languages)], []
            if not videos and not entries:
                raise RuntimeError(_readable(log.errors[-1]) if log.errors else 'Nothing to download was found on this page.')
            if len(videos) == 1 and not entries:
                _unnumber(videos[0])
            return {'title': str(info.get('title') or '')[:300], 'videos': videos, 'entries': entries,
                    'cookies': _cookies_for(downloader.cookiejar, videos), 'more': len(items) >= MAX_ENTRIES}
        video = _video(info, languages)
        _unnumber(video)
        if not video['formats']:
            if any(item.get('has_drm') for item in info.get('formats') or []) or info.get('_has_drm'):
                raise RuntimeError('This video is protected by DRM and can’t be saved.')
            raise RuntimeError(_readable(log.errors[-1]) if log.errors else 'This video has no format the app can save.')
        return {'title': video['title'], 'videos': [video], 'entries': [], 'cookies': _cookies_for(downloader.cookiejar, [video]), 'more': False}


def _readable(message):
    """An extractor's error without its prefix, its advice for the command line and its bug report text."""
    text = str(message)
    for prefix in ('ERROR: ',):
        text = text.removeprefix(prefix)
    if text.startswith('[') and '] ' in text:
        text = text.split('] ', 1)[1]
        head, _, rest = text.partition(': ')
        if rest and ' ' not in head:
            text = rest
    for marker in ('; please report this issue', ' please report this issue', ' Use --', ' (caused by', '. See  https://github.com/yt-dlp', ' Confirm you are on the latest', ' If it is not, then use', ' (with --', ' Try --'):
        text = text.split(marker)[0]
    return text.strip().rstrip(';').strip()[:400] or 'Nothing to download was found on this page.'


def supports(options):
    """The extractor made for this address, if any (the generic one tries every page)."""
    _setup()
    from yt_dlp.extractor import gen_extractor_classes
    url = options['url']
    for extractor in gen_extractor_classes():
        if extractor.IE_NAME != 'generic' and extractor.suitable(url):
            return {'site': extractor.IE_NAME.split(':')[0]}
    return {'site': None}


# gallery-dl ------------------------------------------------------------------------------------

def _setup_galleries():
    global _adapter_ready
    with _setup_lock:
        if _adapter_ready:
            return
        import requests
        import requests.adapters
        from gallery_dl import config
        from urllib3 import HTTPHeaderDict, HTTPResponse

        class AppAdapter(requests.adapters.BaseAdapter):
            def send(self, request, stream=False, timeout=None, verify=True, cert=None, proxies=None):
                seconds = timeout[-1] if isinstance(timeout, tuple) else timeout
                headers = {name: value.decode('latin-1') if isinstance(value, bytes) else value
                           for name, value in request.headers.items() if name.lower() not in ('accept-encoding', 'content-length', 'host')}
                try:
                    body, status, received, cookies = _open(request.method, request.url, headers, request.body, seconds or 30)
                except OSError as error:
                    raise requests.exceptions.ConnectionError(error, request=request) from error
                response = requests.Response()
                response.status_code = status
                response.url = request.url
                response.request = request
                response.connection = self
                response.headers = requests.structures.CaseInsensitiveDict(received)
                response.encoding = requests.utils.get_encoding_from_headers(response.headers)
                response.reason = ''
                response.raw = HTTPResponse(body=body, headers=HTTPHeaderDict(received), status=status, preload_content=False, decode_content=False)
                for item in cookies:
                    response.cookies.set_cookie(_cookie(item))
                return response

            def close(self):
                pass

        # `requests` copies the cookies of an answer itself only for its own connections.
        original = requests.Session.__init__

        def prepared(self, *args, **kwargs):
            original(self, *args, **kwargs)
            adapter = AppAdapter()
            self.mount('https://', adapter)
            self.mount('http://', adapter)
            self.hooks['response'].append(lambda response, *_, **__: self.cookies.update(response.cookies))

        requests.Session.__init__ = prepared
        config.load = lambda *_, **__: None
        config.clear()
        _adapter_ready = True


def gallery(options):
    """The pictures of a gallery, post or profile, with a name for each and the headers it needs."""
    _setup_galleries()
    from gallery_dl import config, exception, extractor, job, text

    url = options['url']
    found = extractor.find(url)
    if found is None:
        return {'site': None, 'title': '', 'files': []}
    config.set(('extractor',), 'cache', ':memory:')
    config.set(('cache',), 'file', ':memory:')
    config.set(('extractor',), 'proxy-env', False)
    config.set(('extractor',), 'ytdl', False)
    config.set(('extractor',), 'user-agent', _agent(options))
    files, title = [], [options.get('title') or '']

    class Full(BaseException):
        pass

    class Collect(job.Job):
        def __init__(self, source, parent=None, depth=0):
            super().__init__(source, parent)
            self.depth = depth

        def run(self):
            self._init()
            # The browser's sign-ins; the jar sends each to its own site only.
            for item in options.get('cookies') or []:
                with contextlib.suppress(Exception):
                    self.extractor.session.cookies.set_cookie(_cookie(item))
            try:
                self.dispatch(self.extractor)
            except exception.StopExtraction:
                pass

        def handle_directory(self, kwdict):
            _check()
            name = kwdict.get('title') or kwdict.get('gallery') or kwdict.get('album')
            if name and not title[0]:
                title[0] = str(name)[:200]

        def handle_url(self, address, kwdict):
            _check()
            if address.startswith('ytdl:') or address.startswith('text:') or not address.startswith(('http://', 'https://')):
                return
            name = '.'.join(filter(None, (str(kwdict.get('filename') or ''), str(kwdict.get('extension') or ''))))
            headers = {str(key): str(value) for key, value in (kwdict.get('_http_headers') or {}).items() if value}
            referer = self.extractor.session.headers.get('Referer')
            if referer and 'Referer' not in headers:
                headers['Referer'] = referer.decode('latin-1') if isinstance(referer, bytes) else referer
            files.append({'url': address, 'name': os.path.basename(name)[:200] or text.nameext_from_url(address).get('filename') or 'Picture', 'headers': headers})
            if len(files) % 20 == 0:
                _fmhost.note(_job(), f'{len(files)} pictures found')
            if len(files) >= MAX_FILES:
                raise Full

        def handle_queue(self, address, kwdict):
            _check()
            if self.depth >= 2:
                return
            made = kwdict.get('_extractor')
            source = made.from_url(address) if made else extractor.find(address)
            if source:
                with contextlib.suppress(exception.GalleryDLException):
                    Collect(source, self, self.depth + 1).run()

        def handle_finalize(self):
            pass

    with contextlib.suppress(Full):
        try:
            Collect(found).run()
        except exception.GalleryDLException as error:
            if not files:
                raise RuntimeError(_readable(str(error) or type(error).__name__)) from error
    return {'site': found.category, 'title': title[0], 'files': files}


def version(_options):
    import gallery_dl.version
    import yt_dlp.version
    return {'ytdlp': yt_dlp.version.__version__, 'gallery': gallery_dl.version.__version__, 'python': sys.version.split()[0]}


# Entry -----------------------------------------------------------------------------------------

_CALLS = {'extract': extract, 'supports': supports, 'gallery': gallery, 'version': version, 'update': update}


def call(name, job, text):
    """One request of the app. Never raises: the answer holds either `result` or `error`."""
    _local.job, _local.bodies = job, []
    started = time.monotonic()
    try:
        options = json.loads(text)
        _use_updates(options.get('updates'))
        result = {'result': _CALLS[name](options)}
    except Cancelled:
        result = {'cancelled': True}
    except RecursionError:
        result = {'error': 'This page is too deeply nested to read.'}
    except Exception as error:  # noqa: BLE001 - every failure is told, none may end the interpreter
        cause = getattr(error, 'exc_info', None)
        if cause and isinstance(cause[1], Cancelled):
            result = {'cancelled': True}
        else:
            result = {'error': _readable(error), 'type': type(error).__name__,
                      'unsupported': type(error).__name__ == 'UnsupportedError' or 'Unsupported URL' in str(error),
                      'needsSignIn': any(words in str(error).lower() for words in ('log in', 'login', 'sign in', 'cookies', 'private video', 'members-only'))}
    finally:
        # Answers an extractor only looked at the start of would keep their connection open.
        for body in [found for reference in _local.bodies if (found := reference())]:
            with contextlib.suppress(Exception):
                body.close()
        _local.job, _local.bodies = 0, []
    result['seconds'] = round(time.monotonic() - started, 2)
    return json.dumps(result, ensure_ascii=False, allow_nan=False, default=str)
