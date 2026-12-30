"""Stands in for the app's `_fmhost` module: the same contract, with urllib and Node.

As in the app, one call sends one request, redirects are not followed, and the body is unpacked.
"""
import gzip
import http.cookies
import io
import itertools
import json
import shutil
import subprocess
import threading
import urllib.error
import urllib.request
import zlib

_handles, _numbers, _lock = {}, itertools.count(1), threading.Lock()
cancelled_jobs, notes, requests = set(), [], []


class _Stay(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *_):
        return None


_opener = urllib.request.build_opener(_Stay)


def open(job, text, body):
    request = json.loads(text)
    requests.append(request)
    made = urllib.request.Request(request['url'], data=body or None, method=request['method'], headers={**request['headers'], 'Accept-Encoding': 'gzip, deflate'})
    try:
        answer = _opener.open(made, timeout=request['timeout'])
    except urllib.error.HTTPError as error:
        answer = error
    except urllib.error.URLError as error:
        raise OSError(str(error.reason)) from error
    cookies = []
    host = urllib.request.urlparse(request['url']).hostname
    for value in answer.headers.get_all('Set-Cookie') or []:
        jar = http.cookies.SimpleCookie()
        try:
            jar.load(value)
        except http.cookies.CookieError:
            continue
        for name, item in jar.items():
            domain = item['domain']
            cookies.append({'name': name, 'value': item.value, 'domain': ('.' + domain.lstrip('.')) if domain else host, 'path': item['path'] or '/', 'secure': bool(item['secure'])})
    stream, packing = answer, (answer.headers.get('Content-Encoding') or '').lower()
    if packing == 'gzip':
        stream = io.BytesIO(gzip.decompress(answer.read()) if request['method'] != 'HEAD' else b'')
    elif packing == 'deflate':
        stream = io.BytesIO(zlib.decompress(answer.read(), -15))
    with _lock:
        handle = next(_numbers)
        _handles[handle] = stream
    return handle, json.dumps({'status': answer.status, 'headers': list(answer.headers.items()), 'cookies': cookies})


def read(handle, count):
    return _handles[handle].read(count) or b''


def close(handle):
    with _lock:
        stream = _handles.pop(handle, None)
    if stream:
        stream.close()


def open_handles():
    return len(_handles)


def evaluate(_job, code):
    node = shutil.which('node')
    if not node:
        raise OSError('Node is needed to run page scripts here')
    result = subprocess.run([node, '-'], input=code, capture_output=True, text=True, encoding='utf-8', timeout=120)
    if result.returncode:
        raise OSError(result.stderr[-500:])
    return result.stdout


def note(_job, text):
    notes.append(text)


def cancelled(job):
    return job in cancelled_jobs
