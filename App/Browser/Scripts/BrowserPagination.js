// Joins the pages of a list while it scrolls. A site's own "load more" button or endless scrolling
// always goes first. Otherwise the next page is fetched and its new entries are added to the list
// itself, so they look like the others; they are inert HTML with ordinary links. Links to the next
// article, chapters of another kind and entries already on the page are left alone.
//
// The next page is a labelled link ("Next", rel=next, the pager's next number), else the nearest later
// page among the links that differ only in a page number or offset (`?page=3`, `/page/3`, `&start=40`),
// else, on a page whose own address numbers it (`?page=3`), the page after it. The last two are only
// guesses: they may only add entries to the page's own list, and the first one that adds none ends it.
//
// In the overlay mode the browser asks `fmPagingOffer()` whether to show its button once the page is
// in its lower tenth (reported as `{lower}`), and pages join only after `fmPagingAllow()`, for as long
// as this document lives.
// Runs in its own content world at document end, in the main frame.
(() => {
  if (globalThis.fmNextPage) return;
  const chunks = new Set();
  const clicked = new WeakMap();
  const thumbnails = new Set();
  const pagers = '[data-pagination], .pagination, .pager, .nav-links, .wp-pagenavi, nav[aria-label*="pag" i]';
  const regions = ['[data-results], [data-pagination-content]', 'main, [role="main"]', '#content, #results, #posts, .post-list', 'article:only-of-type', 'body'];
  const getRegion = doc => {
    for (const selector of regions) {
      const node = doc.querySelector(selector);
      if (node) return [selector, node];
    }
    return [];
  };
  const isNext = /^(next(?: page| results)?|older (?:entries|posts)|suivant(?:e)?|page suivante|siguiente|página siguiente|próxim[ao]|weiter|nächste seite|следующая|التالية|التالي|التالى|الصفحة التالية|الصفحه التاليه|下一[页頁]|次へ|次のページ|다음|[›»→])$/iu;
  const isMore = /^(?:(?:show|load|see|view) more(?: results| images| posts| items)?|more results|voir plus|afficher plus|cargar más|ver más|mostrar mais|mehr laden|показать ещё|عرض المزيد|加载更多|もっと見る|더 보기)$/iu;
  const skip = 'script, style, link, base, meta, form, iframe, object, embed, svg, math, template, noscript, nav, header, footer, button, dialog, [hidden], ' + pagers;
  const tags = new Set('a article aside bdi cite del ins kbd label mark q s sub sup u var aside b blockquote br caption code dd div dl dt em figcaption figure h1 h2 h3 h4 h5 h6 hr i img li ol p picture pre section small source span strong table tbody td th thead time tr ul'.split(' '));
  const plain = new Set('alt aria-label class colspan datetime dir height lang role rowspan sizes title width'.split(' '));
  let current = location.href, next, busy = false, failures = 0, allowed = false, dismissed = false, restUntil = 0, joined = 0;
  let active, generation = 0, routeKey = globalThis.navigation?.currentEntry?.key;
  const guessed = new Set();
  let appended, imageGrid, scroller;
  let siteHeight = 0, siteScrolls = false, siteAsked = false;
  // Entries were added where nobody could see them, and taken out again.
  let unseen = false;
  const expanders = '[aria-expanded], [aria-haspopup], [aria-controls]';
  const asides = 'article, p, figure, details, aside, nav, header, footer, dialog, form, table';
  const safeURL = (raw, base, sameOrigin = false) => {
    if (!raw || raw.length > 8192) return;
    try {
      const url = new URL(raw, base);
      if (!/^https?:$/.test(url.protocol) || url.username || url.password || (sameOrigin && url.origin !== location.origin)) return;
      if (sameOrigin) url.hash = '';
      return url.href;
    } catch (_) {}
  };
  /** A Google search of any kind (web, images, news…), in any language or country. */
  function googleSearch(raw) {
    const url = new URL(raw);
    return /^(?:www\.)?google\.(?:com|[a-z]{2}|(?:co|com)\.[a-z]{2})$/i.test(url.hostname) && url.pathname === '/search' && !!url.searchParams.get('q');
  }
  const imageSearch = raw => googleSearch(raw) && (new URL(raw).searchParams.get('udm') === '2' || new URL(raw).searchParams.get('tbm') === 'isch');
  /** Google's next page, whatever its labels say: the same search (and kind) at the nearest later offset. */
  function searchNextLink(doc, base) {
    const from = new URL(base);
    const start = Number(from.searchParams.get('start') ?? 0);
    if (!googleSearch(base) || !Number.isSafeInteger(start)) return;
    const kind = url => (url.searchParams.get('udm') ?? '') + '|' + (url.searchParams.get('tbm') ?? '');
    let next, index = Infinity;
    for (const link of doc.querySelectorAll('a[href*="start="]')) {
      const address = safeURL(link.getAttribute('href'), base, true);
      if (!address || chunks.has(address) || !googleSearch(address)) continue;
      const url = new URL(address);
      const offset = Number(url.searchParams.get('start'));
      if (url.searchParams.get('q') !== from.searchParams.get('q') || kind(url) !== kind(from) || !Number.isSafeInteger(offset) || offset <= start || offset >= index) continue;
      next = {link, address};
      index = offset;
    }
    return next;
  }
  // Whether `to` is another page of the same list: only a page number, offset or cursor differs.
  const pageNames = /^(?:p|pg|pn|page|paged|pagenum|pageno|page_?number|pageindex|start|offset|from|skip|first|after|before|cursor|ctoken|continuation|max_id|since_id|until|b|o)$/i;
  // Names whose numbers start at 0 rather than 1, and names that only ever mean a page number.
  const offsetNames = /^(?:start|offset|from|skip|first|b|o)$/i;
  const pageOnly = /^(?:page|paged|pagenum|pageno|page_?number|pagenumber|pageindex|pg)$/i;
  // Search engines and trackers change these between pages of one list.
  const passing = /^(?:ved|ei|sei|sa|sstk|sxsrf|sca_esv|sca_upv|fbs|biw|bih|dpr|oq|gs_lp|gs_lcrp|gs_ssp|sclient|source|sourceid|ie|oe|uact|iflsig|ictx|form|cvid|fbclid|gclid|ref_src|utm_[a-z]+)$/i;
  // The words searched for: two addresses with the same ones are one list, whatever else changes.
  const searchNames = ['q', 'query', 'search_query', 'search', 'text', 'wd', 'keyword', 'keywords', 'k', 'term', 's'];
  const pagePart = /^[\/_.-]*(?:p|pg|page|paged|seite|pagina|página|trang|strona|sida|index|part)?[\/_.=-]*(\d{1,4})?[\/_.-]*$/i;
  /** How many pages `to` lies after `from` when only a page number, offset or cursor differs:
   *  a whole number, Infinity for a cursor (later, by how much unknown), undefined for another list. */
  function pageStep(from, to) {
    const a = new URL(from), b = new URL(to);
    const names = [...new Set([...a.searchParams.keys(), ...b.searchParams.keys()])].filter(name => !passing.test(name));
    if (a.pathname.replace(/\/+$/, '') === b.pathname.replace(/\/+$/, '')) {
      const searched = searchNames.some(name => a.searchParams.get(name)?.trim() && a.searchParams.get(name) === b.searchParams.get(name));
      let step;
      for (const name of names) {
        const before = a.searchParams.get(name), after = b.searchParams.get(name);
        if (before === after) continue;
        if (!pageNames.test(name) && !(/page/i.test(name) && /^\d+$/.test(after ?? ''))) {
          if (searched && !searchNames.includes(name)) continue;
          return;
        }
        // Without its number a list is at its first page.
        if (after === null && /^\d+$/.test(before ?? '')) return;
        if (/^\d+$/.test(after ?? '') && (before === null || /^\d+$/.test(before))) {
          const gap = Number(after) - (before === null ? (offsetNames.test(name) ? 0 : 1) : Number(before));
          if (gap <= 0) return;
          step = Math.min(step ?? Infinity, gap);
        } else step ??= Infinity;
      }
      return step;
    }
    for (const name of names)
      if (a.searchParams.get(name) !== b.searchParams.get(name)) return;
    // What is left of both paths once their common start and end are gone, on whole numbers.
    const strip = path => path.replace(/\/+$/, '').replace(/\.(?:html?|php|aspx?)$/i, '');
    const x = strip(a.pathname), y = strip(b.pathname);
    let start = 0;
    while (start < x.length && start < y.length && x[start] === y[start]) start++;
    // Back to the start of a number cut in two ("1|2" and "1|3"), but not when "-2" was only added.
    if (start < x.length || /\d/.test(y[start] ?? '')) while (start > 0 && /\d/.test(y[start - 1])) start--;
    let end = 0;
    while (end < x.length - start && end < y.length - start && x[x.length - 1 - end] === y[y.length - 1 - end] && !/\d/.test(x[x.length - 1 - end])) end++;
    const before = pagePart.exec(x.slice(start, x.length - end)), after = pagePart.exec(y.slice(start, y.length - end));
    if (!before || !after || after[1] === undefined) return;
    const gap = Number(after[1]) - Number(before[1] ?? 1);
    return Number(after[1]) > Number(before[1] ?? 0) && gap <= 200 ? Math.max(1, gap) : undefined;
  }
  const samePagedList = (from, to) => pageStep(from, to) !== undefined;
  /** A page number in the query, or after a page word at the end of the path (`/page/3`, `/p3`). */
  const numberedAddress = raw => {
    const url = new URL(raw);
    for (const [name, value] of url.searchParams) if (pageNames.test(name) && /^\d{1,7}$/.test(value)) return true;
    return /(?:^|[\/_.-])(?:page|p|pg|seite|pagina|trang|strona|sida|part)[\/_.=-]?\d{1,4}\/?(?:\.(?:html?|php|aspx?))?$/i.test(url.pathname);
  };
  /** The number of the page at an address, when the address says: `?page=4`, `/page/4`, Google's `start`. */
  function pageNumber(raw) {
    const url = new URL(raw);
    for (const [name, value] of url.searchParams) if (pageOnly.test(name) && /^\d{1,6}$/.test(value)) return Number(value);
    const path = /\/(?:page|p|seite|pagina)[\/-]?(\d{1,5})\/?$/i.exec(url.pathname);
    if (path) return Number(path[1]);
    if (googleSearch(raw) && !imageSearch(raw)) {
      const start = Number(url.searchParams.get('start') ?? 0), per = Number(url.searchParams.get('num') ?? 10) || 10;
      if (Number.isSafeInteger(start) && start >= 0) return Math.floor(start / per) + 1;
    }
  }
  /** The page after this one, from its own address: `?page=3` → `?page=4`, `/page/3/` → `/page/4/`. */
  function followingAddress(base) {
    const url = new URL(base);
    for (const [name, value] of url.searchParams) {
      if (!pageOnly.test(name) || !/^\d{1,5}$/.test(value)) continue;
      url.searchParams.set(name, String(Number(value) + 1));
      return url.href;
    }
    const path = url.pathname.replace(/\/(page|p|seite|pagina)\/(\d{1,5})(\/?)$/i, (_, word, number, slash) => `/${word}/${Number(number) + 1}${slash}`);
    if (path === url.pathname) return;
    url.pathname = path;
    return url.href;
  }
  const numbered = link => {
    const pager = link.closest(pagers) ?? link.parentElement?.parentElement;
    return !!pager && [...pager.querySelectorAll('a, span, strong, li, button')].some(item => /^\d{1,5}$/.test(item.textContent.trim()));
  };
  function nextLink(doc, base) {
    const search = searchNextLink(doc, base);
    if (search) return search.address;
    function usable(link, trusted = false) {
      if (link.closest('[hidden], [aria-disabled="true"], .disabled')) return;
      const url = safeURL(link.getAttribute('href'), base, true);
      if (!url || url === safeURL(base, base, true) || chunks.has(url)) return;
      // "Next" under an article leads to another article, not to more of this page.
      if (trusted || link.hasAttribute('data-next-page') || samePagedList(base, url) || numbered(link)) return url;
    }
    for (const link of doc.querySelectorAll('link[rel~=next i], a[rel~=next i]')) {
      const address = usable(link, link.localName === 'link' && !link.hasAttribute('title'));
      if (address) return address;
    }
    for (const link of doc.querySelectorAll('a[aria-label], a[title], a[data-next-page], a.next, a.next-page, a#pnnext, a[id*="next" i], a[class*="next" i], .pagination a, .pager a, .nav-links a, .wp-pagenavi a, [data-pagination] a, nav a')) {
      const label = (link.getAttribute('aria-label') || link.title || link.textContent || '').trim().replace(/\s+/g, ' ');
      // Right-to-left pages point forward with ‹ « ← (and back with › » →).
      const rtl = (doc.documentElement?.dir || doc.body?.dir || '').toLowerCase() === 'rtl';
      const named = !link.matches('.next, .next-page, [data-next-page]');
      if (rtl && named && /^[›»→>]+$/u.test(label)) continue;
      const bare = label.replace(rtl ? /^[‹«←<]+\s*|\s*[‹«←<]+$/gu : /\s+[›»→>]+$/u, '');
      if (named && !isNext.test(label) && !isNext.test(bare) && !(rtl && /^[‹«←]+$/u.test(label))) continue;
      const address = usable(link);
      if (address) return address;
    }
    // When a pager marks the current page, follow its next explicitly numbered link.
    for (const pager of doc.querySelectorAll(pagers)) {
      const selected = pager.querySelector('[aria-current="page"], .current, .active');
      const label = selected?.textContent.trim();
      if (!label || !/^\d{1,7}$/.test(label)) continue;
      for (const link of pager.querySelectorAll('a[href]')) {
        if (link.textContent.trim() !== String(Number(label) + 1)) continue;
        const address = usable(link, true);
        if (address) return address;
      }
    }
    // Pages numbered only in their addresses, as in a pager (at least three of them, so the
    // previous and next article do not count): the nearest later one. Else, on a list whose own
    // address numbers it, the page after it.
    const here = safeURL(base, base, true);
    const siblings = new Set();
    let nearest, distance = Infinity, seen = 0;
    for (const link of doc.querySelectorAll('a[href]')) {
      if (++seen > 4000) break;
      const url = safeURL(link.getAttribute('href'), base, true);
      if (!url || url === here || siblings.has(url) || link.closest('[hidden], [aria-disabled="true"], .disabled') || !numberedAddress(url)) continue;
      const step = pageStep(base, url);
      if (Number.isFinite(step)) {
        siblings.add(url);
        if (step < distance && !chunks.has(url)) { distance = step; nearest = url; }
      } else if (Number.isFinite(pageStep(url, base))) siblings.add(url);
    }
    // A page that shows its own pager has said where the list ends.
    let guess = siblings.size >= 3 ? nearest : undefined;
    if (!siblings.size && !doc.querySelector(pagers)) {
      const following = followingAddress(base);
      if (following && listing(doc)) guess = following;
    }
    if (guess && guess !== here && !chunks.has(guess)) { guessed.add(guess); return guess; }
  }
  function moreButton() {
    const rootScroll = document.scrollingElement || document.documentElement;
    const area = scroller?.deref() || rootScroll;
    const documentScroll = area === rootScroll;
    const viewport = documentScroll ? innerHeight : area.clientHeight;
    const origin = documentScroll ? 0 : area.getBoundingClientRect().top;
    const height = area.scrollHeight;
    const bottom = origin + height - area.scrollTop;
    for (const el of area.querySelectorAll('button, [role=button], input[type=button], input[type=submit], [data-load-more]')) {
      if (height <= (clicked.get(el) ?? -1) || el.disabled || el.closest('[aria-disabled="true"], [hidden]')) continue;
      const google = imageSearch(current) && el.matches('.mye4qd, #islmp input');
      if (!google && el.form && el.type === 'submit') continue;
      // "Show more" inside an article or on a menu unfolds text; it does not load entries.
      if (!google && !el.matches('[data-load-more]') && (el.matches(expanders) || el.closest(asides))) continue;
      if (!google && !el.matches('[data-load-more]') &&
          !isMore.test((el.getAttribute('aria-label') || el.value || el.textContent || '').trim().replace(/\s+/g, ' '))) continue;
      const rect = el.getBoundingClientRect();
      if (rect.width > 0 && rect.height > 0 && rect.top >= origin && rect.top < origin + Math.max(480, viewport * 2.5) &&
          rect.bottom > bottom - Math.max(300, viewport * .75)) return [el, height];
    }
  }
  function appendImages(doc, base) {
    const cursor = searchNextLink(document, current)?.link;
    if (!cursor && !imageGrid?.isConnected) return false;
    function thumbnail(img, address) {
      const src = safeURL(img.getAttribute('data-src') || img.getAttribute('src'), address);
      if (src && /^(?:encrypted-tbn\d*|tbn\d*)\.gstatic\.com$/i.test(new URL(src).hostname)) return src;
    }
    if (!imageGrid?.isConnected) {
      thumbnails.clear();
      for (const img of document.images) {
        const src = thumbnail(img, current);
        if (src) thumbnails.add(src);
      }
    }
    const results = document.createDocumentFragment();
    for (const img of doc.images) {
      const src = thumbnail(img, base);
      const result = img.closest('a[href]');
      const href = safeURL(result?.getAttribute('href'), base);
      if (!src || !href || thumbnails.has(src)) continue;
      const cell = result.closest('td');
      const captionCell = cell?.parentElement?.nextElementSibling?.cells?.[cell.cellIndex];
      const label = img.alt || captionCell?.querySelector('a')?.textContent.trim() || '';
      const card = document.createElement('a');
      card.href = href;
      card.style.cssText = 'display:grid;gap:5px;align-content:start;min-width:0;color:inherit;text-decoration:none';
      const picture = document.createElement('img');
      picture.alt = label || 'Image result';
      picture.dataset.fmSrc = src;
      picture.dataset.fmJoined = '1';
      picture.src = blank;
      picture.decoding = 'async';
      picture.style.cssText = 'width:100%;height:135px;object-fit:contain;border-radius:8px;background:rgba(127,127,127,.11)';
      card.append(picture);
      if (label) {
        const caption = document.createElement('span');
        caption.textContent = label;
        caption.style.cssText = 'overflow:hidden;text-overflow:ellipsis;white-space:nowrap';
        card.append(caption);
      }
      results.append(card);
      thumbnails.add(src);
      if (results.childElementCount >= 120) break;
    }
    if (!results.childElementCount) return false;
    if (!imageGrid?.isConnected) {
      imageGrid = document.createElement('section');
      imageGrid.setAttribute('aria-label', 'More image results');
      imageGrid.style.cssText = 'display:grid;grid-template-columns:repeat(auto-fill,minmax(min(138px,100%),1fr));gap:12px;padding:12px 8px;text-align:start';
      // Google's basic layout keeps the next link in a centered table or footer.
      let before = cursor;
      while (before.parentElement && before.parentElement !== document.body && before.parentElement.children.length <= 4 && !before.parentElement.querySelector('img')) {
        before = before.parentElement;
      }
      before.before(imageGrid);
    }
    const cards = [...results.children];
    imageGrid.append(results);
    for (const card of cards) watchPictures(card);
    const following = searchNextLink(doc, base);
    if (cursor && following) cursor.href = following.address;
    else if (cursor) cursor.remove();
    return true;
  }
  const discardBody = response => { void response?.body?.cancel().catch(() => {}); };
  async function boundedHTML(response, signal) {
    if (signal.aborted || Number(response.headers.get('Content-Length')) > 2_097_152) { discardBody(response); return; }
    const reader = response.body?.getReader();
    if (!reader) return;
    const cancel = () => { void reader.cancel().catch(() => {}); };
    signal.addEventListener('abort', cancel, {once: true});
    const decoder = new TextDecoder();
    let bytes = 0, html = '';
    try {
      while (true) {
        const {value, done} = await reader.read();
        if (signal.aborted) return;
        if (done) return html + decoder.decode();
        bytes += value.byteLength;
        if (bytes > 2_097_152) { cancel(); return; }
        html += decoder.decode(value, {stream: true});
      }
    } finally { signal.removeEventListener('abort', cancel); reader.releaseLock(); }
  }
  const styled = node => node.localName + '.' + [...node.classList].filter(name => !/\d/.test(name)).slice(0, 3).sort().join('.');
  /** The element holding the page's entries: the one with the most content in children of one kind. */
  const listing = (doc, kind) => listings(doc, kind)[0];
  /** The likeliest such elements, the best first. */
  function listings(doc, kind) {
    const found = [];
    let seen = 0;
    for (const node of (doc.body ?? doc).querySelectorAll('div, ul, ol, section, main, tbody, article, [role=list], [role=feed]')) {
      if (++seen > 5000) break;
      if (node.childElementCount < 3 || node.closest('nav, header, footer, aside, dialog, [hidden], ' + pagers)) continue;
      const groups = new Map();
      for (const child of node.children) {
        if (child.matches('script, style, template, link, meta')) continue;
        const key = styled(child);
        if (kind && key !== kind) continue;
        const group = groups.get(key) ?? groups.set(key, []).get(key);
        group.push(child);
      }
      for (const [key, items] of groups) {
        if (items.length < (kind ? 1 : 3)) continue;
        let worth = 0, linked = 0;
        for (const item of items.slice(0, 40)) {
          worth += Math.min(400, item.textContent.trim().length) + Math.min(3, item.getElementsByTagName('img').length) * 150;
          if (item.matches('a[href]') || item.querySelector('a[href]')) linked++;
        }
        // Entries link somewhere; the paragraphs of an article do not.
        if (linked * 2 < Math.min(items.length, 40)) continue;
        worth *= Math.log2(items.length + 1);
        if (worth > 0) found.push({node, items, kind: key, worth});
      }
    }
    return found.sort((a, b) => b.worth - a.worth).slice(0, 4);
  }
  /** An entry's own address: its link with the most text (a thread's title, not its author's avatar). */
  const identity = (item, base) => {
    let link, length = -1, seen = 0;
    for (const candidate of item.matches('a[href]') ? [item] : item.querySelectorAll('a[href]')) {
      if (++seen > 24) break;
      const size = candidate.textContent.trim().length;
      if (size > length) { length = size; link = candidate; }
    }
    const href = link && safeURL(link.getAttribute('href'), base);
    return href || item.textContent.trim().replace(/\s+/g, ' ').slice(0, 300);
  };
  const sources = (value, base) => value.split(/,\s+/).slice(0, 12).map(part => {
    const [address, size] = part.trim().split(/\s+/);
    const url = safeURL(address, base);
    return url ? url + (/^[\d.]+[wx]$/.test(size ?? '') ? ' ' + size : '') : '';
  }).filter(Boolean).join(', ');
  // Copied pictures load as they come near the screen. Not with loading="lazy": in some layouts
  // (Google's results) such a picture never starts, even in sight.
  let nearScreen;
  const reveal = picture => {
    if (picture.dataset.fmSrcset) picture.setAttribute('srcset', picture.dataset.fmSrcset);
    if (picture.dataset.fmSrc) picture.setAttribute('src', picture.dataset.fmSrc);
    delete picture.dataset.fmSrcset; delete picture.dataset.fmSrc;
  };
  function showWhenNear(img) {
    if (typeof IntersectionObserver !== 'function') { reveal(img); return; }
    nearScreen ??= new IntersectionObserver(entries => {
      for (const entry of entries) if (entry.isIntersecting) { nearScreen.unobserve(entry.target); reveal(entry.target); }
    }, {rootMargin: '1200px 0px'});
    nearScreen.observe(img);
  }
  /** Copied pictures wait under `data-fm-src`; once on the page they load when near the screen. */
  function watchPictures(root) {
    for (const img of root.querySelectorAll?.('img[data-fm-src], img[data-fm-srcset]') ?? []) showWhenNear(img);
  }
  const blank = 'data:image/gif;base64,R0lGODlhAQABAAAAACH5BAEKAAEALAAAAAABAAEAAAICTAEAOw==';
  /** A picture embedded in its address (jpeg, png, gif, webp only; never svg), within a size. */
  const pictureData = value => /^data:image\/(?:jpeg|png|gif|webp);base64,[a-z0-9+\/=\s]+$/i.test(value ?? '') && value.length <= 600_000 ? value : undefined;
  /** Google fills in its result pictures with inline scripts (embedded pictures, and a list of
   *  addresses for the rest). Those scripts never run in a copy, so their pictures are put in place here. */
  function fillGooglePictures(doc, base) {
    const filled = {embedded: 0, listed: 0};
    if (!googleSearch(base)) return filled;
    const wanted = new Set([...doc.querySelectorAll('img[id^="dimg_"]')].map(img => img.id));
    if (!wanted.size) return filled;
    const set = (id, value, kind) => {
      if (!wanted.has(id) || !value) return;
      const img = doc.getElementById(id);
      img.setAttribute('src', value); img.removeAttribute('data-deferred');
      wanted.delete(id); filled[kind]++;
    };
    const unescape = text => text
      .replace(/\\x([0-9a-f]{2})/gi, (_, hex) => String.fromCharCode(parseInt(hex, 16)))
      .replace(/\\u([0-9a-f]{4})/gi, (_, hex) => String.fromCharCode(parseInt(hex, 16)))
      .replace(/\\\//g, '/');
    const idsIn = text => [...text.matchAll(/['"](dimg_[\w-]{1,120})['"]/g)].map(match => match[1]);
    let seen = 0;
    for (const script of doc.scripts) {
      if (++seen > 400 || !wanted.size) break;
      const text = script.textContent;
      if (text.length > 4_000_000 || !text.includes('dimg_')) continue;
      // Embedded pictures: a data: string, with the list of image ids it is for just after it (or, in
      // some versions, just before it), however the script names or quotes them.
      for (const match of text.matchAll(/(['"])(data:image\/(?:jpeg|png|gif|webp);base64,[A-Za-z0-9+\/=\\]{20,800000})\1/g)) {
        const picture = pictureData(unescape(match[2]));
        if (!picture) continue;
        const end = match.index + match[0].length;
        const after = /\[([^\[\]]{1,4000})\]/.exec(text.slice(end, end + 600));
        let ids = after ? idsIn(after[1]) : [];
        if (!ids.length) {
          const before = [...text.slice(Math.max(0, match.index - 600), match.index).matchAll(/\[([^\[\]]{1,4000})\]/g)].pop();
          ids = before ? idsIn(before[1]) : [];
        }
        for (const id of ids) set(id, picture, 'embedded');
      }
      // Pictures by address: an image id and its address, as in `google.ldi={"dimg_…":"https://…"}`.
      for (const match of text.matchAll(/['"]?(dimg_[\w-]{1,120})['"]?\s*:\s*(['"])(https?:[^'"]{1,2000})\2/g)) {
        set(match[1], safeURL(unescape(match[3]), base), 'listed');
      }
    }
    filled.missing = wanted.size;
    return filled;
  }
  // What happened to the last pages fetched, for the paging report (kept small, never sent anywhere).
  const diagnostics = [];
  const clip = (text, size = 300) => String(text ?? '').slice(0, size);
  function note(entry) {
    diagnostics.push({at: new Date().toISOString(), ...entry});
    if (diagnostics.length > 6) diagnostics.shift();
  }
  /** Regular joins need only counts, not full-document image and script scans. The extra
   *  details explain Google's deferred pictures only on pages that actually use them. */
  function describe(doc, base) {
    if (!googleSearch(base) || !doc.querySelector('img[id^="dimg_"]')) return {images: doc.images.length, scripts: doc.scripts.length};
    const scripts = [];
    for (const script of doc.scripts) { scripts.push(script); if (scripts.length === 400) break; }
    const dimgs = [...doc.querySelectorAll('img[id^="dimg_"]')];
    const sources = [...doc.images].slice(0, 400).map(img => img.getAttribute('src') || '');
    const around = (needle, size = 500) => {
      if (!needle) return '';
      for (const script of scripts) {
        const text = script.textContent, at = text.indexOf(needle);
        if (at >= 0) return clip(text.slice(Math.max(0, at - size / 2), at + size / 2).replace(/(data:image\/[a-z]+;base64,)[A-Za-z0-9+\/=\\]{40,}/g, '$1…'), size + 40);
      }
      return '';
    };
    return {
      images: doc.images.length,
      dataImages: sources.filter(src => src.startsWith('data:')).length,
      googleImages: dimgs.length,
      lazyImages: [...doc.images].filter(img => img.hasAttribute('data-src') || img.hasAttribute('data-srcset') || img.loading === 'lazy').length,
      scripts: scripts.length,
      setSrcScripts: scripts.filter(script => script.textContent.includes('_setImagesSrc')).length,
      listScripts: scripts.filter(script => script.textContent.includes('google.ldi')).length,
      imageSample: dimgs.slice(0, 2).map(img => clip(img.outerHTML)),
      otherImageSample: [...doc.images].filter(img => !img.id.startsWith('dimg_')).slice(0, 2).map(img => clip(img.outerHTML, 200)),
      aroundFirstImage: around(dimgs[0]?.id),
      aroundEmbeddedPicture: around('data:image/jpeg'),
    };
  }
  // Loads and scripts that failed on this page, for the page report.
  const failedLoads = [], pageErrors = [];
  const keep = (list, entry, size) => { list.push({at: new Date().toISOString(), ...entry}); if (list.length > size) list.shift(); };
  addEventListener('error', event => {
    const target = event.target;
    if (target && target !== window && target.localName) {
      keep(failedLoads, {tag: target.localName, address: clip(target.currentSrc || target.src || target.href, 200)}, 40);
    } else if (event.message) {
      keep(pageErrors, {message: clip(event.message, 200), source: clip(event.filename, 160), line: event.lineno}, 25);
    }
  }, true);
  addEventListener('unhandledrejection', event => keep(pageErrors, {message: clip(event.reason?.message ?? event.reason, 200), kind: 'promise'}, 25));
  /** Everything the page itself can tell about how it is doing, for the page report (Site Controls). */
  globalThis.fmPageReport = () => {
    sync();
    const root = document.scrollingElement || document.documentElement;
    const copied = [...document.querySelectorAll('img[data-fm-joined]')];
    const look = img => {
      const box = img.getBoundingClientRect(), style = getComputedStyle(img);
      return {src: clip(img.getAttribute('src'), 80), waiting: clip(img.dataset.fmSrc, 80), complete: img.complete, width: img.naturalWidth,
              box: [Math.round(box.width), Math.round(box.height), Math.round(box.top)], display: style.display, visibility: style.visibility, opacity: style.opacity};
    };
    const images = [...document.images];
    const navigation = performance.getEntriesByType?.('navigation')?.[0];
    const resources = performance.getEntriesByType?.('resource') ?? [];
    const kinds = {};
    for (const entry of resources) kinds[entry.initiatorType || 'other'] = (kinds[entry.initiatorType || 'other'] ?? 0) + 1;
    const time = value => Number.isFinite(value) ? Math.round(value) : null;
    return JSON.stringify({
      page: {
        address: location.href, title: clip(document.title, 200), language: document.documentElement.lang || null, direction: document.dir || null,
        state: document.readyState, hidden: document.hidden, agent: navigator.userAgent, colorScheme: globalThis.matchMedia?.('(prefers-color-scheme: dark)').matches ? 'dark' : 'light',
        darkened: document.documentElement.hasAttribute('data-fm-dark-page'), viewport: [innerWidth, innerHeight, devicePixelRatio],
        scroll: {top: Math.round(root.scrollTop), height: root.scrollHeight}, elements: document.getElementsByTagName('*').length,
        frames: document.querySelectorAll('iframe').length, scripts: document.scripts.length, forms: document.forms.length,
        videos: document.querySelectorAll('video').length, translated: !!globalThis.fmTranslate,
      },
      images: {total: images.length, loaded: images.filter(img => img.complete && img.naturalWidth > 1).length,
               broken: images.filter(img => img.complete && img.naturalWidth === 0 && img.getAttribute('src')).length,
               loading: images.filter(img => !img.complete).length},
      timing: navigation ? {firstByte: time(navigation.responseStart), contentLoaded: time(navigation.domContentLoadedEventEnd), loaded: time(navigation.loadEventEnd),
                            kind: navigation.type, transferred: navigation.transferSize ?? null} : null,
      resources: {count: resources.length, kinds, slowest: [...resources].sort((a, b) => b.duration - a.duration).slice(0, 5)
                    .map(entry => ({address: clip(entry.name, 160), ms: time(entry.duration), kind: entry.initiatorType}))},
      failedLoads, pageErrors,
      paging: {
        observer: typeof IntersectionObserver, allowed, dismissed, joined, failures, next: next ?? null, resting: Math.max(0, Math.round(restUntil - performance.now())),
        offer: globalThis.fmPagingOffer ? (allowed || dismissed ? null : !!(moreButton() || (next === undefined ? nextLink(document, current) : next))) : null,
        pictures: {copied: copied.length, waiting: copied.filter(img => img.dataset.fmSrc).length,
                   loaded: copied.filter(img => img.complete && img.naturalWidth > 1).length,
                   blank: copied.filter(img => img.complete && img.naturalWidth <= 1).length, loading: copied.filter(img => !img.complete).length,
                   sample: copied.slice(0, 4).map(look)},
        fetches: diagnostics,
      },
    });
  };
  function copyInto(root, into, base) {
    let count = 0;
    function copy(node, into, depth) {
      if (++count > 6000 || depth > 48) return;
      if (node.nodeType === Node.TEXT_NODE) { into.append(document.createTextNode(node.textContent)); return; }
      if (node.nodeType !== Node.ELEMENT_NODE || node.matches(skip)) return;
      const tag = node.localName;
      const item = tags.has(tag) ? document.createElement(tag) : into;
      if (item !== into) {
        for (const {name, value} of node.attributes) {
          if (plain.has(name) || name.startsWith('data-') && value.length < 2048) item.setAttribute(name, value);
          else if (name === 'style' && value.length < 2048 && !/position\s*:\s*(?:fixed|sticky)|expression|javascript:/i.test(value)) item.setAttribute(name, value);
          else if (name === 'srcset' && (tag === 'img' || tag === 'source')) {
            const list = sources(value, base);
            if (list) item.setAttribute('srcset', list);
          } else if (name === 'href' && tag === 'a' || name === 'src' && (tag === 'img' || tag === 'source')) {
            const url = safeURL(value, base) ?? (tag === 'img' ? pictureData(value) : undefined);
            if (url) item.setAttribute(name, url);
          }
        }
        if (tag === 'img') {
          // The site's lazy loader never sees these: show the picture it would have put here.
          const lazySet = node.getAttribute('data-srcset') || node.getAttribute('data-lazy-srcset');
          const lazy = ['data-src', 'data-original', 'data-lazy-src', 'data-lazy', 'data-url', 'data-thumb'].map(name => safeURL(node.getAttribute(name), base)).find(Boolean);
          if (lazy) { item.src = lazy; item.removeAttribute('srcset'); }
          if (lazySet) { const list = sources(lazySet, base); if (list) item.setAttribute('srcset', list); }
          item.className = [...item.classList].filter(name => !/lazy|placeholder|skeleton|loading|blur/i.test(name)).join(' ');
          item.style.opacity = '1';
          item.decoding = 'async';
          // Embedded pictures are here already; others wait until near the screen.
          const remote = item.getAttribute('src');
          if (remote && !remote.startsWith('data:')) { item.dataset.fmSrc = remote; item.setAttribute('src', blank); }
          item.dataset.fmJoined = '1';
          const set = item.getAttribute('srcset');
          if (set) { item.dataset.fmSrcset = set; item.removeAttribute('srcset'); }
        }
        into.append(item);
      }
      for (const child of node.childNodes) {
        if (count >= 6000) break;
        copy(child, item, depth + 1);
      }
    }
    copy(root, into, 0);
  }
  const boxed = item => item.getBoundingClientRect().height > 0;
  /** Something around an entry cuts it off: a closed box, or a row of cards that scrolls sideways. */
  function cutOff(item, box) {
    for (let node = item.parentElement; node && node !== document.body && node !== document.documentElement; node = node.parentElement) {
      const style = getComputedStyle(node), frame = node.getBoundingClientRect();
      if (style.display === 'contents') continue;
      if (/hidden|clip/.test(style.overflowY) && box.top >= frame.bottom - 4) return true;
      if (!/visible|^$/.test(style.overflowX) && (box.left >= frame.right - 4 || box.right <= frame.left + 4)) return true;
    }
    return false;
  }
  /** Whether new entries can be seen: as wide as the old ones, below them, with a height, in no closed or narrow box. */
  function inSight(added, old, column) {
    // Nothing is laid out at all: there is nothing to judge by.
    if (!(document.documentElement.getBoundingClientRect().height > 0)) return true;
    const last = old.filter(item => item.isConnected && boxed(item)).at(-1)?.getBoundingClientRect();
    if (!last || column.getBoundingClientRect().width < innerWidth * .3) return false;
    const seen = added.filter(item => {
      const box = item.getBoundingClientRect(), style = getComputedStyle(item);
      return box.height >= 8 && box.width >= last.width * .5 && box.top >= last.top - 4 && style.visibility !== 'hidden' && style.opacity !== '0' && !cutOff(item, box);
    });
    return seen.length > 0 && seen.length * 2 >= added.length;
  }
  /** Puts entries after the last old one. Those that cannot be seen there are taken out again. */
  function place(fragment, old, column) {
    const added = [...fragment.children];
    old[old.length - 1].after(fragment);
    if (!inSight(added, old, column)) { for (const item of added) item.remove(); unseen = true; return; }
    for (const entry of added) watchPictures(entry);
    return 'added';
  }
  /** Google's ordinary results stand in a block of their own, on this page and on the next. */
  const plainResults = raw => {
    if (!googleSearch(raw)) return false;
    const url = new URL(raw), kind = url.searchParams.get('udm');
    return !url.searchParams.get('tbm') && (kind === null || kind === '' || kind === '14');
  };
  const resultLink = item => item.querySelector('a[href] h3, h3 a[href]')?.closest('a');
  function appendResults(doc, base) {
    const here = document.querySelector('#rso'), there = doc.querySelector('#rso');
    if (!here?.childElementCount) return;
    // Without results it is an empty page: the list has ended.
    if (!there || !resultLink(there)) return 'ended';
    const have = new Set([...here.querySelectorAll('a[href] h3, h3 a[href]')].map(title => safeURL(title.closest('a').getAttribute('href'), current)));
    const fragment = document.createDocumentFragment();
    for (const item of there.children) {
      // Boxes that only work with Google's own scripts (questions, more searches) have no title that leads anywhere.
      const address = safeURL(resultLink(item)?.getAttribute('href'), base);
      if (!address || have.has(address)) continue;
      have.add(address);
      copyInto(item, fragment, base);
    }
    if (!fragment.childElementCount) return 'known';
    const result = place(fragment, [...here.children], here);
    if (result) turnPager(doc, base);
    return result;
  }
  const pagerRow = doc => {
    const link = doc.querySelector('#botstuff [role="navigation"] a[href*="start="], [role="navigation"] a[href*="start="]');
    return link?.closest('tr') ?? undefined;
  };
  /** The numbers under the results show the page that was reached; they stand below everything that was added. */
  function turnPager(doc, base) {
    const row = pagerRow(document), other = pagerRow(doc);
    const following = searchNextLink(doc, base)?.address;
    const forward = document.querySelector('#pnnext');
    if (forward) { if (following) forward.setAttribute('href', following); else forward.closest('td')?.remove(); }
    if (!row || !other) return;
    const number = cell => { const text = cell.textContent.trim(); return /^\p{Nd}{1,4}$/u.test(text) ? text : undefined; };
    const cells = [...row.children].filter(number), linked = cells.find(cell => cell.querySelector('a[href]')), plainCell = cells.find(cell => !cell.querySelector('a[href]'));
    if (!linked || !plainCell) return;
    const write = (cell, text) => {
      for (const node of (cell.querySelector('a') ?? cell).childNodes) if (node.nodeType === Node.TEXT_NODE && node.textContent.trim()) { node.textContent = text; return; }
    };
    const made = [];
    for (const cell of [...other.children].filter(number).slice(0, 12)) {
      const address = safeURL(cell.querySelector('a[href]')?.getAttribute('href'), base, true);
      const copy = (address ? linked : plainCell).cloneNode(true);
      write(copy, number(cell));
      if (address) { const link = copy.querySelector('a'); link.setAttribute('href', address); link.removeAttribute('aria-label'); }
      made.push(copy);
    }
    if (!made.length) return;
    cells[0].before(...made);
    for (const cell of cells) cell.remove();
  }
  /** Adds the next page's new entries to the list. 'known' when every entry is already here. */
  function appendEntries(doc, base) {
    if (plainResults(current) && plainResults(base)) {
      const result = appendResults(doc, base);
      if (result) return result;
    }
    const lists = listings(document);
    // A much poorer list is something beside the entries.
    for (const here of lists.filter(list => list.worth >= lists[0].worth * .3)) {
      const result = addTo(here, doc, base);
      if (result) return result;
    }
  }
  function addTo(here, doc, base) {
    const there = listing(doc, here.kind);
    if (!there) return;
    // Entries a script places by hand would land on top of each other.
    if (['absolute', 'fixed'].includes(getComputedStyle(here.items[0]).position)) return;
    const have = new Set([...here.node.children].map(item => identity(item, current)));
    const fragment = document.createDocumentFragment();
    for (const item of there.items) {
      const key = identity(item, base);
      if (!key || have.has(key)) continue;
      have.add(key);
      copyInto(item, fragment, base);
    }
    if (!fragment.childElementCount) return 'known';
    return place(fragment, here.items, here.node);
  }
  function appendContent(doc, base) {
    const entries = appendEntries(doc, base);
    if (entries) return entries;
    const area = scroller?.deref();
    const nestedSource = area?.id && doc.getElementById(area.id);
    const [selector, region] = getRegion(document);
    const destination = nestedSource?.tagName === area?.tagName && nestedSource ? area : region;
    const source = destination === area ? nestedSource : selector && doc.querySelector(selector);
    if (!source || source.tagName !== destination.tagName) return;
    const section = document.createElement('section');
    section.setAttribute('aria-label', 'Next page');
    for (const child of source.childNodes) copyInto(child, section, base);
    if (!section.textContent.trim() && !section.querySelector('img[src]')) return;
    // The same text again: the address changed, the page did not.
    if (section.textContent.trim().length > 40 && destination.textContent.includes(section.textContent.trim())) return 'known';
    const before = [...destination.children].filter(child => !child.matches('footer, ' + pagers));
    if (appended?.parentNode === destination) appended.after(section);
    else {
      const tail = [...destination.children].findLast(child => child.matches('footer, ' + pagers));
      if (tail) tail.before(section);
      else destination.append(section);
    }
    if (before.length && !inSight([section], before, destination)) { section.remove(); unseen = true; return; }
    appended = section;
    watchPictures(section);
    return 'added';
  }
  const pageHeight = () => (scroller?.deref() ?? document.scrollingElement ?? document.documentElement).scrollHeight;
  /** Whether the site is adding entries itself near its end; then this stays out of its way. */
  async function siteLoads(owns) {
    // Settled once for a page: this one adds its pages here, so no later wait is needed.
    if (siteAsked && !siteScrolls) return false;
    siteAsked = true;
    const before = pageHeight();
    if (siteScrolls && before > siteHeight + 80) { siteHeight = before; return true; }
    await new Promise(done => setTimeout(done, globalThis.fmPagingPatience ?? 650));
    if (!owns()) return false;
    const after = pageHeight();
    siteScrolls = after > before + 80;
    siteHeight = after;
    return siteScrolls;
  }
  /** A site that changed its address without loading: start over. */
  function sync() {
    const key = globalThis.navigation?.currentEntry?.key;
    if (current === location.href && key === routeKey) return;
    generation++; routeKey = key; active?.abort(); active = undefined; busy = false;
    allowed = false; dismissed = false; restUntil = 0; scroller = undefined;
    current = location.href; next = undefined; failures = 0; joined = 0; chunks.clear(); thumbnails.clear(); guessed.clear();
    appended = undefined; imageGrid?.remove(); imageGrid = undefined; siteScrolls = false; siteAsked = false; siteHeight = 0; unseen = false;
  }
  /** Whether the overlay button has something to load here. */
  globalThis.fmPagingOffer = () => {
    sync();
    if (allowed || dismissed || busy || failures >= 2 || document.hidden) return false;
    if (moreButton()) return true;
    const address = next === undefined ? nextLink(document, current) : next;
    return !!address && (imageSearch(address) || !!getRegion(document)[1]);
  };
  globalThis.fmPagingAllow = async () => {
    sync();
    if (busy) return false;
    allowed = true; dismissed = false;
    const owner = generation, delivered = await globalThis.fmNextPage(true);
    if (owner === generation && !delivered && !joined) allowed = false;
    return delivered;
  };
  globalThis.fmPagingHide = () => { dismissed = true; };
  /** With `consent`, only once the overlay button was pressed on this page. */
  globalThis.fmNextPage = async (consent = false) => {
    sync();
    if (busy || document.hidden || (consent && !allowed)) return false;
    if (failures >= 2 || performance.now() < restUntil) return false;
    const more = moreButton();
    if (more) { const [button, height] = more; clicked.set(button, height); button.click(); return true; }
    let address = next === undefined ? nextLink(document, current) : next;
    if (!address) return false;
    const images = imageSearch(address) && (imageSearch(current) || !!searchNextLink(document, current));
    if (!images && !getRegion(document)[1]) return false;
    busy = true;
    const controller = new AbortController(), owner = generation, origin = current, key = routeKey;
    active = controller;
    const owns = () => active === controller && owner === generation && origin === location.href &&
      key === globalThis.navigation?.currentEntry?.key && !controller.signal.aborted;
    let timeout, release;
    // Fetch or a stream may resolve after the navigation/timeout, even after abort. Settle
    // immediately, and dispose of any late response without changing the replacement page.
    const stopped = new Promise(done => { release = () => done(undefined); });
    controller.signal.addEventListener('abort', release, {once: true});
    try {
      if (!images && await siteLoads(owns)) return false;
      if (!owns()) return false;
      // A site that filled in some pages itself: pass over what is already here.
      for (let hop = 0; hop < 4 && address; hop++) {
        clearTimeout(timeout);
        timeout = setTimeout(() => {
          if (owns()) { note({address: clip(address, 200), error: 'Loading the next page timed out.'}); failures++; }
          controller.abort();
        }, 8000);
        const pending = fetch(address, {credentials: 'same-origin', mode: 'same-origin', signal: controller.signal}).then(response => {
          if (!owns()) { discardBody(response); return; }
          return response;
        });
        const response = await Promise.race([pending, stopped]);
        if (!response || !owns()) { discardBody(response); return false; }
        // Too many requests: wait as long as the site asks (3–60 s), then go on where it stopped.
        if (response.status === 429 || response.status === 503) {
          const asked = Number(response.headers.get('Retry-After'));
          restUntil = performance.now() + 1000 * Math.min(60, Math.max(3, Number.isFinite(asked) && asked > 0 ? asked : 5));
          next = address; discardBody(response);
          return false;
        }
        const base = safeURL(response.url, current, true);
        if (!response.ok || !base || base === safeURL(current, current, true) || chunks.has(base) || !/^(text\/html|application\/xhtml\+xml)\b/i.test(response.headers.get('Content-Type') || '')) {
          failures++; discardBody(response); return false;
        }
        const html = await Promise.race([boundedHTML(response, controller.signal), stopped]);
        if (!owns()) return false;
        if (!html) { failures++; return false; }
        const doc = new DOMParser().parseFromString(html, 'text/html');
        const before = describe(doc, base);
        const filled = fillGooglePictures(doc, base);
        // A guessed address may only add entries to the page's own list.
        const guess = guessed.has(address);
        const result = images && appendImages(doc, base) ? 'added' : guess ? appendEntries(doc, base) : appendContent(doc, base);
        note({address: clip(base, 200), bytes: html.length, way: images ? 'images' : guess ? 'guess' : 'list', result: result ?? 'nothing', ...before, filled});
        if (result === 'ended') {
          // No more pages: the page keeps its own end, without a link that leads nowhere.
          next = null; failures = 0;
          document.querySelector('#pnnext')?.closest('td')?.remove();
          globalThis.webkit?.messageHandlers.pagination?.postMessage({ended: true});
          return false;
        }
        if (guess && result !== 'added') { failures = 2; return false; }
        if (!result) {
          failures++;
          // The page's own links are still there and lead on.
          if (unseen || failures >= 2) { failures = 2; globalThis.webkit?.messageHandlers.pagination?.postMessage({failed: true}); }
          return false;
        }
        chunks.add(safeURL(current, current, true)); chunks.add(address); chunks.add(base);
        next = nextLink(doc, base) ?? null;
        if (result === 'added') {
          failures = 0; siteHeight = pageHeight(); joined++;
          // The browser keeps a button with this page's number: it opens the page on its own.
          const number = pageNumber(base) ?? (pageNumber(current) ?? 1) + joined;
          if (!dismissed) globalThis.webkit?.messageHandlers.pagination?.postMessage({joined: number, address: base});
          return true;
        }
        address = next;
      }
      failures++;
      return false;
    } catch (error) {
      if (owns()) { note({address: clip(address, 200), error: clip(error?.message ?? error, 200)}); failures++; }
      return false;
    } finally {
      clearTimeout(timeout); controller.signal.removeEventListener('abort', release);
      if (active === controller) { active = undefined; busy = false; }
    }
  };
  globalThis.navigation?.addEventListener?.('currententrychange', sync);
  addEventListener('popstate', sync);
  addEventListener('pagehide', () => { generation++; active?.abort(); active = undefined; busy = false; });
  const positions = new WeakMap();
  let lastSignal = -Infinity, lower = false;
  const post = value => globalThis.webkit?.messageHandlers.pagination?.postMessage(value);
  // A page back from the back-forward cache starts again for the browser.
  addEventListener('pageshow', event => { if (event.persisted) lower = false; });
  addEventListener('scroll', event => {
    const page = document.scrollingElement || document.documentElement;
    const area = event.target === document ? page : event.target;
    if (!area || !(area instanceof Element)) return;
    const root = area === page;
    const viewport = root ? innerHeight : area.clientHeight;
    if (viewport < 200 || (!root && area.clientWidth < innerWidth * .35)) return;
    const offset = area.scrollTop, previous = positions.get(area) ?? 0;
    positions.set(area, offset);
    if (offset > previous) scroller = root ? undefined : new WeakRef(area);
    const remaining = area.scrollHeight - offset - viewport;
    // The lower tenth of the list being scrolled (the page, or the panel last moved down), with
    // some give on the way back up.
    if (root ? !scroller?.deref() : area === scroller?.deref()) {
      const edge = Math.max(area.scrollHeight * .1, viewport * .25);
      const low = area.scrollHeight > viewport * 1.2 && remaining <= (lower ? edge * 1.5 + 40 : edge);
      if (low !== lower) { lower = low; post({lower: low}); }
    }
    if (offset <= previous) return;
    if (remaining > Math.max(480, viewport * 1.5) || busy || document.hidden) return;
    const now = performance.now();
    if (now - lastSignal < 320) return;
    lastSignal = now;
    post(null);
  }, {capture:true, passive:true});
})();
