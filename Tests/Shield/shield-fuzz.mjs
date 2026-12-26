// Seeded fuzz of the shield's bundled scripts (App/Shield/Scripts) under jsdom:
//   ShieldPage.js  — random pages (overlays, links, players, iframes), random trusted press sequences,
//                    autoplay events, procedural filters and picker commands.
//   Scriptlets.js  — every scriptlet with realistic and hostile arguments, then page activity.
// Invariants: no exception escapes either script; messages to the app are well formed; a press that
// starts on a detected overlay never reaches page listeners; picker selectors are valid and match
// what they report; scriptlets keep their documented behavior.
//
//   node Tests/Shield/shield-fuzz.mjs [seed] [cases]      (needs jsdom: scripts/test-shield-js.sh)
import { readFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = join(dirname(fileURLToPath(import.meta.url)), '..', '..');
const require = createRequire(process.env.JSDOM_PATH || join(root, '.tools/node-shield/package.json'));
const { JSDOM, VirtualConsole } = require('jsdom');
const { implForWrapper } = require('jsdom/lib/jsdom/living/generated/utils.js');

const pageSource = readFileSync(join(root, 'App/Shield/Scripts/ShieldPage.js'), 'utf8');
const scriptletSource = readFileSync(join(root, 'App/Shield/Scripts/Scriptlets.js'), 'utf8');
const script = name => readFileSync(join(root, 'App/Shield/Scripts', name + '.js'), 'utf8');
const kitSource = script('PageKit');
/// Joins page-world scripts with their kit, as `ShieldScripts.pageWorld` does.
const joined = body => '(()=>{const kit=(' + kitSource + ')();' + body + '})();';
const surrogateSource = joined('const stand=(' + script('StandIns') + ')(kit);(' + script('Surrogates') + ')(kit,stand,{redirects:[["^https?://([^/]+\\\\.)?widgets\\\\.test/","noopjs","s"]]});');
const withScriptlets = rules => joined('(' + scriptletSource + ')(' + JSON.stringify(rules) + ',kit);');
const seed = Number(process.argv[2] || 0x5eed2026) >>> 0;
const cases = Number(process.argv[3] || 400);

function random(state) {
  return () => {
    state |= 0; state = (state + 0x6d2b79f5) | 0;
    let t = Math.imul(state ^ (state >>> 15), 1 | state);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

let failures = 0;
function check(condition, message) {
  if (!condition) { failures++; if (failures <= 30) console.log('FAIL: ' + message); }
}

function makeWindow(url, errors) {
  const virtualConsole = new VirtualConsole();
  virtualConsole.on('jsdomError', error => errors.push(String(error && (error.stack || error.message) || error)));
  const dom = new JSDOM('<!doctype html><html><head></head><body></body></html>', { url, runScripts: 'outside-only', pretendToBeVisual: true, virtualConsole });
  const window = dom.window;
  window.addEventListener('error', event => errors.push(String(event.message)));
  return { dom, window };
}

// dispatchEvent() marks events untrusted (as the DOM standard says); dispatch internally, as a browser does.
function fire(target, event) {
  const impl = implForWrapper(event);
  impl.isTrusted = true;
  return implForWrapper(target)._dispatch(impl);
}

// MARK: ShieldPage.js

function layoutStubs(window, rand, width, height) {
  Object.defineProperty(window, 'innerWidth', { value: width, configurable: true });
  Object.defineProperty(window, 'innerHeight', { value: height, configurable: true });
  window.Element.prototype.getBoundingClientRect = function () {
    const r = (this.dataset && this.dataset.rect ? this.dataset.rect.split(',').map(Number) : [0, 0, 0, 0]);
    return { left: r[0], top: r[1], width: r[2], height: r[3], right: r[0] + r[2], bottom: r[1] + r[3], x: r[0], y: r[1] };
  };
  window.document.elementsFromPoint = function (x, y) {
    const hits = [];
    for (const element of window.document.querySelectorAll('*')) {
      const style = window.getComputedStyle(element);
      if (style.pointerEvents === 'none') continue;
      const rect = element.getBoundingClientRect();
      if (x >= rect.left && x <= rect.right && y >= rect.top && y <= rect.bottom) hits.push(element);
    }
    hits.sort((a, b) => (parseInt(window.getComputedStyle(b).zIndex, 10) || 0) - (parseInt(window.getComputedStyle(a).zIndex, 10) || 0));
    return hits.concat([window.document.body, window.document.documentElement]);
  };
  window.HTMLMediaElement.prototype.pause = function () { this.dataset.paused = 'yes'; };
  window.CSS = window.CSS || { escape: value => String(value).replace(/[^a-zA-Z0-9_-]/g, c => '\\' + c) };
}

function randomPage(window, rand, width, height) {
  const document = window.document;
  const tags = ['div', 'a', 'button', 'span', 'video', 'section', 'iframe', 'p', 'ins', 'label'];
  const classes = ['player', 'ad', 'story', 'css-1x2y3z', 'banner', 'vjs-tech', 'card', 'sc-abc123', 'x' + Math.floor(rand() * 1e6)];
  const nodes = [document.body];
  for (let i = 0; i < 4 + Math.floor(rand() * 40); i++) {
    const tag = tags[Math.floor(rand() * tags.length)];
    const element = document.createElement(tag);
    if (rand() < 0.5) element.className = classes[Math.floor(rand() * classes.length)] + (rand() < 0.3 ? ' ' + classes[Math.floor(rand() * classes.length)] : '');
    if (rand() < 0.3) element.id = rand() < 0.5 ? 'el' + i : 'id-' + Math.floor(rand() * 1e9).toString(16);
    if (tag === 'a') element.href = rand() < 0.7 ? 'https://site' + Math.floor(rand() * 3) + '.test/p' + i : (rand() < 0.5 ? 'javascript:void(0)' : '#');
    if (tag === 'a' && rand() < 0.4) element.target = '_blank';
    if (rand() < 0.5) element.textContent = rand() < 0.3 ? 'Sponsored ' + i : 'Text ' + i;
    const fixed = rand() < 0.25;
    const style = [];
    if (fixed) style.push('position:' + (rand() < 0.7 ? 'fixed' : 'absolute'));
    if (rand() < 0.3) style.push('z-index:' + [1, 10, 100, 9999, 2147483647][Math.floor(rand() * 5)]);
    if (rand() < 0.2) style.push('opacity:' + [0, 0.01, 0.5, 1][Math.floor(rand() * 4)]);
    if (rand() < 0.2) style.push('background-color:' + ['transparent', 'rgba(0,0,0,0.5)', 'red', 'rgba(0, 0, 0, 0)'][Math.floor(rand() * 4)]);
    element.setAttribute('style', style.join(';'));
    const big = fixed && rand() < 0.6;
    const rect = big ? [0, 0, width, height] : [Math.floor(rand() * width), Math.floor(rand() * height), Math.floor(rand() * 400), Math.floor(rand() * 300)];
    element.dataset.rect = rect.join(',');
    const parent = nodes[Math.floor(rand() * nodes.length)];
    (parent.localName === 'video' || parent.localName === 'iframe' ? document.body : parent).appendChild(element);
    nodes.push(element);
  }
  return nodes.slice(1);
}

const pressTypes = ['pointerdown', 'touchstart', 'mousedown'];
const liftTypes = ['pointerup', 'touchend', 'mouseup', 'click'];

function fuzzPage(rand, index) {
  const errors = [];
  const { window } = makeWindow('https://page.test/' + index, errors);
  const width = 320 + Math.floor(rand() * 1100), height = 400 + Math.floor(rand() * 900);
  layoutStubs(window, rand, width, height);
  const messages = [];
  window.webkit = { messageHandlers: { shield: { postMessage(message) { messages.push(JSON.parse(JSON.stringify(message))); } } } };
  const proceduralPool = ['.story:has-text(Sponsored)', 'div:has-text(/spon[s]ored/i):upward(1)', '.card:upward(.banner)', 'p:has-text(Text):remove()',
    '.ad:min-text-length(3)', 'span:matches-attr(class="x")', ':has-text(', 'div:has-text(/[/)', '.x:upward(999)', 'a:matches-css(display: block)'];
  const procedural = Array.from({ length: Math.floor(rand() * 4) }, () => proceduralPool[Math.floor(rand() * proceduralPool.length)]);
  // Page listeners registered after the shield script, like real page code.
  const nodes = randomPage(window, rand, width, height);
  const defuse = rand() < 0.9;
  try { window.eval(pageSource + '(' + JSON.stringify({ defuse, autoplay: rand() < 0.9, generic: rand() < 0.8, procedural }) + ');'); }
  catch (error) { check(false, 'ShieldPage.js threw while loading: ' + error); return; }
  let seen = [];
  for (const type of pressTypes.concat(liftTypes)) {
    window.addEventListener(type, event => seen.push(type), true);
    window.document.addEventListener(type, () => seen.push(type));
  }
  window.document.dispatchEvent(new window.Event('DOMContentLoaded'));
  const api = window.__fmShield;
  check(api && typeof api.zapper === 'function', 'picker API exists');
  for (let step = 0; step < 30; step++) {
    const choice = rand();
    if (choice < 0.55 && nodes.length) {
      const target = nodes[Math.floor(rand() * nodes.length)];
      const rect = target.getBoundingClientRect();
      const x = rect.left + rand() * Math.max(1, rect.width), y = rect.top + rand() * Math.max(1, rect.height);
      const before = messages.length;
      seen = [];
      const press = pressTypes.filter(() => rand() < 0.8);
      for (const type of press) fire(target, new window.MouseEvent(type, { bubbles: true, cancelable: true, clientX: x, clientY: y }));
      const reported = messages.slice(before).find(message => message.type === 'activation');
      for (const type of liftTypes) if (rand() < 0.85) fire(target, new window.MouseEvent(type, { bubbles: true, cancelable: true, clientX: x, clientY: y }));
      if (reported && reported.overlay && defuse) {
        // A press on a defused layer is invisible to the page; only the forwarded click may follow.
        check(!seen.some(type => type !== 'click'), 'overlay press reached page listeners: ' + seen.join(','));
      }
      // Untrusted copies are ignored entirely.
      const count = messages.length;
      target.dispatchEvent(new window.MouseEvent('pointerdown', { bubbles: true, clientX: x, clientY: y }));
      check(messages.length === count, 'untrusted events are not reported');
    } else if (choice < 0.65) {
      const videos = nodes.filter(node => node.localName === 'video');
      if (videos.length) {
        const video = videos[Math.floor(rand() * videos.length)];
        Object.defineProperty(video, 'muted', { value: rand() < 0.3, configurable: true, writable: true });
        fire(video, new window.Event('play', { bubbles: false }));
      }
    } else if (choice < 0.95) {
      const command = ['start', 'parent', 'child', 'stop', 'hide', 'bogus'][Math.floor(rand() * 6)];
      const before = messages.length;
      try { api.zapper(command, command === 'hide' ? ['#el1', 'div', '][', ''][Math.floor(rand() * 4)] : undefined); }
      catch (error) { check(false, 'picker command ' + command + ' threw: ' + error); }
      if (command === 'start' || command === 'parent' || command === 'child') {
        const target = nodes[Math.floor(rand() * nodes.length)];
        if (target) {
          const rect = target.getBoundingClientRect();
          fire(target, new window.MouseEvent('pointerup', { bubbles: true, cancelable: true, clientX: rect.left + 1, clientY: rect.top + 1 }));
        }
      }
      for (const message of messages.slice(before).filter(message => message.type === 'zapper')) {
        if (message.selector === null) continue;
        let matched = -1;
        try { matched = window.document.querySelectorAll(message.selector).length; } catch (error) { check(false, 'picker selector invalid: ' + message.selector); }
        check(matched === message.count, 'picker count matches its selector: ' + message.selector);
      }
    } else if (choice < 0.98) {
      const late = window.document.body.appendChild(window.document.createElement('div'));
      late.textContent = 'Sponsored late'; late.className = 'late x' + Math.floor(rand() * 50);
    } else {
      try { check(typeof api.hide([".x1", 7, "][", "#late"]) === 'number', 'hide returns a count'); } catch (error) { check(false, 'hide threw: ' + error); }
    }
  }
  for (const message of messages) {
    check(['activation', 'tap', 'defused', 'autoplay', 'hidden', 'zapper', 'names'].includes(message.type), 'message type ' + message.type);
    if (message.type === 'names') {
      check(Array.isArray(message.names) && message.names.length <= 2000 && message.names.every(name => /^[.#]./.test(name)), 'names batch');
    }
    if (message.type === 'activation') {
      check(typeof message.interactive === 'boolean' && typeof message.overlay === 'boolean' && typeof message.media === 'boolean', 'activation flags');
      check(message.link === null || /^https?:\/\//.test(message.link), 'activation link is http(s) or null: ' + message.link);
    }
    if (message.type === 'hidden') check(Number.isInteger(message.count) && message.count >= 0, 'hidden count');
  }
  for (const error of errors) check(false, 'page error: ' + error.split('\n')[0]);
  window.close();
}

// Overlay defusal, deterministic: a full-page invisible link over a button.
function overlayScenario() {
  const errors = [];
  const { window } = makeWindow('https://video.test/', errors);
  layoutStubs(window, null, 1000, 800);
  const messages = [];
  window.webkit = { messageHandlers: { shield: { postMessage(message) { messages.push(message); } } } };
  const document = window.document;
  const button = document.body.appendChild(document.createElement('button'));
  button.textContent = 'Play'; button.dataset.rect = '400,300,120,60';
  let clicked = 0, pageSaw = 0;
  button.addEventListener('click', () => clicked++);
  window.eval(pageSource + '({"defuse":true,"autoplay":true,"procedural":[]});');
  const overlay = document.body.appendChild(document.createElement('a'));
  overlay.href = 'https://ads.test/'; overlay.target = '_blank';
  overlay.setAttribute('style', 'position:fixed;z-index:2147483647'); overlay.dataset.rect = '0,0,1000,800';
  document.addEventListener('click', () => pageSaw++);
  window.addEventListener('pointerdown', () => pageSaw++, true);
  for (const type of ['pointerdown', 'pointerup', 'click']) fire(overlay, new window.MouseEvent(type, { bubbles: true, cancelable: true, clientX: 450, clientY: 320 }));
  check(messages.some(message => message.type === 'activation' && message.overlay === true), 'overlay detected');
  check(messages.some(message => message.type === 'defused'), 'overlay defused');
  check(clicked === 1, 'the tap reached the button underneath exactly once (' + clicked + ')');
  check(pageSaw === 1, 'page listeners saw only the forwarded click (' + pageSaw + ')');
  check(overlay.style.pointerEvents === 'none', 'overlay no longer catches taps');
  for (const error of errors) check(false, 'overlay scenario error: ' + error);
  window.close();
}

// Generic hiding names: each name reported once, class changes scan only the changed element, and a
// procedural entry that is plain CSS still hides (B-162, B-164).
async function namesScenario() {
  const errors = [];
  const { window } = makeWindow('https://names.test/', errors);
  layoutStubs(window, null, 1000, 800);
  const messages = [];
  window.webkit = { messageHandlers: { shield: { postMessage(message) { messages.push(JSON.parse(JSON.stringify(message))); } } } };
  const document = window.document;
  document.body.innerHTML = '<div id="top" class="a b"><span class="c"></span></div><p class="plain-ad">x</p>';
  document.body.insertAdjacentHTML('beforeend', '<div id="styled" class="lock"></div><div id="attr" onclick="x" class="blur keep"></div><section id="keep"><b></b></section><aside id="other"></aside><div id="path"></div><i id="xp"><u></u></i>');
  window.eval(pageSource + '({"generic":true,"procedural":[".plain-ad","#styled:style(overflow: auto !important; color: red)","#attr:remove-attr(onclick)","#attr:remove-class(/^blur$/)","#path:matches-path(/^\\/$/)","#path:matches-path(nope):remove()",":xpath(//i[@id=\\"xp\\"]/u)","#styled:style(background: url(x))"]});');
  document.dispatchEvent(new window.Event('DOMContentLoaded'));
  const wait = ms => new Promise(resolve => setTimeout(resolve, ms));
  await wait(20);
  const sent = () => messages.filter(message => message.type === 'names').flatMap(message => message.names);
  check(['#top', '.a', '.b', '.c', '.plain-ad'].every(name => sent().includes(name)), 'initial names reported: ' + sent().join(' '));
  check(document.querySelector('.plain-ad').style.display === 'none', 'plain CSS procedural entry hides its element');
  const styled = document.getElementById('styled').style, attr = document.getElementById('attr');
  check(styled.overflow === 'auto' && styled.getPropertyPriority('overflow') === 'important' && styled.color === 'red' && !styled.background, ':style() sets its own properties, never an address');
  check(!attr.hasAttribute('onclick') && attr.className === 'keep' && attr.style.display !== 'none', ':remove-attr and :remove-class change only that');
  check(document.getElementById('path') && document.getElementById('path').style.display === 'none', ':matches-path');
  check(document.querySelector('u').style.display === 'none' && document.getElementById('xp').style.display !== 'none', ':xpath');
  // Many descendants, then repeated class toggles on <body>: only the new class is reported, once.
  const big = document.body.appendChild(document.createElement('section'));
  for (let i = 0; i < 300; i++) big.appendChild(document.createElement('i')).className = 'n' + i;
  await wait(120);
  check(sent().includes('.n299'), 'added subtree reported');
  let scans = 0;
  const original = window.Element.prototype.querySelectorAll;
  window.Element.prototype.querySelectorAll = function (...args) { if (args[0] === '[id],[class]') scans++; return original.apply(this, args); };
  for (let i = 0; i < 21; i++) document.body.classList.toggle('scrolled');
  await wait(120);
  window.Element.prototype.querySelectorAll = original;
  check(scans === 0, 'a class change does not rescan the subtree (' + scans + ' scans)');
  check(sent().filter(name => name === '.scrolled').length === 1, 'a toggled class is reported once');
  check(new Set(sent()).size === sent().length, 'no name is reported twice');
  for (const error of errors) check(false, 'names scenario error: ' + error);
  window.close();
}

// Anti-adblock stand-ins: a failed ad script looks loaded and its API works; detectors are defused;
// bait requests that fail succeed; unrelated failures are untouched; toString still reads native.
async function surrogateScenario() {
  const errors = [];
  const { window } = makeWindow('https://news.test/', errors);
  const document = window.document;
  window.dataLayer = [{ eventCallback() { window.flushed = (window.flushed || 0) + 1; } }];
  window.dataLayer.hide = { end() { window.unhidden = true; } };
  window.googletag = { cmd: [() => { window.queued = true; }] };
  const originalOpen = window.XMLHttpRequest.prototype.open;
  const originalText = window.Function.prototype.toString.call(originalOpen);
  window.eval(surrogateSource);
  const wait = ms => new Promise(resolve => setTimeout(resolve, ms));
  const outcome = {};
  function loadScript(url) {
    const script = document.createElement('script');
    script.src = url;
    let state = 'none';
    script.onerror = () => { state = 'error'; };
    script.addEventListener('load', () => { state = 'load'; });
    window.addEventListener('error', event => { if (event.target === script) state = 'window-error'; }, true);
    document.head.appendChild(script);
    fire(script, new window.Event('error'));
    return () => state;
  }
  const adsense = loadScript('https://pagead2.googlesyndication.com/pagead/js/adsbygoogle.js?client=x');
  const gpt = loadScript('https://securepubads.g.doubleclick.net/tag/js/gpt.js');
  const gtm = loadScript('https://www.googletagmanager.com/gtm.js?id=GTM-X');
  const analytics = loadScript('https://www.google-analytics.com/analytics.js');
  const unrelated = loadScript('https://cdn.news.test/app.js'), listed = loadScript('https://x.widgets.test/w.js');
  const image = document.createElement('img');
  let imageState = 'none';
  image.onerror = () => { imageState = 'error'; };
  image.onload = () => { imageState = 'load'; };
  image.src = 'https://pagead2.googlesyndication.com/pagead/images/ad_banner.gif';
  fire(image, new window.Event('error'));
  check(imageState === 'load', 'a failed bait image looks loaded: ' + imageState);
  check(adsense() === 'load' && gpt() === 'load' && gtm() === 'load' && analytics() === 'load', 'failed ad scripts look loaded: ' + [adsense(), gpt(), gtm(), analytics()]);
  check(listed() === 'load', 'a script a list redirects looks loaded: ' + listed());
  check(unrelated() === 'error' || unrelated() === 'window-error', 'unrelated failures are untouched: ' + unrelated());
  check(window.adsbygoogle && window.adsbygoogle.loaded === true && window.adsbygoogle.push({}) === 1, 'adsbygoogle stand-in');
  check(window.queued === true, 'queued googletag commands run');
  let ran = false; window.googletag.cmd.push(() => { ran = true; });
  check(ran && window.googletag.pubads().setTargeting('a', 'b').enableSingleRequest() !== undefined, 'googletag API is chainable');
  check(window.googletag.defineSlot('/1/x', [300, 250], 'slot').addService(window.googletag.pubads()).getSlotElementId() === 'slot', 'slots keep their ids');
  check(window.unhidden === true, 'anti-flicker hide ends');
  let hit = false; window.ga('send', 'event', { hitCallback() { hit = true; } });
  window.dataLayer.push({ event: 'x', eventCallback() { window.pushed = true; } });
  let notDetected = false; window.fuckAdBlock.onDetected(() => { throw new Error('detected'); }).onNotDetected(() => { notDetected = true; });
  window.fuckAdBlock = 7;
  await wait(20);
  check(hit && window.pushed === true && window.flushed === 1, 'analytics and tag manager callbacks run');
  check(notDetected && typeof window.fuckAdBlock === 'object' && typeof window.BlockAdBlock === 'function', 'detectors are defused and cannot be replaced');
  check(window.XMLHttpRequest.prototype.open !== originalOpen && window.Function.prototype.toString.call(window.XMLHttpRequest.prototype.open) === originalText,
    'wrapped functions read as the originals');
  // Bait XMLHttpRequest to a closed port: the page sees success, never the error.
  const result = await new Promise(resolve => {
    const xhr = new window.XMLHttpRequest();
    let errored = false;
    xhr.open('GET', 'http://127.0.0.1:9/ads.js');
    xhr.onerror = () => { errored = true; };
    xhr.onload = () => resolve({ status: xhr.status, errored });
    xhr.send();
    setTimeout(() => resolve({ status: -1, errored }), 3000);
  });
  check(result.status === 200 && !result.errored, 'failed bait XHR succeeds: ' + JSON.stringify(result));
  for (const error of errors) if (!/Could not load script|ECONNREFUSED|Error: connect/.test(error)) check(false, 'surrogate scenario error: ' + error.split('\n')[0]);
  window.close();
}

// Walls: a fixed layer asking to disable the ad blocker is reported once and removed with its backdrop,
// scroll lock and blur; shown-element keys go on <html> and come back; the count API works.
async function wallScenario() {
  const errors = [];
  const { window } = makeWindow('https://wall.test/', errors);
  layoutStubs(window, null, 1000, 800);
  const messages = [];
  window.webkit = { messageHandlers: { shield: { postMessage(message) { messages.push(JSON.parse(JSON.stringify(message))); } } } };
  const document = window.document;
  document.body.innerHTML = '<main id="content" style="filter: blur(4px)">Article text</main>'
    + '<div id="backdrop" style="position:fixed;z-index:999" data-rect="0,0,1000,800"></div>'
    + '<div id="wall" style="position:fixed;z-index:1000" data-rect="200,200,600,400"><h2>Ad blocker detected</h2><p>Please disable your ad blocker to continue reading.</p></div>';
  document.body.setAttribute('style', 'overflow:hidden');
  window.eval(pageSource + '({"wall":{"detect":true,"remove":false},"show":["s1a2b","bad key","s9"]});');
  check(document.documentElement.getAttribute('data-fm-show') === 's1a2b s9', 'show keys set, invalid ones dropped');
  document.documentElement.removeAttribute('data-fm-show');
  await new Promise(resolve => setTimeout(resolve, 0));
  check(document.documentElement.getAttribute('data-fm-show') === 's1a2b s9', 'show keys come back');
  document.dispatchEvent(new window.Event('DOMContentLoaded'));
  const walls = messages.filter(message => message.type === 'wall');
  check(walls.length === 1 && walls[0].removed === false && walls[0].typed === false && walls[0].age >= 0, 'wall reported once: ' + JSON.stringify(walls));
  check(window.__fmShield.removeWall() === true, 'wall removed');
  check(!document.getElementById('wall') && !document.getElementById('backdrop'), 'wall and backdrop are gone');
  check(document.body.style.overflow === 'auto' && document.getElementById('content').style.filter === 'none', 'scrolling and focus restored');
  check(JSON.stringify(window.__fmShield.count(['main', '#nothing', '][', 7])) === '[1,0,-1,-1]', 'count API');
  // An article that merely mentions ad blockers is not a wall.
  const { window: plain } = makeWindow('https://plain.test/', errors);
  layoutStubs(plain, null, 1000, 800);
  const plainMessages = [];
  plain.webkit = { messageHandlers: { shield: { postMessage(message) { plainMessages.push(message); } } } };
  plain.document.body.innerHTML = '<article data-rect="0,0,1000,3000">How ad blockers work, and why you might disable your ad blocker.</article>';
  plain.eval(pageSource + '({"wall":{"detect":true,"remove":true}});');
  plain.document.dispatchEvent(new plain.Event('DOMContentLoaded'));
  check(!plainMessages.some(message => message.type === 'wall'), 'an ordinary article is not a wall');
  // A centred modal whose words merely contain "ad block" ("bad blocking") is not a wall either.
  const { window: modal } = makeWindow('https://sports.test/', errors);
  layoutStubs(modal, null, 1000, 800);
  const modalMessages = [];
  modal.webkit = { messageHandlers: { shield: { postMessage(message) { modalMessages.push(message); } } } };
  modal.document.body.innerHTML = '<div style="position:fixed;z-index:50" data-rect="200,200,600,400">Bad blocking ruined the match. Subscribe for highlights.</div>';
  modal.eval(pageSource + '({"wall":{"detect":true,"remove":false}});');
  modal.document.dispatchEvent(new modal.Event('DOMContentLoaded'));
  check(!modalMessages.some(message => message.type === 'wall'), 'words containing "ad block" are not a wall');
  modal.close();
  for (const error of errors) check(false, 'wall scenario error: ' + error.split('\n')[0]);
  window.close(); plain.close();
}

// Cloak: hidden bait elements report believable measurements; real content and visible bait are untouched.
function cloakScenario() {
  const errors = [];
  const { window } = makeWindow('https://cloak.test/', errors);
  const cloakSource = joined('(' + script('Cloak') + ')(kit);');
  const document = window.document;
  const style = document.createElement('style');
  style.textContent = '.adsbox, #ad-banner, .story { display: none !important; }';
  document.head.appendChild(style);
  document.body.innerHTML = '<div class="adsbox pub_300x250">&nbsp;</div><div id="ad-banner" style="height:1px"></div>'
    + '<div class="story"><p>' + 'Long real article text. '.repeat(10) + '</p></div><div class="ad-slot" id="visible"></div>';
  window.eval(cloakSource);
  const bait = document.querySelector('.adsbox'), banner = document.getElementById('ad-banner'), story = document.querySelector('.story');
  check(bait.offsetHeight > 0 && bait.clientHeight > 0 && bait.offsetParent !== null, 'hidden bait reports a size');
  check(window.getComputedStyle(bait).display === 'block' && window.getComputedStyle(bait).getPropertyValue('display') === 'block', 'hidden bait reads as displayed');
  check(bait.getClientRects().length === 1 && bait.getBoundingClientRect().height > 0, 'hidden bait has a box');
  check(banner.offsetHeight === 1, 'declared bait sizes are kept');
  check(story.offsetHeight === 0 && window.getComputedStyle(story).display === 'none', 'real content is never cloaked');
  check(window.getComputedStyle(document.getElementById('visible')).display === 'block', 'visible elements are untouched');
  check(window.Function.prototype.toString.call(window.getComputedStyle).includes('getComputedStyle'), 'getComputedStyle reads as the original');
  for (const error of errors) check(false, 'cloak scenario error: ' + error.split('\n')[0]);
  window.close();
}

// MARK: Scriptlets.js

const names = ['set-constant', 'abort-on-property-read', 'abort-on-property-write', 'abort-current-script', 'abort-on-stack-trace',
  'prevent-addEventListener', 'prevent-setTimeout', 'prevent-setInterval', 'prevent-window-open', 'nowebrtc', 'remove-attr', 'remove-class',
  'json-prune', 'prevent-fetch', 'prevent-xhr', 'noeval', 'noeval-if', 'nano-setInterval-booster', 'nano-setTimeout-booster',
  'remove-node-text', 'set-local-storage-item', 'set-session-storage-item', 'remove-cookie', 'disable-newtab-links', '__timer', 'toString', 'constructor',
  'set-cookie', 'trusted-set-cookie', 'trusted-set-local-storage-item', 'href-sanitizer', 'json-prune-fetch-response', 'json-prune-xhr-response',
  'defuse-detectors', 'popads-dummy', 'refresh-defuser', '__cookie', 'replace-node-text', 'replace-argument', 'replace-outbound-text', 'prevent-dom-bypass', 'suppress-native-method', 'set-value',
  'replace-fetch-response', 'replace-xhr-response', 'json-edit', 'json-edit-fetch-response', 'json-edit-xhr-response', 'jsonl-edit-xhr-response', 'edit-inbound-object', 'edit-object-on-setter', 'xml-prune', 'm3u-prune',
  'prevent-requestAnimationFrame', 'prevent-innerHTML', 'prevent-canvas', 'set-attr', 'set-attr-value', 'spoof-css', 'set-cookie-reload', 'set-session-value', 'click-element', 'override-element-method', 'alert-buster'];
const argPool = ['', 'adsBlocked', 'a.b', 'a.b.c', 'window.foo', 'document.cookie', 'false', 'true', 'noopFunc', 'emptyObj', '0', '32768', '-1', '1000', '*',
  '/ad[sb]/', '/(/', '!/x/', '!adblock', 'click', 'load', 'onclick', 'class', 'data-x|onclick', '.ad', '][', 'url:/ads/ method:POST', 'emptyArr',
  'stay', 'script', '#text', 'consent', '$remove$', 'accepted', 'x'.repeat(2000), '__proto__', 'constructor', 'Object.prototype.x', 'JSON.parse',
  '.a[?.b==1].c', '..ads=null', '.x+={"a":1}', '[?', 'Element.prototype.appendChild', 'HTMLAnchorElement.prototype.click', 'propsToMatch', 'location.href', 'eval', 'setTimeout', ' ', '"quoted"', "'", '\\'];

function fuzzScriptlets(rand, index) {
  const errors = [];
  const { window } = makeWindow('https://example.com/page' + index, errors);
  const calls = Array.from({ length: 1 + Math.floor(rand() * 6) }, () =>
    [names[Math.floor(rand() * names.length)], ...Array.from({ length: Math.floor(rand() * 4) }, () => argPool[Math.floor(rand() * argPool.length)])]);
  if (rand() < 0.1) calls.push('not-an-array', [42], null);
  // Scriptlets may legitimately replace window.eval; the harness drives the page with its own copy.
  const evaluate = window.eval;
  try { evaluate(withScriptlets({ 'example.com': calls, 'other.com': [['noeval']] })); }
  catch (error) { check(false, 'Scriptlets.js threw while loading ' + JSON.stringify(calls) + ': ' + error); return; }
  // Page activity: every operation either works or is stopped by a scriptlet's own error.
  const operations = [
    'window.a = { b: { c: 1 } }; window.a.b', 'window.adsBlocked = true', 'window.foo', 'setTimeout(function adblock(){}, 1000)',
    'setInterval(function(){}, 1000)', 'document.addEventListener("click", function onclick(){})', 'JSON.parse(\'{"a":{"b":1}}\')',
    'window.open("https://ads.test/")', 'document.body.innerHTML = \'<div class="ad" onclick="x" data-x="1">t</div><script>adblock</script>\'',
    'localStorage.getItem("consent")', 'eval("1+1")', 'new XMLHttpRequest().open("GET", "https://example.com/ads")', 'document.cookie = "consent=1"'
  ];
  for (let step = 0; step < 12; step++) {
    const operation = operations[Math.floor(rand() * operations.length)];
    try { evaluate(operation); }
    catch (error) {
      const text = String(error && error.message);
      check(/fm-shield-/.test(text) || error instanceof window.TypeError || error instanceof window.ReferenceError || error instanceof window.SyntaxError,
        'operation ' + operation + ' failed unexpectedly with ' + JSON.stringify(calls) + ': ' + error);
    }
  }
  for (const error of errors) {
    if (!/fm-shield-|Not implemented|Could not load/.test(error)) check(false, 'scriptlet page error with ' + JSON.stringify(calls) + ': ' + error.split('\n')[0]);
  }
  window.close();
}

function scriptletBehavior() {
  const run = (calls, code) => {
    const errors = [];
    const { window } = makeWindow('https://example.com/', errors);
    window.eval(withScriptlets({ 'example.com': calls }));
    let result;
    try { result = window.eval(code); } catch (error) { errors.push(String(error && error.message)); }
    window.close();
    return { result, thrown: errors.length ? { message: errors.join('\n') } : undefined };
  };
  check(run([['set-constant', 'adsBlocked', 'false']], 'window.adsBlocked = true; window.adsBlocked').result === false, 'set-constant keeps its value');
  check(run([['set-constant', 'a.b.c', 'true']], 'window.a = {}; window.a.b = {}; window.a.b.c = 5; window.a.b.c').result === true, 'set-constant follows a chain');
  check(run([['set-constant', 'x', '32768']], 'window.x = 1; window.x').result === 1, 'out-of-range constants are ignored');
  const caught = code => 'try { ' + code + '; "ran" } catch (error) { error instanceof ReferenceError ? error.message : "other" }';
  // jsdom's VM global ignores accessors defined on window itself, so these use an ordinary owner.
  check(/fm-shield-/.test(String(run([['abort-on-property-read', 'document.adWall']], caught('document.adWall')).result)), 'abort-on-property-read throws');
  check(/fm-shield-/.test(String(run([['abort-on-property-write', 'document.adWall']], caught('document.adWall = 1')).result)), 'abort-on-property-write throws');
  check(run([['abort-on-property-read', 'document.adWall']], caught('document.other')).result === 'ran', 'other properties still work');
  check(run([['set-constant', 'document.adsOn', 'false']], 'document.adsOn = true; document.adsOn').result === false, 'set-constant on an object');
  check(run([['prevent-window-open', '']], 'const w = window.open("https://ads.test/"); w && w.closed === false').result === true, 'prevent-window-open returns a decoy');
  check(run([['json-prune', 'a.b']], 'JSON.stringify(JSON.parse(\'{"a":{"b":1,"c":2}}\'))').result === '{"a":{"c":2}}', 'json-prune removes paths');
  check(run([['json-prune', 'a.b', 'z']], 'JSON.stringify(JSON.parse(\'{"a":{"b":1}}\'))').result === '{"a":{"b":1}}', 'json-prune needs its needle paths');
  check(run([['noeval-if', 'ads']], 'eval("\'ads\'")').result === undefined, 'noeval-if blocks matching code');
  check(run([['noeval-if', 'ads']], 'eval("1+1")').result === 2, 'noeval-if keeps other code');
  check(run([['set-local-storage-item', 'consent', 'accepted']], 'localStorage.getItem("consent")').result === 'accepted', 'set-local-storage-item');
  check(run([['set-local-storage-item', 'consent', '<script>']], 'localStorage.getItem("consent")').result === null, 'unsafe storage values are refused');
  check(run([['remove-attr', 'onclick']], 'document.body.innerHTML = \'<div onclick="x"></div>\'; document.dispatchEvent(new Event("DOMContentLoaded")); 1').result === 1, 'remove-attr runs');
  check(run([['__timer', 'x']], '1').result === 1 && run([['toString']], '1').result === 1, 'internal helpers are not callable from lists');
  check(run([['set-cookie', 'consent', 'accepted']], 'document.cookie').result.includes('consent=accepted'), 'set-cookie with a safe value');
  check(!run([['set-cookie', 'consent', '<script>']], 'document.cookie').result.includes('consent'), 'set-cookie refuses other values');
  check(run([['trusted-set-cookie', 'pref', 'a=b|c']], 'document.cookie').result.includes('pref=a=b|c'), 'trusted-set-cookie writes its value as it is');
  check(run([['href-sanitizer', 'a.out', '[data-url]']], 'document.body.innerHTML = \'<a class="out" href="https://go.test/r?1" data-url="https://real.test/x">x</a>\'; document.dispatchEvent(new Event("DOMContentLoaded")); document.querySelector("a").href').result === 'https://real.test/x', 'href-sanitizer');
  check(run([['defuse-detectors']], 'let n = 0; blockAdBlock.onNotDetected(function(){}); typeof BlockAdBlock').result === 'function', 'defuse-detectors');
  check(run([['popads-dummy']], 'window.PopAds = 5; typeof PopAds').result === 'object', 'popads-dummy');
  // Trusted, JSON-path and manifest scriptlets.
  const text = (calls, code) => String(run(calls, code).result);
  check(text([['json-edit', '..ads']], 'JSON.stringify(JSON.parse(\'{"a":{"ads":[1],"b":[{"ads":2,"c":3}]}}\'))') === '{"a":{"b":[{"c":3}]}}', 'json-edit removes a name at any depth');
  check(text([['json-edit', '.items.*[?.kind=="ad"]']], 'JSON.stringify(JSON.parse(\'{"items":[{"kind":"ad"},{"kind":"x"},{"kind":"ad"}]}\'))') === '{"items":[{"kind":"x"}]}', 'json-edit removes matching entries of a list');
  check(text([['json-edit', '.flags.*[?.name=="AdShield"].on=false']], 'JSON.stringify(JSON.parse(\'{"flags":[{"name":"AdShield","on":true},{"name":"b","on":true}]}\'))') === '{"flags":[{"name":"AdShield","on":false},{"name":"b","on":true}]}', 'json-edit sets a value');
  check(text([['json-edit', '..renderer.contents[?.*.slot]+={"hidden":true}']], 'JSON.stringify(JSON.parse(\'{"renderer":{"contents":{"a":{"slot":1}}}}\'))') === '{"renderer":{"contents":{"a":{"slot":1},"hidden":true}}}', 'json-edit adds to an object');
  check(text([['json-edit', '..[']], 'JSON.stringify(JSON.parse(\'{"a":1}\'))') === '{"a":1}', 'a malformed path does nothing');
  check(text([['set-value', 'premium', 'json:{"a":[1]}']], 'premium.a[0]') === '1' && text([['set-value', 'user', "'1'"]], 'typeof user + user') === 'string1', 'set-value takes any JSON or string');
  check(text([['replace-argument', 'JSON.stringify', '0', "'x'", 'condition', 'secret']], 'JSON.stringify("secret") + JSON.stringify("other")') === '"x""other"', 'replace-argument swaps matching arguments only');
  check(text([['replace-outbound-text', 'atob', 'ads', 'none']], 'atob(btoa("/ads.js"))') === '/none.js', 'replace-outbound-text');
  check(/fm-shield-/.test(text([['suppress-native-method', 'JSON.stringify', '"debugger"', 'abort']], caught('JSON.stringify("debugger")'))), 'suppress-native-method stops a call');
  check(text([['suppress-native-method', 'JSON.stringify', '"debugger"', 'prevent']], 'JSON.stringify("debugger") + JSON.stringify(1)') === 'undefined1', 'and can answer nothing');
  check(text([['prevent-innerHTML', 'div', 'adblock']], 'const e = document.createElement("div"); e.innerHTML = "<b>adblock</b>"; const kept = e.innerHTML; e.innerHTML = "ok"; kept + e.innerHTML') === 'ok', 'prevent-innerHTML');
  check(text([['set-attr', 'ins', 'data-ad-status', 'unfill-optimized'], ['set-attr', 'ins', 'onclick', 'true']], 'document.body.innerHTML = "<ins></ins>"; document.dispatchEvent(new Event("DOMContentLoaded")); document.querySelector("ins").outerHTML') === '<ins data-ad-status="unfill-optimized"></ins>', 'set-attr, never a handler');
  check(text([['spoof-css', '.box', 'display', 'block', 'max-height', '9px']], 'document.body.innerHTML = \'<i class="box" style="display:none"></i><i style="display:none"></i>\'; const [a, b] = document.querySelectorAll("i"); getComputedStyle(a).display + getComputedStyle(a).getPropertyValue("max-height") + getComputedStyle(b).display') === 'block9pxnone', 'spoof-css');
  check(text([['override-element-method', 'HTMLAnchorElement.prototype.click', '[target="_blank"]']], 'let n = 0; HTMLAnchorElement.prototype.addEventListener.call(document, "click", () => n++); document.body.innerHTML = "<a target=_blank>1</a><a>2</a>"; for (const a of document.querySelectorAll("a")) a.click(); n') === '1', 'override-element-method');
  check(text([['json-edit', '.x'], ['replace-argument', 'JSON.stringify', '0', '1']], '[JSON.stringify, JSON.parse].every(f => /native code/.test(Function.prototype.toString.call(f)) && !Object.hasOwn(f, "toString"))') === 'true', 'replaced functions read as the originals');

  // As the lists write them.
  check(text([['set-constant', 'document.a.b', 'true'], ['set-constant', 'document.a.c', 'false']], 'document.a = { b: 1, c: 1 }; [document.a.b, document.a.c].join()') === 'true,false', 'two rules under one object both hold');
  check(text([['set-constant', 'document.body.oncopy', 'null', '3']], '!!document.body') === 'true', 'a rule on the body leaves the body there');
  check(text([['abort-current-script', 'document.cookie', 'adblock'], ['abort-on-property-write', 'document.x']], 'document.cookie = "a=1"; document.cookie = "b=2"; document.cookie') === 'a=1; b=2', 'a watched property of the browser stays alive');
  // Scripts do not run here: the one that reads the name is set as the current one.
  const script = (rules, body) => text(rules, `const s = document.createElement("script"); s.textContent = ${JSON.stringify(body)}; Object.defineProperty(document, "currentScript", { value: s }); ` + caught('document.write'));
  const stops = [['abort-current-script', 'document.write', 'first'], ['abort-current-script', 'document.write', 'second']];
  check(['first', 'second', 'third'].map(word => script(stops, `/*${word}*/`).replace(/fm-shield-.*/, 'stopped')).join() === 'stopped,stopped,ran', 'two script stops on one name both hold');
  check(/fm-shield-/.test(text([['abort-on-stack-trace', 'document.probe', 'adCheck']], 'function adCheck() { return document.probe; } ' + caught('adCheck()'))) && text([['abort-on-stack-trace', 'document.probe', 'adCheck']], caught('document.probe')) === 'ran', 'abort-on-stack-trace');
  check(text([['json-prune', 'items.[-].ad.id']], 'JSON.stringify(JSON.parse(\'{"items":[{"ad":{"id":1}},{"x":1},{"ad":{}},{"ad":{"id":2}}]}\'))') === '{"items":[{"x":1},{"ad":{}}]}', 'json-prune takes whole entries out of a list');
  const listens = (rules, on) => text(rules, `let n = 0; document.body.innerHTML = "<i class=ad></i><b></b>"; const at = document.querySelector("${on}"); at.addEventListener("click", () => n++); at.click(); n`);
  check(listens([['prevent-addEventListener', 'click', '', 'elements', '.ad']], '.ad') === '0' && listens([['prevent-addEventListener', 'click', '', 'elements', '.ad']], 'b') === '1', 'prevent-addEventListener only on the named elements');
  const cookie = (...rule) => text([rule], 'document.cookie');
  check(cookie('set-cookie', 'consent', 'declined') === 'consent=declined' && cookie('set-cookie', 'Law[ads]', '1') === 'Law[ads]=1' && cookie('set-cookie', '__Host-c', 'true') === '__Host-c=true', 'cookies by their real names');
  check(/^seen=\d{13}$/.test(cookie('trusted-set-cookie', 'seen', '$now$', '1year')) && cookie('trusted-set-cookie', 'c', '%7B%22a%22%3A1%7D') === 'c=%7B%22a%22%3A1%7D', 'trusted-set-cookie: the time, and nothing encoded twice');
  check(text([['set-local-storage-item', 'seen', '1']], 'localStorage.getItem("seen")') === '1' && text([['set-local-storage-item', '/^ad/', '$remove$']], 'localStorage.length') === '0', 'set-local-storage-item with numbers and names by pattern');
  const link = (from, html) => text([['href-sanitizer', 'a', from]], `document.body.innerHTML = ${JSON.stringify(html)}; document.dispatchEvent(new Event("DOMContentLoaded")); document.querySelector("a").href`);
  check(link('text', '<a href="https://go.test/r">click here</a>') === 'https://go.test/r' && link('?url', '<a href="https://go.test/r">x</a>') === 'https://go.test/r', 'href-sanitizer keeps a link it cannot read');
  check(link('?u /^a1(.*)$/ -base64', '<a href="https://go.test/r?u=a1aHR0cHM6Ly9yZWFsLnRlc3QveA">x</a>') === 'https://real.test/x', 'href-sanitizer in steps');
  const added = (rule, name, body) => { const errors = [], { window } = makeWindow('https://example.com/', errors); window.eval(withScriptlets({ 'example.com': [rule] })); const node = window.document.createElement(name); node.type = 'x'; node.textContent = body; window.document.body.append(node); return new Promise(done => setTimeout(() => { done(node.textContent); window.close(); }, 5)); };
  const requests = async rule => { const errors = [], { window } = makeWindow('https://example.com/a/', errors); const sent = []; window.Response ??= Response; window.Request ??= Request;
    window.fetch = async (url, init) => { sent.push(String(url)); return new Response('{"ads":1,"list":[1]}'); };
    window.eval(withScriptlets({ 'example.com': [rule] }));
    const answer = async (url, init) => { const before = sent.length, reply = await window.fetch(url, init); return (sent.length === before ? 'stopped' : await reply.text()); };
    const out = [await answer('/api/one'), await answer('https://ads.test/x', { method: 'head' }), await answer('/api/two', { mode: 'no-cors' })]; window.close(); return out.join(' '); };
  const all = '{"ads":1,"list":[1]}';
  const late = async () => {
    check(await added(['remove-node-text', 'script', 'reviveScroll', 'excludes', 'self.__next'], 'script', 'reviveScroll self.__next') !== '' && await added(['remove-node-text', 'script', 'reviveScroll', 'excludes', 'self.__next'], 'script', 'reviveScroll') === '', 'remove-node-text keeps what a rule excludes');
    check(await added(['remove-node-text', 'p', 'ads'], 'script', 'ads') === 'ads', 'remove-node-text by the whole name of a node');
    check(await requests(['prevent-fetch', 'ads.test method:HEAD']) === [all, 'stopped', all].join(' '), 'prevent-fetch by address and method');
    check(await requests(['prevent-fetch', 'mode:no-cors']) === [all, all, 'stopped'].join(' '), 'prevent-fetch by mode');
    check(await requests(['prevent-fetch', '/^https:\\/\\/example\\.com\\/api/']) === ['stopped', all, 'stopped'].join(' '), 'prevent-fetch by the full address');
    check(await requests(['prevent-fetch', '']) === [all, all, all].join(' '), 'prevent-fetch without a rule stops nothing');
    check(await requests(['json-prune-fetch-response', 'ads', '', 'propsToMatch', '/api/one']) === ['{"list":[1]}', all, all].join(' '), 'json-prune-fetch-response with propsToMatch');
  };

  const errors = [];
  const { window } = makeWindow('https://example.com/', errors);
  window.eval(withScriptlets({ 'example.com': [['prevent-setTimeout', 'adblock'], ['prevent-setTimeout', '', '20-30'], ['prevent-setInterval', '']] }));
  window.eval('window.ran = 0; setTimeout(function adblockCheck(){ window.ran++; }, 0); setTimeout(function other(){ window.ran += 10; }, 0); setTimeout(function between(){ window.ran += 100; }, 25); setTimeout(function after(){ window.ran += 1000; }, 31);');
  return late().then(() => new Promise(resolve => setTimeout(() => {
    check(window.ran === 1010, 'prevent-setTimeout skips only matching callbacks (' + window.ran + ')');
    window.close();
    resolve();
  }, 50)));
}

const rand = random(seed);
console.log(`SHIELD_JS_FUZZ seed=0x${seed.toString(16)} cases=${cases}`);
overlayScenario();
await namesScenario();
await surrogateScenario();
await wallScenario();
cloakScenario();
await scriptletBehavior();
for (let index = 0; index < cases; index++) fuzzPage(rand, index);
for (let index = 0; index < cases; index++) fuzzScriptlets(rand, index);
console.log(failures === 0 ? 'SHIELD_JS_FUZZ passed' : `SHIELD_JS_FUZZ failed: ${failures} problem(s)`);
process.exit(failures === 0 ? 0 : 1);
