// Seeded fuzz of the browser's Reader extractor (App/Browser/Reader.js) under jsdom (A09).
// Random documents (nested containers, clutter with ad/nav/share names, scripts, handlers, hostile
// links and pictures, deep nesting, huge text) and fixed articles. Invariants: never throws; the
// result is null or a well-formed article whose HTML has only allowlisted tags and attributes,
// absolute http(s) links and http(s)/data:image pictures, no scripts, handlers or javascript: URLs,
// within the size limits; a real article is found and its clutter left out.
//
//   node Tests/Browser/reader-fuzz.mjs [seed] [cases]      (needs jsdom: scripts/test-browser-js.sh)
import { readFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import vm from 'node:vm';

const root = join(dirname(fileURLToPath(import.meta.url)), '..', '..');
const require = createRequire(process.env.JSDOM_PATH || join(root, '.tools/node-shield/package.json'));
const { JSDOM, VirtualConsole } = require('jsdom');
const source = readFileSync(join(root, 'App/Browser/Reader.js'), 'utf8');
const run = new vm.Script(source + '\nfmReaderExtract(document, pageURL)');
const sandbox = vm.createContext({ URL, document: undefined, pageURL: '' });
// This separate, always-run production probe runs on every page, before the person
// requests Reader. Icon metadata must not disable article detection or pull-to-refresh.
{
  const swift = readFileSync(join(root, 'App/Browser/ReaderMode.swift'), 'utf8');
  const literal = swift.match(/static let probe = #"""([\s\S]*?)"""#/);
  if (!literal) throw Error('Reader probe source unavailable');
  const probe = new vm.Script('(() => {' + literal[1] + '})()');
  const dom = new JSDOM('<html><link rel="icon" href="/oversized"><link rel="icon" href="/small" sizes="16x16"><link rel="icon" href="/winner" sizes="16x16 64x64"><body><article><p></p></article></body></html>', { url:'https://fixture.example/article' });
  try {
    const document = dom.window.document, icons = document.querySelectorAll('link');
    const sandbox = {document, getComputedStyle: () => ({overscrollBehaviorY: 'contain'})};
    document.querySelector('p').textContent = 'word '.repeat(350);
    for (const raw of ['16x16 '.repeat(200_000), 'x'.repeat(4097), '0x0 -256x-256 bad 16xyz', 'any', '4294967295x4294967295']) {
      icons[0].setAttribute('sizes',raw);
      const result=probe.runInNewContext(sandbox,{timeout:5000});
      if (!result.reader || !result.overscroll || result.icon !== 'https://fixture.example/winner')
        throw Error('Ordinary malformed favicon interrupted independent page features');
    }
    icons[0].setAttribute('sizes','16x16 512x512');
    if (probe.runInNewContext(sandbox).icon !== 'https://fixture.example/oversized') throw Error('multiple ordinary sizes');
    if (probe.runInNewContext({document:{documentElement:null,body:null,querySelectorAll:()=>[]},getComputedStyle:()=>{throw Error('no root')}}).overscroll)
      throw Error('bodyless document must not disable refresh');
    console.log('Reader page probe: bounded malformed icon, valid sizes, article/overscroll and rootless page passed.');
  } finally { dom.window.close(); }
}
const seed = Number(process.argv[2] || 0x5eed2026) >>> 0;
const cases = Number(process.argv[3] || 600);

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

const ALLOWED = new Set(['P', 'BR', 'HR', 'H1', 'H2', 'H3', 'H4', 'H5', 'H6', 'UL', 'OL', 'LI', 'DL', 'DT', 'DD', 'BLOCKQUOTE', 'PRE', 'CODE',
  'EM', 'STRONG', 'B', 'I', 'U', 'S', 'SMALL', 'SUB', 'SUP', 'MARK', 'Q', 'CITE', 'ABBR', 'TIME', 'KBD', 'SAMP', 'VAR',
  'A', 'IMG', 'FIGURE', 'FIGCAPTION', 'TABLE', 'THEAD', 'TBODY', 'TFOOT', 'TR', 'TD', 'TH', 'CAPTION']);
const ATTRS = new Set(['href', 'title', 'src', 'alt', 'width', 'height', 'colspan', 'rowspan', 'scope', 'start', 'reversed', 'value', 'cite', 'datetime']);

// jsdom can leave named frame slots sparse after parsing malformed, deeply nested frame markup.
// Remove the frame elements first, then release the normal window listeners and timers.
function dispose(window) {
  for (const frame of window.document.querySelectorAll('iframe, frame')) frame.remove();
  if (window.length && !window.document.querySelector('iframe, frame')) Object.defineProperty(window, 'length', {value: 0, configurable: true});
  window.close();
}
function extract(html, url) {
  const dom = new JSDOM(html, { url, virtualConsole: new VirtualConsole() });
  try {
    sandbox.document = dom.window.document;
    sandbox.pageURL = url;
    return { result: run.runInContext(sandbox, { timeout: 5000 }), window: dom.window };
  } catch (error) {
    dispose(dom.window);
    throw error;
  } finally { sandbox.document = undefined; }
}

function verify(result, window, label) {
  if (result === null) return;
  check(typeof result === 'object', label + ': object');
  for (const key of ['title', 'byline', 'site', 'html', 'text', 'lang', 'dir']) check(typeof result[key] === 'string', label + ': ' + key + ' is text');
  check(result.html.length <= 2 * 1024 * 1024 && result.text.length <= 300 * 1024 && result.text.length >= 140, label + ': bounds');
  check(result.dir === 'ltr' || result.dir === 'rtl', label + ': dir');
  const doc = new window.DOMParser().parseFromString('<div>' + result.html + '</div>', 'text/html');
  for (const el of doc.body.firstElementChild.querySelectorAll('*')) {
    check(ALLOWED.has(el.tagName), label + ': tag ' + el.tagName);
    for (const attr of el.attributes) {
      check(ATTRS.has(attr.name), label + ': attribute ' + attr.name + ' on ' + el.tagName);
      if (attr.name === 'href' || attr.name === 'cite') check(/^https?:\/\//.test(attr.value), label + ': link ' + attr.value.slice(0, 80));
      if (attr.name === 'src') check(/^https?:\/\//.test(attr.value) || /^data:image\/(png|jpe?g|gif|webp|avif)[;,]/i.test(attr.value), label + ': src ' + attr.value.slice(0, 80));
    }
  }
  check(!/<script|javascript:|\son\w+=/i.test(result.html), label + ': no script, handler or javascript: URL');
}

// Fixed article: found, clutter left out.
{
  const paragraphs = Array.from({ length: 12 }, (_, i) => `<p>Paragraph ${i}, with enough words, commas, and detail to look like real reading material for the scorer, which counts them.</p>`).join('');
  const html = `<html lang="fr" dir="rtl"><head><title>Doc title</title><meta property="og:site_name" content="Site"></head><body>
    <nav class="menu"><a href="/1">One</a><a href="/2">Two</a></nav><div class="share-bar">Share this</div>
    <article><h1>Heading</h1>${paragraphs}<img data-src="/lazy.jpg" src="data:image/gif;base64,R0lGOD"><p><a href="javascript:x()">bad</a> <a href="/ok">ok</a></p></article>
    <aside class="sidebar">Sidebar junk</aside><footer>Foot</footer><script>evil()</script></body></html>`;
  const { result, window } = extract(html, 'https://example.com/news/story');
  check(result && result.title === 'Heading' && result.site === 'Site' && result.lang === 'fr' && result.dir === 'rtl', 'fixed article metadata');
  check(result && result.html.includes('Paragraph 11') && !/Sidebar junk|Share this|Foot|evil/.test(result.html), 'fixed article content and clutter');
  check(result && result.html.includes('https://example.com/lazy.jpg'), 'lazy image resolved');
  check(result && result.html.includes('href="https://example.com/ok"') && !result.html.includes('javascript'), 'links absolutized, javascript dropped');
  verify(result, window, 'fixed');
  dispose(window);
}
{
  const { result, window } = extract('<html><body><p>Too short.</p></body></html>', 'https://example.com/');
  check(result === null, 'short page has no article');
  dispose(window);
}
{
  const html = '<base href="https://assets.example/media/"><article><p>' + 'A reader can follow links. '.repeat(14)
    + '<a href="next">Next</a></p><img src="cover.jpg"></article>';
  const { result, window } = extract(html, 'https://publisher.example/articles/one');
  check(result?.site === 'publisher.example' && result?.html.includes('https://assets.example/media/cover.jpg') &&
    result?.html.includes('https://assets.example/media/next'), 'document base is not the publisher URL');
  dispose(window);
}

{
  // When it was published and its own picture, in the ways websites write them; nonsense is left out.
  const text = '<article>' + '<p>The harbour is quiet, the boats are resting, and the gulls keep circling.</p>'.repeat(6);
  for (const [head, inner, expected] of [
    ['<meta property="article:published_time" content="2026-03-04T10:00:00Z"><meta property="og:image" content="/lead.jpg">', '', 1772618400],
    ['<script type="application/ld+json">{"@type":"NewsArticle", "datePublished" : "2026-03-04T10:00:00Z"}</script>', '', 1772618400],
    ['', '<time datetime="2026-03-04T10:00:00Z">4 March</time>', 1772618400],
    ['<meta itemprop="datePublished" content="soon">', '', 0], ['', '', 0]]) {
    const { result, window } = extract('<html><head>' + head + '</head><body>' + text + inner + '</article></body></html>', 'https://news.example/a');
    check(result?.published === expected, 'published ' + head + inner + ': ' + result?.published);
    check(result?.picture === (head.includes('og:image') ? 'https://news.example/lead.jpg' : ''), 'lead picture ' + result?.picture);
    dispose(window);
  }
}

const rand = random(seed);
const pick = list => list[Math.floor(rand() * list.length)];
const tags = ['div', 'section', 'article', 'main', 'p', 'span', 'ul', 'li', 'aside', 'nav', 'footer', 'figure', 'table', 'tr', 'td', 'blockquote',
  'pre', 'h2', 'a', 'img', 'script', 'style', 'iframe', 'form', 'button', 'svg', 'video', 'picture', 'template', 'em', 'strong', 'b', 'custom-el'];
const classes = ['content', 'post-body', 'ad-slot', 'advert', 'share', 'social', 'related', 'sidebar', 'story', 'entry', 'nav', 'comment', 'menu', '', 'x'];
const hrefs = ['/a', 'https://other.test/b', 'javascript:alert(1)', 'data:text/html,x', 'mailto:a@b.c', '  /spaced  ', '//proto.test/c', '#frag', 'http://[bad', 'ftp://x/y'];
const srcs = ['/i.png', 'data:image/png;base64,AAAA', 'data:text/html,<b>', 'javascript:1', 'https://cdn.test/p.jpg', '', 'blob:https://x/1'];
const words = ['harbour', 'quiet', 'the', 'and,', 'boats', 'resting,', 'water', 'gulls', 'circling', 'town'];
function text() { return Array.from({ length: Math.floor(rand() * 60) }, () => pick(words)).join(' '); }
function element(depth) {
  const tag = depth > 9 ? 'p' : pick(tags);
  const attrs = [];
  if (rand() < 0.5) attrs.push(`class="${pick(classes)} ${pick(classes)}"`);
  if (rand() < 0.15) attrs.push(`onclick="evil()"`);
  if (rand() < 0.1) attrs.push(`style="display:none"`);
  if (rand() < 0.05) attrs.push('hidden');
  if (tag === 'a') attrs.push(`href="${pick(hrefs)}"`);
  if (tag === 'img') { attrs.push(`src="${pick(srcs)}"`); if (rand() < 0.3) attrs.push(`data-src="${pick(srcs)}"`); if (rand() < 0.2) attrs.push(`srcset="${pick(srcs)} 2x, /x.png 1x"`); attrs.push(`width="${pick(['100', 'abc', '99999999'])}"`); }
  if (tag === 'td') attrs.push(`colspan="${pick(['2', '-1', 'x'])}"`);
  const open = `<${tag} ${attrs.join(' ')}>`;
  if (tag === 'img') return open;
  let inner = rand() < 0.6 ? text() : '';
  const children = depth > 10 ? 0 : Math.floor(rand() * 4);
  for (let i = 0; i < children; i++) inner += element(depth + 1);
  return open + inner + `</${tag}>`;
}
for (let index = 0; index < cases; index++) {
  if (index % 8 === 0) await new Promise(resolve => setImmediate(resolve));
  let body = '';
  for (let i = 0; i < 1 + Math.floor(rand() * 8); i++) body += element(0);
  if (rand() < 0.4) body += '<article>' + Array.from({ length: 6 }, () => `<p>${text()} ${text()}</p>`).join('') + '</article>';
  if (rand() < 0.05) body += '<p>' + 'x, '.repeat(200000) + '</p>';
  const html = `<!doctype html><html ${rand() < 0.3 ? 'lang="' + pick(['en', '"><script>', 'ar']) + '"' : ''}><head><title>${text()}</title></head><body>${body}</body></html>`;
  try {
    const { result, window } = extract(html, pick(['https://example.com/a/b', 'http://site.test/', 'about:blank']));
    try { verify(result, window, 'case ' + index); } finally { dispose(window); }
  } catch (error) {
    check(false, 'case ' + index + ' threw ' + (error && error.stack || error));
  }
}
console.log(failures === 0 ? `READER_FUZZ passed seed=0x${seed.toString(16)} cases=${cases}` : `READER_FUZZ failed: ${failures} problem(s)`);
process.exit(failures === 0 ? 0 : 1);
