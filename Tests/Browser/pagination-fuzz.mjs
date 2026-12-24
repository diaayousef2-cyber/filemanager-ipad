import { readFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import assert from 'node:assert/strict';

const require = createRequire(new URL('../../.tools/node-shield/package.json', import.meta.url));
const { JSDOM } = require('jsdom');
const source = readFileSync(new URL('../../App/Browser/Scripts/BrowserPagination.js', import.meta.url), 'utf8');
let seed = BigInt(process.argv[2] ?? '0x5eed2026');
const cases = Number(process.argv[3] ?? 200);
function next(limit) {
  seed = (seed * 6364136223846793005n + 1442695040888963407n) & ((1n << 64n) - 1n);
  return Number((seed >> 33n) % BigInt(limit));
}

function documentWith(link) {
  const dom = new JSDOM('<main><article>First page</article></main>', {
    url: 'https://fixture.example/start',
    runScripts: 'outside-only',
    pretendToBeVisual: true,
  });
  const { window } = dom;
  const element = window.document.createElement('link');
  element.rel = 'next';
  element.setAttribute('href', link);
  window.document.head.append(element);
  window.TextDecoder = TextDecoder;
  window.fmPagingPatience = 0;
  window.eval(source);
  return window;
}

for (let index = 0; index < cases; index++) {
  const mode = next(7);
  const addresses = ['/p2?token=a%2Bb#footer', 'https://unrelated.test/next', 'javascript:void(0)', '/p2', '/p2', '/p2', '/start#footer'];
  const window = documentWith(addresses[mode]);
  try {
    let calls = 0;
    window.fetch = async (address, preferences) => {
      calls++;
      assert.equal(preferences.mode, 'same-origin');
      assert.ok(address.startsWith('https://fixture.example/p2'));
      const reply = mode === 3 ? '/start' : '/p2';
      const kind = mode === 4 ? 'application/json' : 'text/html';
      const html = "<main><article><b onmouseover='x()'>Second page</b><script>x()</script>"
        + "<a href='javascript:x()'>Unsafe</a><a href='details.html'>Details</a>"
        + "<iframe src='https://unexpected.test'></iframe></article></main><link rel='next' href='/start'>";
      const response = new Response(mode === 5 ? 'x'.repeat(2_097_153) + html : html, { headers: {'Content-Type': kind} });
      Object.defineProperty(response, 'url', { value: 'https://fixture.example' + reply });
      return response;
    };
    const [result, duplicate] = await Promise.all([window.fmNextPage(), window.fmNextPage()]);
    assert.equal(result, mode === 0);
    assert.equal(duplicate, false);
    assert.equal(calls, [0, 3, 4, 5].includes(mode) ? 1 : 0);
    if (result) {
      const added = window.document.querySelector('section');
      assert.ok(added.textContent.includes('Second page'));
      assert.equal(added.querySelector('script, iframe, [onmouseover], a[href^="javascript:"]'), null);
      assert.equal(added.querySelector('a[href]').href, 'https://fixture.example/details.html');
      assert.equal(await window.fmNextPage(), false);
      assert.equal(calls, 1);
    }
  } finally {
    window.close();
  }
}

// Google can serve a basic, localized page without a main landmark or rel=next.
const google = new JSDOM(`<!doctype html><html lang="ar"><body>
  <a href="/url?q=https://example.test/0"><img src="https://encrypted-tbn0.gstatic.com/images?q=0"></a>
  <div><a href="https://example.test/search?q=people&tbm=isch&start=1">التالية</a>
  <a href="/search?q=other&tbm=isch&start=1">التالية</a>
  <a href="/search?q=people&tbm=isch&start=20">التالية</a></div>
  </body></html>`, { url: 'https://www.google.com/search?q=people&tbm=isch#ip=1', runScripts: 'outside-only', pretendToBeVisual: true });
try {
  const { window } = google;
  window.TextDecoder = TextDecoder;
  let offset = 20;
  window.fetch = async address => {
    assert.equal(address, `https://www.google.com/search?q=people&tbm=isch&start=${offset}`);
    const html = `<a href="/url?q=https://example.test/${offset}"><img src="https://encrypted-tbn0.gstatic.com/images?q=${offset}" onerror="alert(1)"></a>
      <a href="javascript:alert(1)"><img src="https://encrypted-tbn0.gstatic.com/images?q=bad"></a>
      <a href="/url?q=https://example.test/0"><img src="https://encrypted-tbn0.gstatic.com/images?q=0"></a>
      <a href="/search?q=people&tbm=isch&start=${offset - 20}">السابق</a>
      ${offset === 20 ? '<a href="/search?q=people&tbm=isch&start=40">التالية</a>' : ''}`;
    const response = new Response(html, {headers: {'Content-Type': 'text/html'}});
    Object.defineProperty(response, 'url', {value: address});
    offset += 20;
    return response;
  };
  window.fmPagingPatience = 0;
  window.eval(source);
  assert.equal(await window.fmNextPage(), true);
  assert.equal(await window.fmNextPage(), true);
  assert.equal(await window.fmNextPage(), false);
  assert.equal(window.document.querySelectorAll('section img').length, 2);
  assert.equal(window.document.querySelector('section [onerror], section a[href^="javascript:"]'), null);
  assert.equal(window.location.hash, '#ip=1');
} finally { google.window.close(); }

for (const link of ['<a title="Nächste Seite" href="/blog/2">Weitere Artikel</a>',
                    '<span aria-current="page">1</span><a href="/blog/2">2</a><a href="/blog/3">3</a>']) {
  const dom = new JSDOM(`<div>First page</div><div class="pager">${link}</div>`, {
    url: 'https://fixture.example/blog/1', runScripts: 'outside-only', pretendToBeVisual: true,
  });
  try {
    const { window } = dom;
    window.TextDecoder = TextDecoder;
    window.fetch = async address => {
      assert.equal(address, 'https://fixture.example/blog/2');
      const reply = new Response('<div>Second page</div>', { headers: {'Content-Type': 'text/html'} });
      Object.defineProperty(reply, 'url', { value: address });
      return reply;
    };
    window.fmPagingPatience = 0;
  window.eval(source);
    assert.equal(await window.fmNextPage(), true);
    assert.equal(window.document.querySelector('section').textContent, 'Second page');
    assert.equal(window.document.querySelector('.pager').previousElementSibling.tagName, 'SECTION');
  } finally { dom.window.close(); }
}

const nested = new JSDOM('<main><div id="feed"><button type="button" data-load-more>Voir plus</button></div></main>', {
  url: 'https://fixture.example/feed', runScripts: 'outside-only', pretendToBeVisual: true,
});
try {
  const { window } = nested;
  const feed = window.document.querySelector('#feed');
  const button = feed.querySelector('button');
  Object.defineProperties(feed, {clientHeight: {value: 500}, clientWidth: {value: 800}, scrollHeight: {value: 2800}});
  feed.getBoundingClientRect = () => ({top: 100});
  button.getBoundingClientRect = () => ({width: 150, height: 40, top: 1190, bottom: 1230});
  let signals = 0, clicks = 0;
  window.webkit = { messageHandlers: { pagination: {postMessage: () => signals++} } };
  button.onclick = () => clicks++;
  window.fmPagingPatience = 0;
  window.eval(source);
  feed.scrollTop = 500;
  feed.dispatchEvent(new window.Event('scroll'));
  assert.equal(signals, 0);
  feed.scrollTop = 1660;
  feed.dispatchEvent(new window.Event('scroll'));
  assert.equal(signals, 1, 'scrolling inside a feed requests the next page while 640 px remain');
  assert.equal(await window.fmNextPage(), true);
  assert.equal(await window.fmNextPage(), false);
  assert.equal(clicks, 1);
} finally { nested.window.close(); }
// Runs a list page whose next pages come from `pages` (path → HTML); returns the window to inspect.
async function browse(first, pages, { start = '/list', calls = 1, setup, host = 'https://fixture.example' } = {}) {
  const dom = new JSDOM(first, { url: host + start, runScripts: 'outside-only', pretendToBeVisual: true });
  const { window } = dom;
  const requested = [], results = [];
  window.TextDecoder = TextDecoder;
  window.fmPagingPatience = 0;
  window.fetch = async address => {
    const path = address.replace(host, '');
    requested.push(path);
    const reply = new Response(pages[path] ?? '', { status: path in pages ? 200 : 404, headers: { 'Content-Type': 'text/html' } });
    Object.defineProperty(reply, 'url', { value: address });
    return reply;
  };
  setup?.(window);
  window.eval(source);
  for (let n = 0; n < calls; n++) results.push(await window.fmNextPage());
  return { window, document: window.document, requested, results };
}
const card = (n, extra = '') => `<div class="card shop-${n}" data-id="${n}" ${extra}><a href="/item/${n}"><img class="thumb lazyload" src="/blank.gif" data-src="/img/${n}.jpg"></a><h3>Item ${n}</h3></div>`;
const cards = (from, to) => Array.from({ length: to - from + 1 }, (_, i) => card(from + i)).join('');
const shop = (from, to, next) => `<header>Shop</header><main><aside><ul><li><a href="/a">A</a></li><li><a href="/b">B</a></li><li><a href="/c">C</a></li></ul></aside>
  <h1>Things</h1><div class="grid">${cards(from, to)}</div><div class="pagination"><a href="/list">1</a>${next ? `<a rel="next" href="${next}">2</a>` : ''}</div></main><footer>Foot</footer>`;

// New entries join the grid itself: same classes, no repeated headings, side lists or pagers.
{
  const { window, document, results, requested } = await browse(shop(1, 6, '/list?page=2'), { '/list?page=2': shop(6, 12, '/list?page=3'), '/list?page=3': shop(13, 15) }, { calls: 3 });
  assert.deepEqual(results, [true, true, false]);
  assert.deepEqual(requested, ['/list?page=2', '/list?page=3']);
  const grid = document.querySelector('.grid');
  assert.deepEqual([...grid.children].map(item => item.dataset.id), Array.from({ length: 15 }, (_, i) => String(i + 1)));
  assert.equal(document.querySelectorAll('h1, aside, .pagination, main > section').length, 3);
  const image = grid.children[10].querySelector('img');
  assert.equal(image.src, 'https://fixture.example/img/11.jpg', 'lazy pictures get their real address');
  assert.ok(!image.className.includes('lazy'));
  window.close();
}
// Google's ordinary results as they stood on 24 December 2026 (its blocks and class names, invented words): results in
// `#rso` between empty blocks and boxes that need scripts, a row of cards above them, the pager below.
{
  const result = (n, picture = true) => `<div class="MjjYud"></div><div class="MjjYud"><div class="A6K0A"><div class="wHYlTd Ww4FFb"><div class="N54PNb"><a href="https://site${n}.example/"><h3>Title ${n}</h3></a>${picture ? `<img src="data:image/png;base64,AAAA">` : ''}<div>Words about ${n}</div></div></div></div></div>`;
  const span = (from, to) => Array.from({ length: to - from + 1 }, (_, i) => result(from + i, i % 2 === 0)).join('');
  const questions = '<div class="ULSxyf"><div class="MjjYud"><div data-q="Why?">Why?</div><div data-q="How?">How?</div><a href="/search?q=why">More</a></div></div>';
  const carousel = '<div id="top" class="trap">' + Array.from({ length: 12 }, (_, i) => `<div class="card"><a href="https://video${i}.example/">${'A long title of a card in a row '.repeat(12)}</a><img src="data:image/png;base64,AAAA"></div>`).join('') + '</div>';
  const page = (body, at, last, { dir = 'ltr', words = ['Next'], empty = false } = {}) => {
    const digits = n => dir === 'rtl' ? n.toLocaleString('ar-EG') : String(n);
    const numbers = Array.from({ length: last }, (_, i) => i + 1 === at ? `<td class="here"><span></span>${digits(i + 1)}</td>` : `<td class="other"><a class="fl" href="/search?q=lights&start=${i * 10}&sa=N" aria-label="Page ${i + 1}"><span></span>${digits(i + 1)}</a></td>`).join('');
    return `<!doctype html><html dir="${dir}"><body><div id="main"><div id="center_col">${carousel}<div id="search"><div id="rso">${empty ? '' : body}</div></div>
      <div id="botstuff"><div id="bres"><a href="/search?q=more">More searches</a></div><div role="navigation"><h1>Pages</h1><table><tbody><tr><td></td>${numbers}${at < last ? `<td><a id="pnnext" href="/search?q=lights&start=${at * 10}&sa=N"><span>${words[0]}</span></a></td>` : ''}</tr></tbody></table></div></div></div></div></body></html>`;
  };
  // Boxes as a browser would lay them out: one under the other; the cards of the row stand beside each other in a closed box.
  const laidOut = window => {
    window.innerWidth = 1210;
    const all = () => [...window.document.querySelectorAll('body *')];
    window.Element.prototype.getBoundingClientRect = function () {
      const row = this.closest('.trap'), blank = !this.textContent.trim() && !this.querySelector('img') && this.localName !== 'img';
      const order = this === window.document.documentElement ? 0 : all().indexOf(this), height = this === window.document.documentElement ? 5000 : blank ? 0 : 20;
      const left = row && row !== this ? [...row.children].indexOf(this) * 160 : 0, width = row && row !== this ? 150 : 650, top = row ? 10 : order * 20;
      return { top, left, width, height, bottom: top + height, right: left + width };
    };
  };
  for (const dir of ['ltr', 'rtl']) {
    const options = { dir, words: [dir === 'rtl' ? 'التالية' : 'Next'] }, messages = [];
    const { window, document, results } = await browse(page(span(1, 9) + questions, 1, 3, options), {
      '/search?q=lights&start=10&sa=N': page(span(9, 18), 2, 4, options), '/search?q=lights&start=20&sa=N': page(span(19, 27), 3, 4, options),
      '/search?q=lights&start=30&sa=N': page('', 4, 4, { ...options, empty: true }),
    }, { start: '/search?q=lights', host: 'https://www.google.com', calls: 4, setup: window => { laidOut(window); window.webkit = { messageHandlers: { pagination: { postMessage: value => messages.push(value) } } }; } });
    assert.deepEqual(results, [true, true, false, false], dir);
    const titles = [...document.querySelectorAll('#rso h3')].map(title => title.textContent);
    assert.deepEqual(titles, Array.from({ length: 27 }, (_, i) => `Title ${i + 1}`), 'every result once, in the results’ own block');
    assert.equal(document.querySelectorAll('#top .card').length, 12, 'nothing joins the row of cards');
    assert.ok(document.querySelector('#rso').compareDocumentPosition(document.querySelector('[role=navigation]')) & 4, 'the pager stands below');
    const pager = [...document.querySelectorAll('[role=navigation] td')].filter(cell => /\p{Nd}/u.test(cell.textContent));
    assert.equal(pager.length, 4); assert.ok(!pager[2].querySelector('a') && pager[1].querySelector('a'), 'it shows the page that was reached');
    assert.equal(document.querySelector('#pnnext'), null, 'an empty page ends the list');
    assert.deepEqual(messages.filter(value => value?.joined).map(value => value.joined), [2, 3]);
    assert.equal(messages.filter(value => value?.ended).length, 1); assert.ok(!messages.some(value => value?.failed));
    window.close();
  }
}
// Entries nobody would see are taken out again, and the browser says so once.
{
  const boxes = hidden => window => {
    window.Element.prototype.getBoundingClientRect = function () {
      const joined = Number(this.dataset?.id ?? 0) > 6 || this.localName === 'section';
      const height = this === window.document.documentElement ? 3000 : joined && hidden ? 0 : 40, top = Number(this.dataset?.id ?? 0) * 40;
      return { top, left: 0, width: 700, height, bottom: top + height, right: 700 };
    };
  };
  for (const hidden of [true, false]) {
    const messages = [];
    const { window, document, results } = await browse(shop(1, 6, '/list?page=2'), { '/list?page=2': shop(7, 12) }, { setup: window => { boxes(hidden)(window); window.webkit = { messageHandlers: { pagination: { postMessage: value => messages.push(value) } } }; } });
    assert.deepEqual(results, [!hidden]);
    assert.equal(document.querySelectorAll('.card').length, hidden ? 6 : 12); assert.equal(document.querySelectorAll('main > section').length, 0);
    assert.equal(messages.filter(value => value?.failed).length, hidden ? 1 : 0); assert.ok(document.querySelector('.pagination a[rel=next]'), 'the website’s own link stays');
    window.close();
  }
}
// "Next" under an article goes to another article: nothing is loaded.
for (const link of ['<a rel="next" href="/2026/12/another-story">Another story</a>', '<a class="next" href="/about">Next</a>', '<a rel="next" href="/news/901234">Next</a>']) {
  const { window, requested, results } = await browse(`<main><article><p>Story</p></article><nav class="nav-links">${link}</nav></main>`, {}, { start: '/news/901233' });
  assert.deepEqual([results, requested], [[false], []], link);
  window.close();
}
// Pages of one list in the forms sites use.
for (const [from, to] of [['/blog', '/blog/page/2'], ['/blog/', '/blog/page/2/'], ['/t/cats?sort=new', '/t/cats?sort=new&page=2'], ['/t?start=20', '/t?start=40'], ['/forum-12.html', '/forum-12-2.html'],
                          ['/f/viewforum.php?f=3', '/f/viewforum.php?f=3&start=50'], ['/x/p1', '/x/p2'], ['/feed?after=aa', '/feed?after=bb'], ['/index.html', '/index_2.html'], ['/chapter-9', '/chapter-10']]) {
  const { window, requested } = await browse(`<main><p>One</p><a rel="next" href="${to}">Next</a></main>`, { [to]: '<main><p>Two</p></main>' }, { start: from });
  assert.deepEqual(requested, [to], `${from} → ${to}`);
  window.close();
}
// Sites that scroll endlessly by themselves are left alone, and "show more" on a text is not pressed.
{
  let height = 1000;
  const { window, requested, results } = await browse(shop(1, 6, '/list?page=2'), { '/list?page=2': shop(7, 12) }, {
    calls: 2, setup: window => Object.defineProperty(window.document.documentElement, 'scrollHeight', { get: () => (height += 500) }),
  });
  assert.deepEqual([results, requested], [[false, false], []]);
  window.close();
  let presses = 0;
  const text = await browse('<main><article><p>Words</p><button>Show more</button></article><button aria-expanded="false">See more</button></main>', {}, {
    setup: window => { for (const button of window.document.querySelectorAll('button')) {
      button.onclick = () => presses++;
      button.getBoundingClientRect = () => ({ width: 90, height: 40, top: 100, bottom: 140 });
    } },
  });
  assert.equal(presses, 0);
  text.window.close();
}
// Entries positioned by a script are not added by hand; a page that only repeats itself adds nothing.
{
  const masonry = shop(1, 4, '/list?page=2').replaceAll('class="card', 'style="position:absolute;top:0" class="card');
  const { window, document } = await browse(masonry, { '/list?page=2': shop(5, 9) });
  assert.equal(document.querySelector('.grid').childElementCount, 4);
  assert.equal(document.querySelectorAll('main > section').length, 1);
  window.close();
  const same = await browse(shop(1, 6, '/list?page=2'), { '/list?page=2': shop(1, 6, '/list?page=3'), '/list?page=3': shop(1, 6) });
  assert.equal(same.document.querySelectorAll('.card').length, 6);
  assert.deepEqual(same.results, [false]);
  same.window.close();
}
// Google's web results: the next page changes tracking values too; its results join the list.
{
  const result = n => `<div class="MjjYud"><div class="g"><a href="https://site${n}.test/"><h3>Result ${n}</h3></a><span>Snippet ${n}</span></div></div>`;
  const results = (from, to) => Array.from({ length: to - from + 1 }, (_, i) => result(from + i)).join('');
  const page = (from, to, start) => `<div id="search"><div id="rso">${results(from, to)}</div></div>
    <table class="AaVjTc"><tr><td><a aria-label="Page 2" href="/search?q=cats&sca_esv=9&ei=b&start=10&sa=N">2</a></td>
    <td><a id="pnnext" aria-label="Next page" href="/search?q=cats&sca_esv=${start}&ei=x${start}&start=${start}&sa=N&ved=y"><span>Next</span></a></td></tr></table>`;
  const dom = new JSDOM(page(1, 10, 10), { url: 'https://www.google.com/search?q=cats&sca_esv=1&ei=a', runScripts: 'outside-only', pretendToBeVisual: true });
  const { window } = dom;
  const requested = [];
  window.TextDecoder = TextDecoder;
  window.fmPagingPatience = 0;
  window.fetch = async address => {
    requested.push(address);
    const reply = new Response(page(11, 20, 20), { headers: { 'Content-Type': 'text/html' } });
    Object.defineProperty(reply, 'url', { value: address });
    return reply;
  };
  window.eval(source);
  assert.equal(await window.fmNextPage(), true);
  assert.equal(requested.length, 1);
  assert.equal(new URL(requested[0]).searchParams.get('start'), '10', 'the next offset, whichever link names it');
  assert.equal(window.document.querySelectorAll('#rso h3').length, 20, 'the next results join the list');
  window.close();
}
// Google's first page: its own address has values the next page's link lacks (sei) and the link has
// values the address lacks (sstk, sxsrf…). The same search words make them one list.
{
  const item = n => `<div class="MjjYud"><a href="https://site${n}.test/"><h3>Result ${n}</h3></a></div>`;
  const items = (from, to) => Array.from({ length: to - from + 1 }, (_, i) => item(from + i)).join('');
  const link = start => `/search?q=hi&sca_esv=96a&sxsrf=AKL5:1797&ei=YHYk&start=${start}&sa=N&sstk=AYl2yk&ved=2ahUK${start}`;
  const page = (from, to, start) => `<div id="rso">${items(from, to)}</div><a href="/search?q=hi&udm=2&fbs=x">Images</a>
    <table><tr><td><a aria-label="Page 2" href="${link(10)}">2</a></td><td><a aria-label="Page 3" href="${link(20)}">3</a></td>
    <td><a id="pnnext" href="${link(start)}"><span>Next</span></a></td></tr></table>`;
  const dom = new JSDOM(page(1, 10, 10), { url: 'https://www.google.com/search?q=hi&sei=YHYka-aUKPWvhbIPvPWskQI', runScripts: 'outside-only', pretendToBeVisual: true });
  const { window } = dom;
  const requested = [];
  window.TextDecoder = TextDecoder;
  window.fmPagingPatience = 0;
  window.fetch = async address => {
    requested.push(address.replace('https://www.google.com', ''));
    const reply = new Response(page(11, 20, 20), { headers: { 'Content-Type': 'text/html' } });
    Object.defineProperty(reply, 'url', { value: address });
    return reply;
  };
  window.eval(source);
  assert.equal(window.fmPagingOffer(), true, 'the first page offers its next page');
  assert.equal(await window.fmNextPage(), true);
  assert.deepEqual(requested, [link(10)]);
  assert.equal(window.document.querySelectorAll('#rso h3').length, 20);
  window.close();
}
// XenForo: each thread starts with its author's avatar link; threads by the same authors still join.
{
  const thread = (n, author) => `<div class="structItem structItem--thread js-inlineModContainer js-threadListItem-${n}"><a href="/members/u.${author}/">@</a><div><a href="/threads/topic-${n}.${n}/">Thread title number ${n}</a></div></div>`;
  const list = (from, authors) => `<div class="structItemContainer-group js-threadList">${authors.map((a, i) => thread(from + i, a)).join('')}</div>`;
  const page = (from, next) => `<main>${list(from, [1, 2, 3, 1, 2, 3])}</main><div class="pageNav"><a class="pageNav-jump pageNav-jump--next" href="${next}">التالي</a></div>`;
  const { window, results } = await browse(page(1, '/f/page-2'), { '/f/page-2': page(7, '/f/page-3') }, { start: '/f/' });
  assert.deepEqual(results, [true]);
  assert.equal(window.document.querySelectorAll('.structItem').length, 12, 'all six new threads join, whoever wrote them');
  window.close();
}
// Arabic Google without the usual id or English labels, results nested a level deeper; RTL arrows.
{
  const item = n => `<div class="MjjYud"><a href="https://site${n}.test/"><h3>نتيجة ${n}</h3></a></div>`;
  const items = (from, to) => Array.from({ length: to - from + 1 }, (_, i) => item(from + i)).join('');
  const page = (from, start) => `<div id="rso"><div class="MjjYud"></div><div>${items(from, from + 9)}</div></div>
    <a aria-label="الصفحة التالية" href="/search?q=%D9%85%D8%B1%D8%AD%D8%A8%D8%A7&hl=ar&start=${start}&sa=N&sstk=z">›</a>`;
  const dom = new JSDOM(`<html dir="rtl" lang="ar"><body>${page(1, 10)}</body></html>`, { url: 'https://www.google.jo/search?q=%D9%85%D8%B1%D8%AD%D8%A8%D8%A7&hl=ar&sei=x', runScripts: 'outside-only', pretendToBeVisual: true });
  const { window } = dom;
  const requested = [];
  window.TextDecoder = TextDecoder;
  window.fmPagingPatience = 0;
  window.fetch = async address => {
    requested.push(new URL(address).searchParams.get('start'));
    const reply = new Response(page(11, 20), { headers: { 'Content-Type': 'text/html' } });
    Object.defineProperty(reply, 'url', { value: address });
    return reply;
  };
  window.eval(source);
  assert.equal(await window.fmNextPage(), true);
  assert.deepEqual(requested, ['10']);
  assert.equal(window.document.querySelectorAll('#rso h3').length, 20);
  window.close();
  for (const [label, follows] of [['‹', true], ['›', false], ['التالي «', true]]) {
    const rtl = await browse(`<html dir="rtl"><body><main>${cards(1, 4)}</main><nav><a href="/list?page=2">${label}</a></nav></body></html>`, { '/list?page=2': `<main>${cards(5, 8)}</main>` });
    assert.equal(rtl.requested.length > 0, follows, label);
    rtl.window.close();
  }
}
// "Too many requests": nothing is lost; the same page loads once the site's wait is over.
{
  let calls = 0;
  const dom = new JSDOM(shop(1, 6, '/list?page=2'), { url: 'https://fixture.example/list', runScripts: 'outside-only', pretendToBeVisual: true });
  const { window } = dom;
  window.TextDecoder = TextDecoder;
  window.fmPagingPatience = 0;
  let now = 0;
  window.performance.now = () => now;
  window.fetch = async address => {
    calls++;
    const busy = calls === 1;
    const reply = new Response(busy ? '' : shop(7, 12), { status: busy ? 429 : 200, headers: busy ? { 'Retry-After': '4' } : { 'Content-Type': 'text/html' } });
    Object.defineProperty(reply, 'url', { value: address });
    return reply;
  };
  window.eval(source);
  assert.equal(await window.fmNextPage(), false);
  assert.equal(await window.fmNextPage(), false, 'it waits as asked');
  assert.equal(calls, 1);
  now = 4_100;
  assert.equal(await window.fmNextPage(), true, 'then the same page joins');
  assert.equal(window.document.querySelectorAll('.card').length, 12);
  window.close();
}
// Google Videos: pictures come from inline scripts (embedded ones and a list of addresses); the joined
// results show them. Each joined page reports its number for the browser's button.
{
  const pixel = 'data:image/gif;base64,R0lGODlhAQABAIAAAP';
  const jpeg = 'data:image/jpeg;base64,/9j/4AAQSkZJRgABAQAAAQ';
  const card = n => `<div class="MjjYud"><a href="https://video${n}.test/"><img id="dimg_${n}" src="${pixel}" data-deferred="1"><h3>Video ${n}</h3></a></div>`;
  const page = (from, start) => `<div id="rso"><div>${[0, 1, 2].map(i => card(from + i)).join('')}</div></div>
    <a aria-label="More results" href="/search?q=cats&udm=7&start=${start}&sa=N">More results</a>
    <script>(function(){var s='${jpeg}\\x3d';var ii=['dimg_${from}','dimg_${from + 1}'];_setImagesSrc(ii,s);})();</script>
    <script>(function(){google.ldi={"dimg_${from + 2}":"https://encrypted-tbn0.gstatic.com/images?q\\u003dtbn:${from}"};})();</script>
    <script>(function(){var s='data:image/svg+xml;base64,PHN2Zz4=';var ii=['dimg_${from}'];_setImagesSrc(ii,s);})();</script>`;
  const dom = new JSDOM(page(1, 10), { url: 'https://www.google.com/search?q=cats&udm=7', runScripts: 'outside-only', pretendToBeVisual: true });
  const { window } = dom;
  const messages = [];
  window.webkit = { messageHandlers: { pagination: { postMessage: value => messages.push(value) } } };
  window.TextDecoder = TextDecoder;
  window.fmPagingPatience = 0;
  let start = 10;
  window.fetch = async address => {
    const reply = new Response(page(start + 1, start + 10), { headers: { 'Content-Type': 'text/html' } });
    Object.defineProperty(reply, 'url', { value: address });
    start += 10;
    return reply;
  };
  window.eval(source);
  assert.equal(await window.fmNextPage(), true);
  const added = [...window.document.querySelectorAll('#rso img')].slice(3);
  assert.deepEqual(added.map(img => img.getAttribute('src').slice(0, 23)), [jpeg.slice(0, 23), jpeg.slice(0, 23), 'https://encrypted-tbn0.']);
  assert.ok(added.every(img => !img.getAttribute('src').startsWith('data:image/svg')), 'never an svg');
  assert.equal(await window.fmNextPage(), true);
  const joined = messages.filter(value => value && 'joined' in value).map(value => value.joined);
  assert.deepEqual(joined, [2, 3], 'page numbers from the offset');
  const report = JSON.parse(window.fmPageReport()).paging;
  assert.equal(report.fetches.length, 2);
  assert.deepEqual([report.fetches[0].googleImages, report.fetches[0].setSrcScripts, report.fetches[0].listScripts, report.fetches[0].filled.embedded, report.fetches[0].filled.listed], [3, 2, 1, 2, 1]);
  assert.equal(report.pictures.copied, 6);
  assert.ok(report.fetches[0].imageSample[0].startsWith('<img'));
  window.fmPagingHide();
  assert.equal(await window.fmNextPage(), true);
  assert.equal(messages.filter(value => value && 'joined' in value).length, 2, 'hidden: no more numbers');
  window.close();
}
// Copied pictures wait until near the screen (never loading="lazy", which never starts in some layouts);
// embedded ones are there at once.
{
  const observed = [];
  let fire;
  const shop2 = (from, to, next) => shop(from, to, next).replace('src="/blank.gif" data-src', 'data-src');
  const { window, document } = await browse(shop2(1, 4, '/list?page=2'), { '/list?page=2': shop2(5, 8) + `<div class="grid"></div>` }, {
    setup: window => {
      window.IntersectionObserver = class { constructor(callback) { fire = callback; } observe(target) { observed.push(target); } unobserve() {} };
    },
  });
  const added = [...document.querySelectorAll('.grid img')].slice(4);
  assert.equal(added.length, 4);
  assert.ok(added.every(img => !img.hasAttribute('loading')), 'no loading="lazy"');
  assert.ok(added.every(img => img.getAttribute('src').startsWith('data:image/gif') && img.dataset.fmSrc), 'waiting for the screen');
  assert.equal(observed.length, 4);
  fire(observed.map(target => ({ target, isIntersecting: true })));
  assert.equal(added[0].getAttribute('src'), 'https://fixture.example/img/5.jpg');
  assert.equal(added[0].dataset.fmSrc, undefined);
  window.close();
}
// A joined indicator is a receipt for an actual append, never a promise for an outstanding request.
{
  const messages = [];
  let release;
  const { window } = await browse(shop(1, 6, '/list?page=2'), {}, {
    calls: 0,
    setup: window => { window.webkit = { messageHandlers: { pagination: { postMessage: value => messages.push(value) } } }; },
  });
  window.fetch = address => new Promise(done => { release = () => { const reply = new Response(shop(7, 12), { headers: { 'Content-Type': 'text/html' } }); Object.defineProperty(reply, 'url', { value: address }); done(reply); }; });
  const loading = window.fmPagingAllow();
  assert.equal(messages.filter(value => value && 'joined' in value).length, 0, 'no false receipt while fetching');
  await new Promise(done => setTimeout(done, 0));
  release();
  assert.equal(await loading, true);
  assert.deepEqual(JSON.parse(JSON.stringify(messages.filter(value => value && 'joined' in value))), [{ joined: 2, address: 'https://fixture.example/list?page=2' }]);
  window.close();
}
// Old responses (even on a fetch implementation that ignores abort) cannot populate another SPA
// route. A 503 from that old route must not impose its Retry-After delay on the new route either.
for (const status of [200, 503]) {
  const { window } = await browse(shop(1, 6, '/list?page=2'), {}, {calls: 0});
  try {
    let resolveFetch, started;
    const fetching = new Promise(res => { started = res; });
    window.fetch = address => new Promise(res => { resolveFetch = () => {
      const response = new Response(shop(7, 12), {status, headers: {'Content-Type': 'text/html', 'Retry-After': '60'}});
      Object.defineProperty(response, 'url', {value: address}); res(response);
    }; started(); });
    const old = window.fmPagingAllow(); await fetching;
    window.history.pushState({}, '', '/other');
    window.document.body.innerHTML = shop(101, 106, '/other?page=2');
    assert.equal(window.fmPagingOffer(), true);
    resolveFetch();
    assert.equal(await old, false);
    assert.equal(window.document.querySelectorAll('.card').length, 6);
    window.fetch = async address => {
      const response = new Response(shop(107, 112), {headers: {'Content-Type': 'text/html'}});
      Object.defineProperty(response, 'url', {value: address}); return response;
    };
    assert.equal(await window.fmPagingAllow(), true);
    assert.equal(window.document.querySelectorAll('.card').length, 12);
  } finally { window.close(); }
}
// Every response whose body is deliberately ignored is cancelled without starting a read.
// A provider that keeps producing after cancellation cannot keep the document busy forever.
for (const reason of ['advertised', 'media', 'unavailable', 'not-found']) {
  const window = documentWith('/p2');
  try {
    let cancel = 0;
    window.fetch = async address => {
      const stream = new ReadableStream({cancel() { cancel++; }});
      const response = new Response(stream, {status: reason === 'unavailable' ? 503 : reason === 'not-found' ? 404 : 200,
        headers: {'Content-Type': reason === 'media' ? 'image/jpeg' : 'text/html', 'Content-Length': reason === 'advertised' ? '2097153' : '12'}});
      Object.defineProperty(response, 'url', {value: address}); return response;
    };
    assert.equal(await window.fmNextPage(), false);
    assert.equal(cancel, 1, `release the ${reason} body`);
  } finally { window.close(); }
}
for (const stage of ['headers', 'body']) {
  const window = documentWith('/p2');
  try {
    const timer = window.setTimeout.bind(window);
    window.setTimeout = (fn, ms, ...args) => timer(fn, ms === 8000 ? 3 : ms, ...args);
    let calls = 0, discarded = 0, late = [];
    window.fetch = async address => {
      calls++;
      if (stage === 'headers') await new Promise(done => late.push(done));
      const stream = new ReadableStream({cancel() { discarded++; }});
      const response = new Response(stream, {headers: {'Content-Type': 'text/html'}});
      Object.defineProperty(response, 'url', {value: address}); return response;
    };
    let watchdogID;
    try {
      await Promise.race([(async () => {
        assert.equal(await window.fmNextPage(), false); assert.equal(await window.fmNextPage(), false);
        assert.equal(await window.fmNextPage(), false); assert.equal(calls, 2, `bounded retries at ${stage}`);
        assert.equal(window.fmPagingOffer(), false);
      })(), new Promise((_, reject) => { watchdogID = timer(() => reject(Error(`timeout did not release ${stage}`)), 1000); })]);
    } finally { window.clearTimeout(watchdogID); for (const done of late) done(); }
    await new Promise(done => timer(done, 0));
    assert.equal(discarded, 2, `release stalled or late ${stage}`);
  } finally { window.close(); }
}
// Ordinary joined pages must not read or serialize unused script diagnostics.
{
  let scriptReads = 0;
  const {window, results} = await browse(shop(1, 6, '/list?page=2'), {'/list?page=2': shop(7, 12) + '<script>large diagnostic</script>'}, {
    setup: window => {
      const get = Object.getOwnPropertyDescriptor(window.Node.prototype, 'textContent').get;
      Object.defineProperty(window.HTMLScriptElement.prototype, 'textContent', {get() {scriptReads++; return get.call(this);}});
    },
  });
  try { assert.deepEqual(results, [true]); assert.equal(scriptReads, 0); }
  finally { window.close(); }
}
// Other ways Google's script versions carry the pictures: double quotes, ids before the picture, a call
// with both, escaped addresses. Whatever the form, each id gets its picture.
{
  const jpeg = 'data:image/jpeg;base64,/9j/4AAQSkZJRgABAQAAAQ';
  const card = n => `<div class="MjjYud"><a href="https://v${n}.test/"><img id="dimg_A-b_${n}" src="data:image/gif;base64,R0lGOD" data-deferred="1"><h3>Clip ${n}</h3></a></div>`;
  const page = (from, start) => `<div id="rso"><div>${[0, 1, 2, 3, 4].map(i => card(from + i)).join('')}</div></div>
    <a href="/search?q=x&tbm=vid&start=${start}&sa=N">Next</a>
    <script>(function(){var s="${jpeg}\\u003d";var ii=["dimg_A-b_${from}"];_setImagesSrc(ii,s);})();</script>
    <script>(function(){var ii=['dimg_A-b_${from + 1}'];var s='${jpeg}\\x3d';_setImagesSrc(ii,s);})();</script>
    <script>_setImagesSrc(["dimg_A-b_${from + 2}"], '${jpeg}==');</script>
    <script>google.ldi = {"dimg_A-b_${from + 3}": "https:\\/\\/encrypted-tbn0.gstatic.com\\/images?q\\u003dtbn:${from}"};</script>
    <script>(function(){var m={'dimg_A-b_${from + 4}':'https://encrypted-tbn1.gstatic.com/images?q=${from}'};})();</script>`;
  const dom = new JSDOM(page(1, 10), { url: 'https://www.google.com/search?q=x&tbm=vid', runScripts: 'outside-only', pretendToBeVisual: true });
  const { window } = dom;
  window.TextDecoder = TextDecoder;
  window.fmPagingPatience = 0;
  window.fetch = async address => {
    const reply = new Response(page(6, 20), { headers: { 'Content-Type': 'text/html' } });
    Object.defineProperty(reply, 'url', { value: address });
    return reply;
  };
  window.eval(source);
  assert.equal(await window.fmNextPage(), true);
  const added = [...window.document.querySelectorAll('#rso img')].slice(5).map(img => img.getAttribute('src'));
  assert.equal(added.filter(src => src.startsWith(jpeg)).length, 3, 'embedded in every form');
  assert.deepEqual(added.slice(3).map(src => new URL(src).hostname), ['encrypted-tbn0.gstatic.com', 'encrypted-tbn1.gstatic.com'], 'addresses in every form');
  const report = JSON.parse(window.fmPageReport()).paging;
  assert.deepEqual([report.fetches[0].filled.embedded, report.fetches[0].filled.listed, report.fetches[0].filled.missing], [3, 2, 0]);
  window.close();
}
// A pager of bare numbers: the nearest later page. An article's previous and next posts are not a pager.
{
  const pager = '<div class="links"><a href="/thread?id=5&page=3">3</a><a href="/thread?id=5&page=2">2</a><a href="/thread?id=5&page=9">9</a></div>';
  const { window, requested } = await browse(`<main>${cards(1, 4)}</main>${pager}`, { '/thread?id=5&page=2': `<main>${cards(5, 8)}</main>` }, { start: '/thread?id=5' });
  assert.deepEqual(requested, ['/thread?id=5&page=2']);
  assert.equal(window.document.querySelectorAll('.card').length, 8);
  window.close();
  for (const links of ['<a href="/?p=122">Older</a><a href="/?p=124">Newer</a>', '<a href="/story/122">A</a><a href="/story/124">B</a><a href="/story/125">C</a>']) {
    const article = await browse(`<main><article><p>Story</p>${cards(1, 3)}</article>${links}</main>`, {}, { start: '/?p=123'.replace('/?p=123', links.includes('story') ? '/story/123' : '/?p=123') });
    assert.deepEqual([article.results, article.requested], [[false], []], links);
    article.window.close();
  }
}
// A list numbered only in its own address, with a pager drawn by script: the pages after it, until
// one adds nothing new.
{
  const { window, requested, results } = await browse(`<main><div class="grid">${cards(1, 6)}</div></main>`, {
    '/items?sort=new&page=4': `<main><div class="grid">${cards(7, 12)}</div></main>`,
    '/items?sort=new&page=5': `<main><div class="grid">${cards(7, 12)}</div></main>`,
  }, { start: '/items?sort=new&page=3', calls: 3 });
  assert.deepEqual(results, [true, false, false]);
  assert.deepEqual(requested, ['/items?sort=new&page=4', '/items?sort=new&page=5']);
  assert.equal(window.document.querySelectorAll('.card').length, 12);
  window.close();
  const text = await browse('<main><article><p>Chapter text</p><p>More text</p></article></main>', {}, { start: '/read?page=3' });
  assert.deepEqual([text.results, text.requested], [[false], []], 'a page without a list is not continued by guess');
  text.window.close();
}
// The overlay button: nothing joins before it is pressed; after that, for the rest of this page.
{
  const { window, requested } = await browse(shop(1, 6, '/list?page=2'), { '/list?page=2': shop(7, 12, '/list?page=3'), '/list?page=3': shop(13, 18) }, { calls: 0 });
  assert.equal(window.fmPagingOffer(), true);
  assert.equal(await window.fmNextPage(true), false);
  assert.deepEqual(requested, []);
  assert.equal(await window.fmPagingAllow(), true);
  assert.equal(window.fmPagingOffer(), false, 'no button once allowed');
  assert.equal(await window.fmNextPage(true), true);
  assert.deepEqual(requested, ['/list?page=2', '/list?page=3']);
  window.close();
  const hidden = await browse(shop(1, 6, '/list?page=2'), {}, { calls: 0 });
  hidden.window.fmPagingHide();
  assert.equal(hidden.window.fmPagingOffer(), false, 'hidden for the rest of the page');
  hidden.window.close();
  const plain = await browse('<main><article><p>Just words</p></article></main>', {}, { calls: 0 });
  assert.equal(plain.window.fmPagingOffer(), false, 'nothing to offer');
  plain.window.close();
}
// The lower tenth of the page is reported once on the way in and once on the way out.
{
  const dom = new JSDOM('<main><p>Long</p></main>', { url: 'https://fixture.example/long', runScripts: 'outside-only', pretendToBeVisual: true });
  const { window } = dom;
  const messages = [];
  window.webkit = { messageHandlers: { pagination: { postMessage: value => messages.push(value) } } };
  const root = window.document.documentElement;
  Object.defineProperty(root, 'scrollHeight', { value: 10_000 });
  Object.defineProperty(window, 'innerHeight', { value: 800 });
  window.eval(source);
  const scrollTo = y => { root.scrollTop = y; window.document.dispatchEvent(new window.Event('scroll')); };
  for (const y of [1_000, 5_000, 8_100, 8_300, 9_000, 9_200, 8_100, 7_900, 6_000]) scrollTo(y);
  const lower = messages.filter(value => value && 'lower' in value).map(value => value.lower);
  assert.deepEqual(lower, [true, false], 'in at 90 %, out only well above it');
  assert.ok(messages.includes(null), 'near the end it still asks for the next page');
  window.close();
}
// Random addresses never throw in the page-number rules, and a guess is always a later page.
for (let index = 0; index < cases; index++) {
  const words = ['page', 'p', 'start', 'offset', 'id', 'q', 'sa', 'ved', 'pg', 'after'];
  const query = () => Array.from({ length: next(4) }, () => `${words[next(words.length)]}=${next(3) ? next(60) : 'x' + next(9)}`).join('&');
  const path = () => ['/list', '/page/' + next(30), '/forum-' + next(9) + '-' + next(9) + '.html', '/p' + next(20), '/a/b'][next(5)];
  const start = path() + '?' + query();
  const links = Array.from({ length: next(8) }, () => `<a href="${next(2) ? path() : start.split('?')[0]}?${query()}">${next(40)}</a>`).join('');
  const { window, requested } = await browse(`<main><div class="grid">${cards(1, 4)}</div>${links}</main>`, {}, { start });
  for (const address of requested) {
    const from = new URL('https://fixture.example' + start), to = new URL('https://fixture.example' + address);
    assert.equal(from.origin, to.origin);
    assert.notEqual(to.href, from.href, `${start} → ${address}`);
  }
  assert.ok(requested.length <= 4, 'at most four pages a call');
  window.close();
}
console.log(`pagination fuzz: ${cases} cases passed`);
