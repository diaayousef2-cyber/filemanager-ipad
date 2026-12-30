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
  const nextWords = /^(next(?: ?page| results| posts| entries)?|older(?: entries| posts| stories| articles| topics)?|suivant(?:e)?|page suivante|siguiente|página siguiente|próxim[ao]|weiter|nächste(?: seite)?|следующая|вперед|التاليه|التالي|الصفحه (?:التاليه|القادمه)|(?:رسائل|مشاركات|تدوينات|مواضيع|مقالات|اخبار) اقدم|(?:الرسائل|المشاركات|التدوينات|المواضيع|المقالات|الاخبار|الصفحات)? ?(?:ال)?اقدم|下一[页頁]|次へ|次のページ|다음|[›»→])$/iu;
  /** Arabic is written with and without its marks: أ إ آ as ا, ة as ه, ى as ي. */
  const evenly = text => text.replace(/[\u064B-\u0652\u0640]/g, '').replace(/[أإآ]/g, 'ا').replace(/ة/g, 'ه').replace(/ى/g, 'ي').replace(/ё/g, 'е');
  const isNext = {test: text => nextWords.test(evenly(text))};
  const moreWords = /^(?:(?:show|load|see|view) more(?: (?:results|images|photos|videos|posts|items|topics|threads|discussions|articles|stories|comments|news|products|entries))?|more (?:results|posts|topics|articles|stories|comments|news)|voir plus|afficher plus|charger (?:plus|davantage|la suite)(?: d.{2,20})?|cargar mas|cargar más|ver más|mostrar mais|carregar mais|carica altr[oi]|mehr (?:laden|anzeigen)|meer laden|daha fazla (?:göster|yükle)|показать еще|загрузить еще|(?:عرض|تحميل|حمل|اظهر|اظهار|شاهد|مشاهده|اقرا|جلب) (?:المزيد|مزيد|اكثر)(?: من \S{2,14})?|(?:المزيد|مزيد) من \S{2,14}|加载更多|载入更多|もっと見る|더 보기)$/iu;
  const isMore = {test: text => moreWords.test(evenly(text))};
  const skip = 'script, style, link, base, meta, form, iframe, object, embed, svg, math, template, noscript, nav, header, footer, button, dialog, [hidden], ' + pagers;
  const tags = new Set('a abbr address center dfn font tfoot colgroup col big strike tt article aside bdi cite del ins kbd label mark q s sub sup u var aside b blockquote br caption code dd div dl dt em figcaption figure h1 h2 h3 h4 h5 h6 hr i img li ol p picture pre section small source span strong table tbody td th thead time tr ul'.split(' '));
  const plain = new Set('alt aria-label class colspan datetime dir height lang role rowspan sizes title width align valign bgcolor border cellpadding cellspacing nowrap color face size'.split(' '));
  let current = location.href, next, busy = false, failures = 0, allowed = false, dismissed = false, restUntil = 0, joined = 0;
  let active, generation = 0, routeKey = globalThis.navigation?.currentEntry?.key;
  const guessed = new Set();
  let appended, imageGrid, scroller;
  let asked;
  let siteHeight = 0, siteScrolls = false, siteAsked = false;
  // Entries were added where nobody could see them, and taken out again.
  let unseen = false;
  // The page being joined, for the style rules its entries need; the sheet that holds those here.
  let wardrobe, borrowed;
  // The last try went wrong (rather than there being nothing more); entries, not whole pages, have joined so far.
  let trouble = false, byEntries = false;
  // The browser was told how the last try ended.
  let answered = false, pressed = false;
  // The last page that joined, as the browser was told: told again when the page comes back from the cache.
  let receipt;
  // This website calls its first page 0.
  let zeroBased = false, startsAt = 1;
  // The page the button was pressed for; one that cannot be joined is opened on its own instead.
  let tried;
  const expanders = '[aria-expanded], [aria-haspopup], [aria-controls]';
  const asides = 'article, p, figure, details, aside, nav, header, footer, dialog, form, table';
  // Long lists ask for the same addresses, texts and looks again and again: each is worked out once and forgotten when
  // the work is done (`settled`), because a page may change in between.
  let addresses = new Map(), parsed = new Map(), notes = new WeakMap();
  const settled = () => { addresses = new Map(); parsed = new Map(); notes = new WeakMap(); };
  const once = (name, make) => node => {
    let known = notes.get(node);
    if (!known) notes.set(node, known = {});
    return name in known ? known[name] : known[name] = make(node);
  };
  /** A link that is switched off, itself or the item of the pager it stands in. */
  const off = link => !!link.closest('[hidden], [inert], [disabled], [aria-disabled="true"], .disabled') ||
    /(?:^|[\s_-])(?:disabled|inactive)(?:$|\s)/i.test(link.className) ||
    !!link.parentElement?.matches('li, span, div, td') && /(?:^|[\s_-])disabled(?:$|\s)/i.test(link.parentElement.className);
  const safeURL = (raw, base, sameOrigin = false) => {
    if (!raw || raw.length > 8192) return;
    const key = (sameOrigin ? 1 : 0) + base + '\n' + raw;
    if (addresses.has(key)) return addresses.get(key);
    if (addresses.size > 30_000) addresses.clear();
    let address;
    try {
      const url = new URL(raw, base);
      if (/^https?:$/.test(url.protocol) && !url.username && !url.password && !(sameOrigin && url.origin !== location.origin)) {
        if (sameOrigin) url.hash = '';
        address = url.href;
      }
    } catch (_) {}
    addresses.set(key, address);
    return address;
  };
  /** An address in its parts, only to be read. */
  const parts = raw => {
    let url = parsed.get(raw);
    if (!url) { if (parsed.size > 30_000) parsed.clear(); parsed.set(raw, url = new URL(raw)); }
    return url;
  };
  /** The links of a page. Of very many the first and the last: that is where the page numbers stand. */
  const linksOf = doc => {
    const all = doc.querySelectorAll('a[href]'), count = all.length;
    if (count <= 4000) return all;
    const some = new Array(4000), tail = count - 2000;
    for (let at = 0; at < 2000; at++) { some[at] = all[at]; some[2000 + at] = all[tail + at]; }
    return some;
  };
  /** What the links of a page are read from: its <base>, if it has one, else its address. */
  const rooted = (doc, base) => safeURL(doc.querySelector('base[href]')?.getAttribute('href'), base) ?? base;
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
  const pageNames = /^(?:p|pg|pn|page|paged|pagenum|pageno|page_?number|pageindex|start|offset|from|skip|first|after|before|cursor|ctoken|updated-max|pagenumber|continuation|max_id|since_id|until|b|o)$/i;
  // Where the next page starts, by an entry of its own: no number to count.
  const cursorNames = /^(?:after|before|cursor|ctoken|continuation|max_id|since_id|until|updated-max|next|marker|token|page_?token|pagefrom|subcatfrom|filefrom|from)$/i;
  // Other names for it, believed only from a link that is a page number or says "Next".
  const partNames = /^(?:part|pp?age|seite|pagina|sheet|st|pos|index|idx|curpage|cp|pag|side|num|no|n|limitstart|start_?index|start_?row|begin|fp|pnum|i)$/i;
  // The next and previous thread or article, by the names forums give them; never more of this one.
  const elsewhere = /[?&;](?:prev_next=|goto=(?:next|prev|last|new)|view=(?:next|prev|unread|newest))|[=\/](?:nextnewest|nextoldest)\b/i;
  // Names whose numbers start at 0 rather than 1, and names that only ever mean a page number.
  const offsetNames = /^(?:start|offset|from|skip|first|b|o)$/i;
  const pageOnly = /^(?:page|paged|pagenum|pageno|page_?number|pagenumber|pageindex|pg)$/i;
  // Search engines and trackers change these between pages of one list.
  const passing = /^(?:ved|ei|sei|sa|sstk|sxsrf|sca_esv|sca_upv|fbs|biw|bih|dpr|oq|gs_lp|gs_lcrp|gs_ssp|sclient|source|sourceid|ie|oe|uact|iflsig|ictx|form|cvid|fbclid|gclid|ref_src|utm_[a-z]+)$/i;
  // The words searched for: two addresses with the same ones are one list, whatever else changes.
  const searchNames = ['q', 'query', 'search_query', 'search', 'text', 'wd', 'keyword', 'keywords', 'k', 'term', 's'];
  /** This page itself under another address: a slash or tracking more, or something added beside the same page number. */
  function samePage(to, from) {
    const a = parts(to), b = parts(from);
    if (a.pathname.replace(/\/+$/, '') !== b.pathname.replace(/\/+$/, '')) return false;
    const other = [...new Set([...a.searchParams.keys(), ...b.searchParams.keys()])].filter(name => !passing.test(name) && a.searchParams.get(name) !== b.searchParams.get(name));
    return !other.length || !other.some(name => pageNames.test(name) || partNames.test(name) || cursorNames.test(name) || /page/i.test(name)) &&
      [...a.searchParams].some(([name, value]) => pageOnly.test(name) && value === b.searchParams.get(name));
  }
  const pagePart = /^[\/_.-]*(?:p|pg|page|paged|seite|pagina|página|trang|strona|sida|index|part)?[\/_.=-]*(\d{1,4})?[\/_.-]*$/i;
  /** How many pages `to` lies after `from` when only a page number, offset or cursor differs:
   *  a whole number, Infinity for a cursor (later, by how much unknown), undefined for another list. */
  function pageStep(from, to, loose = false) {
    const a = parts(from), b = parts(to);
    const names = [...new Set([...a.searchParams.keys(), ...b.searchParams.keys()])].filter(name => !passing.test(name));
    if (a.pathname.replace(/\/+$/, '') === b.pathname.replace(/\/+$/, '')) {
      const searched = searchNames.some(name => a.searchParams.get(name)?.trim() && a.searchParams.get(name) === b.searchParams.get(name));
      let step;
      for (const name of names) {
        const before = a.searchParams.get(name), after = b.searchParams.get(name);
        if (before === after) continue;
        // `board=1.0` → `board=1.40`: the same board, further on.
        const dotted = [before, after].map(value => /^(\d+)(?:\.(\d+))?$/.exec(value ?? ''));
        if (dotted[0] && dotted[1]?.[2] !== undefined && dotted[0][1] === dotted[1][1]) {
          const gap = Number(dotted[1][2]) - Number(dotted[0][2] ?? 0);
          if (gap <= 0) return;
          step = Math.min(step ?? Infinity, gap);
          continue;
        }
        if (loose && after && cursorNames.test(name)) { step ??= Infinity; continue; }
        // Beside a "Next" or a page number: what the pager adds of its own (entries a page, order, session), and a page
        // number by any name that this address does not have yet or counts up.
        if (loose && !pageNames.test(name) && !/page/i.test(name)) {
          if (after === null) { if (/^(?:s|sid|phpsessid|session.*)$/i.test(name) || !before) continue; return; }
          if (before !== null && !(/^\d+$/.test(before) && /^\d+$/.test(after) && partNames.test(name))) return;
          if (!partNames.test(name)) continue;
        } else if (!pageNames.test(name) && !(/page/i.test(name) && /^\d+$/.test(after ?? ''))) {
          if (searched && !searchNames.includes(name)) continue;
          return;
        }
        // Without its number a list is at its first page.
        if (after === null && /^\d+$/.test(before ?? '')) return;
        if (/^\d+$/.test(after ?? '') && (before === null || /^\d+$/.test(before))) {
          const gap = Number(after) - (before === null ? (offsetNames.test(name) ? 0 : 1) : Number(before));
          // Some count from 0: the second page is `page=1`. Only a link that says so tells.
          if (gap < 0 || (gap === 0 && !(loose && before === null && after === '1'))) return;
          step = Math.min(step ?? Infinity, Math.max(1, gap));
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
    // Back to the start of a number cut in two ("1|2" and "1|3"), but not when "-2" or "p10" was only added.
    if (/\d/.test(x[start] ?? '') || /\d/.test(y[start] ?? '')) while (start > 0 && /\d/.test(y[start - 1])) start--;
    let end = 0;
    while (end < x.length - start && end < y.length - start && x[x.length - 1 - end] === y[y.length - 1 - end] && !/\d/.test(x[x.length - 1 - end])) end++;
    const before = pagePart.exec(x.slice(start, x.length - end)), after = pagePart.exec(y.slice(start, y.length - end));
    if (!before || !after || after[1] === undefined) return;
    const gap = Number(after[1]) - Number(before[1] ?? 1);
    // `/page1` after an address without a number is this page itself, unless a link says otherwise.
    if (gap === 0 && !loose) return;
    return Number(after[1]) > Number(before[1] ?? 0) && gap <= 200 ? Math.max(1, gap) : undefined;
  }
  /** A page number in the query, or after a page word at the end of the path (`/page/3`, `/p3`). */
  const numberedAddress = raw => {
    if (!/\d/.test(raw)) return false;
    const url = parts(raw);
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
  const latin = text => text.replace(/[\u0660-\u0669]/g, digit => digit.charCodeAt(0) - 0x660).replace(/[\u06F0-\u06F9]/g, digit => digit.charCodeAt(0) - 0x6F0);
  /** The number a pager shows for a page: "2", "[2]", "(٢)". */
  const pagerNumber = text => { const found = /^[\s\[(|,.]*(\d{1,6})[\s\])|,.]*$/.exec(latin(text)); return found ? Number(found[1]) : undefined; };
  const calendar = '[class*="calendar" i], [id*="calendar" i], [class*="datepicker" i]';
  const template = address => address.replace(/\d+/g, '#');
  const numbered = link => {
    const pager = link.closest(pagers) ?? link.parentElement?.parentElement;
    return !!pager && !link.closest(calendar) && [...pager.querySelectorAll('a, span, strong, li, button')].some(item => /^\d{1,5}$/.test(latin(item.textContent.trim())));
  };
  /** The page numbers standing around a link, in their order: {number, link}. */
  function numbersAround(link) {
    let box = link.parentElement, found = [];
    for (let up = 0; up < 5 && box && box.localName !== 'body'; up++, box = box.parentElement) {
      if (box.textContent.length > 1500) break;
      const numbers = [];
      const walker = box.ownerDocument.createTreeWalker(box, 4);
      for (let node = walker.nextNode(); node && numbers.length < 60; node = walker.nextNode()) {
        if (node.parentElement.closest('script, style, option, noscript')) continue;
        const anchor = node.parentElement.closest('a[href]');
        // "[1] 2 3" may be one text around its links; the words of the pager are passed over.
        for (const part of latin(node.textContent).split(/[\s,|\[\]()\u00a0]+/)) if (/^\d{1,6}$/.test(part)) numbers.push({number: Number(part), link: anchor});
      }
      found = numbers;
      if (numbers.length > 1 && numbers.some(entry => !entry.link)) break;
    }
    return found;
  }
  /** The page after the one a pager shows without a link, whatever the pager is called and its addresses look like.
   *  null when a pager shows that this is its last page. */
  function numberedNext(doc, root, here, usable, shown) {
    // Page numbers in a menu that opens: the entry after the chosen one.
    for (const menu of doc.querySelectorAll('select')) {
      const options = [...menu.options], at = options.findIndex(option => option.hasAttribute('selected')), after = options[at + 1];
      if (options.length < 2 || !after) continue;
      const now = pagerNumber(options[Math.max(at, 0)].textContent), value = after.getAttribute('value') ?? '';
      if (at < 0 || now === undefined || pagerNumber(after.textContent) !== now + 1 || !/[\/?]/.test(value)) continue;
      const link = doc.createElement('a');
      link.setAttribute('href', value);
      const to = safeURL(value, root, true);
      if (!to || pageStep(here, to, true) === undefined) continue;
      const found = usable(link, true);
      if (found) { shown?.(now); return found; }
    }
    let last = false;
    const looked = new Set();
    for (const link of linksOf(doc)) {
      const number = link.textContent.length < 16 ? pagerNumber(link.textContent) : undefined;
      if (number === undefined || looked.has(link) || link.closest(calendar)) continue;
      const numbers = numbersAround(link);
      for (const entry of numbers) if (entry.link) looked.add(entry.link);
      // The days of a month are no pages.
      if (new Set(numbers.map(entry => entry.number)).size >= 28 && Math.max(...numbers.map(entry => entry.number)) <= 31) continue;
      // Nor are years with an article each.
      if (Math.min(...numbers.map(entry => entry.number)) >= 1000) continue;
      const address = entry => safeURL(entry.link.getAttribute('href'), root, true);
      // The page shown has no link, leads to itself, is marked, or is `/page1` of an address without a number.
      const marked = entry => /(?:^|[\s_-])(?:active|current|selected)(?:$|[\s_-])/i.test(entry.link.className + ' ' + entry.link.parentElement.className);
      const current = entry => !entry.link || address(entry) === here || marked(entry) || (entry.number === 1 && !/\d\/?$/.test(here) && /\D1\/?$/.test(address(entry) ?? '') && pageStep(here, address(entry), true) === 1);
      const links = numbers.filter(entry => entry.link && !current(entry) && address(entry));
      const shapes = links.map(entry => template(address(entry)));
      for (let at = 0; at < numbers.length; at++) {
        if (!current(numbers[at])) continue;
        const now = numbers[at].number, after = numbers[at + 1], before = numbers[at - 1];
        if (after?.link && after.number === now + 1 && !current(after)) {
          const to = address(after);
          if (!to || elsewhere.test(to)) continue;
          // The number is in the address, as itself, counted from 0, or in entries.
          const fits = [...to.matchAll(/\d+/g)].some(([value]) => [after.number, now].includes(Number(value)) || (now > 0 && Number(value) > 0 && Number(value) % now === 0));
          const known = pageStep(here, to, true) !== undefined;
          if (fits && (known || (shapes.filter(shape => shape === template(to)).length > 1 && new URL(to).pathname.split('/')[1]?.slice(0, 1) === new URL(here).pathname.split('/')[1]?.slice(0, 1)))) {
            const found = usable(after.link, true);
            if (found) { shown?.(now); return found; }
          }
        } else if (before?.link && before.number === now - 1 && !(after && after.number > now) &&
                   (pageStep(address(before) ?? here, here, true) !== undefined || (now === 2 && address(before)))) last = true;
      }
    }
    return last ? null : undefined;
  }
  /** The number of the page this document is, as its pager shows it. */
  function shownNumber() {
    let number;
    numberedNext(document, rooted(document, current), safeURL(current, current, true), link => safeURL(link.getAttribute('href'), document.baseURI, true), now => { number = now; });
    return number;
  }
  function nextLink(doc, base) {
    const search = searchNextLink(doc, base);
    if (search) return search.address;
    const root = rooted(doc, base), here = safeURL(base, base, true);
    function usable(link, trusted = false) {
      if (off(link)) return;
      const url = safeURL(link.getAttribute('href'), root, true);
      if (!url || url === here || samePage(url, here) || chunks.has(url) || elsewhere.test(url)) return;
      // On the last page "Next" may lead back to the first.
      if (Number.isFinite(pageStep(url, base)) && pageStep(base, url) === undefined) return;
      // "Next" under an article leads to another article, not to more of this page.
      const to = new URL(url), name = to.searchParams.get('title');
      // A wiki's list has a short address and a long one.
      if (name && [...to.searchParams.keys()].some(key => cursorNames.test(key)) && new URL(base).href.includes(encodeURI(name))) return url;
      if (trusted || link.hasAttribute('data-next-page') || pageStep(base, url, true) !== undefined || numbered(link) || /[?&]updated-max=/.test(url)) return url;
    }
    // "Next" of a pager in groups leads ten pages on; the number after this page's is nearer.
    const nearer = address => {
      const step = pageStep(base, address, true);
      if (!(Number.isFinite(step) && step > 1)) return address;
      const counted = numberedNext(doc, root, here, usable);
      return counted && pageStep(base, counted, true) < step ? counted : address;
    };
    // A front page is the first page of a list kept elsewhere: "Page 1 of 50", next `/catalogue/page-2.html`.
    const second = link => {
      const url = safeURL(link.getAttribute('href'), root, true), pager = link.closest(pagers) ?? link.closest('.next')?.parentElement;
      return url && pager && !off(link) && !chunks.has(url) && !elsewhere.test(url) && numberedAddress(url) && !numberedAddress(base) && /(?:\D|^)2\/?(?:\.\w+)?$/.test(url) && /(?:^|\D)1(?:\D|$)/.test(latin(words(pager))) ? url : undefined;
    };
    for (const link of doc.querySelectorAll('link[rel~=next i], a[rel~=next i]')) {
      const address = usable(link, link.localName === 'link' && !link.hasAttribute('title'));
      if (address) return nearer(address);
    }
    // Right-to-left pages point forward with ‹ « ← (and back with › » →).
    const rtl = (doc.documentElement?.dir || doc.body?.dir || '').toLowerCase() === 'rtl';
    const likely = 'a[aria-label], a[title], a[data-next-page], a.next, a.next-page, a#pnnext, a[id*="next" i], a[class*="next" i], .pagination a, .pager a, .nav-links a, .wp-pagenavi a, [data-pagination] a, nav a';
    for (const link of linksOf(doc)) {
      const named = !link.matches('.next, .next-page, [data-next-page]');
      const text = link.textContent.length < 200 ? link.textContent.trim().replace(/\s+/g, ' ') : '';
      const labels = link.matches(likely) ? [(link.getAttribute('aria-label') || link.title || text).trim().replace(/\s+/g, ' '), text] : [text];
      if (named && !labels.some(label => {
        if (!label || label.length > 90 || /^[‹›«»→←<>]+$/u.test(label)) return false; // Arrows alone: below, by where they lead.
        const bare = label.replace(/\s*\([^()]*(?:\([^()]*\)[^()]*)*\)$/u, '').replace(/^[\s‹›«»→←<>|\[(]+|[\s‹›«»→←<>|\])]+$/gu, '');
        return isNext.test(label) || isNext.test(bare);
      })) continue;
      if (link.closest(calendar)) continue;
      const address = usable(link) ?? second(link);
      if (address) return nearer(address);
    }
    // An arrow without words: a picture named "Next page", or an empty button called so in the code (`mobile_next_button`).
    for (const link of doc.querySelectorAll('a[href] > img[alt], a[href] > img[title], a[href][class*="next" i]:empty, a[href][id*="next" i]:empty')) {
      const anchor = link.closest('a');
      const says = link === anchor ? /(?:^|[-_\s])next(?:$|[-_\s])|^next[A-Z]|[a-z]Next(?:$|[A-Z])/.test(link.className + ' ' + link.id)
        : isNext.test((link.alt || link.title).trim().replace(/\s+/g, ' '));
      const address = says && usable(anchor);
      if (address) return address;
    }
    // When a pager marks the current page, follow its next explicitly numbered link.
    for (const pager of doc.querySelectorAll(pagers)) {
      const selected = pager.querySelector('[aria-current="page"], .current, .active');
      const label = latin(selected?.textContent.trim() ?? '');
      if (!label || !/^\d{1,7}$/.test(label)) continue;
      for (const link of pager.querySelectorAll('a[href]')) {
        if (latin(link.textContent.trim()) !== String(Number(label) + 1)) continue;
        const address = usable(link, true);
        if (address) return address;
      }
    }
    const counted = numberedNext(doc, root, here, usable);
    if (counted) return counted;
    // Pages numbered only in their addresses, as in a pager (at least three of them, so the
    // previous and next article do not count): the nearest later one. Else, on a list whose own
    // address numbers it, the page after it.
    const siblings = new Set();
    let nearest, distance = Infinity, arrow, reach = Infinity;
    for (const link of linksOf(doc)) {
      const url = safeURL(link.getAttribute('href'), root, true);
      if (!url || url === here) continue;
      // Arrows alone point either way in either writing: the one that leads to the nearest later page is it.
      const text = link.textContent, label = text.length < 40 ? text.trim() : '', points = /^[‹›«»→←<>]+$/u.test(label) && !chunks.has(url);
      if (!points && (siblings.has(url) || !numberedAddress(url)) || off(link) || elsewhere.test(url)) continue;
      const step = pageStep(base, url) ?? (numberedAddress(url) ? pageStep(base, url, true) : undefined);
      if (points) {
        const forward = rtl ? /^[‹«←<]+$/u : /^[›»→>]+$/u;
        if (Number.isFinite(step) ? step < reach : arrow === undefined && step === Infinity && forward.test(label)) { arrow = url; reach = step; }
      }
      if (siblings.has(url) || !numberedAddress(url)) continue;
      if (Number.isFinite(step)) {
        siblings.add(url);
        if (step < distance && !chunks.has(url)) { distance = step; nearest = url; }
      } else if (Number.isFinite(pageStep(url, base, true))) siblings.add(url);
    }
    if (arrow) return arrow;
    // A page that shows its own pager has said where the list ends.
    if (counted === null) return;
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
    for (const el of area.querySelectorAll('button, [role=button], input[type=button], input[type=submit], [data-load-more], a:not([href]), a[href^="#"], a[href^="javascript:" i]')) {
      // A link that leads nowhere is a button only by its name; adverts and menus have such links too.
      if (el.localName === 'a' && !/(?:load|show|view)[-_]?more|more[-_]?(?:btn|button|posts|results|items|link)|infinite/i.test(el.className + ' ' + el.id)) continue;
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
  /** What a page in a language was mostly written in before UTF-8. */
  const olderLetters = [[/^(?:ar|fa|ur|ps|ckb)\b/, 'windows-1256'], [/^(?:he|yi)\b/, 'windows-1255'], [/^(?:ru|uk|be|bg|mk|sr)\b/, 'windows-1251'], [/^el\b/, 'windows-1253'], [/^(?:tr|az)\b/, 'windows-1254'],
    [/^(?:pl|cs|sk|hu|ro|hr|sl)\b/, 'windows-1250'], [/^(?:lt|lv|et)\b/, 'windows-1257'], [/^vi\b/, 'windows-1258'], [/^th\b/, 'windows-874'], [/^ja\b/, 'shift_jis'], [/^ko\b/, 'euc-kr'], [/^zh-(?:tw|hk|hant)\b/, 'big5'], [/^zh\b/, 'gb18030']];
  /** The text of a page in the letters it was written in: by its mark, as the server says, as the page itself says, else what
   *  its bytes can be: UTF-8 when they are, else the letters of this page or of the language. Older Arabic sites (windows-1256)
   *  and others are not UTF-8, and some say that they are. */
  function decoded(bytes, response) {
    const read = (name, fatal = false) => { try { return new TextDecoder(name, {fatal}).decode(bytes); } catch (_) {} }; // Not a name of any letters, or (fatal) not in them.
    const mark = bytes[0] === 0xEF && bytes[1] === 0xBB && bytes[2] === 0xBF ? 'utf-8' : bytes[0] === 0xFF && bytes[1] === 0xFE ? 'utf-16le' : bytes[0] === 0xFE && bytes[1] === 0xFF ? 'utf-16be' : undefined;
    if (mark) return read(mark);
    const head = Array.from(bytes.subarray(0, 16_384), byte => byte < 128 ? String.fromCharCode(byte) : ' ').join('').replace(/<!--[\s\S]*?-->|<(script|style|title)\b[\s\S]*?<\/\1\s*>/gi, ' ');
    const said = /charset\s*=\s*["']?\s*([\w.:-]+)/i.exec(response.headers.get('Content-Type') ?? '')?.[1];
    // What could be read as plain letters so far cannot be two bytes for each.
    const written = (/<meta[^>]+charset\s*=\s*["']?\s*([\w.:-]+)/i.exec(head) ?? /^\s*<\?xml[^>]+encoding\s*=\s*["']([\w.:-]+)/i.exec(head))?.[1].replace(/^utf-?16.*/i, 'utf-8');
    const here = document.characterSet;
    const guess = () => {
      if (here && !/^utf-?8$/i.test(here)) return here;
      const root = /<html\b[^>]*>/i.exec(head)?.[0] ?? '', language = (/\blang\s*=\s*["']?([\w-]+)/i.exec(root)?.[1] || document.documentElement.lang || '').toLowerCase();
      return olderLetters.find(([known]) => known.test(language))?.[1] ?? (/\bdir\s*=\s*["']?rtl/i.test(root) || document.dir === 'rtl' ? 'windows-1256' : 'windows-1252');
    };
    for (const name of [said, written]) {
      const text = name && read(name);
      if (text === undefined || text === '') continue;
      if (!/^(?:utf-?8|unicode-1-1-utf-8)$/i.test(name)) return text;
      // Called UTF-8 and full of what is none (more than a letter cut in two here and there): it is written in other letters.
      const broken = text.split('\uFFFD').length - 1;
      if (broken < 12 || broken * 4 < text.replace(/[\0-\x7F]+/g, '').length) return text;
      const real = said && written && written.toLowerCase() !== said.toLowerCase() ? written : guess();
      return read(real) ?? text;
    }
    return read('utf-8', true) ?? read(guess()) ?? read('utf-8');
  }
  async function boundedHTML(response, signal) {
    if (signal.aborted || Number(response.headers.get('Content-Length')) > 6_291_456) { discardBody(response); return; }
    const reader = response.body?.getReader();
    if (!reader) return;
    const cancel = () => { void reader.cancel().catch(() => {}); };
    signal.addEventListener('abort', cancel, {once: true});
    const parts = [];
    let bytes = 0;
    try {
      while (true) {
        const {value, done} = await reader.read();
        if (signal.aborted) return;
        if (done) {
          const all = new Uint8Array(bytes);
          let at = 0;
          for (const part of parts) { all.set(part, at); at += part.byteLength; }
          return decoded(all, response);
        }
        bytes += value.byteLength;
        if (bytes > 6_291_456) { cancel(); return; }
        parts.push(value);
      }
    } finally { signal.removeEventListener('abort', cancel); reader.releaseLock(); }
  }
  const named = once('named', node => [...node.classList].filter(name => !/\d/.test(name)));
  const styled = once('styled', node => node.localName + '.' + named(node).slice(0, 3).sort().join('.'));
  /** What a forum calls a message, on the element itself or on the one thing in it. */
  const spoken = once('spoken', node => /post|comment|reply|message|msg|answer/i.test(node.className + ' ' + node.id) && node.childElementCount > 0);
  const message = node => spoken(node) || (node.childElementCount === 1 && spoken(node.firstElementChild));
  const makeup = once('makeup', node => [...node.children].map(child => child.localName).join());
  const idle = 'script, style, template, link, meta, noscript';
  /** Entries of one list differ a little: odd and even rows, read and unread, hot and closed. */
  const alike = (node, sample) => node.localName === sample.localName && (styled(node) === styled(sample) ||
    (named(sample).length ? named(node).some(name => sample.classList.contains(name)) : false) ||
    (sample.childElementCount > 1 && !named(sample).length === !named(node).length && makeup(node) === makeup(sample)));
  /** A row that only holds page numbers. */
  const pagerLine = once('pagerLine', node => {
    if (node.matches(pagers)) return true;
    if (message(node)) return false;
    const text = words(node);
    if (text.length > 250) return false;
    if (/(?:^|[\s_-])(?:pages?|paging|pager|pagination|page-?nav|page-?links)(?:$|[\s_-])/i.test(node.className) && node.localName !== 'article' && text.length < 120) return true;
    const numbers = [...node.querySelectorAll('a[href]')].filter(link => pagerNumber(link.textContent) !== undefined);
    // Several to one address but for the number, or one beside the page shown.
    if (numbers.length > 1 && new Set(numbers.map(link => template(link.getAttribute('href')))).size > Math.ceil(numbers.length / 2)) return false;
    return numbers.length > 0 && latin(text).replace(/[\d\s\p{P}\p{S}]+/gu, '').length < 40 && text.length < 30 + numbers.length * 30;
  });
  /** The element holding the page's entries: the one with the most content in children of one kind. */
  const listing = (doc, like) => listings(doc, like)[0];
  /** One entry of each look a list has. */
  const looks = list => { const found = new Map(); for (const {node, entry} of family(list)) if (entry && found.size < 8 && !found.has(styled(node))) found.set(styled(node), node); return found.size ? [...found.values()] : [list.items[0]]; };
  const spot = node => { const names = []; for (let at = node; at && names.length < 3; at = at.parentElement) names.push(at.localName + '#' + (/\d/.test(at.id) ? '' : at.id) + '.' + named(at).join('.')); return names.join(' < '); };
  /** The likeliest such elements, the best first. With `like` (a list of the first page), those holding entries like its. */
  function listings(doc, like) {
    const found = [], where = like && spot(like.node), samples = like && looks(like);
    let seen = 0;
    const beside = once('beside', node => node.matches('nav, header, footer, aside, dialog, [hidden], ' + pagers) || !!node.parentElement && beside(node.parentElement));
    for (const node of (doc.body ?? doc).querySelectorAll('div, ul, ol, dl, li, section, main, tbody, td, form, center, article, [role=list], [role=feed]')) {
      if (++seen > 9000) break;
      if (node.childElementCount < (like ? 1 : 3) || beside(node)) continue;
      const groups = new Map();
      for (const child of node.children) {
        if (child.matches(idle)) continue;
        if (like && !samples.some(sample => alike(child, sample))) continue;
        const key = like ? like.kind : styled(child);
        const group = groups.get(key) ?? groups.set(key, []).get(key);
        group.push(child);
      }
      for (const [key, items] of groups) {
        if (items.length < (like ? 1 : 3)) continue;
        let worth = 0, linked = 0, longest = 0, length = 0;
        for (const item of items.slice(0, 40)) {
          const size = item.textContent.trim().length;
          length += size; longest = Math.max(longest, size);
          worth += Math.min(400, size) + Math.min(3, item.getElementsByTagName('img').length) * 150;
          if (item.matches('a[href]') || item.querySelector('a[href]') || message(item)) linked++;
        }
        // Entries link somewhere; the paragraphs of an article do not.
        if (linked * 2 < Math.min(items.length, 40)) continue;
        worth *= Math.log2(items.length + 1);
        // The parts of a page (top, middle, bottom) are no entries: nearly all of it is in one of them, with a list inside.
        if (!like && items.length < 8 && longest > 800 && longest > length * .75) worth *= .05;
        if (node.localName === 'td' || node.localName === 'center') worth *= .7;
        if (worth > 0) found.push({node, items, kind: key, worth, same: like ? spot(node) === where : false});
      }
    }
    return found.sort((a, b) => (b.same - a.same) || b.worth - a.worth).slice(0, 4);
  }
  /** A list's entries with what stands between them (a row of buttons, a gap), in order: {node, entry, often}. */
  function family(list) {
    const children = [...list.node.children].filter(child => !child.matches(idle)), samples = list.items;
    const model = samples.find(item => styled(item) === list.kind) ?? samples[0], like = child => alike(child, model);
    // Topics with short names and page numbers of their own look like a pager each; what most of a list is, is an entry.
    const lines = children.filter(pagerLine).length * 2 > children.length, pager = child => !lines && pagerLine(child);
    let from = children.indexOf(samples[0]), to = children.indexOf(samples.at(-1));
    while (from > 0 && like(children[from - 1]) && !pager(children[from - 1])) from--;
    while (to < children.length - 1 && like(children[to + 1]) && !pager(children[to + 1])) to++;
    // A row of controls at either end ("Show topics from the last day") is none of them.
    const writing = child => (!!child.querySelector('textarea, input[type=password]') || !!child.querySelector('a[href*="login" i]') && !!child.querySelector('a[href*="register" i], form')) && !samples.slice(0, 3).some(item => item.querySelector('textarea, input[type=password], a[href*="login" i]'));
    const stray = child => writing(child) || child.localName === 'tr' && !child.querySelector('a[href]') && !message(child) && makeup(child) !== makeup(samples[samples.length >> 1]);
    while (to > from && (stray(children[to]) || pager(children[to]))) to--;
    while (from < to && (stray(children[from]) || pager(children[from]))) from++;
    const between = new Map();
    let entries = 0, gap = 0, widest = 0;
    for (const child of children.slice(from, to + 1)) {
      if (like(child)) { entries++; widest = Math.max(widest, gap); gap = 0; continue; }
      gap++; between.set(styled(child), (between.get(styled(child)) ?? 0) + 1);
    }
    const often = child => entries > 1 && (between.get(styled(child)) ?? 0) * 2 >= entries - 1;
    // What stands before every entry stands before the first one too; what follows every entry follows the last.
    if (entries > 1 && !(to < children.length - 1 && often(children[to + 1])))
      for (let extra = 0; extra < widest && from > 0 && often(children[from - 1]) && !pager(children[from - 1]); extra++) from--;
    for (let extra = 0; entries > 1 && extra < widest && to < children.length - 1 && often(children[to + 1]) && !pager(children[to + 1]); extra++) to++;
    return children.slice(from, to + 1).filter(child => !pager(child)).map(node => ({node, entry: like(node), often: often(node)}));
  }
  /** Where one entry is several things in a row (a title, its category, its picture): for each member the place of the one
   *  that says most of its entry, and the set of those. */
  function groups(members) {
    const look = ({node}) => node.localName + '.' + [...node.classList].filter(name => !/\d{2,}|\d$/.test(name)).join('.');
    const first = members.length && look(members[0]), heads = [];
    members.forEach((member, index) => { if (look(member) === first) heads.push(index); });
    if (heads.length < 3 || members.length < heads.length * 1.7 || members.length > heads.length * 9) return;
    const several = heads.filter((head, index) => members.slice(head + 1, heads[index + 1]).some(({node}) => makeup(node) !== makeup(members[head].node)));
    if (several.length < heads.length * .8) return;
    const of = [], main = new Set();
    heads.forEach((head, index) => {
      const end = heads[index + 1] ?? members.length;
      let best = head, most = -1;
      for (let at = head; at < end; at++) {
        const size = words(members[at].node).length + (message(members[at].node) ? 5000 : 0);
        if (size > most) { best = at; most = size; }
      }
      main.add(best);
      for (let at = head; at < end; at++) of[at] = best;
    });
    return {of, main};
  }
  /** What an entry says, without the scripts and styles in it. */
  const words = once('words', item => {
    let text = '';
    const gather = node => {
      for (let child = node.firstChild; child && text.length < 12_000; child = child.nextSibling) {
        if (child.nodeType === 3) text += child.data;
        else if (child.nodeType === 1 && !/^(?:script|style|noscript|template)$/.test(child.localName)) gather(child);
      }
    };
    if (item.querySelector('script, style, noscript, template')) gather(item); else text = item.textContent;
    return text.trim().replace(/\s+/g, ' ').slice(0, 4000);
  });
  /** Whether two texts share half their words, whatever their numbers (an entry with a reply more is the same entry). */
  const kindred = (one, other) => {
    const [a, b] = [one, other].map(text => new Set(text.toLowerCase().split(/[^\p{L}]+/u).filter(word => word.length > 1)));
    if (!a.size || !b.size) return true;
    let shared = 0;
    for (const word of a) if (b.has(word)) shared++;
    return shared * 2 >= Math.min(a.size, b.size);
  };
  const person = /member|profile|\/users?[\/.-]|author|[?&;](?:u|uid|user|userid)=|\/u\d+|action=pm|mailto:/i;
  /** What tells entries apart: an entry's own address (its link with the most text, a thread's title and not its author),
   *  if no other entry has it; a message is told by its number or its words, whoever wrote it and whatever it links to. */
  function identities(items, base) {
    const links = items.map(item => {
      const found = new Map();
      let seen = 0;
      for (const link of item.matches('a[href]') ? [item] : item.querySelectorAll('a[href]')) {
        if (++seen > 24) break;
        const address = safeURL(link.getAttribute('href'), base);
        if (address) found.set(address, Math.max(found.get(address) ?? 0, link.textContent.trim().length));
      }
      return found;
    });
    const times = new Map();
    for (const found of links) for (const address of found.keys()) times.set(address, (times.get(address) ?? 0) + 1);
    return items.map((item, index) => {
      const text = words(item);
      if (message(item)) {
        const number = ['id', 'data-id', 'data-pid', 'data-post-id', 'data-content'].map(name => /\d{3,}/.exec(item.getAttribute(name) ?? '')?.[0]).find(Boolean);
        if (number) return 'message ' + number;
        if (text.length > 150 || !links[index].size) return text;
      }
      let best, length = -1;
      for (const [address, size] of links[index]) if (size > length && times.get(address) === 1 && !person.test(address)) { best = address; length = size; }
      return best ?? text;
    });
  }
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
  function copyInto(root, into, base, entry = false) {
    let count = 0;
    function copy(node, into, depth) {
      if (++count > 6000 || depth > 48) return;
      if (node.nodeType === Node.TEXT_NODE) { into.append(document.createTextNode(node.textContent)); return; }
      if (node.nodeType !== Node.ELEMENT_NODE) return;
      let tag = node.localName;
      if (node.matches(skip)) {
        // Inside an entry a <header> holds its author and date, and a form without anything to write may hold all of it.
        if (!entry || node.matches('[hidden], ' + pagers)) return;
        if (/^(?:header|footer)$/.test(tag)) tag = 'div';
        else if (tag !== 'form' || node.querySelector('textarea, select, input:not([type=hidden], [type=checkbox], [type=radio])')) return;
      }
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
  /** Rules a page keeps in its own <style> for its own entries (Google names the columns of each result anew on every
   *  page). The ones this page does not have and the new entries need come along; without them their parts overlap. */
  function dress(added) {
    if (!wardrobe || typeof CSSStyleSheet !== 'function' || !document.adoptedStyleSheets) return;
    try {
      // Not those for browsers without scripts, which hide the page, nor for paper.
      const styles = [...wardrobe.querySelectorAll('style')].filter(style => !style.closest('noscript, template, svg') && !style.media).slice(0, 300);
      const worn = new Set([...document.querySelectorAll('style')].map(style => style.textContent));
      const fresh = styles.map(style => style.textContent).filter(text => text.length < 400_000 && !worn.has(text));
      if (!fresh.length) return;
      const known = new Set();
      let seen = 0;
      const learn = (rules, around) => {
        for (const rule of rules) {
          if (++seen > 40_000) return;
          if (rule.selectorText) known.add(around + rule.selectorText);
          else if (rule.cssRules) learn(rule.cssRules, around + (rule.conditionText ?? rule.name ?? '') + '|');
        }
      };
      for (const sheet of [...document.styleSheets, ...document.adoptedStyleSheets]) { try { learn(sheet.cssRules, ''); } catch (_) {} }
      const needed = selector => {
        const plainSelector = selector.replace(/::?[\w-]+(?:\([^()]*\))?/g, '').trim();
        if (!plainSelector || /^[*,\s]*$/.test(plainSelector)) return false;
        try { return added.some(entry => entry.matches(plainSelector) || entry.querySelector(plainSelector)); } catch (_) { return false; }
      };
      let read = 0, taken = 0;
      const pick = (rules, around) => {
        let text = '';
        for (const rule of rules) {
          if (++read > 20_000 || taken > 2_000) break;
          if (rule.selectorText) {
            if (known.has(around + rule.selectorText) || !needed(rule.selectorText)) continue;
            // As with the entries themselves: nothing that stands over the page.
            if (/fixed|sticky/.test(rule.style.position)) rule.style.removeProperty('position');
            text += rule.cssText + '\n'; taken++;
          } else if (rule.cssRules && /^@(?:media|container|supports|layer)\b/.test(rule.cssText)) {
            const inside = pick(rule.cssRules, around + (rule.conditionText ?? rule.name ?? '') + '|');
            if (inside) text += rule.cssText.slice(0, rule.cssText.indexOf('{') + 1) + inside + '}\n';
          }
        }
        return text;
      };
      let text = '';
      for (const part of fresh) {
        const sheet = new CSSStyleSheet();
        sheet.replaceSync(part);
        text += pick(sheet.cssRules, '');
      }
      if (!text) return;
      if (!borrowed || !document.adoptedStyleSheets.includes(borrowed)) {
        borrowed = new CSSStyleSheet();
        document.adoptedStyleSheets = [...document.adoptedStyleSheets, borrowed];
      }
      // For the new entries alone: what the page itself has keeps its own looks.
      for (const entry of added) entry.setAttribute('data-fm-worn', '');
      borrowed.insertRule('@scope ([data-fm-worn]) {' + text + '}', borrowed.cssRules.length);
    } catch (_) {} // Only looks: the entries are there either way.
  }
  /** What around the entries cuts one off: a closed box, or a row of cards that scrolls sideways. */
  function limits(around) {
    const found = [];
    for (let node = around; node && node !== document.body && node !== document.documentElement; node = node.parentElement) {
      const style = getComputedStyle(node);
      if (style.display === 'contents') continue;
      const below = /hidden|clip/.test(style.overflowY), aside = !/visible|^$/.test(style.overflowX);
      if (below || aside) found.push({below, aside, frame: node.getBoundingClientRect()});
    }
    return found;
  }
  const cutOff = (box, limits) => limits.some(({below, aside, frame}) => below && box.top >= frame.bottom - 4 || aside && (box.left >= frame.right - 4 || box.right <= frame.left + 4));
  /** Whether new entries can be seen: as wide as the old ones, below them, with a height, in no closed or narrow box. */
  function inSight(added, old, column) {
    // Nothing is laid out at all: there is nothing to judge by.
    if (!(document.documentElement.getBoundingClientRect().height > 0)) return true;
    const boxes = old.filter(item => item.isConnected).map(item => item.getBoundingClientRect()).filter(box => box.height > 0), last = boxes.at(-1);
    if (!last || column.getBoundingClientRect().width < innerWidth * .2) return false;
    // Far wider than any before it: made for another layout than this list's.
    const widest = Math.max(Math.max(...boxes.slice(-200).map(box => box.width)) * 1.6, column.getBoundingClientRect().width * 1.02);
    const full = added.filter(item => item.textContent.trim() || item.querySelector('img'));
    const first = boxes[0], around = added.length ? limits(added[0].parentElement) : [];
    const seen = full.filter(item => {
      const box = item.getBoundingClientRect(), style = getComputedStyle(item);
      return box.height >= 8 && box.width >= last.width * .5 && box.width <= widest && (box.top >= last.top - 4 || box.top >= first.top - 4 && (box.right <= last.left + 4 || box.left >= last.right - 4)) && style.visibility !== 'hidden' && style.opacity !== '0' && !cutOff(box, around);
    });
    return seen.length > 0 && seen.length * 2 >= full.length;
  }
  /** Some sites keep an entry invisible until a script of theirs lets it in. No script runs for these. */
  function light(added) {
    for (const item of added) {
      const style = getComputedStyle(item);
      if (style.opacity === '0') { item.style.setProperty('opacity', '1', 'important'); item.style.setProperty('transform', 'none', 'important'); }
      if (style.visibility === 'hidden') item.style.setProperty('visibility', 'visible', 'important');
    }
  }
  /** Puts entries after the last old one. Those that cannot be seen there are taken out again. */
  function place(fragment, old, column) {
    const added = [...fragment.children];
    old[old.length - 1].after(fragment);
    dress(added);
    light(added);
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
    // Without results it is an empty page: the list has ended. Something else altogether (a question, a sign-in) says nothing.
    if (!there && !doc.querySelector('#search, #topstuff, #botstuff')) return;
    if (!there || !resultLink(there)) return 'ended';
    const have = new Set([...here.querySelectorAll('a[href] h3, h3 a[href]')].map(title => safeURL(title.closest('a').getAttribute('href'), current)));
    const fragment = document.createDocumentFragment();
    for (const item of there.children) {
      // Boxes that only work with Google's own scripts (questions, more searches) have no title that leads anywhere.
      const address = safeURL(resultLink(item)?.getAttribute('href'), base);
      if (!address || have.has(address)) continue;
      have.add(address);
      copyInto(item, fragment, base, true);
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
    let known;
    for (const here of lists.filter(list => list.worth >= lists[0].worth * .3)) {
      const result = addTo(here, doc, base);
      // The same everywhere (a menu, the forums above): the entries may be in another list.
      if (result === 'known') known = result; else if (result) return result;
    }
    return known;
  }
  function addTo(here, doc, base) {
    const there = listing(doc, here);
    if (!there) return;
    // Entries a script places by hand would land on top of each other.
    if (['absolute', 'fixed'].includes(getComputedStyle(here.items[0]).position)) return;
    const old = [...here.node.children].filter(child => !child.matches(idle)), root = rooted(doc, base);
    const have = new Map(), said = new Map(), texts = new Set();
    for (const text of old.map(words)) said.set(text, (said.get(text) ?? 0) + 1);
    // What several entries here say ("Read more" under a picture) tells none of them apart.
    for (const [text, times] of said) if (times === 1) texts.add(text);
    identities(old, document.baseURI).forEach((name, index) => { if (name) have.set(name, words(old[index])); });
    const members = family(there), parts = groups(members), chosen = members.filter((member, index) => parts ? parts.main.has(index) : member.entry);
    const names = new Map(identities(chosen.map(member => member.node), root).map((name, index) => [chosen[index], name]));
    /** Whether an entry is new here; it is known from now on. */
    const fresh = member => {
      const text = words(member.node), name = names.get(member);
      if (!name && !member.node.querySelector('img')) return false;
      // The same address and other words: two remarks about one book, not one entry twice.
      if (!name || texts.has(text) || (have.has(name) && (name.startsWith('message ') || kindred(have.get(name), text)))) return false;
      have.set(name, text); if (name === text) texts.add(text);
      return true;
    };
    const fragment = document.createDocumentFragment();
    let taken = false, part;
    members.forEach((member, index) => {
      if (parts) {
        if (parts.of[index] !== part) { part = parts.of[index]; taken = fresh(members[parts.of[index]]); }
        if (!taken) return;
      } else if (member.entry) { taken = fresh(member); if (!taken) return; }
      else if (member.often ? !taken : !words(member.node) || said.has(words(member.node))) return;
      copyInto(member.node, fragment, root, true);
    });
    if (![...fragment.children].some(child => child.textContent.trim() || child.querySelector('img'))) return 'known';
    return place(fragment, family(here).map(member => member.node), here.node);
  }
  /** `asks`: the page has a sign-in or a check in it. With the list's entries beside it that is only a box of the website
   *  (forums keep one on every page); without them it is all there is. */
  function appendContent(doc, base, asks) {
    const entries = appendEntries(doc, base);
    if (entries) { byEntries = true; return entries; }
    if (asks) return;
    // Entries came until now, and this page has none: not the next page of the list, whatever it is.
    if (joined && byEntries) return;
    const area = scroller?.deref();
    const nestedSource = area?.id && doc.getElementById(area.id);
    const [selector, region] = getRegion(document);
    const destination = nestedSource?.tagName === area?.tagName && nestedSource ? area : region;
    const source = destination === area ? nestedSource : selector && doc.querySelector(selector);
    if (!source || source.tagName !== destination.tagName) return;
    const section = document.createElement('section');
    section.setAttribute('aria-label', 'Next page');
    for (const child of source.childNodes) copyInto(child, section, rooted(doc, base));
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
    dress([section]);
    if (before.length && !inSight([section], before, destination)) { section.remove(); unseen = true; return; }
    appended = section;
    watchPictures(section);
    return 'added';
  }
  /** The page asks for something this one does not: a password, a code, a check. */
  function questions(doc) {
    const asks = page => !!page.querySelector('input[type=password], input[autocomplete="one-time-code"], [class*="captcha" i], [id*="captcha" i], iframe[src*="captcha" i]');
    return asks(doc) && !asks(document);
  }
  /** The website led somewhere else than the next page: to a sign-in, a check, a question about cookies. */
  function interrupts(base, address) {
    const word = /(?:^|[\/._-])(?:log-?in|sign-?in|sign-?up|register|auth|oauth|sso|challenge|captcha|verify|consent|checkpoint|sorry)(?:[\/._-]|$)/i;
    return base !== address && word.test(new URL(base).pathname) && !word.test(new URL(current).pathname);
  }
  const pageHeight = () => (scroller?.deref() ?? document.scrollingElement ?? document.documentElement).scrollHeight;
  const loaded = () => [...document.images].filter(img => img.complete).length + [...document.querySelectorAll('iframe')].filter(frame => frame.clientHeight > 0).length;
  /** Whether the site is adding entries itself near its end; then this stays out of its way. */
  async function siteLoads(owns) {
    // Settled once for a page: this one adds its pages here, so no later wait is needed.
    if (siteAsked && !siteScrolls) return false;
    siteAsked = true;
    const before = pageHeight(), links = document.links.length, pictures = document.images.length, shown = loaded();
    if (siteScrolls && before > siteHeight + 80) { siteHeight = before; return true; }
    await new Promise(done => setTimeout(done, globalThis.fmPagingPatience ?? 650));
    if (!owns()) return false;
    const after = pageHeight();
    // Pictures and adverts that arrive late make a page longer too; entries bring links or pictures of their own.
    siteScrolls = after > before + 80 && (document.links.length > links + 2 || document.images.length > pictures + 2 || loaded() === shown);
    siteHeight = after;
    return siteScrolls;
  }
  /** A site that changed its address without loading: start over. */
  function sync() {
    const key = globalThis.navigation?.currentEntry?.key;
    if (current === location.href && key === routeKey) return;
    // What the button said was of the page that was here.
    if (lower || joined) { lower = false; post({lower: false, ended: true}); }
    generation++; routeKey = key; active?.abort(); active = undefined; busy = false;
    allowed = false; dismissed = false; restUntil = 0; scroller = undefined;
    current = location.href; next = undefined; failures = 0; joined = 0; chunks.clear(); thumbnails.clear(); guessed.clear();
    appended = undefined; imageGrid?.remove(); imageGrid = undefined; siteScrolls = false; siteAsked = false; siteHeight = 0; asked = undefined; unseen = false; byEntries = false; trouble = false; receipt = undefined;
  }
  /** Whether the overlay button has something to load here. */
  globalThis.fmPagingOffer = () => {
    sync();
    if (allowed || dismissed || busy || failures >= 2 || document.hidden) return false;
    if (moreButton()) return true;
    const address = next === undefined ? nextLink(document, current) : next;
    settled();
    return !!address && (imageSearch(address) || !!getRegion(document)[1]);
  };
  globalThis.fmPagingAllow = async () => {
    sync();
    if (busy) return false;
    allowed = true; dismissed = false;
    // Pressed again: what failed before is tried once more. A website that asked to wait is still waited for.
    failures = 0; answered = false; pressed = true; tried = undefined;
    const owner = generation, delivered = await globalThis.fmNextPage(true);
    if (owner === generation && !delivered && !joined) {
      allowed = false;
      // Never without a word: the page opens on its own, or the button stays and says that nothing came.
      if (!answered) tell({failed: true, retry: true});
    }
    pressed = false;
    return delivered;
  };
  globalThis.fmPagingHide = () => { dismissed = true; };
  /** There is no next page any more: the button goes. */
  const end = () => { next = null; answered = true; receipt = undefined; post({ended: true}); };
  const fail = () => { failures++; trouble = true; };
  /** Says that the page did not join. Pressed, with a page to go to, the browser goes there; not while the website asks to
   *  wait or there is no network. */
  const tell = value => post(pressed && !joined && tried && navigator.onLine !== false && performance.now() >= restUntil ? {...value, address: tried} : value);
  /** With `consent`, only once the overlay button was pressed on this page. */
  globalThis.fmNextPage = async (consent = false) => {
    sync();
    if (busy) return false;
    trouble = false;
    const owner = generation, delivered = await loadNext(consent);
    // Once pages have joined, the button keeps the number of the last one and shows that the next did not come.
    if (!delivered && trouble && joined && owner === generation && !dismissed) { answered = true; post({failed: true}); }
    return delivered;
  };
  /** Whether a pressed button did nothing although the page has a next page of its own: an advert's button, or a menu's. */
  async function idleButton(height) {
    if (!(next === undefined ? nextLink(document, current) : next)) return false;
    const owner = generation, wait = (globalThis.fmPagingPatience ?? 650) * 6;
    busy = true;
    for (let waited = 0; waited < wait; waited += 200) {
      await new Promise(done => setTimeout(done, 200));
      if (owner !== generation) return false;
      if (current !== location.href || pageHeight() > height + 80) { busy = false; return false; }
    }
    busy = false; asked = undefined;
    return wait > 0;
  }
  const breath = () => new Promise(done => setTimeout(done, 0));
  async function loadNext(consent) {
    if (document.hidden || (consent && !allowed)) return false;
    if (failures >= 2 || performance.now() < restUntil) return false;
    const more = moreButton();
    if (more) { const [button, height] = more; clicked.set(button, height); asked = {at: performance.now(), height}; button.click(); if (!(await idleButton(height))) return true; }
    // The website was asked for more a moment ago: its entries are on their way.
    if (asked && performance.now() - asked.at < 6000 && pageHeight() <= asked.height + 80) return false;
    let address = next === undefined ? nextLink(document, current) : next;
    settled();
    if (!address) return false;
    const images = imageSearch(address) && (imageSearch(current) || !!searchNextLink(document, current));
    if (!images && !getRegion(document)[1]) return false;
    busy = true;
    tried = undefined;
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
      if (!images && await siteLoads(owns)) {
        // The website goes on by itself: the button is not needed.
        if (pressed && owns()) { answered = true; post({ended: true}); }
        return false;
      }
      if (!owns()) return false;
      // A site that filled in some pages itself: pass over what is already here.
      for (let hop = 0; hop < 4 && address; hop++) {
        tried ??= address;
        clearTimeout(timeout);
        timeout = setTimeout(() => {
          if (owns()) { note({address: clip(address, 200), error: 'Loading the next page timed out.'}); fail(); }
          controller.abort();
        }, 15000);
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
          next = address; trouble = true; discardBody(response);
          return false;
        }
        const base = safeURL(response.url, current, true);
        if (guessed.has(address) && [404, 410].includes(response.status)) {
          failures = 2; discardBody(response);
          end();
          return false;
        }
        if (!response.ok || !base || base === safeURL(current, current, true) || chunks.has(base) || !/^(text\/html|application\/xhtml\+xml)\b/i.test(response.headers.get('Content-Type') || '')) {
          fail(); discardBody(response); return false;
        }
        // Asked for a page past the end, some websites answer with an earlier one.
        if (base !== address && pageStep(base, current) !== undefined && pageStep(current, base) === undefined) {
          discardBody(response);
          end();
          return false;
        }
        const html = await Promise.race([boundedHTML(response, controller.signal), stopped]);
        if (!owns()) return false;
        if (!html) { fail(); return false; }
        const doc = new DOMParser().parseFromString(html, 'text/html');
        // Reading a long page and putting its entries in place are two pieces of work: the page may move in between.
        await breath();
        if (!owns()) return false;
        settled();
        if (interrupts(base, address)) {
          note({address: clip(base, 200), bytes: html.length, result: 'interrupted'});
          fail(); failures = 2;
          if (!joined) { answered = true; tell({failed: true}); }
          return false;
        }
        wardrobe = doc;
        const before = describe(doc, base);
        const filled = fillGooglePictures(doc, base);
        // A guessed address may only add entries to the page's own list.
        const guess = guessed.has(address);
        const result = images && appendImages(doc, base) ? 'added' : guess ? appendEntries(doc, base) : appendContent(doc, base, questions(doc));
        note({address: clip(base, 200), bytes: html.length, way: images ? 'images' : guess ? 'guess' : 'list', result: result ?? 'nothing', ...before, filled});
        if (result === 'ended') {
          // No more pages: the page keeps its own end, without a link that leads nowhere.
          failures = 0;
          document.querySelector('#pnnext')?.closest('td')?.remove();
          end();
          return false;
        }
        if (guess && result !== 'added') {
          // The guess was wrong: there is nothing more.
          failures = 2;
          end();
          return false;
        }
        if (!result) {
          fail();
          // The page's own links are still there and lead on.
          if (unseen || pressed || failures >= 2) { failures = 2; answered = true; tell({failed: true}); }
          return false;
        }
        chunks.add(safeURL(current, current, true)); chunks.add(address); chunks.add(base);
        next = nextLink(doc, base) ?? null;
        if (result === 'added') {
          failures = 0; siteHeight = pageHeight(); joined++;
          // The browser keeps a button with this page's number: it opens the page on its own.
          const shown = pageNumber(base);
          // `page=1` after a page without a number is the second one.
          if (joined === 1) zeroBased = shown === 1 && !pageNumber(current);
          if (joined === 1) startsAt = pageNumber(current) ?? shownNumber() ?? 1;
          const number = shown === undefined ? startsAt + joined : shown + (zeroBased ? 1 : 0);
          receipt = {joined: number, address: base};
          // The last page: nothing is left to press for.
          if (!next && !moreButton()) receipt.ended = true;
          if (!dismissed) post(receipt);
          return true;
        }
        address = next;
      }
      // Everything of the last page was here already: the list has ended, and the button with it.
      if (!address) { end(); return false; }
      fail();
      return false;
    } catch (error) {
      if (owns()) { note({address: clip(address, 200), error: clip(error?.message ?? error, 200)}); fail(); }
      return false;
    } finally {
      clearTimeout(timeout); controller.signal.removeEventListener('abort', release);
      wardrobe = undefined; settled();
      if (active === controller) { active = undefined; busy = false; }
    }
  }
  globalThis.navigation?.addEventListener?.('currententrychange', sync);
  addEventListener('popstate', sync);
  // Without a network nothing could be loaded: that says nothing about the page.
  addEventListener('online', () => { if (!unseen) failures = 0; });
  addEventListener('pagehide', () => { generation++; active?.abort(); active = undefined; busy = false; });
  const positions = new WeakMap();
  let lastSignal = -Infinity, lower = false;
  const post = value => globalThis.webkit?.messageHandlers.pagination?.postMessage(value);
  // A page back from the back-forward cache starts again for the browser.
  addEventListener('pageshow', event => { if (event.persisted) { lower = false; if (receipt && joined && !dismissed) post(receipt); } });
  // A pager that turns its page in place: the button is asked for again once the page has changed.
  addEventListener('click', event => {
    if (lower && event.target.closest?.('a, button, [role=button], li')) setTimeout(() => { if (lower) post({lower: true}); }, 800);
  }, {capture: true, passive: true});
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
