// What media detection (App/Browser/Scripts/BrowserMedia.js) costs on heavy pages, in headless Edge or Chrome with
// local pages only. Chromium is not WebKit: the numbers show what the script does, not what the iPad will show.
//
//   node Tests/Browser/media-cost.mjs [--script old-BrowserMedia.js] [--only long|feed|busy|videos] [--browser path]
//
// Each page runs without and with the script. Reported: time inside the script (from the profiler, everything it
// calls included) and its share of the run, its longest single block, how much more the page's thread worked and
// how much more memory it holds. Exit status 1 when a video is missed or a limit below is passed.
import { spawn } from 'node:child_process';
import { existsSync, mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = join(dirname(fileURLToPath(import.meta.url)), '..', '..');
const option = name => { const at = process.argv.indexOf('--' + name); return at === -1 ? '' : process.argv[at + 1]; };
const read = path => readFileSync(join(root, path), 'utf8');
const LIMIT = { share: 2.5, block: 10 }, SECONDS = 5;

const media = option('script') ? readFileSync(option('script'), 'utf8') : read('App/Browser/Scripts/BrowserMedia.js');
const script = 'window.reports=[];window.webkit={messageHandlers:{media:{postMessage(m){reports.push(m)}}}};\n' +
  '(()=>{const kit=(' + read('App/Shield/Scripts/PageKit.js') + ')();(' + media.replace('/*MEDIA_ADDRESSES*/', () => read('App/Browser/Scripts/BrowserMediaAddresses.js')) +
  ')(kit,{"tools":"__fmMediaTools"});})();\n//# sourceURL=fm-media.js';

// Every page names the videos it has in `expected`, also those that come late.
const card = `let made=0;const expected=window.expected=[];
  const video=(name)=>{const url=location.origin+'/clips/'+name+'.mp4';expected.push(url);return url};
  function card(){const n=made++,a=document.createElement('article');a.className='card';
    a.innerHTML='<header><a href="/user/'+n+'"><img alt="" width=40 height=40><span>User '+n+'</span></a><time>now</time></header><h3><a href="/post/'+n+'">Title '+n+'</a></h3>'+
      '<p>Some <b>text</b> with <a href="/tag/'+n%50+'">#tag</a> and <i>more</i> <span>of</span> <span>it</span></p><footer><button>Like</button><button>Share</button><span>'+n+'</span><a href="/post/'+n+'#c">Comments</a></footer>'+
      (n%25===7?'<video preload="none" src="'+video('card'+n)+'"></video>':'')+(n%40===9?'<a href="'+video('link'+n)+'">Download</a>':'');
    return a}`;
const pages = {
  long: `<main id=m></main><script>${card}
    const box=document.createDocumentFragment();while(made<2500)box.append(card());m.append(box);
    setTimeout(()=>{const v=document.createElement('video');v.src=video('late');m.append(v)},2500);
    setInterval(()=>{const s=document.createElement('span');s.textContent=Date.now();m.lastChild.append(s)},700)</script>`,
  feed: `<main id=m></main><script>${card}
    for(let i=0;i<200;i++)m.append(card());
    setInterval(()=>{const box=document.createDocumentFragment();for(let i=0;i<40;i++)box.append(card());m.append(box)},250)</script>`,
  busy: `<main id=m></main><script>${card}
    for(let i=0;i<300;i++)m.append(card());const images=document.images,cells=document.querySelectorAll('footer span');let t=0;
    setTimeout(()=>{const v=document.createElement('video');v.src=video('late');m.children[3].append(v)},2000);
    setTimeout(()=>{m.children[5].querySelector('a').href=video('changed')},3000);
    function step(){t++;for(let i=0;i<60;i++)cells[(t*7+i)%cells.length].textContent=t;
      for(let i=0;i<20;i++)images[(t+i)%images.length].src='data:image/gif;base64,R0lGODlhAQABAAAAACw=#'+t;
      for(let i=0;i<8;i++){const old=m.children[20+(t*3+i)%200],p=old.querySelector('p');const next=p.cloneNode(true);next.querySelector('a').href='/tag/'+t+i;p.replaceWith(next)}
      requestAnimationFrame(step)}step()</script>`,
  videos: `<main id=m></main><canvas id=c width=64 height=36></canvas><script>${card}
    const draw=c.getContext('2d');setInterval(()=>{draw.fillStyle='hsl('+Date.now()%360+' 80% 50%)';draw.fillRect(0,0,64,36)},40);
    for(let i=0;i<200;i++){const a=card();a.querySelector('video')?.remove();const v=document.createElement('video');v.muted=true;v.controls=true;v.width=160;
      if(i<8){v.srcObject=c.captureStream(20);v.autoplay=true}else if(i%2){v.src=video('v'+i)}else v.innerHTML='<source label="720p" src="'+video('v'+i)+'">';
      a.append(v);m.append(a)}
    let n=0;setInterval(()=>{const v=document.querySelectorAll('video')[n++%8];v.paused?v.play().catch(()=>{}):v.pause()},120);
    setInterval(()=>{const v=document.querySelectorAll('video')[20+n%150];v.src=video('swap'+n)},400)</script>`
};
// The script keeps 220 addresses a page (the panel cannot use more), so no page here has more than that.
// Cards whose video was taken out again are not missed.
const present = `(()=>{const all=new Set([...document.querySelectorAll('video,source')].map(e=>e.src).concat([...document.links].map(e=>e.href)));return expected.filter(u=>all.has(u))})()`;

const server = createServer((request, response) => {
  const name = new URL(request.url, 'http://127.0.0.1').pathname.slice(1);
  if (pages[name]) { response.writeHead(200, { 'content-type': 'text/html' }); response.end('<!doctype html><meta charset=utf-8><title>' + name + '</title><body>' + pages[name]); }
  else { response.writeHead(404); response.end(); }
});
await new Promise(done => server.listen(0, '127.0.0.1', done));
const origin = 'http://127.0.0.1:' + server.address().port;

const browser = [option('browser'), process.env.BROWSER_PATH, 'C:/Program Files (x86)/Microsoft/Edge/Application/msedge.exe', 'C:/Program Files/Microsoft/Edge/Application/msedge.exe', 'C:/Program Files/Google/Chrome/Application/chrome.exe',
  '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome', '/usr/bin/chromium', '/usr/bin/google-chrome'].filter(Boolean).find(existsSync);
if (!browser) { console.log('MEDIA_COST skipped (no Edge or Chrome)'); process.exit(0); }
const profile = mkdtempSync(join(tmpdir(), 'fm-media-cost-'));
const child = spawn(browser, ['--headless=new', '--disable-gpu', '--no-first-run', '--no-default-browser-check', '--disable-extensions', '--disable-background-networking', '--disable-sync', '--disable-component-update',
  '--autoplay-policy=no-user-gesture-required', '--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1', '--user-data-dir=' + profile, '--remote-debugging-port=0', 'about:blank'], { stdio: ['ignore', 'ignore', 'pipe'] });
const wait = ms => new Promise(done => setTimeout(done, ms));
const address = await new Promise((done, fail) => {
  let text = ''; child.stderr.on('data', part => { text += part; const found = /ws:\/\/\S+/.exec(text); if (found) done(found[0]); }); setTimeout(() => fail(new Error('The browser did not start')), 15000);
});
const socket = new WebSocket(address), calls = new Map(); let last = 0;
await new Promise(done => { socket.onopen = done; });
socket.onmessage = event => { const message = JSON.parse(event.data), call = calls.get(message.id); if (call) { calls.delete(message.id); message.error ? call.fail(new Error(message.error.message)) : call.done(message.result); } };
const send = (method, params = {}, sessionId) => new Promise((done, fail) => { const id = ++last; calls.set(id, { done, fail }); socket.send(JSON.stringify({ id, method, params, sessionId })); });

/// Time in the script, called functions included, and the longest stretch without a break, in milliseconds.
function own(profile) {
  const nodes = new Map(profile.nodes.map(node => [node.id, node])), parents = new Map();
  for (const node of profile.nodes) for (const id of node.children || []) parents.set(id, node.id);
  const ours = new Map();
  const mine = id => {
    if (ours.has(id)) return ours.get(id);
    const node = nodes.get(id), result = node.callFrame.url === 'fm-media.js' || (parents.has(id) && mine(parents.get(id)));
    ours.set(id, result); return result;
  };
  let total = 0, run = 0, longest = 0; const by = new Map();
  profile.samples.forEach((id, index) => {
    const spent = Math.max(0, profile.timeDeltas[index + 1] ?? 0) / 1000, name = nodes.get(id).callFrame.functionName;
    if (mine(id)) {
      total += spent; run += spent; longest = Math.max(longest, run);
      const label = nodes.get(id).callFrame.url === 'fm-media.js' ? name || 'anonymous' : name; by.set(label, (by.get(label) || 0) + spent);
    } else if (name !== '(garbage collector)') run = 0;
  });
  return { total, longest, top: [...by].sort((a, b) => b[1] - a[1]).slice(0, 5).map(([name, ms]) => name + ' ' + ms.toFixed(1)).join(', ') };
}

async function visit(name, on) {
  const { targetId } = await send('Target.createTarget', { url: 'about:blank' }), { sessionId } = await send('Target.attachToTarget', { targetId, flatten: true });
  const call = (method, params) => send(method, params, sessionId), value = async expression => (await call('Runtime.evaluate', { expression, returnByValue: true })).result.value;
  for (const domain of ['Page', 'Runtime', 'Performance', 'Profiler', 'HeapProfiler']) await call(domain + '.enable');
  await call('Page.addScriptToEvaluateOnNewDocument', { source: on ? script : 'window.reports=[];' });
  await call('Profiler.setSamplingInterval', { interval: 100 });
  await call('Profiler.start');
  await call('Page.navigate', { url: origin + '/' + name });
  await wait(SECONDS * 1000);
  const { profile } = await call('Profiler.stop');
  const facts = Object.fromEntries((await call('Performance.getMetrics')).metrics.map(item => [item.name, item.value]));
  let missing = [];
  if (on) {
    // What the last sweep has not reached yet, the panel's own look finds; nothing may be left after it.
    const expected = await value(present); await value('__fmMediaTools.scan()'); await wait(300);
    const found = new Set(await value('reports.flatMap(m=>m.items.map(i=>i.url))'));
    missing = expected.filter(url => !found.has(url));
  }
  await call('HeapProfiler.collectGarbage');
  const heap = Object.fromEntries((await call('Performance.getMetrics')).metrics.map(item => [item.name, item.value])).JSHeapUsedSize / 1048576;
  await send('Target.closeTarget', { targetId });
  return { ...own(profile), busy: facts.TaskDuration * 1000, heap, missing, nodes: facts.Nodes };
}

let failed = false;
try {
  for (const name of Object.keys(pages).filter(name => !option('only') || option('only') === name)) {
    const off = await visit(name, false);
    // A busy computer makes a single run slow; what the script itself costs shows in each of three.
    let on, share, over;
    for (let run = 0; run < 3; run++) {
      on = await visit(name, true); share = on.total / (SECONDS * 10);
      over = share > LIMIT.share || on.longest > LIMIT.block || on.missing.length > 0;
      if (!over || on.missing.length) break;
    }
    failed ||= over;
    console.log(`${name.padEnd(7)} script ${on.total.toFixed(1)} ms (${share.toFixed(2)} %), longest ${on.longest.toFixed(1)} ms, thread ${off.busy.toFixed(0)} -> ${on.busy.toFixed(0)} ms, memory ${(on.heap - off.heap >= 0 ? '+' : '') + (on.heap - off.heap).toFixed(2)} MB, missed ${on.missing.length}${over ? '  OVER' : ''}`);
    console.log('        ' + on.top + (on.missing.length ? '; missed: ' + on.missing.slice(0, 4).join(' ') : ''));
  }
} finally {
  child.kill(); server.close(); socket.close();
  await wait(500); try { rmSync(profile, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 }); } catch (_) {}
}
console.log(failed ? 'MEDIA_COST FAILED' : 'MEDIA_COST passed');
process.exit(failed && !option('script') ? 1 : 0);
