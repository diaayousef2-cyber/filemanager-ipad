// The downloader's page player (App/Browser/Scripts/PagePlayer.js) with a pretend Media Source player, and what the
// media script (BrowserMedia.js) tells about a page's videos: qualities, subtitles, title, and the videos it links to.
import { readFileSync } from 'node:fs';
import { createRequire } from 'node:module';
const require = createRequire(new URL('../../.tools/node-shield/package.json', import.meta.url));
const { JSDOM } = require('jsdom');
const file = path => readFileSync(new URL('../../App/' + path, import.meta.url), 'utf8');
const kit = '(' + file('Shield/Scripts/PageKit.js') + ')()';
const player = config => `(()=>{const kit=${kit};(${file('Browser/Scripts/PagePlayer.js')})(kit,${JSON.stringify(config)});})();`;
const media = '(()=>{const kit=' + kit + ';(' + file('Browser/Scripts/BrowserMedia.js').replace('/*MEDIA_ADDRESSES*/', () => file('Browser/Scripts/BrowserMediaAddresses.js')) + ")(kit,{tools:'tools',muted:false});})();";
let failures = 0;
const check = (good, ...what) => { if (!good) { failures++; console.error('FAILED', ...what); } };
const wait = time => new Promise(done => setTimeout(done, time));
let seed = BigInt(process.argv[2] ?? '0x5eed2026');
const next = limit => { seed = (seed * 6364136223846793005n + 1442695040888963407n) & ((1n << 64n) - 1n); return Number((seed >> 33n) % BigInt(limit)); };

/// A page with a player that loads `length` seconds in pieces, one whenever less than `goal` seconds are left.
async function play({ length = 60, step = 5, goal = 10, answer = () => ({}), capture = true, from = 0, slow = 0, time = 6000, refuse = false }) {
  const dom = new JSDOM('<!doctype html><body><video id="v"></video><div class="vjs-big-play-button"></div></body>', { url: 'https://page.example/watch', runScripts: 'outside-only', pretendToBeVisual: true });
  const { window } = dom, messages = [], sent = [];
  window.webkit = { messageHandlers: { player: { postMessage: async message => {
    if (slow) await wait(slow);
    messages.push(JSON.parse(JSON.stringify(message)));
    return answer(message, messages) ?? {};
  } } } };
  window.eval(`
    window.SourceBuffer = class { constructor(owner) { this.owner = owner; this.timestampOffset = 0; this.mode = 'segments'; }
      appendBuffer(data) { if (this.refuse) throw new Error('full'); this.owner.got(this, data); } abort() {} changeType() {} };
    window.MediaSource = class { constructor() { this.duration = NaN; this.buffers = []; } addSourceBuffer(type) { const b = new SourceBuffer(this); this.buffers.push(b); return b; } endOfStream() {} got() {} };`);
  window.HTMLMediaElement.prototype.play = function () { this.playing = true; return Promise.resolve(); };
  window.HTMLMediaElement.prototype.pause = function () { this.playing = false; };
  window.eval(player({ capture, from }));
  const video = window.document.getElementById('v'), source = new window.MediaSource();
  const state = { ranges: [], time: 0, seeks: 0 };
  Object.defineProperties(video, {
    duration: { get: () => length }, readyState: { get: () => 4 }, paused: { get: () => !video.playing }, seeking: { get: () => false }, ended: { get: () => state.time >= length - .01 },
    currentTime: { get: () => state.time, set: value => { state.time = Math.min(value, length); state.seeks++; } },
    buffered: { get: () => ({ length: state.ranges.length, start: index => state.ranges[index][0], end: index => state.ranges[index][1] }) }, currentSrc: { get: () => 'blob:x' }
  });
  source.duration = length;
  const picture = source.addSourceBuffer('video/mp4; codecs="avc1.64001f"'), begun = Date.now();
  if (refuse) { picture.refuse = true; try { picture.appendBuffer(new window.Uint8Array([1])); check(false, 'The page did not see the refusal'); } catch (_) {} picture.refuse = false; }
  while (Date.now() - begun < time) {
    await wait(60);
    const range = state.ranges.find(range => range[0] <= state.time + .3 && range[1] >= state.time), end = range ? range[1] : Math.floor(state.time / step) * step;
    if (video.playing) state.time = Math.min(state.time + .06, range ? range[1] : state.time);
    if (end < length && end - state.time < goal) {
      const bytes = new window.Uint8Array(200 + next(2000)).map(() => next(256));
      // Parts of a segment, also as a view into something larger that the page uses again.
      const whole = new window.Uint8Array(bytes.length + 40); whole.set(bytes, 20);
      picture.appendBuffer(new window.Uint8Array(whole.buffer, 20, bytes.length)); whole.fill(0);
      sent.push({ start: end, bytes: Buffer.from(bytes) });
      if (range) range[1] = Math.min(length, end + step); else state.ranges.push([end, Math.min(length, end + step)]);
      state.ranges.sort((a, b) => a[0] - b[0]);
      for (let index = state.ranges.length - 1; index > 0; index--) if (state.ranges[index][0] <= state.ranges[index - 1][1]) { state.ranges[index - 1][1] = Math.max(state.ranges[index - 1][1], state.ranges[index][1]); state.ranges.splice(index, 1); }
    }
    if (messages.some(message => message.event === 'turn' && message.buffered >= length - .5) && next(8) === 0) break;
  }
  await wait(120);
  window.close();
  return { messages, sent, state, video, seconds: (Date.now() - begun) / 1000 };
}

{ // Mute All Media: everything starts silent, the page cannot turn it on by itself, raising the volume can, and only
  // for what plays, until the page moves on to something else.
  const dom = new JSDOM('<!doctype html><body><video id="a"></video><video id="b"></video></body>', {url:'https://page.example/watch/1',runScripts:'outside-only'}), w = dom.window;
  w.webkit = {messageHandlers:{media:{postMessage(){}}}};
  w.eval(media.replace('muted:false', 'muted:true'));
  const [a, b] = ['a','b'].map(id => w.document.getElementById(id)), told = (video, name) => video.dispatchEvent(new w.Event(name));
  const plays = new Set(); for (const video of [a, b]) { let muted = false; Object.defineProperty(video, 'paused', {get: () => !plays.has(video)}); Object.defineProperty(video, 'muted', {get: () => muted, set: value => { if (muted !== value) { muted = value; told(video, 'volumechange'); } }}); }
  const start = video => { plays.add(video); told(video, 'play'); told(video, 'playing'); };
  start(a); check(a.muted, 'Starts silent');
  a.muted = false; check(a.muted, 'The page turned the sound on by itself');
  w.tools.hear(); check(!a.muted && !b.muted, 'Raising the volume gives the playing one its sound'); 
  start(b); check(b.muted && !a.muted, 'The next one starts silent');
  told(a, 'play'); check(!a.muted, 'Going on after a pause keeps the sound');
  dom.reconfigure({url:'https://page.example/watch/2'}); told(a, 'loadedmetadata'); check(a.muted, 'Another video in the same player starts silent');
  w.tools.mute(false); check(!a.muted && !b.muted, 'Turned off'); a.muted = true; a.muted = false; check(!a.muted, 'Nothing is held back when it is off');
  w.close();
}
{ // A slow bridge cannot cause a 49-MiB copy, more than 48 MiB of retained appends, or an
  // unbounded queue of tiny metadata events. Preserve native append semantics and tell Swift once.
  for (const mode of ['single','sum','count']) {
    const dom = new JSDOM('<!doctype html><body></body>', {url:'https://fixture.example/',runScripts:'outside-only'});
    const w=dom.window, events=[]; let copies=0, accepted=0;
    const slice=w.ArrayBuffer.prototype.slice;
    w.ArrayBuffer.prototype.slice=function(...args){ copies++; return slice.apply(this,args); };
    w.SourceBuffer=class { appendBuffer(){ accepted++; } abort(){} };
    w.MediaSource=class { addSourceBuffer(){ return new w.SourceBuffer(); } };
    w.webkit={messageHandlers:{player:{postMessage: m=>{ events.push(m.event); return m.event==='capacity'?Promise.resolve({stop:true}):new Promise(()=>{}); }}}};
    w.eval(player({capture:true}));
    const source=new w.MediaSource(), buffer=source.addSourceBuffer('video/mp4');
    if (mode==='count') { for(let n=0;n<300;n++) buffer.abort(); }
    else {
      const input=new w.ArrayBuffer((mode==='single'?49:25)*1048576);
      buffer.appendBuffer(input); buffer.appendBuffer(input);
    }
    check(events.filter(e=>e==='capacity').length===1 && !events.includes('end') && !events.includes('data'),'Unmistakable terminal limit', mode,events);
    check(copies===(mode==='sum'?1:0) && accepted===(mode==='count'?0:2),'Before copy limit, leave original append unaffected',mode,copies,accepted);
    w.close();
  }
}
{ // Everything the player loads arrives, byte for byte, much faster than it plays.
  const { messages, sent, seconds, video } = await play({ refuse: true });
  const data = Buffer.concat(messages.filter(message => message.event === 'data').map(message => Buffer.from(message.data, 'base64')));
  check(data.equals(Buffer.concat(sent.map(part => part.bytes))), 'Other bytes than the player loaded', data.length);
  check(sent.length === 12 && sent.every((part, index) => part.start === index * 5), 'Parts', sent.map(part => part.start));
  check(seconds < 10, 'Slow', seconds); check(video.muted === true, 'Played with sound');
  check(messages[0].event === 'buffer' && /avc1/.test(messages[0].type) && messages.filter(message => message.event === 'data').every(message => message.duration === 60 && message.offset === 0), 'What was told');
}
{ // It begins where an earlier run stopped, and goes back for what is missing.
  let asked = false;
  const { sent } = await play({ from: 40, answer: message => message.event === 'turn' && message.buffered >= 59 && !asked ? (asked = true, { seek: 10 }) : {}, time: 5000 });
  check(sent.slice(0, 4).some(part => part.start === 40) && !sent.slice(0, 4).some(part => part.start > 10 && part.start < 40), 'Began at', sent.map(part => part.start)); check(sent.some(part => part.start === 10), 'Did not go back', sent.map(part => part.start));
}
{ // Stop means stop, and an app that cannot keep up is not flooded.
  const ended = await play({ answer: message => message.event === 'data' ? { stop: true } : {}, time: 2500 });
  check(ended.messages.filter(message => message.event === 'data').length === 1, 'Went on after the end'); check(ended.video.playing === false, 'Still plays');
  const idle = await play({ capture: false, time: 1500 });
  check(idle.messages.length === 0 && idle.video.playing && idle.state.seeks === 0, 'Only plays when nothing is collected', idle.messages.length);
}

async function page(html, act = () => {}) {
  const dom = new JSDOM(html, { url: 'https://site.example/list', runScripts: 'outside-only' }), batches = [];
  dom.window.webkit = { messageHandlers: { media: { postMessage: batch => batches.push(JSON.parse(JSON.stringify(batch))) } } };
  dom.window.eval(media); act(dom.window); dom.window.tools.scan(); await wait(150);
  const result = { items: batches.flatMap(batch => batch.items), captions: batches.flatMap(batch => batch.captions ?? []), facts: JSON.parse(JSON.stringify(dom.window.tools.facts())), related: JSON.parse(JSON.stringify(dom.window.tools.related())) };
  dom.window.close();
  return result;
}
{
  const { items, captions, facts } = await page(`<!doctype html><head><title>Site - Harbour</title><meta property="og:image" content="/cover.jpg">
    <script type="application/ld+json">{"@graph":[{"@type":"WebPage"},{"@type":"VideoObject","name":"Harbour at Night","duration":"PT1H2M3S","author":{"name":"Ann"},"thumbnailUrl":["https://cdn.example/a.jpg"]}]}</script></head>
    <body><video><source src="/v/clip-low.mp4" label="360p"><source src="/v/clip-high.mp4" res="1080"><track kind="captions" src="/en.vtt" srclang="en" label="English"><track kind="metadata" src="/sprites.vtt"></video>
    <script>var config={sources:[{file:"https://cdn.example/m/a.mp4",label:"720p"}]}</script></body>`);
  const low = items.find(item => item.url.endsWith('clip-low.mp4')), high = items.find(item => item.url.endsWith('clip-high.mp4'));
  check(low?.height === 360 && high?.height === 1080 && low.group && low.group === high.group, 'Qualities', low, high);
  check(captions.length === 1 && captions[0].language === 'en' && captions[0].label === 'English', 'Subtitles', captions);
  check(facts.title === 'Harbour at Night' && facts.author === 'Ann' && facts.duration === 3723 && facts.picture === 'https://cdn.example/a.jpg', 'Facts', facts);
}
{ // Smooth Streaming names its playlist after a folder.
  const { items } = await page('<!doctype html><body><script>var a={src:"https:\\/\\/cdn.example\\/v\\/film.ism\\/Manifest?t=1"}</script><a href="/x/other.isml/manifest(format=x)">x</a></body>');
  check(items.some(item => item.url === 'https://cdn.example/v/film.ism/Manifest?t=1' && item.kind === 'dash'), 'Smooth Streaming', items);
}
{ // Lists in answers of the site's own server.
  const body = JSON.stringify({ video: { title: 'x', sources: [{ src: 'https://cdn.example/1', type: 'video/mp4', quality: '720p' }, { src: 'https://cdn.example/2', type: 'video/mp4', height: 1440 }], tracks: [{ kind: 'captions', file: 'https://cdn.example/de.vtt', label: 'Deutsch', srclang: 'de' }, { kind: 'thumbnails', file: 'https://cdn.example/t.png' }] } });
  const { items, captions } = await page('<!doctype html><body></body>', window => {
    window.Response = class { constructor() { this.url = 'https://site.example/api'; this.status = 200; this.headers = { get: () => 'application/json' }; } async json() { return JSON.parse(body); } };
    window.eval(media.replaceAll("'tools'", "'more'"));
    new window.Response().json();
  });
  const one = items.find(item => item.url === 'https://cdn.example/1'), two = items.find(item => item.url === 'https://cdn.example/2');
  check(one?.height === 720 && two?.height === 1440 && one.group === two.group, 'Qualities in an answer', one, two);
  check(captions.some(item => item.language === 'de') && !captions.some(item => /t\.png/.test(item.url)), 'Subtitles in an answer', captions);
}
{
  const card = (path, title, time, extra = '') => `<li class="card"><a href="${path}"><img src="https://cdn.example/t.jpg" alt=""><span>${time}</span></a><h3>${title}</h3>${extra}</li>`;
  const { related } = await page(`<!doctype html><body><a href="/about">About us</a><a href="/list">Here</a><ul>${card('/watch?v=1', 'First one', '12:34')}${card('/p/2', 'Second &amp; one', '1:02:03')}${card('/photo/3', 'A picture', '')}
    <li class="card"><a href="/watch?v=1">First one</a></li><li><a href="https://other.example/watch?v=9"><img src="x.jpg"><span>1:00</span></a></li></ul></body>`);
  check(related.length === 2 && related[0].title === 'First one' && related[0].duration === 754 && related[1].duration === 3723 && related[1].title === 'Second & one', 'Videos of a page', related);
}
console.log(failures ? `PLAYER_CHECK FAILED ${failures}` : 'PLAYER_CHECK passed');
process.exit(failures ? 1 : 0);
