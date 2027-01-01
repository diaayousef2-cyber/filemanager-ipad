// In-place page translation (App/Browser/PageTranslation.swift): text is replaced where it stands,
// code and form fields are left alone, new text is reported, and Show Original restores every node.
import { readFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import assert from 'node:assert/strict';

const require = createRequire(new URL('../../.tools/node-shield/package.json', import.meta.url));
const { JSDOM } = require('jsdom');
const swift = readFileSync(new URL('../../App/Browser/PageTranslation.swift', import.meta.url), 'utf8');
const source = swift.split('static let source = #"""')[1].split('"""#')[0];
let seed = BigInt(process.argv[2] ?? '0x5eed2026');
const cases = Number(process.argv[3] ?? 200);
function next(limit) {
  seed = (seed * 6364136223846793005n + 1442695040888963407n) & ((1n << 64n) - 1n);
  return Number((seed >> 33n) % BigInt(limit));
}
const settle = window => new Promise(done => window.setTimeout(done, 400));

{
  const dom = new JSDOM('<html lang="en"><body><textarea>SECRET-INPUT</textarea><b hidden>SECRET-HIDDEN</b><div contenteditable>SECRET-EDITOR</div><p></p></body></html>', {runScripts:'outside-only'});
  const w = dom.window, d = w.document;
  d.querySelector('p').textContent = 'visible words. '.repeat(150000);
  Object.defineProperty(d.body,'innerText',{get(){ throw Error('Whole-page layout is not a language sample'); }});
  Object.defineProperty(d.body,'textContent',{get(){ throw Error('Whole-page copying is not a language sample'); }});
  w.eval(source);
  const sample = w.fmTranslate.sample();
  assert.equal(sample.lang,'en'); assert.ok(sample.text.startsWith('visible words.'));
  assert.ok(!sample.text.includes('SECRET')); assert.ok(sample.text.length <= 3000);
  d.createTreeWalker = () => { throw Error('Known language must not traverse the DOM'); };
  assert.equal(w.fmTranslate.sample(false).text,'');
  w.close();
}

{
  const dom = new JSDOM(`<body><h1> مرحبا بالعالم </h1><p>نص <b>عريض</b> هنا</p><code>let x = 1</code><textarea>اكتب</textarea>
    <span translate="no">اسم</span><p class="notranslate">ثابت</p><p>12</p><a href="/x">رابط</a></body>`, { runScripts: 'outside-only' });
  const { window } = dom;
  const posted = [];
  window.webkit = { messageHandlers: { translation: { postMessage: value => posted.push(value) } } };
  window.eval(source);
  const sample = window.fmTranslate.sample();
  assert.ok(sample.text.includes('مرحبا'));
  const found = window.fmTranslate.start(window.fmTranslate.sample().documentID, 'active');
  const texts = Array.from(found, ([, text]) => text);
  assert.deepEqual(texts, ['مرحبا بالعالم', 'نص', 'عريض', 'هنا', 'رابط'], 'only readable text outside code, fields and no-translate parts');
  window.fmTranslate.apply('active', found.map(([id, text]) => [id, text.toUpperCase() === text ? 'T:' + text : 'T:' + text]));
  assert.equal(window.document.querySelector('h1').textContent, ' T:مرحبا بالعالم ', 'spaces around the text stay');
  assert.equal(window.document.querySelector('code').textContent, 'let x = 1');
  assert.equal(window.document.querySelector('a').getAttribute('href'), '/x');
  // Text the page adds later is reported once, not what is already translated.
  const added = window.document.createElement('p');
  added.innerHTML = 'سطر <i>جديد</i>';
  window.document.body.append(added);
  await settle(window);
  assert.equal(posted.length, 1);
  assert.deepEqual(Array.from(posted[0].items, ([, text]) => text), ['سطر', 'جديد']);
  window.fmTranslate.restore('active');
  assert.equal(window.document.querySelector('h1').textContent, ' مرحبا بالعالم ');
  assert.equal(window.document.querySelector('p').textContent, 'نص عريض هنا');
  // After Show Original nothing more is reported, and a new start sees every text again.
  window.document.body.append(window.document.createElement('p'));
  await settle(window);
  assert.equal(posted.length, 1);
  assert.equal(window.fmTranslate.start(window.fmTranslate.sample().documentID, 'active').length, 7);
  window.close();
}
// Slow translations cannot overwrite a site edit, a newer run, or a newly loaded document
// that reuses the same numeric text IDs. A long article must not lose the tail or split Unicode.
{
  const original = '  ' + ('long sentence 🙂 with exact spacing. '.repeat(500)) + 'END  ';
  const dom = new JSDOM('<body><p></p><b>site original</b></body>', {runScripts:'outside-only'});
  const w = dom.window, p = w.document.querySelector('p'), b = w.document.querySelector('b');
  try {
    p.textContent = original;
    w.eval(source); const t = w.fmTranslate, doc = t.sample().documentID;
    assert.equal(t.start('another-document','a').length, 0);
    const items = [...t.start(doc,'a')];
    assert.ok(items.length > 5 && items.every(([,v]) => v.length <= 3000));
    assert.ok(items.every(([,v]) => !/[\uD800-\uDBFF]$|^[\uDC00-\uDFFF]/.test(v)), 'intact UTF-16 pairs');
    t.apply('stale',items.map(([id]) => [id,'STALE']));
    assert.equal(p.textContent,original);
    b.firstChild.nodeValue = 'site edited';
    t.apply('a',items.map(([id,v]) => [id,v.toUpperCase()]));
    assert.equal(p.textContent,original.toUpperCase());
    assert.equal(b.textContent,'site edited');
    t.restore('a'); assert.equal(p.textContent,original); assert.equal(b.textContent,'site edited');
    const old = t.start(doc,'old'); t.start(doc,'new');
    t.apply('old',old.map(([id]) => [id,'STALE'])); t.restore('old');
    assert.equal(p.textContent,original);
  } finally { w.close(); }
}
{
  const n = 6_025;
  const dom = new JSDOM('<body>'+ '<p>hello</p>'.repeat(n)+'</body>', {runScripts:'outside-only'});
  const w = dom.window;
  try {
    w.eval(source); const t = w.fmTranslate; let count = 0, done;
    const completed = new Promise(resolve => {done = resolve});
    function process(items) {
      count += items.length; assert.ok(items.length <= 48);
      t.apply('bulk',items.map(([id]) => [id,'goodbye']));
      if (count >= n) done();
    }
    w.webkit = {messageHandlers:{translation:{postMessage(p){assert.equal(p.ticket,'bulk'); process(p.items)}}}};
    process(t.start(t.sample().documentID,'bulk'));
    let timer;
    try { await Promise.race([completed,new Promise((_,reject) => {timer = setTimeout(() => reject(Error('queue stopped at '+count)),25_000)})]); }
    finally {clearTimeout(timer);}
    assert.equal(count,n);
    assert.equal(w.document.body.lastElementChild.textContent,'goodbye');
    t.restore('bulk');
    assert.equal(w.document.body.lastElementChild.textContent,'hello');
  } finally { w.close(); }
}
// Random documents: ids are unique, apply never throws on stale or odd input, restore is exact.
for (let index = 0; index < cases; index++) {
  const words = ['alpha', 'كلمة', '日本語', '42', ' ', 'beta gamma', ''];
  const tags = ['p', 'div', 'span', 'code', 'li', 'b'];
  const build = depth => Array.from({ length: next(4) }, () => {
    const tag = tags[next(tags.length)];
    return `<${tag}>${words[next(words.length)]}${depth < 3 ? build(depth + 1) : ''}</${tag}>`;
  }).join('');
  const dom = new JSDOM(`<body>${build(0)}</body>`, { runScripts: 'outside-only' });
  const { window } = dom;
  window.eval(source);
  const before = window.document.body.innerHTML;
  const found = window.fmTranslate.start(window.fmTranslate.sample().documentID, 'active');
  assert.equal(new Set(found.map(([id]) => id)).size, found.length);
  window.fmTranslate.apply('active', [...found.map(([id]) => [id, 'x' + next(9)]), [999999, 'stale'], ['bad', 3], [found[0]?.[0] ?? 1, null]]);
  window.fmTranslate.restore('active');
  assert.equal(window.document.body.innerHTML, before);
  window.close();
}
console.log(`translation fuzz: ${cases} cases passed`);
