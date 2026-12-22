// Exercise the exact document-start script, including delivery before the parser creates <html>.
// Real WebKit first-inline-script/foreground coverage is in BrowserPlatformTests.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import vm from 'node:vm';
const file = readFileSync(new URL('../../App/Browser/BrowserMediaScript.swift', import.meta.url), 'utf8');
const section = file.split('enum BrowserWebAppearance {')[1];
const source = section.match(/private static let source = #"""\r?\n([\s\S]*?)\r?\n    """#/)[1];
const script = new vm.Script(source);
function probe({ early = true, dark = true, background = 'transparent', meta = '', declared = 'normal' } = {}) {
  const attrs = new Map(), watchers = new Set(), frames = new Map(); let sequence = 0;
  const root = { localName:'html', removeAttribute: k => attrs.delete(k), setAttribute: (k,v) => attrs.set(k,v), hasAttribute: k => attrs.has(k) };
  const body = { style:{backgroundColor:background, colorScheme:declared} };
  const scheme = {matches:dark, addEventListener(_, f) { this.change=f; }};
  const doc = {contentType:'text/html', adoptedStyleSheets:[], documentElement:early ? null : root, body:early ? null : body,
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
console.log('Document-start browser appearance: parser timing, native themes, P3, 256 shade transitions and coalescing passed.');
