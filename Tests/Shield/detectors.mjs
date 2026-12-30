// How sites notice an ad blocker, and whether they notice this one. Local pages modelled on common detectors
// (bait elements and requests, missing globals, checks of patched functions, blank frames, workers, player ad
// SDKs) run in a real engine: headless Edge or Chrome, where every host but this server fails to resolve, as a
// blocked request does. The shield's scripts are joined exactly as `ShieldScripts.pageWorld` joins them.
//
//   node Tests/Shield/detectors.mjs [--baseline folder-of-old-scripts] [--browser path]
//
// Exit status 1 when a detector sees the shield in Standard or Strong mode.
import { spawn } from 'node:child_process';
import { existsSync, mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = join(dirname(fileURLToPath(import.meta.url)), '..', '..'), scripts = join(root, 'App/Shield/Scripts');
const option = name => { const at = process.argv.indexOf('--' + name); return at === -1 ? '' : process.argv[at + 1]; };
const read = (folder, name) => readFileSync(join(folder, name), 'utf8');

/// The page-world script of each shield mode, as the app builds it.
function pageWorld(mode) {
  if (mode === 'none') return '';
  if (mode.startsWith('old')) {
    const folder = option('baseline');
    return read(folder, 'old-Surrogates.js') + '\n' + (mode === 'old-cloak' ? read(folder, 'old-Cloak.js') : '');
  }
  const strong = mode === 'strong';
  return '(()=>{const kit=(' + read(scripts, 'PageKit.js') + ')();const stand=(' + read(scripts, 'StandIns.js') + ')(kit);(' + read(scripts, 'Surrogates.js') + ')(kit,stand,' + JSON.stringify({ strong })
    + ');' + (strong ? '(' + read(scripts, 'Cloak.js') + ')(kit);' : '') + '(' + read(scripts, 'Scriptlets.js') + ')({},kit);})();';
}

// The generic hiding the bundled lists contain for the names baits use.
const generic = ['.adsbox', '.ad-banner', '#ad-banner', '.banner_ad', '#banner_ad', '.pub_300x250', '.pub_300x250m', '.pub_728x90', '.text-ad', '.textAd', '.text_ad', '.text_ads', '.text-ads', '.text-ad-links',
  '.ad-placement', '.sponsor', '#adsense', '.doubleclick', '.ad-slot', '.AdSense', '#ad_box', '.adBanner', '.afs_ads', '.ad-text', '.ads', '#google_ads', '.adBox', '.carbon-ads'];

function shield(mode) {
  if (mode === 'none') return '';
  const page = mode.startsWith('old') ? read(option('baseline'), 'old-ShieldPage.js') : read(scripts, 'ShieldPage.js');
  const hides = mode !== 'strong';
  return `{const generic=${JSON.stringify(generic)};window.webkit={messageHandlers:{shield:{postMessage(m){if(m.type==='names'){const list=generic.filter(s=>m.names.includes(s));if(list.length)setTimeout(()=>window.__fmShield.hide(list),5);}}}}};
    (${page})({"generic":${hides},"defuse":true,"autoplay":true,"wall":{"detect":false}});}`;
}

// Each returns (or resolves to) true when it thinks an ad blocker is there.
const wait = 'const wait=ms=>new Promise(r=>setTimeout(r,ms));const adsense="https://pagead2.googlesyndication.com/pagead/js/adsbygoogle.js";const load=(url,tag="script")=>new Promise(r=>{const e=document.createElement(tag);e.onload=()=>r("load");e.onerror=()=>r("error");if(tag==="link"){e.rel="stylesheet";e.href=url}else e.src=url;document.head.append(e);setTimeout(()=>r("none"),2500)});';
const detectors = {
  'BlockAdBlock bait': `const b=document.createElement('div');b.className='pub_300x250 pub_300x250m pub_728x90 text-ad textAd text_ad text_ads text-ads text-ad-links';b.setAttribute('style','width: 1px !important; height: 1px !important; position: absolute !important; left: -10000px !important; top: -1000px !important;');document.body.append(b);
    for(let i=0;i<8;i++){await wait(100);const s=getComputedStyle(b);if(b.getAttribute('abp')!==null||b.offsetParent===null||b.offsetHeight===0||b.offsetWidth===0||b.clientHeight===0||b.clientWidth===0||s.display==='none'||s.visibility==='hidden')return true}return false`,
  'adsbox with a space': `const b=document.createElement('div');b.innerHTML='&nbsp;';b.className='adsbox';document.body.append(b);await wait(100);const early=b.offsetHeight===0;await wait(900);return early||b.offsetHeight===0`,
  'static banner in the page': `await wait(1000);const b=document.getElementById('ad-banner');return b.offsetHeight===0||getComputedStyle(b).display==='none'`,
  'bait client rects': `const b=document.createElement('div');b.className='banner_ad ad-placement sponsor';b.style.cssText='position:absolute;left:-9999px;height:10px;width:10px';document.body.append(b);await wait(900);return b.getClientRects().length===0||b.getBoundingClientRect().height===0||!b.checkVisibility()`,
  'bait observed for changes': `const b=document.createElement('div');b.className='adsbox text-ad';b.textContent=' ';document.body.append(b);let touched=false;new MutationObserver(()=>{touched=true}).observe(b,{attributes:true,childList:true,characterData:true,subtree:true});await wait(900);return touched||!b.isConnected`,
  'bait seen by IntersectionObserver': `const b=document.createElement('div');b.className='adsbox';b.innerHTML='&nbsp;';document.body.prepend(b);await wait(600);return new Promise(r=>{new IntersectionObserver(e=>r(!e[0].isIntersecting),{root:document}).observe(b);setTimeout(()=>r(false),3000)})`,
  'bait inserted by HTML': `document.body.insertAdjacentHTML('beforeend','<div id="google_ads" class="ads ad-banner adBanner" style="height:1px;width:1px;position:absolute;left:-999px;top:-999px">x</div>');await wait(900);return document.getElementById('google_ads').offsetHeight===0`,
  'fetch no-cors': `return fetch(adsense,{method:'HEAD',mode:'no-cors',cache:'no-store'}).then(()=>false,()=>true)`,
  'fetch no-cors is opaque': `return fetch(adsense,{mode:'no-cors'}).then(r=>r.type!=='opaque'||r.status!==0||r.url!=='',()=>true)`,
  'fetch HEAD and its answer': `return fetch(new Request(adsense,{method:'HEAD'})).then(r=>!r.ok||r.status!==200||r.redirected||r.url!==adsense||!/javascript/.test(r.headers.get('content-type')),()=>true)`,
  'fetch and read the file': `return fetch(adsense).then(r=>r.text()).then(t=>t.length<5000||!t.includes('adsbygoogle'),()=>true)`,
  'XHR, onerror before open': `return new Promise(r=>{const x=new XMLHttpRequest();x.onerror=()=>r(true);x.onload=()=>r(x.status!==200);x.open('GET',adsense,true);x.send();setTimeout(()=>r(true),3000)})`,
  'XHR readyState and headers': `return new Promise(r=>{const x=new XMLHttpRequest();x.onreadystatechange=()=>{if(x.readyState===4)r(x.status===0||x.responseText.length<1000||!/javascript/.test(x.getResponseHeader('Content-Type'))||x.responseURL!==adsense)};x.open('GET',adsense);x.send();setTimeout(()=>r(true),3000)})`,
  'XHR synchronous': `const x=new XMLHttpRequest();x.open('GET',adsense,false);try{x.send()}catch(_){return true}return x.status!==200`,
  'ad script error': `return await load(adsense)!=='load'`,
  'ad script in the markup': `await wait(700);return !!window.markupFailed||!window.adsbygoogle||window.adsbygoogle.loaded!==true`,
  'AdSense slot is processed': `await wait(1200);const s=document.querySelector('ins.adsbygoogle');return s.getAttribute('data-adsbygoogle-status')!=='done'||!s.querySelector('iframe')||!s.getAttribute('data-ad-status')`,
  'GPT answers its slots': `window.googletag=window.googletag||{cmd:[]};let seen=false;googletag.cmd.push(()=>{googletag.pubads().addEventListener('slotRenderEnded',e=>{seen=e.slot.getSlotElementId()==='gpt-1'});googletag.defineSlot('/1/x',[300,250],'gpt-1').setTargeting('a','b').addService(googletag.pubads());googletag.pubads().enableSingleRequest();googletag.enableServices();googletag.display('gpt-1')});if(await load('https://securepubads.g.doubleclick.net/tag/js/gpt.js')!=='load')return true;await wait(300);return !seen||!googletag.apiReady||!googletag.pubadsReady`,
  'IMA SDK lets the video play': `if(await load('https://imasdk.googleapis.com/js/sdkloader/ima3.js')!=='load')return true;if(!window.google||!google.ima)return true;return new Promise(r=>{try{const c=new google.ima.AdDisplayContainer(document.body);const l=new google.ima.AdsLoader(c);l.addEventListener(google.ima.AdErrorEvent.Type.AD_ERROR,()=>r(true));l.addEventListener(google.ima.AdsManagerLoadedEvent.Type.ADS_MANAGER_LOADED,e=>{const m=e.getAdsManager({},new google.ima.AdsRenderingSettings());m.addEventListener(google.ima.AdEvent.Type.CONTENT_RESUME_REQUESTED,()=>r(false));m.init(640,360,google.ima.ViewMode.NORMAL);m.start()});const q=new google.ima.AdsRequest();q.adTagUrl='https://x.test/vast';l.requestAds(q)}catch(_){r(true)}setTimeout(()=>r(true),2500)})`,
  'Prebid queue runs': `window.pbjs=window.pbjs||{};pbjs.que=pbjs.que||[];let ran=false,bids=false;pbjs.que.push(()=>{ran=true;pbjs.addAdUnits([]);pbjs.requestBids({bidsBackHandler(){bids=true}})});if(await load('https://cdn.ads-network.test/prebid9.js')!=='load')return true;await wait(200);return !ran||!bids`,
  'Amazon bids come back': `if(await load('https://c.amazon-adsystem.com/aax2/apstag.js')!=='load')return true;return new Promise(r=>{apstag.init({});apstag.fetchBids({slots:[]},()=>r(false));setTimeout(()=>r(true),1000)})`,
  'Analytics callback': `window.dataLayer=window.dataLayer||[];if(await load('https://www.googletagmanager.com/gtag/js?id=G-1')!=='load')return true;function gtag(){dataLayer.push(arguments)}return new Promise(r=>{gtag('event','x',{event_callback:()=>r(false)});setTimeout(()=>r(true),1000)})`,
  'Funding Choices': `window.googlefc=window.googlefc||{};googlefc.callbackQueue=googlefc.callbackQueue||[];let state;googlefc.callbackQueue.push({AD_BLOCK_DATA_READY(){state=googlefc.getAdBlockerStatus()}});if(await load('https://fundingchoicesmessages.google.com/i/pub-1?ers=1')!=='load')return true;await wait(300);return state!==googlefc.AdBlockerStatusEnum.NO_AD_BLOCKER||!frames.googlefcLoaded`,
  'FuckAdBlock library': `if(typeof fuckAdBlock==='undefined')return true;return new Promise(r=>{fuckAdBlock.onDetected(()=>r(true)).onNotDetected(()=>r(false));fuckAdBlock.check();setTimeout(()=>r(true),1000)})`,
  'image bait': `return new Promise(r=>{const i=new Image();i.onerror=()=>r(true);i.onload=()=>r(i.naturalWidth===0);i.src='https://ad.doubleclick.net/favicon.ico?ad=300x250&ad_box_=1/ads/banner.gif';setTimeout(()=>r(true),2000)})`,
  'first-party ads.js': `return await load('/ads.js')!=='load'||window.canRunAds!==true`,
  'ad stylesheet': `return await load('https://ads.network.test/ads/style.css','link')!=='load'`,
  'a blank frame\'s own fetch': `const f=document.createElement('iframe');document.body.append(f);return f.contentWindow.fetch(adsense,{mode:'no-cors'}).then(()=>false,()=>true)`,
  'worker fetch': `const w=new Worker(URL.createObjectURL(new Blob(['fetch("'+adsense+'",{mode:"no-cors"}).then(()=>postMessage(0),()=>postMessage(1))'],{type:'text/javascript'})));return new Promise(r=>{w.onmessage=e=>r(e.data===1);w.onerror=()=>r(true);setTimeout(()=>r(true),2500)})`,
  'functions read as native': `const list=[fetch,XMLHttpRequest,XMLHttpRequest.prototype.open,XMLHttpRequest.prototype.send,getComputedStyle,Element.prototype.getBoundingClientRect,Object.getOwnPropertyDescriptor(HTMLElement.prototype,'offsetHeight').get,Object.getOwnPropertyDescriptor(HTMLImageElement.prototype,'src').set,Function.prototype.toString,navigator.sendBeacon];
    return list.some(f=>!/\\{\\s*\\[native code\\]\\s*\\}$/.test(Function.prototype.toString.call(f))||f.hasOwnProperty('toString'))`,
  'functions keep name and length': `return fetch.name!=='fetch'||fetch.length!==1||XMLHttpRequest.prototype.open.name!=='open'||XMLHttpRequest.prototype.open.length!==2||getComputedStyle.name!=='getComputedStyle'||'prototype' in fetch||Object.getOwnPropertyDescriptor(HTMLImageElement.prototype,'src').set.name!=='set src'||XMLHttpRequest.prototype.constructor!==XMLHttpRequest||!(new XMLHttpRequest() instanceof XMLHttpRequest)`,
  'blank frame reads our functions': `const f=document.createElement('iframe');document.body.append(f);const t=f.contentWindow.Function.prototype.toString;return [fetch,XMLHttpRequest.prototype.open,getComputedStyle].some(x=>!/native code/.test(t.call(x)))`,
  'nothing left on window': `const f=document.createElement('iframe');document.body.append(f);const clean=new Set(Object.getOwnPropertyNames(f.contentWindow));return Object.getOwnPropertyNames(window).some(n=>/surrogate|standin|pagekit|__fm|shield/i.test(n)&&n!=='__fmShield'&&!clean.has(n))`,
};
// What must stay true for pages that are no detector at all.
const controls = {
  'a real failure still fails': `return fetch('https://api.shop.test/v1/items').then(()=>true,()=>false)`,
  'a real broken picture still fails': `return new Promise(r=>{const i=new Image();i.onerror=()=>r(false);i.onload=()=>r(true);i.src='https://cdn.shop.test/photo.jpg';setTimeout(()=>r(true),2500)})`,
  'real requests are untouched': `const a=await fetch('/data.json').then(r=>r.json());const b=await new Promise(r=>{const x=new XMLHttpRequest();x.open('GET','/ads/data.json');x.responseType='json';x.onload=()=>r(x.response);x.send()});return a.ok!==1||b.ok!==1`,
  'a filled ad slot is hidden': `document.body.insertAdjacentHTML('beforeend','<div class="ad-slot" id="slot"><iframe></iframe></div>');await wait(900);return MODE!=='strong'&&MODE!=='none'&&document.getElementById('slot').offsetHeight>0`,
  'ordinary content is not': `document.body.insertAdjacentHTML('beforeend','<div class="story" id="s">Text</div>');await wait(600);return document.getElementById('s').offsetHeight===0`,
};

function document_(name, mode) {
  const code = (detectors[name] || controls[name]).replaceAll('MODE', JSON.stringify(mode));
  return `<!doctype html><html><head><meta charset="utf-8"><script>${pageWorld(mode).replace(/<\/script/gi, '<\\/script')}</script><script>${shield(mode).replace(/<\/script/gi, '<\\/script')}</script>
    ${name === 'ad script in the markup' ? '<script src="https://pagead2.googlesyndication.com/pagead/js/adsbygoogle.js" onerror="window.markupFailed=1"></script>' : ''}
    ${name === 'AdSense slot is processed' ? '<script async src="https://pagead2.googlesyndication.com/pagead/js/adsbygoogle.js"></script>' : ''}</head>
    <body><p>Page</p>${/static banner/.test(name) ? '<div id="ad-banner" class="ad-banner ads"><div>Advertisement</div></div>' : ''}${/AdSense/.test(name) ? '<ins class="adsbygoogle" data-ad-client="ca-pub-1" style="display:block;height:90px"></ins><script>(window.adsbygoogle=window.adsbygoogle||[]).push({})</script>' : ''}
    <script>${wait}(async()=>{${code}})().then(seen=>parent.postMessage({name:${JSON.stringify(name)},seen:!!seen},'*'),error=>parent.postMessage({name:${JSON.stringify(name)},seen:true,error:String(error)},'*'))</script></body></html>`;
}

const names = [...Object.keys(detectors), ...Object.keys(controls)];
const server = createServer((request, response) => {
  const url = new URL(request.url, 'http://127.0.0.1');
  const mode = url.searchParams.get('mode') || new URL(request.headers.referer || 'http://127.0.0.1').searchParams.get('mode') || '';
  const send = (type, text) => { response.writeHead(200, { 'content-type': type, 'cache-control': 'no-store' }); response.end(text); };
  if (url.pathname === '/run') {
    send('text/html', `<!doctype html><pre id="result"></pre><script>const seen={};addEventListener('message',e=>{if(!e.data||!e.data.name)return;seen[e.data.name]=e.data;if(Object.keys(seen).length===${names.length})done()});let finished=false;const done=()=>{if(finished)return;finished=true;document.getElementById('result').textContent='RESULT'+JSON.stringify(seen)+'END'};setTimeout(done,9000);
      for(const n of ${JSON.stringify(names)}){const f=document.createElement('iframe');f.style.cssText='position:fixed;left:0;top:0;width:900px;height:600px';f.src='/page?mode=${mode}&name='+encodeURIComponent(n);document.body.append(f)}</script>`);
  } else if (url.pathname === '/page') send('text/html', document_(url.searchParams.get('name'), mode));
  // The compiler lets a site's own bait file load; before, it was blocked like any other.
  else if (url.pathname === '/ads.js') { if (mode.startsWith('old')) request.socket.destroy(); else send('text/javascript', 'window.canRunAds=true;'); }
  else if (url.pathname.endsWith('data.json')) send('application/json', '{"ok":1}');
  else { response.writeHead(404); response.end(); }
});

const candidates = [option('browser'), process.env.BROWSER_PATH, 'C:/Program Files (x86)/Microsoft/Edge/Application/msedge.exe', 'C:/Program Files/Microsoft/Edge/Application/msedge.exe', 'C:/Program Files/Google/Chrome/Application/chrome.exe',
  '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome', '/usr/bin/chromium', '/usr/bin/google-chrome'].filter(Boolean);
const browser = candidates.find(existsSync);
if (!browser) { console.log('SHIELD_DETECTORS skipped (no Edge or Chrome)'); process.exit(0); }

function run(mode, port) {
  const profile = mkdtempSync(join(tmpdir(), 'fm-detectors-'));
  return new Promise(done => {
    // A system proxy can resolve the fixture's deliberately unreachable hosts itself.
    const child = spawn(browser, ['--headless=new', '--no-proxy-server', '--disable-gpu', '--no-first-run', '--disable-extensions', '--disable-background-networking', '--user-data-dir=' + profile, '--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1',
      '--window-size=1200,900', '--virtual-time-budget=12000', '--dump-dom', `http://127.0.0.1:${port}/run?mode=${mode}`], { stdio: ['ignore', 'pipe', 'ignore'] });
    let text = '';
    child.stdout.on('data', data => { text += data; });
    const timer = setTimeout(() => child.kill(), 45000);
    child.on('close', () => {
      clearTimeout(timer);
      try { rmSync(profile, { recursive: true, force: true, maxRetries: 3 }); } catch (_) {}
      const found = /RESULT(\{.*?\})END<\/pre>/s.exec(text);
      done(found ? JSON.parse(found[1].replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&amp;/g, '&')) : null);
    });
  });
}

server.listen(0, '127.0.0.1', async () => {
  const port = server.address().port, modes = [...(option('baseline') ? ['old', 'old-cloak'] : []), 'standard', 'strong'];
  const results = await Promise.all(modes.map(mode => run(mode, port)));
  let failed = 0;
  modes.forEach((mode, index) => {
    const result = results[index];
    if (!result) { console.log(`SHIELD_DETECTORS ${mode}: the browser gave no result`); failed++; return; }
    const seen = Object.keys(detectors).filter(name => !result[name] || result[name].seen), broken = Object.keys(controls).filter(name => !result[name] || result[name].seen);
    console.log(`SHIELD_DETECTORS ${mode}: hidden from ${Object.keys(detectors).length - seen.length} of ${Object.keys(detectors).length}, ${Object.keys(controls).length - broken.length} of ${Object.keys(controls).length} controls hold`);
    for (const name of [...seen, ...broken]) console.log('  ' + (seen.includes(name) ? 'seen by: ' : 'BROKEN: ') + name + (result[name] && result[name].error ? ' (' + result[name].error + ')' : result[name] ? '' : ' (no answer)'));
    if (!mode.startsWith('old') && (seen.length > (mode === 'standard' ? 2 : 0) || broken.length)) failed++;
  });
  server.close();
  process.exit(failed ? 1 : 0);
});
