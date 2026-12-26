// The search excerpt for a PDF fallback (not Reader's independent article extraction).
import {readFileSync} from 'node:fs';
import {createRequire} from 'node:module';
import assert from 'node:assert/strict';
const require = createRequire(new URL('../../.tools/node-shield/package.json', import.meta.url));
const {JSDOM} = require('jsdom');
const swift = readFileSync(new URL('../../App/Browser/ReadingCapture.swift', import.meta.url), 'utf8');
const facts = swift.split('private static let facts = #"""')[1].split('"""#')[0];
function withPage(html, test) {
  const dom = new JSDOM(html,{url:'https://reading.example/article',runScripts:'outside-only'});
  try {
    const w=dom.window, d=w.document;
    for(const k of ['innerText','textContent']) Object.defineProperty(d.body,k,{get(){throw Error('unbounded whole-page read')}});
    test(d,()=>w.eval('(function(){'+facts+'})()'));
  } finally {dom.window.close()}
}
withPage('<html lang="fr"><head><style>.invisible{display:none}</style><meta property="og:image" content="cover.jpg"></head><body><p>be<b>au</b></p><span>jour</span><textarea>PRIVATE INPUT</textarea><div contenteditable>PRIVATE DRAFT</div><div class="invisible">HIDDEN CSS</div><div aria-hidden="true">HIDDEN ARIA</div><p>fin</p></body></html>',(d,take)=>{
  const x=take();
  assert.equal(x.lang,'fr');assert.equal(x.picture,'https://reading.example/cover.jpg');
  assert.equal(x.text.trim(),'beau\njour\nfin');
});
withPage('<p></p><b>late</b>',(d,take)=>{
  d.querySelector('p').textContent='a'.repeat(299999)+'😀'+'b'.repeat(2500000);
  const x=take();assert.equal(x.text.length,299999);assert.ok(x.text.endsWith('a'));assert.ok(!x.text.includes('late'));
});
withPage('<p>early</p><b>unread tail</b>',(d,take)=>{
  const late=d.querySelector('b'), many=d.createDocumentFragment();
  for(let i=0;i<24001;i++) many.appendChild(d.createComment('irrelevant'));
  late.before(many);
  const x=take();assert.equal(x.text.trim(),'early');
});
console.log('reading-capture: projection, form/hidden exclusion, 2.8M-character cap, Unicode boundary, 24k-node cap passed');
