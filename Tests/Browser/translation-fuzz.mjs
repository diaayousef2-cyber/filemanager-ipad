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
  const dom = new JSDOM(`<body><h1> مرحبا بالعالم </h1><p>نص <b>عريض</b> هنا</p><code>let x = 1</code><textarea>اكتب</textarea>
    <span translate="no">اسم</span><p class="notranslate">ثابت</p><p>12</p><a href="/x">رابط</a></body>`, { runScripts: 'outside-only' });
  const { window } = dom;
  const posted = [];
  window.webkit = { messageHandlers: { translation: { postMessage: value => posted.push(value) } } };
  window.eval(source);
  const sample = window.fmTranslate.sample();
  assert.ok(sample.text.includes('مرحبا'));
  const found = window.fmTranslate.start();
  const texts = Array.from(found, ([, text]) => text);
  assert.deepEqual(texts, ['مرحبا بالعالم', 'نص', 'عريض', 'هنا', 'رابط'], 'only readable text outside code, fields and no-translate parts');
  window.fmTranslate.apply(found.map(([id, text]) => [id, text.toUpperCase() === text ? 'T:' + text : 'T:' + text]));
  assert.equal(window.document.querySelector('h1').textContent, ' T:مرحبا بالعالم ', 'spaces around the text stay');
  assert.equal(window.document.querySelector('code').textContent, 'let x = 1');
  assert.equal(window.document.querySelector('a').getAttribute('href'), '/x');
  // Text the page adds later is reported once, not what is already translated.
  const added = window.document.createElement('p');
  added.innerHTML = 'سطر <i>جديد</i>';
  window.document.body.append(added);
  await settle(window);
  assert.equal(posted.length, 1);
  assert.deepEqual(Array.from(posted[0], ([, text]) => text), ['سطر', 'جديد']);
  window.fmTranslate.restore();
  assert.equal(window.document.querySelector('h1').textContent, ' مرحبا بالعالم ');
  assert.equal(window.document.querySelector('p').textContent, 'نص عريض هنا');
  // After Show Original nothing more is reported, and a new start sees every text again.
  window.document.body.append(window.document.createElement('p'));
  await settle(window);
  assert.equal(posted.length, 1);
  assert.equal(window.fmTranslate.start().length, 7);
  window.close();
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
  const found = window.fmTranslate.start();
  assert.equal(new Set(found.map(([id]) => id)).size, found.length);
  window.fmTranslate.apply([...found.map(([id]) => [id, 'x' + next(9)]), [999999, 'stale'], ['bad', 3], [found[0]?.[0] ?? 1, null]]);
  window.fmTranslate.restore();
  assert.equal(window.document.body.innerHTML, before);
  window.close();
}
console.log(`translation fuzz: ${cases} cases passed`);
