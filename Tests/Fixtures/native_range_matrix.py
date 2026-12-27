"""Only a loopback test server helper. No third-party media or network."""
from pathlib import Path
import re
def route(handler, tail, head):
    mode, _, name=tail.partition('/')
    if mode not in ('correct','wrong-range','missing') or name not in ('index.m3u8','backing.mp4'):
        handler.send_error(404);return True
    base=Path(handler.directory)/'Streams'/'a10'/'dash'
    init=(base/'init-0.m4s').read_bytes()
    a=(base/'seg-0-001.m4s').read_bytes()
    b=(base/'seg-0-002.m4s').read_bytes()
    if name=='index.m3u8':
        doc=['#EXTM3U','#EXT-X-VERSION:7','#EXT-X-PLAYLIST-TYPE:VOD','#EXT-X-TARGETDURATION:2',
             f'#EXT-X-MAP:URI="backing.mp4",BYTERANGE="{len(init)}@0"',
             '#EXTINF:2.0,',f'#EXT-X-BYTERANGE:{len(a)}@{len(init)}','backing.mp4',
             '#EXTINF:2.0,',f'#EXT-X-BYTERANGE:{len(b)}','backing.mp4','#EXT-X-ENDLIST']
        return handler.send_fixture(('\n'.join(doc)+'\n').encode(),'application/vnd.apple.mpegurl',head)
    if mode=='missing':
        handler.send_error(404);return True
    data=init+a+b; n=len(data)
    requested=handler.headers.get('Range')
    etag='\"'+__import__('hashlib').sha256(data).hexdigest()+'\"'
    if not requested:return handler.send_fixture(data,'video/mp4',head)
    m=re.fullmatch(r'bytes=(\d+)-(\d*)',requested.strip())
    if not m:
        handler.send_error(416);return True
    lo=int(m[1]);hi=min(n-1,int(m[2])) if m[2] else n-1
    if not 0<=lo<=hi<n:
        handler.send_error(416);return True
    payload=data[lo:hi+1]
    if mode=='wrong-range' and lo>=len(init):lo+=1;hi+=1
    handler.send_response(206)
    for key,val in {'Content-Type':'video/mp4','Content-Length':str(len(payload)),
                    'Accept-Ranges':'bytes','ETag':etag,'Content-Range':f'bytes {lo}-{hi}/{n}'}.items():
        handler.send_header(key,val)
    handler.end_headers()
    if not head:
        try:handler.wfile.write(payload)
        except (BrokenPipeError,ConnectionResetError):pass
    return True

