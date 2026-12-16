// Seeded fuzz of the media detection script (App/Browser/BrowserMediaScript.swift) under jsdom:
// random pages with media elements, inline scripts and JSON holding manifest addresses (also with
// escaped slashes), fetch/XHR bodies, Media Source and DRM calls in random order. The script must
// never throw, and every report must be a bounded HTTP(S) item of a known kind.
import { readFileSync } from 'node:fs';
import { createRequire } from 'node:module';
const require = createRequire(new URL('../../.tools/node-shield/package.json', import.meta.url));
const { JSDOM } = require('jsdom');

const swift = readFileSync(new URL('../../App/Browser/BrowserMediaScript.swift', import.meta.url), 'utf8');
const literal = name => swift.split('static let ' + name + ' = #"""')[1].split('"""#')[0];
const source = literal('source').replace('\\#(manifestDiscovery)', () => literal('manifestDiscovery'));
let seed = BigInt(process.argv[2] ?? '0x5eed2026');
const cases = Number(process.argv[3] ?? 400);
function next() { seed = (seed * 6364136223846793005n + 1442695040888963407n) & ((1n << 64n) - 1n); return Number(seed >> 33n); }
const pick = list => list[next() % list.length];
const kinds = new Set(['hls', 'dash', 'video', 'audio', 'media', 'blob']);
const hosts = ['https://cdn.example.com', 'http://media.test:8080', 'https://x.y'];
const paths = ['/master.m3u8', '/v/index.m3u8?token=abc&exp=1', '/dash/manifest.mpd', '/clip.mp4', '/song.mp3', '/a/b', '/seg-001.m4s', '/live/playlist.m3u8#t=1'];
function address() { return pick(hosts) + pick(paths); }
function escaped(url) { return pick([url, url.replace(/\//g, '\\/'), url.replace(/\//g, '\\u002F'), encodeURI(url)]); }
let failures = 0, reports = 0, manifests = 0;
for (let index = 0; index < cases; index++) {
  const parts = [];
  for (let n = next() % 6; n >= 0; n--) {
    switch (next() % 7) {
      case 0: parts.push(`<video src="${address()}"></video>`); break;
      case 1: parts.push(`<script>var config = {"file":"${escaped(address())}","hls":"${escaped(address())}"};</script>`); break;
      case 2: parts.push(`<script type="application/ld+json">{"@type":"VideoObject","contentUrl":"${address()}","name":"T"}</script>`); break;
      case 3: parts.push(`<a href="${address()}">x</a>`); break;
      case 4: parts.push(`<meta property="og:video" content="${address()}">`); break;
      case 5: parts.push(`<iframe src="${address()}"></iframe>`); break;
      default: parts.push(`<script>${'x'.repeat(next() % 3000)} "${escaped(address())}"</script>`);
    }
  }
  const dom = new JSDOM(`<!doctype html><html><head></head><body>${parts.join('')}</body></html>`, { url: 'https://page.example.com/watch', runScripts: 'outside-only' });
  const { window } = dom;
  const messages = [];
  window.webkit = { messageHandlers: { media: { postMessage: m => messages.push(JSON.parse(JSON.stringify(m))) } } };
  window.Response = class FakeResponse {
    constructor(body, url) { this.body = body; this.url = url; this.status = 200; this.headers = { get: () => 'text/plain' }; }
    async text() { return this.body; }
    async json() { return JSON.parse(this.body); }
    async arrayBuffer() { return new TextEncoder().encode(this.body).buffer; }
    async blob() { return { type: 'text/plain', size: this.body.length }; }
  };
  window.fetch = async () => new window.Response(`{"stream":"${escaped(address())}","list":["${escaped(address())}"]}`, address());
  window.MediaSource = function () {}; window.MediaSource.prototype.addSourceBuffer = function () { return {}; };
  window.navigator.requestMediaKeySystemAccess = () => Promise.resolve({});
  try {
    window.eval(source);
    for (let step = next() % 8; step > 0; step--) {
      switch (next() % 5) {
        case 0: window.__fmMediaTools.scan(); break;
        case 1: new window.MediaSource().addSourceBuffer('video/mp4; codecs="avc1.64001f"'); break;
        case 2: window.navigator.requestMediaKeySystemAccess(pick(['com.widevine.alpha', 'com.apple.fps.1_0'])); break;
        case 3: { const s = window.document.createElement('script'); s.textContent = `x="${escaped(address())}"`; window.document.body.append(s); break; }
        default: await window.fetch('x').then(r => r.text()).catch(() => {});
      }
    }
    window.__fmMediaTools.scan();
    await new Promise(r => setTimeout(r, 90));
  } catch (error) { failures++; console.error('case', index, error); }
  for (const message of messages) {
    if (!Array.isArray(message.items) || message.items.length > 64) { failures++; console.error('bad batch', message); continue; }
    for (const item of message.items) {
      reports++;
      if (item.kind === 'hls' || item.kind === 'dash') manifests++;
      const ok = typeof item.url === 'string' && item.url.length <= 8192 && /^https?:\/\//.test(item.url) && kinds.has(item.kind) && !item.url.includes('\\');
      if (!ok) { failures++; console.error('bad item', item); }
    }
    if (message.drm !== undefined && (typeof message.drm !== 'string' || message.drm.length > 80)) { failures++; console.error('bad drm', message); }
  }
  window.close();
}
// The embedded-player format is read as data, including the signed query.
for (const [radix, shouldDetect] of [[36, true], [93, false]]) {
  const packed = "(function(){return false;}('0:\/\/1.2/3.4?5=6&7=8'," + radix + ",9,'https|cdn|test|master|m3u8|token|abc|expires|123'.split('|')))";
  const dom = new JSDOM("<script>" + packed + "</script>", { url: 'https://frame.example/player', runScripts: 'outside-only' });
  const urls = [];
  dom.window.webkit = { messageHandlers: { media: { postMessage: batch => urls.push(...batch.items.map(item => item.url)) } } };
  dom.window.eval(source);
  dom.window.__fmMediaTools.scan();
  const actual = urls.includes('https://cdn.test/master.m3u8?token=abc&expires=123');
  if (actual !== shouldDetect) { failures++; console.error('Packed manifest detection', radix, urls); }
  dom.window.close();
}
console.log(`media script fuzz: ${cases} pages, ${reports} reports (${manifests} manifests), ${failures} failures`);
process.exit(failures ? 1 : 0);
