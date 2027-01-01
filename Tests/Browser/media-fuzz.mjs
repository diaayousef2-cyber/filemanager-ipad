// Seeded fuzz of the media detection script (App/Browser/Scripts/BrowserMedia.js) under jsdom:
// random pages with media elements, inline scripts and JSON holding manifest addresses (also with
// escaped slashes), fetch/XHR bodies, Media Source and DRM calls in random order. The script must
// never throw, and every report must be a bounded HTTP(S) item of a known kind.
import { readFileSync } from 'node:fs';
import { createRequire } from 'node:module';
const require = createRequire(new URL('../../.tools/node-shield/package.json', import.meta.url));
const { JSDOM } = require('jsdom');

const file = path => readFileSync(new URL('../../App/' + path, import.meta.url), 'utf8');
const addresses = file('Browser/Scripts/BrowserMediaAddresses.js');
// Joined with the page kit, as `BrowserScripts` does.
const source = '(()=>{const kit=(' + file('Shield/Scripts/PageKit.js') + ')();(' + file('Browser/Scripts/BrowserMedia.js').replace('/*MEDIA_ADDRESSES*/', () => addresses) + ')(kit,{"tools":"__fmMediaTools"});})();';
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
// Every way pages hide a stream address, each next to unrelated text.
{
  const dom = new JSDOM('', { runScripts: 'outside-only' });
  dom.window.eval(addresses + ';window.find = fmMediaAddresses;');
  const { find } = dom.window;
  const url = 'https://cdn7.site.example/hls/a_b/master.m3u8?t=x-Y_z&s=179&e=28800';
  const base64 = Buffer.from(url).toString('base64');
  const forms = {
    plain: `file:"${url}"`,
    json: JSON.stringify({ file: url }).replace(/\//g, '\\/'),
    twice: JSON.stringify(JSON.stringify({ file: url }).replace(/\//g, '\\/')),
    unicode: `"${url.replace(/\//g, '\\u002F').replace(/&/g, '\\u0026')}"`,
    hex: `'${url.replace(/\//g, '\\x2f').replace(/:/g, '\\x3a')}'`,
    html: `<x src="${url.replace(/&/g, '&amp;')}">`,
    query: `https://player.example/embed?src=${encodeURIComponent(url)}&autoplay=1`,
    base64: `atob("${base64}")`,
    base64url: `"${base64.replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '')}"`,
    protocolRelative: `src:'${url.slice(6)}'`,
    template: 'const u = `' + url + '`;',
    doubleQuotedPack: `}("0 1='2://3.4.5/6/7/8.9?t=x-Y_z&s=179&e=28800'",10,10,"var|file|https|cdn7|site|example|hls|a_b|master|m3u8".split("|"))`,
  };
  for (const [name, text] of Object.entries(forms)) {
    const list = find(`var a=1;/* https://other.example/page */ ${text}; done()`);
    if (!list.includes(url)) { failures++; console.error('Hidden address', name, list); }
  }
  if (find('src: "/vod/movie/index.m3u8?id=1"')[0] !== '/vod/movie/index.m3u8?id=1') { failures++; console.error('Relative address'); }
  if (find(`"${url.replace('m3u8', 'mp4')}"`).length || find(`"${url.replace('m3u8', 'mp4')}"`, true).length !== 1) { failures++; console.error('Files are optional'); }
  // Hostile text never makes the scan slow.
  const hostile = ["}('", '\\/', 'https://', "'aHR0c", '%3A%2F%2F', '"a/', 'https:\\/\\/a', "}('\\'", "'.split('|')", '"//', '.m3u8'];
  for (let index = 0; index < 60; index++) {
    let text = '';
    const piece = index < hostile.length ? hostile[index] : pick(hostile) + pick(hostile) + pick(['', ' ', '"', "'", ',1,2,']);
    while (text.length < 600_000) text += piece;
    if (index % 2) text += ".split('|')";
    const begun = performance.now();
    find(text, true);
    const took = performance.now() - begun;
    if (took > 1500) { failures++; console.error('Slow scan', JSON.stringify(piece), Math.round(took) + ' ms'); }
  }
  dom.window.close();
}
// Which videos play: reported once per change, also when a playing video is taken out of the page or
// lives in a shadow tree, and the controls reach the video that played last.
{
  const dom = new JSDOM('<!doctype html><body><video id="a"></video><video id="b"></video><audio id="c"></audio><div id="host"></div></body>', { url: 'https://page.example/watch', runScripts: 'outside-only' });
  const { window } = dom, { document } = window;
  const states = [];
  window.webkit = { messageHandlers: { media: { postMessage: m => { if (typeof m.playing === 'boolean') states.push(m); } } } };
  window.eval(source);
  const shadow = document.getElementById('host').attachShadow({ mode: 'closed' });
  shadow.innerHTML = '<video></video>';
  const videos = [document.getElementById('a'), document.getElementById('b'), shadow.querySelector('video')];
  const audio = document.getElementById('c');
  for (const media of [...videos, audio]) Object.defineProperties(media, {
    paused: { get() { return !this.going; } }, ended: { get() { return !!this.over; } }, duration: { value: 100 }, currentTime: { value: 50, writable: true }, playbackRate: { value: 1, writable: true },
  });
  const fire = (media, type) => media.dispatchEvent(new window.Event(type));
  const expect = (value, what) => { if (value !== true) { failures++; console.error('Playing:', what, states.map(s => s.playing)); } };
  audio.going = true; fire(audio, 'playing');
  expect(states.length === 0, 'sound alone is no video');
  const running = new Set();
  for (let step = 0; step < 400; step++) {
    const video = pick(videos);
    switch (next() % 4) {
      case 0: case 1: video.going = true; video.over = false; fire(video, 'playing'); running.add(video); break;
      case 2: video.going = false; fire(video, 'pause'); running.delete(video); break;
      default: video.over = true; fire(video, 'ended'); running.delete(video);
    }
    const now = running.size > 0;
    expect((states.at(-1)?.playing ?? false) === now, 'state after step ' + step);
  }
  expect(states.every((s, i) => i === 0 || s.playing !== states[i - 1].playing), 'only changes are reported');
  expect(new Set(states.map(s => s.frame)).size === 1 && states[0].frame.length > 3 && states[0].frame.length <= 40, 'one name for the frame');
  for (const video of videos) { video.going = false; fire(video, 'pause'); }
  videos[0].going = true; videos[0].over = false; fire(videos[0], 'playing');
  window.__fmMediaTools.control('skip', 10); expect(videos[0].currentTime === 60 && videos[1].currentTime === 50, 'skips the one that plays');
  window.__fmMediaTools.control('skip', 1000); expect(videos[0].currentTime === 100, 'not past the end');
  window.__fmMediaTools.control('loop', 1); expect(videos[0].loop === true, 'repeats');
  window.__fmMediaTools.speed(2); expect(videos[0].playbackRate === 2 && videos[2].playbackRate === 2, 'speed, in shadow trees too');
  videos[0].remove();
  await new Promise(r => setTimeout(r, 30));
  expect(states.at(-1).playing === false, 'a video taken out of the page no longer plays');
  window.close();
}
// Replacing virtualized component cards must release their registration slots.
// With two players, closing/pausing the most recent one returns controls to
// the still-playing player rather than seeking the wrong video.
{
  const dom = new JSDOM('<!doctype html><body><video id="first"></video><video id="last"></video></body>', {
    url: 'https://page.example/watch', runScripts: 'outside-only',
  });
  const {window} = dom, {document} = window, states = [];
  window.webkit = {messageHandlers: {media: {postMessage: m => { if (typeof m.playing === 'boolean') states.push(m.playing); }}}};
  window.eval(source);
  const prepare = media => {
    Object.defineProperties(media, {paused: {get() { return !this.on; }}, ended: {value: false},
      duration: {value: 100}, currentTime: {value: 20, writable: true}, playbackRate: {value: 1, writable: true}});
    return media;
  };
  const fire = (media, type) => { media.on = type === 'playing'; media.dispatchEvent(new window.Event(type)); };
  const first = prepare(document.getElementById('first')), last = prepare(document.getElementById('last'));
  fire(first, 'playing'); fire(last, 'playing'); fire(last, 'pause');
  window.__fmMediaTools.control('skip', 5);
  if (first.currentTime !== 25 || last.currentTime !== 20) { failures++; console.error('Control targeted a paused player instead of the playing one'); }
  fire(first, 'pause');
  for (let i = 0; i < 80; i++) {
    const host = document.createElement('div'); document.body.append(host);
    const root = host.attachShadow({mode: 'closed'});
    root.innerHTML = '<video></video>';
    if (i < 79) { host.remove(); continue; }
    const video = prepare(root.querySelector('video'));
    fire(video, 'playing');
    window.__fmMediaTools.speed(1.75);
    if (states.at(-1) !== true || video.playbackRate !== 1.75) { failures++; console.error('Recycled shadow roots disabled controls on a visible video'); }
    host.remove();
  }
  await new Promise(resolve => setTimeout(resolve, 20));
  if (states.at(-1) !== false) { failures++; console.error('Detached shadow video left the browser playing'); }
  window.close();
}
// Extensionless short ranged video, relative media and retained metadata.
{
  const dom = new JSDOM('<!doctype html><video src="/watch/stream"></video><script>var c={file:"/media/clip.mp4?sig=1"}</script>', {url:'https://page.example/watch', runScripts:'outside-only'});
  const {window}=dom, messages=[];
  window.webkit={messageHandlers:{media:{postMessage:m=>messages.push(JSON.parse(JSON.stringify(m)))}}};
  window.Response = class {
    constructor() { this.url='https://page.example/watch/stream'; this.status=206;
      this.headers={get:key=>({'content-type':'video/mp4','content-length':'800','content-range':'bytes 0-799/2400'})[key]||null}; }
    async text(){return '';}
  };
  window.fetch=async()=>new window.Response();
  window.eval(source);
  window.__fmMediaTools.scan();
  await window.fetch('/watch/stream');
  window.__fmMediaTools.scan();
  const items=messages.flatMap(m=>m.items||[]);
  if (!items.some(x=>x.url==='https://page.example/watch/stream' && x.size===2400)) { failures++; console.error('Range total not reported',items); }
  if (!items.some(x=>x.url==='https://page.example/media/clip.mp4?sig=1')) { failures++; console.error('Relative clip missing',items); }
  window.close();
}
// The app lets go of what it was told when a page is left or a load leads nowhere: on the way back to a kept page, and
// whenever somebody asks, everything is told again.
{
  const dom = new JSDOM('<!doctype html><video src="/film.mp4"></video><track><script>var c={file:"https://cdn.example/master.m3u8"}</script>', {url:'https://page.example/watch', runScripts:'outside-only'});
  const {window} = dom; let messages = [];
  window.webkit = {messageHandlers:{media:{postMessage:m=>messages.push(JSON.parse(JSON.stringify(m)))}}};
  window.eval(source);
  const rest = () => new Promise(done => setTimeout(done, 90)), told = () => [...new Set(messages.flatMap(m => m.items ?? []).map(item => item.url))].sort().join();
  window.__fmMediaTools.scan(); await rest();
  const first = told();
  if (!/film\.mp4/.test(first) || !/master\.m3u8/.test(first)) { failures++; console.error('Nothing found', first); }
  messages = []; window.__fmMediaTools.scan(); await rest();
  if (told() !== first) { failures++; console.error('Rescan told', told()); }
  messages = [];
  const back = new window.Event('pageshow'); Object.defineProperty(back, 'persisted', {value: true}); window.dispatchEvent(back); await rest();
  if (told() !== first) { failures++; console.error('Back on the page told', told()); }
  messages = []; await rest();
  if (messages.some(m => m.items?.length)) { failures++; console.error('Told without a reason'); }
  window.close();
}
console.log(`media script fuzz: ${cases} pages, ${reports} reports (${manifests} manifests), ${failures} failures`);
process.exit(failures ? 1 : 0);
