import { readFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import assert from 'node:assert/strict';

const require = createRequire(new URL('../../.tools/node-shield/package.json', import.meta.url));
const { JSDOM } = require('jsdom');
const swift = readFileSync(new URL('../../App/Browser/BrowserMediaScript.swift', import.meta.url), 'utf8');
const source = swift.split('enum BrowserPagination')[1].split('#"""')[1].split('"""#')[0];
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
async function browse(first, pages, { start = '/list', calls = 1, setup } = {}) {
  const dom = new JSDOM(first, { url: 'https://fixture.example' + start, runScripts: 'outside-only', pretendToBeVisual: true });
  const { window } = dom;
  const requested = [], results = [];
  window.TextDecoder = TextDecoder;
  window.fmPagingPatience = 0;
  window.fetch = async address => {
    const path = address.replace('https://fixture.example', '');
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
console.log(`pagination fuzz: ${cases} cases passed`);
