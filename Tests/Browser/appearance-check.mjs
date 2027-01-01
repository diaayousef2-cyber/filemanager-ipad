// Exercise the exact document-start script, including delivery before the parser creates <html>.
// Real WebKit first-inline-script/foreground coverage is in BrowserPlatformTests.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import vm from 'node:vm';
const source = readFileSync(new URL('../../App/Browser/Scripts/BrowserAppearance.js', import.meta.url), 'utf8');
const script = new vm.Script(source);
function probe({ early = true, dark = true, background = 'transparent', meta = '', declared = 'normal', images } = {}) {
  const attrs = new Map(), watchers = new Set(), frames = new Map(); let sequence = 0;
  const root = { localName:'html', removeAttribute: k => attrs.delete(k), setAttribute: (k,v) => attrs.set(k,v), hasAttribute: k => attrs.has(k) };
  const body = { style:{backgroundColor:background, colorScheme:declared} };
  const scheme = {matches:dark, addEventListener(_, f) { this.change=f; }};
  const doc = {contentType:'text/html', adoptedStyleSheets:[], images, documentElement:early ? null : root, body:early ? null : body,
    querySelector:()=>meta ? {content:meta} : null, addEventListener() {}};
  const observes = target => { for (const w of [...watchers]) if (w.targets.has(target)) w.f(); };
  const tick = () => { const pending=[...frames.values()]; frames.clear(); pending.forEach(f=>f()); };
  script.runInNewContext({
    document:doc, matchMedia:()=>scheme, addEventListener(){},
    requestAnimationFrame:f=>{frames.set(++sequence,f);return sequence;},
    MutationObserver:class {constructor(f){this.f=f;this.targets=new Set();watchers.add(this);} observe(t){this.targets.add(t);} disconnect(){this.targets.clear();}},
    CSSStyleSheet:class {replaceSync(text){this.text=text;}},
    getComputedStyle(el){return el===root ? {colorScheme:'normal',backgroundColor:'rgba(0, 0, 0, 0)'} : el.style;}
  });
  assert.match(doc.adoptedStyleSheets[0].text, /prefers-color-scheme: dark/);
  if (early) {
    assert.equal(attrs.has('data-fm-appearance-ready'),false);
    doc.documentElement=root; observes(doc);
    doc.body=body; observes(root); tick();
  }
  assert.equal(attrs.has('data-fm-appearance-ready'),true);
  return {flag:()=>attrs.get('data-fm-dark-page'), scheme, tick, body, notify:()=>observes(body), pending:()=>frames.size};
}
// No large HTMLCollection spread, even in the dark-theme first paint path.
let imageReads = 0;
probe({background:'rgb(255,255,255)', images:new Proxy({length:1_000_000}, { get(target, key) {
  if (key === 'length') return target.length;
  assert.notEqual(key, Symbol.iterator); assert.ok(Number(key) < 1500); imageReads++; return {localName:'stub'};
}})});
assert.equal(imageReads,1500);
for (const early of [true,false]) {
  assert.equal(probe({early}).flag(),'canvas');
  assert.equal(probe({early, dark:false}).flag(),undefined);
  assert.equal(probe({early,meta:'light dark'}).flag(),undefined);
  assert.equal(probe({early,declared:'dark light'}).flag(),undefined);
  assert.equal(probe({early,background:'color(display-p3 1 1 1)'}).flag(),'page');
  assert.equal(probe({early,background:'color(display-p3 0.1 0.05 0.11)'}).flag(),undefined);
}
const page=probe({background:'rgb(240, 240, 240)'});
assert.equal(page.flag(),'page');
for (let shade=255; shade>=0; shade--) {
  page.body.style.backgroundColor='rgb('+[shade,shade,shade].join(', ')+')';
  for (let i=0;i<10;i++) page.notify();
  assert.equal(page.pending(),1); page.tick();
  assert.equal(page.flag(),shade>=115?'page':undefined);
}
page.body.style.backgroundColor='rgb(255, 255, 255)'; page.notify(); page.tick();
page.scheme.matches=false; page.scheme.change(); page.tick(); assert.equal(page.flag(),undefined);
// Pictures on a darkened page: line drawings turn with it, others that may be transparent get the light ground they had.
{
  const { createRequire } = await import('node:module');
  const { JSDOM } = createRequire(new URL('../../.tools/node-shield/package.json', import.meta.url))('jsdom');
  const { readFileSync } = await import('node:fs');
  const script = readFileSync(new URL('../../App/Browser/Scripts/BrowserAppearance.js', import.meta.url), 'utf8');
  const { window } = new JSDOM(`<body style="background-color:rgb(255,255,255)"><img id="a" src="https://x.test/E.svg/220px-E.svg.png"><img id="b" src="https://x.test/logo.png?1">
    <img id="c" src="https://x.test/photo.jpg"><div style="background-color:rgb(20,20,20)"><img id="d" src="https://x.test/white.png"></div></body>`, { runScripts: 'outside-only', pretendToBeVisual: true });
  window.matchMedia = () => ({ matches: true, addEventListener() {} });
  window.CSSStyleSheet = class { replaceSync() {} };
  Object.defineProperty(window.document, 'adoptedStyleSheets', { value: [], writable: true });
  window.eval(script);
  assert.equal(window.document.documentElement.getAttribute('data-fm-dark-page'), 'page');
  assert.deepEqual(['a', 'b', 'c', 'd'].map(id => window.document.getElementById(id).getAttribute('data-fm-drawing')), ['turn', 'ground', null, null]);
  window.close();
}
console.log('Document-start browser appearance: parser timing, native themes, P3, 256 shade transitions and coalescing passed.');
