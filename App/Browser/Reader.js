// Reader extraction for File Manager's browser (A09). The app runs it on demand in an isolated content
// world (`fmReaderExtract(document, location.href)`); Tests/Browser/reader-fuzz.mjs runs it under jsdom.
// Output is rebuilt from an allowlist of tags and attributes, links and pictures absolutized to
// http(s) (pictures also data:image), so the reader page never carries scripts, styles or handlers.
function fmReaderExtract(doc, baseHref) {
  'use strict';
  const OUTPUT_LIMIT = 2 * 1024 * 1024;
  const TEXT_LIMIT = 300 * 1024;
  const NODE_LIMIT = 40000;
  const ATTRS = {
    A: ['href', 'title'], IMG: ['src', 'alt', 'title', 'width', 'height'], TD: ['colspan', 'rowspan'], TH: ['colspan', 'rowspan', 'scope'],
    OL: ['start', 'reversed'], LI: ['value'], Q: ['cite'], BLOCKQUOTE: ['cite'], TIME: ['datetime'], ABBR: ['title']
  };
  const KEEP = new Set(['P', 'BR', 'HR', 'H1', 'H2', 'H3', 'H4', 'H5', 'H6', 'UL', 'OL', 'LI', 'DL', 'DT', 'DD', 'BLOCKQUOTE', 'PRE', 'CODE',
    'EM', 'STRONG', 'B', 'I', 'U', 'S', 'SMALL', 'SUB', 'SUP', 'MARK', 'Q', 'CITE', 'ABBR', 'TIME', 'KBD', 'SAMP', 'VAR',
    'A', 'IMG', 'FIGURE', 'FIGCAPTION', 'TABLE', 'THEAD', 'TBODY', 'TFOOT', 'TR', 'TD', 'TH', 'CAPTION']);
  const DROP = new Set(['SCRIPT', 'STYLE', 'NOSCRIPT', 'IFRAME', 'FRAME', 'OBJECT', 'EMBED', 'FORM', 'BUTTON', 'INPUT', 'SELECT', 'TEXTAREA',
    'NAV', 'ASIDE', 'FOOTER', 'SVG', 'CANVAS', 'TEMPLATE', 'DIALOG', 'AUDIO', 'VIDEO', 'SOURCE', 'TRACK', 'MAP', 'LINK', 'META', 'MENU', 'HEAD', 'TITLE']);
  const NEGATIVE = /comment|meta|footer|footnote|related|share|social|sidebar|sponsor|promo|advert|\bads?\b|ad-|banner|popup|cookie|consent|subscribe|newsletter|\bnav|menu|breadcrumb|widget|outbrain|taboola|recommend|signup|login|masthead|toolbar|modal/i;
  const POSITIVE = /article|body|content|entry|main|post|story|text|blog|prose|hentry/i;

  // Resolve artwork/links like the originating page (including <base href>), but never
  // attribute an article to a different site just because it uses a separate asset host.
  const webURL = value => {
    try { const url = new URL(value); return /^https?:$/.test(url.protocol) ? url : null; }
    catch (_) { return null; }
  };
  const page = webURL(baseHref) || webURL(doc.URL);
  const base = webURL(doc.baseURI) || page;
  const absolute = (value, images) => {
    if (typeof value !== 'string') return null;
    const raw = value.trim();
    if (!raw || raw.length > 8192 && !(images && raw.startsWith('data:image/'))) return null;
    try {
      const url = base ? new URL(raw, base) : new URL(raw);
      if (url.protocol === 'http:' || url.protocol === 'https:') return url.href;
      if (images && url.protocol === 'data:' && /^data:image\/(png|jpe?g|gif|webp|avif)[;,]/i.test(raw) && raw.length <= 4 * 1024 * 1024) return raw;
    } catch (_) {}
    return null;
  };
  const weight = el => {
    const name = ((typeof el.className === 'string' ? el.className : '') + ' ' + (el.id || '')).slice(0, 400);
    let value = 0;
    if (NEGATIVE.test(name)) value -= 25;
    if (POSITIVE.test(name)) value += 25;
    return value;
  };
  const textOf = el => (el && el.textContent ? el.textContent : '').replace(/\s+/g, ' ').trim();
  const linkDensity = el => {
    const total = textOf(el).length;
    if (!total) return 0;
    let links = 0;
    for (const a of el.getElementsByTagName('a')) links += textOf(a).length;
    return Math.min(1, links / total);
  };

  const root = doc.body || doc.documentElement;
  if (!root) return null;

  // Score paragraph-like blocks into their parent and grandparent.
  const scores = new Map();
  const add = (el, amount) => {
    if (!el || el === doc.documentElement) return;
    if (!scores.has(el)) scores.set(el, weight(el) + (el.tagName === 'ARTICLE' ? 30 : el.tagName === 'MAIN' ? 15 : el.tagName === 'SECTION' ? 3 : 0));
    scores.set(el, scores.get(el) + amount);
  };
  let examined = 0;
  for (const el of root.querySelectorAll('p, pre, td, blockquote, li')) {
    if (++examined > NODE_LIMIT) break;
    const text = textOf(el);
    if (text.length < 25) continue;
    const score = 1 + (text.match(/[,،、，]/g) || []).length + Math.min(3, Math.floor(text.length / 100));
    add(el.parentElement, score);
    if (el.parentElement) add(el.parentElement.parentElement, score / 2);
  }
  let best = null, bestScore = 0;
  for (const [el, score] of scores) {
    const adjusted = score * (1 - linkDensity(el));
    if (adjusted > bestScore) { best = el; bestScore = adjusted; }
  }
  if (!best || bestScore < 5) best = root.querySelector('article') || root.querySelector('main') || root.querySelector('[itemprop="articleBody"]') || null;
  if (!best) return null;

  // Siblings that belong to the article.
  const parts = [];
  const parent = best.parentElement;
  const threshold = Math.max(10, bestScore * 0.2);
  for (const sibling of parent ? parent.children : [best]) {
    if (sibling === best) { parts.push(sibling); continue; }
    const score = scores.get(sibling) || 0;
    const text = textOf(sibling);
    if (score * (1 - linkDensity(sibling)) >= threshold) parts.push(sibling);
    else if (sibling.tagName === 'P' && text.length > 80 && linkDensity(sibling) < 0.25) parts.push(sibling);
  }

  // Rebuild from the allowlist.
  const out = doc.implementation.createHTMLDocument('');
  const container = out.createElement('div');
  let budget = NODE_LIMIT;
  const copy = (node, into, depth) => {
    if (budget-- <= 0 || depth > 60) return;
    if (node.nodeType === 3) { into.appendChild(out.createTextNode(node.nodeValue)); return; }
    if (node.nodeType !== 1) return;
    const tag = node.tagName.toUpperCase();
    if (DROP.has(tag)) return;
    if (node.hidden || node.getAttribute('aria-hidden') === 'true') return;
    const style = node.getAttribute('style') || '';
    if (/display\s*:\s*none|visibility\s*:\s*hidden/i.test(style)) return;
    // Clutter inside the article: small link-heavy or negatively named blocks.
    if (depth > 0 && (!KEEP.has(tag) || tag === 'UL' || tag === 'OL')) {
      const text = textOf(node);
      if (weight(node) < 0 && text.length < 600) return;
      if (text.length < 200 && linkDensity(node) > 0.5 && !node.querySelector('img')) return;
    }
    let target = into;
    if (KEEP.has(tag)) {
      const el = out.createElement(tag);
      for (const name of ATTRS[tag] || []) {
        let value = node.getAttribute(name);
        if (tag === 'IMG' && name === 'src') {
          value = node.getAttribute('data-src') || node.getAttribute('data-original') || node.getAttribute('data-lazy-src') || node.currentSrc || value;
          if (!value && node.getAttribute('srcset')) value = node.getAttribute('srcset').split(',')[0].trim().split(/\s+/)[0];
          value = absolute(value, true);
          if (!value) return;
        } else if (name === 'href' || name === 'cite') {
          value = absolute(value, false);
        } else if (value !== null) {
          value = String(value).slice(0, name === 'alt' || name === 'title' ? 400 : 16);
          if ((name === 'width' || name === 'height' || name === 'colspan' || name === 'rowspan' || name === 'start' || name === 'value') && !/^\d{1,5}$/.test(value)) value = null;
        }
        if (value !== null && value !== undefined) el.setAttribute(name, value);
      }
      into.appendChild(el);
      target = el;
      if (tag === 'IMG' || tag === 'BR' || tag === 'HR') return;
    }
    for (const child of Array.from(node.childNodes)) copy(child, target, depth + 1);
  };
  for (const part of parts) copy(part, container, 0);
  // Empty wrappers left behind.
  for (const el of Array.from(container.querySelectorAll('p, li, figure, blockquote, a'))) {
    if (!el.textContent.trim() && !el.querySelector('img')) el.remove();
  }
  let html = container.innerHTML;
  if (html.length > OUTPUT_LIMIT) html = html.slice(0, OUTPUT_LIMIT).replace(/<[^>]*$/, '');
  const text = textOf(container).slice(0, TEXT_LIMIT);
  if (text.length < 140) return null;

  const meta = name => {
    const el = doc.querySelector('meta[property="' + name + '"], meta[name="' + name + '"]');
    const value = el && el.getAttribute('content');
    return value ? String(value).replace(/\s+/g, ' ').trim().slice(0, 400) : '';
  };
  const heading = doc.querySelector('h1');
  const title = meta('og:title') || (heading && textOf(heading).slice(0, 400)) || String(doc.title || '').trim().slice(0, 400);
  const bylineNode = doc.querySelector('[rel="author"], [itemprop="author"], .byline, .author');
  const byline = meta('author') || (bylineNode ? textOf(bylineNode).slice(0, 200) : '');
  const site = meta('og:site_name') || (page ? page.hostname : '');
  const html5 = doc.documentElement;
  const lang = html5 && html5.getAttribute('lang') ? html5.getAttribute('lang').slice(0, 35) : '';
  const dir = html5 && html5.getAttribute('dir') === 'rtl' ? 'rtl' : 'ltr';
  // When it was published, and the picture the page names for itself.
  const stated = meta('article:published_time') || meta('datePublished') || meta('date')
    || (doc.querySelector('[itemprop="datePublished"]') || { getAttribute: () => '' }).getAttribute('content')
    || (doc.querySelector('[itemprop="datePublished"][datetime], article time[datetime], time[pubdate]') || { getAttribute: () => '' }).getAttribute('datetime')
    || (Array.from(doc.querySelectorAll('script[type="application/ld+json"]')).slice(0, 12).map(e => /"datePublished"\s*:\s*"([^"]{4,40})"/.exec(e.textContent.slice(0, 262144))).find(Boolean) || [])[1] || '';
  const time = Date.parse(String(stated).slice(0, 40)), published = Number.isFinite(time) ? time / 1000 : 0;
  const picture = absolute(meta('og:image') || meta('twitter:image'), false) || '';
  return { title, byline, site, html, text, lang, dir, published, picture };
}

if (typeof module !== 'undefined') module.exports = { fmReaderExtract };
