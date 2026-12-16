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
console.log(`pagination fuzz: ${cases} cases passed`);
