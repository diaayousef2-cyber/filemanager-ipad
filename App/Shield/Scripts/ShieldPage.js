// File Manager shield page script. Runs at document start in every frame, in the app's own isolated
// JavaScript world: page scripts can neither see nor patch it, and only this world can message the app.
// It reports trusted taps (so the app can tell real pop-ups from ad scripts), defuses invisible
// click-jacking layers, stops tiny or hidden autoplaying ads, applies procedural cosmetic filters
// and drives the "Hide Elements" picker. Configuration is appended by the app as one JSON object.
(function (config) {
  'use strict';
  if (window.__fmShield) return;
  const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.shield;
  const post = message => { try { if (handler) handler.postMessage(message); } catch (_) {} };
  const options = config && typeof config === 'object' ? config : {};
  const top = window === window.top;
  let lastActivation = -1e9;
  let pending = null; // the press being tracked: { overlay, x, y, defuse }
  const defused = new WeakSet();

  // MARK: Geometry and element tests

  function viewportArea() { return Math.max(1, innerWidth * innerHeight); }

  function coverage(rect) {
    const width = Math.max(0, Math.min(rect.right, innerWidth) - Math.max(rect.left, 0));
    const height = Math.max(0, Math.min(rect.bottom, innerHeight) - Math.max(rect.top, 0));
    return (width * height) / viewportArea();
  }

  function zIndex(style) { const value = parseInt(style.zIndex, 10); return Number.isFinite(value) ? value : 0; }

  function transparent(color) {
    if (!color || color === 'transparent') return true;
    const match = /rgba?\(([^)]+)\)/.exec(color);
    if (!match) return false;
    const parts = match[1].split(/[ ,\/]+/).filter(Boolean);
    return parts.length >= 4 && parseFloat(parts[3]) < 0.1;
  }

  // Nothing a person could mean to tap: no text, media, controls or visible background.
  function visuallyEmpty(element, style) {
    if (!transparent(style.backgroundColor) || (style.backgroundImage && style.backgroundImage !== 'none')) return false;
    if (element.querySelector('img,video,canvas,iframe,svg,input,button,select,textarea,picture,object,embed')) return false;
    const text = (element.textContent || '').trim();
    return text.length < 2;
  }

  /// A layer placed over most of the page to catch taps: invisible, or empty, high and wide.
  function overlayFor(target) {
    let node = target instanceof Element ? target : null;
    for (let depth = 0; node && depth < 8 && node !== document.documentElement && node !== document.body; depth++, node = node.parentElement) {
      let style;
      try { style = getComputedStyle(node); } catch (_) { return null; }
      const rect = node.getBoundingClientRect();
      const covered = coverage(rect);
      const positioned = style.position === 'fixed' || (style.position === 'absolute' && (node.parentElement === document.body || node.parentElement === document.documentElement));
      if (parseFloat(style.opacity) < 0.1 && covered >= 0.25 && zIndex(style) >= 10) return node;
      if (positioned && covered >= 0.6 && zIndex(style) >= 100 && visuallyEmpty(node, style)) return node;
    }
    return null;
  }

  function interactive(target) {
    return !!(target && target.closest && target.closest(
      'a[href],button,input:not([type=hidden]),select,textarea,summary,label,[role=button],[role=link],[role=menuitem],[role=tab],[role=checkbox],[role=switch],[contenteditable=""],[contenteditable=true]'));
  }

  function linkFor(target) {
    const anchor = target && target.closest ? target.closest('a[href]') : null;
    if (!anchor) return null;
    try {
      const url = new URL(anchor.href, document.baseURI);
      return /^https?:$/.test(url.protocol) ? url.href : null;
    } catch (_) { return null; }
  }

  function onMedia(target, x, y) {
    if (!(target instanceof Element)) return false;
    if (target.closest('video,audio')) return true;
    if (target.closest('[class*="player" i],[id*="player" i],[class*="vjs-" i],[class*="jwplayer" i],[class*="plyr" i],[class*="video-js" i]')) return true;
    const videos = document.getElementsByTagName('video');
    for (let i = 0; i < Math.min(videos.length, 24); i++) {
      const rect = videos[i].getBoundingClientRect();
      if (rect.width > 40 && x >= rect.left && x <= rect.right && y >= rect.top && y <= rect.bottom) return true;
    }
    return false;
  }

  // MARK: Activation tracking and overlay defusal

  function press(event) {
    if (!event.isTrusted || zapper.active) return;
    const now = performance.now();
    const point = event.touches && event.touches[0] ? event.touches[0] : event;
    const x = point.clientX || 0, y = point.clientY || 0;
    // One tap arrives as touchstart, pointerdown and mousedown at one point: report it once.
    if (!pending || now - pending.time > 400 || Math.abs(x - pending.x) > 12 || Math.abs(y - pending.y) > 12) {
      const target = event.composedPath ? event.composedPath()[0] : event.target;
      const overlay = overlayFor(target);
      pending = { overlay, x, y, time: now };
      post({ type: 'activation', interactive: interactive(target), overlay: !!overlay, media: onMedia(target, x, y), link: linkFor(target) });
    }
    lastActivation = now;
    if (pending.overlay && options.defuse !== false) event.stopImmediatePropagation();
  }

  function keyPress(event) {
    if (!event.isTrusted || (event.key !== 'Enter' && event.key !== ' ')) return;
    lastActivation = performance.now();
    const target = event.target;
    post({ type: 'activation', interactive: interactive(target), overlay: false, media: onMedia(target, -1, -1), link: linkFor(target) });
  }

  // Passes the tap to what the person could actually see under a defused layer.
  function forward(layer, x, y) {
    if (!defused.has(layer)) {
      defused.add(layer);
      try { layer.style.setProperty('pointer-events', 'none', 'important'); } catch (_) {}
      post({ type: 'defused' });
    }
    let under = null;
    try {
      for (const element of document.elementsFromPoint(x, y)) {
        if (element === layer || layer.contains(element) || element === document.documentElement || element === document.body) continue;
        under = element; break;
      }
    } catch (_) {}
    if (under && typeof under.click === 'function') { try { under.click(); } catch (_) {} }
  }

  // The end of a press: refresh the tap time (pop-ups open from click handlers, which can come long after
  // touch-down), and keep the rest of a press on a defused layer away from page listeners.
  function follow(event) {
    if (!event.isTrusted || zapper.active) return;
    if (event.type === 'click' || event.type === 'pointerup' || event.type === 'touchend') {
      lastActivation = performance.now();
      if (pending) post({ type: 'tap' });
    }
    if (!pending || !pending.overlay || options.defuse === false) return;
    event.stopImmediatePropagation();
    // iOS fires click only on clickable elements, so act when the finger lifts.
    if (event.type === 'pointerup' || event.type === 'touchend' || event.type === 'click') {
      if (event.type === 'click') event.preventDefault();
      if (!pending.forwarded) {
        pending.forwarded = true;
        const point = event.changedTouches && event.changedTouches[0] ? event.changedTouches[0] : event;
        forward(pending.overlay, point.clientX || pending.x, point.clientY || pending.y);
      }
    }
  }

  for (const type of ['pointerdown', 'touchstart', 'mousedown']) window.addEventListener(type, press, { capture: true, passive: false });
  for (const type of ['pointerup', 'touchend', 'mouseup', 'click', 'auxclick', 'dblclick']) window.addEventListener(type, follow, { capture: true, passive: false });
  window.addEventListener('keydown', keyPress, true);

  // MARK: Autoplaying ads

  document.addEventListener('play', event => {
    const media = event.target;
    if (options.autoplay === false || !(media instanceof HTMLMediaElement) || !event.isTrusted) return;
    if (performance.now() - lastActivation < 1500 || media.muted || media.volume === 0) return;
    const rect = media.getBoundingClientRect();
    const tiny = rect.width * rect.height < 320 * 180 || innerWidth * innerHeight < 400 * 225;
    const hidden = rect.bottom <= 0 || rect.right <= 0 || rect.top >= innerHeight || rect.left >= innerWidth || rect.width < 2 || rect.height < 2;
    if (!tiny && !hidden) return;
    try { media.pause(); media.muted = true; } catch (_) {}
    post({ type: 'autoplay' });
  }, true);

  // MARK: Generic element hiding by class and id names
  // Lists hide thousands of `.class` and `#id` selectors on every site. Instead of making WebKit parse all
  // of them for each document, this reports the names the page actually uses; the app answers with the
  // few selectors that name them, applied through one stylesheet the page's DOM never sees.

  const sentNames = new Set();
  // Elements added to the page are scanned with their subtrees; a class or id change only needs the element
  // itself (pages toggle classes on <body> while scrolling). Sets keep repeated changes to one scan per flush.
  let deepRoots = new Set(), changedElements = new Set(), nameTimer = 0, sheet = null;

  function visit(element, names) {
    if (sentNames.size >= 30000) return;
    if (element.id && typeof element.id === 'string') {
      const name = '#' + element.id;
      if (!sentNames.has(name)) { sentNames.add(name); names.push(name); }
    }
    const list = element.classList;
    if (list) for (let i = 0; i < list.length; i++) {
      const name = '.' + list[i];
      if (!sentNames.has(name)) { sentNames.add(name); names.push(name); }
    }
  }

  function collectNames(root, names) {
    if (root.nodeType === 1) visit(root, names);
    if (root.querySelectorAll) {
      const nodes = root.querySelectorAll('[id],[class]');
      for (let i = 0; i < nodes.length && i < 20000 && sentNames.size < 30000; i++) visit(nodes[i], names);
    }
  }

  /// Whether an ancestor is scanned anyway: the parser reports every element it adds, each inside the last.
  function within(node, roots) {
    for (let at = node.parentNode, depth = 0; at && depth < 64; at = at.parentNode, depth++) if (roots.has(at)) return true;
    return false;
  }

  function flushNames() {
    nameTimer = 0;
    const names = [], roots = deepRoots, changed = changedElements;
    deepRoots = new Set(); changedElements = new Set();
    for (const root of roots) if (root.isConnected && !within(root, roots)) collectNames(root, names);
    for (const element of changed) if (element.isConnected && !roots.has(element)) visit(element, names);
    for (let i = 0; i < names.length; i += 2000) post({ type: 'names', names: names.slice(i, i + 2000) });
  }

  function queueNames(node, deep) {
    if (sentNames.size >= 30000) return;
    if (deep) {
      deepRoots.add(node);
      if (deepRoots.size > 256) deepRoots = new Set([document.documentElement]);
    } else if (changedElements.size < 4096) changedElements.add(node);
    else deepRoots.add(document.documentElement);
    if (!nameTimer) nameTimer = setTimeout(flushNames, sentNames.size === 0 ? 0 : 80);
  }

  // Detectors add an empty element named like an ad and look whether it was hidden. Such bait is out of sight
  // already (far off the page, or a pixel high), and an ad slot without anything in it shows nothing, so
  // neither is hidden: there is nothing to detect, and nothing to see.
  const offPage = [];
  for (const side of ['left', 'top']) for (const gap of ['', ' ']) for (const far of ['-9', '-1', '-5']) offPage.push('[style*="position"][style*="' + side + ':' + gap + far + '" i]');
  for (const side of ['height', 'width']) for (const gap of ['', ' ']) for (const size of ['0;', '0px', '1px', '2px']) for (const start of ['^="', '*=";', '*="; ', '*=" '])
    offPage.push('[style' + start + side + ':' + gap + size + '" i]');
  const spare = ':not(' + offPage.join(',') + ')';
  const baitName = /(?:^|[.#])(?:adsbox|ad-?sense|ads?-?box|adblock|pub_\d+x\d+m?|text-?_?ads?(?:-links)?|ad-?_?text|ad-?_?placement|ad-?_?banner|banner-?_?ads?|adbadge|bannerad|sponsors?|afs_ads|ads?|advert|advertisement|google-ad|ad-?_?unit|ad-?_?zone|ad-?_?container)(?=$|[.#:])/i;
  const filled = ':has(iframe,img,ins,a,video,object,embed,canvas,svg,script,div,span,picture)';
  const careful = selector => selector + spare + (baitName.test(selector) ? filled : '');

  /// Hides what lists name. `exact` selectors (the person's, a site's own) are used as they are.
  function hideSelectors(list, exact) {
    if (!Array.isArray(list)) return 0;
    try {
      if (!sheet) sheet = new CSSStyleSheet();
      // Pages may replace the adopted list; put the sheet back when they do.
      if (!document.adoptedStyleSheets.includes(sheet)) document.adoptedStyleSheets = [...document.adoptedStyleSheets, sheet];
    } catch (_) { return 0; }
    let added = 0;
    for (const selector of list.slice(0, 5000)) {
      if (typeof selector !== 'string') continue;
      try { sheet.insertRule((exact === true ? selector : careful(selector)) + '{display:none!important}', sheet.cssRules.length); added++; } catch (_) {}
    }
    return added;
  }

  if (Array.isArray(options.hidden) && options.hidden.length > 0) hideSelectors(options.hidden, true);

  // Styles lists give a site's own elements (`:style(…)`): mostly scrolling and blur that walls take away.
  if (top && Array.isArray(options.styles) && options.styles.length > 0) {
    hideSelectors([], true);
    for (const [selector, style] of options.styles.slice(0, 512)) {
      if (typeof selector !== 'string' || typeof style !== 'string' || /[{}@\\]|url\(|expression/i.test(style)) continue;
      try { sheet.insertRule(selector + '{' + style + '}', sheet.cssRules.length); } catch (_) {}
    }
  }

  // MARK: Elements shown again
  // List selectors a person showed on this page carry `:not(:root[data-fm-show~="key"] *)` in WebKit's rules;
  // the keys go on <html> before the page renders, and come back if the page clears them.
  const showKeys = Array.isArray(options.show) ? options.show.filter(key => typeof key === 'string' && /^s[0-9a-z]{1,16}$/.test(key)).join(' ') : '';
  if (showKeys) {
    const root = document.documentElement;
    const mark = () => { if (root.getAttribute('data-fm-show') !== showKeys) root.setAttribute('data-fm-show', showKeys); };
    mark();
    new MutationObserver(mark).observe(root, { attributes: true, attributeFilter: ['data-fm-show'] });
  }

  if (options.generic) {
    new MutationObserver(records => {
      for (const record of records) {
        if (record.type === 'attributes') queueNames(record.target, false);
        else for (const node of record.addedNodes) if (node.nodeType === 1) queueNames(node, true);
      }
    }).observe(document, { childList: true, subtree: true, attributes: true, attributeFilter: ['class', 'id'] });
    document.addEventListener('DOMContentLoaded', () => queueNames(document.documentElement, true), { once: true });
  }

  // MARK: Procedural cosmetic filters (main frame)

  const procedural = top && Array.isArray(options.procedural) ? options.procedural.slice(0, 256) : [];
  const operators = ['has-text', 'upward', 'remove', 'min-text-length', 'matches-css', 'matches-css-before', 'matches-css-after', 'matches-attr',
    'matches-path', 'matches-media', 'others', 'xpath', 'watch-attr', 'style', 'remove-attr', 'remove-class'];
  const actions = new Set(['remove', 'style', 'remove-attr', 'remove-class']);

  function textTest(raw) {
    const regex = /^\/(.+)\/([imsu]*)$/.exec(raw);
    if (regex) { try { const pattern = new RegExp(regex[1], regex[2]); return value => pattern.test(value); } catch (_) { return null; } }
    return value => value.includes(raw);
  }

  // "base:op(arg):op(arg)" → { base, steps }; plain CSS is { base, steps: [] }; null when not supported.
  function parseProcedural(text) {
    if (typeof text !== 'string') return null;
    let index = 0, base = '', steps = [];
    let firstOperator = -1;
    for (const name of operators) {
      const at = text.indexOf(':' + name + '(');
      if (at !== -1 && (firstOperator === -1 || at < firstOperator)) firstOperator = at;
    }
    if (firstOperator === -1) { base = text.trim(); return base ? { base, steps } : null; }
    base = text.slice(0, firstOperator).trim();
    index = firstOperator;
    while (index < text.length) {
      if (text[index] !== ':') return null;
      const open = text.indexOf('(', index);
      if (open === -1) return null;
      const name = text.slice(index + 1, open);
      if (!operators.includes(name)) return null;
      let depth = 0, close = -1;
      for (let i = open; i < text.length; i++) {
        if (text[i] === '\\') { i++; continue; }
        if (text[i] === '(') depth++;
        else if (text[i] === ')' && --depth === 0) { close = i; break; }
      }
      if (close === -1) return null;
      steps.push({ name, argument: text.slice(open + 1, close).trim() });
      index = close + 1;
    }
    return { base, steps };
  }

  function apply(nodes, step) {
    const output = [];
    switch (step.name) {
      case 'has-text': {
        const test = textTest(step.argument);
        if (!test) return [];
        for (const node of nodes) if (test(node.textContent || '')) output.push(node);
        return output;
      }
      case 'min-text-length': {
        const length = parseInt(step.argument, 10) || 0;
        for (const node of nodes) if ((node.textContent || '').length >= length) output.push(node);
        return output;
      }
      case 'upward': {
        const count = /^\d+$/.test(step.argument) ? Math.min(256, parseInt(step.argument, 10)) : 0;
        for (const node of nodes) {
          let current = node;
          if (count > 0) { for (let i = 0; i < count && current; i++) current = current.parentElement; }
          else { try { current = node.parentElement && node.parentElement.closest(step.argument); } catch (_) { current = null; } }
          if (current && current !== document.documentElement && current !== document.body) output.push(current);
        }
        return output;
      }
      case 'matches-css': case 'matches-css-before': case 'matches-css-after': {
        const pseudo = step.name === 'matches-css' ? null : step.name.replace('matches-css-', '::');
        const colon = step.argument.indexOf(':');
        if (colon <= 0) return [];
        const property = step.argument.slice(0, colon).trim(), test = textTest(step.argument.slice(colon + 1).trim());
        if (!test) return [];
        for (const node of nodes) { try { if (test(getComputedStyle(node, pseudo).getPropertyValue(property))) output.push(node); } catch (_) {} }
        return output;
      }
      case 'matches-attr': {
        const match = /^"?([^"=]+)"?(?:="?(.*?)"?)?$/.exec(step.argument);
        if (!match) return [];
        const name = textTest(match[1]), value = match[2] === undefined ? null : textTest(match[2]);
        if (!name) return [];
        for (const node of nodes) {
          for (const attribute of node.attributes || []) {
            if (name(attribute.name) && (!value || value(attribute.value))) { output.push(node); break; }
          }
        }
        return output;
      }
      case 'matches-path': { const test = textTest(step.argument); return test && test(location.pathname + location.search) ? nodes : []; }
      case 'matches-media': return matchMedia(step.argument).matches ? nodes : [];
      case 'others': {
        // Everything beside the element and its ancestors.
        const keep = new Set();
        for (const node of nodes) for (let at = node; at && at !== document.documentElement; at = at.parentElement) keep.add(at);
        const others = new Set();
        for (const node of keep) { const parent = node.parentElement; if (parent && node !== document.body) for (const child of parent.children) if (!keep.has(child) && !child.matches('script,style,link')) others.add(child); }
        return Array.from(others);
      }
      case 'xpath': {
        const found = new Set();
        for (const node of nodes) {
          try { const result = document.evaluate(step.argument, node, null, XPathResult.UNORDERED_NODE_SNAPSHOT_TYPE, null); for (let i = 0; i < Math.min(2000, result.snapshotLength); i++) if (result.snapshotItem(i).nodeType === 1) found.add(result.snapshotItem(i)); } catch (_) {}
        }
        return Array.from(found);
      }
      case 'watch-attr': return nodes;
      default: return actions.has(step.name) ? nodes : [];
    }
  }

  const compiled = procedural.map(parseProcedural).filter(Boolean);
  const watchesAttributes = compiled.some(rule => rule.steps.some(step => step.name === 'remove-attr' || step.name === 'remove-class' || step.name === 'watch-attr'));
  const hiddenNodes = new WeakSet();
  let hiddenCount = 0, reported = 0, runs = 0, scheduled = false;

  function change(node, action) {
    const quoted = /^"(.*)"$|^'(.*)'$/.exec(action.argument), name = quoted ? quoted[1] || quoted[2] || '' : action.argument;
    if (action.name === 'style') {
      if (hiddenNodes.has(node) || /[{}@\\]|url\(/i.test(action.argument)) return;
      hiddenNodes.add(node);
      for (const part of action.argument.split(';')) { const [property, value] = part.split(/:(.*)/s); if (value) node.style.setProperty(property.trim(), value.replace(/!\s*important/i, '').trim(), /!\s*important/i.test(value) ? 'important' : ''); }
      return;
    }
    const test = /^\/.+\/[a-z]*$/.test(name) ? textTest(name) : value => value === name;
    if (!test) return;
    if (action.name === 'remove-attr') { for (const attribute of Array.from(node.attributes)) if (test(attribute.name)) node.removeAttribute(attribute.name); }
    else for (const item of Array.from(node.classList)) if (test(item)) node.classList.remove(item);
  }

  function runProcedural() {
    scheduled = false;
    runs++;
    for (const rule of compiled) {
      let nodes;
      try { nodes = !rule.base && rule.steps[0] && rule.steps[0].name === 'xpath' ? [document] : Array.from(document.querySelectorAll(rule.base || '*')).slice(0, 2000); } catch (_) { continue; }
      for (const step of rule.steps) { if (nodes.length === 0) break; nodes = apply(nodes, step); }
      const action = rule.steps.find(step => actions.has(step.name)), remove = action && action.name === 'remove';
      if (action && !remove) { for (const node of nodes) { try { change(node, action); } catch (_) {} } continue; }
      for (const node of nodes) {
        if (hiddenNodes.has(node)) continue;
        hiddenNodes.add(node);
        hiddenCount++;
        if (remove) { try { node.remove(); } catch (_) {} }
        else { try { node.style.setProperty('display', 'none', 'important'); } catch (_) {} }
      }
    }
    if (hiddenCount !== reported) { reported = hiddenCount; post({ type: 'hidden', count: hiddenCount }); }
  }

  function scheduleProcedural() {
    if (scheduled || compiled.length === 0) return;
    scheduled = true;
    // Back off on busy pages: at most a few runs a second, fewer as the page keeps changing.
    setTimeout(runProcedural, runs < 20 ? 120 : 1000);
  }

  if (compiled.length > 0) {
    const start = () => {
      runProcedural();
      new MutationObserver(scheduleProcedural).observe(document.documentElement, { childList: true, subtree: true, characterData: true, ...(watchesAttributes ? { attributes: true, attributeFilter: ['class', 'style', 'id', 'hidden'] } : {}) });
    };
    if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', start, { once: true }); else start();
  }

  // MARK: Element picker ("Hide Elements")

  const zapper = { active: false, host: null, box: null, label: null, selected: null, trail: [], frame: 0 };

  function stableName(value) {
    return typeof value === 'string' && /^[A-Za-z_][\w-]{0,47}$/.test(value) && !/\d{4,}/.test(value)
      && !/^(?:css|sc|jsx|emotion|svelte)-[A-Za-z0-9]+$/.test(value) && !/[0-9a-f]{8,}/i.test(value);
  }

  function selectorFor(element) {
    if (element.id && stableName(element.id)) {
      const single = '#' + CSS.escape(element.id);
      try { if (document.querySelectorAll(single).length === 1) return single; } catch (_) {}
    }
    const parts = [];
    let node = element;
    while (node && node !== document.body && node !== document.documentElement && parts.length < 6) {
      let part = node.localName;
      if (node.id && stableName(node.id)) { parts.unshift('#' + CSS.escape(node.id)); break; }
      const classes = Array.from(node.classList).filter(stableName).slice(0, 3);
      part += classes.map(name => '.' + CSS.escape(name)).join('');
      const parent = node.parentElement;
      if (parent) {
        const same = Array.from(parent.children).filter(child => child.localName === node.localName && classes.every(name => child.classList.contains(name)));
        if (same.length > 1) part += ':nth-of-type(' + (Array.from(parent.children).filter(child => child.localName === node.localName).indexOf(node) + 1) + ')';
      }
      parts.unshift(part);
      const candidate = parts.join(' > ');
      try { if (document.querySelectorAll(candidate).length === 1) return candidate; } catch (_) {}
      node = parent;
    }
    const selector = parts.join(' > ');
    try { return Array.from(document.querySelectorAll(selector)).includes(element) ? selector : null; } catch (_) { return null; }
  }

  function describe(element) {
    const rect = element.getBoundingClientRect();
    let name = element.localName;
    if (element.id) name += '#' + element.id.slice(0, 24);
    else if (element.classList.length) name += '.' + String(element.classList[0]).slice(0, 24);
    return name + ' · ' + Math.round(rect.width) + '×' + Math.round(rect.height);
  }

  function drawZapper() {
    zapper.frame = 0;
    if (!zapper.active || !zapper.box) return;
    const element = zapper.selected;
    if (!element || !element.isConnected) { zapper.box.style.display = 'none'; return; }
    const rect = element.getBoundingClientRect();
    Object.assign(zapper.box.style, { display: 'block', left: rect.left + 'px', top: rect.top + 'px', width: rect.width + 'px', height: rect.height + 'px' });
  }

  function redraw() { if (!zapper.frame) zapper.frame = requestAnimationFrame(drawZapper); }

  function select(element, resetTrail) {
    if (!element || element === document.documentElement || element === document.body || element === zapper.host) return;
    if (resetTrail) zapper.trail = [];
    zapper.selected = element;
    redraw();
    const selector = selectorFor(element);
    let count = 0;
    try { count = selector ? document.querySelectorAll(selector).length : 0; } catch (_) {}
    post({ type: 'zapper', selector, label: describe(element), count });
  }

  function zapperPress(event) {
    if (!zapper.active || !event.isTrusted) return;
    event.stopImmediatePropagation();
    // Cancelling touchstart or pointerdown would also cancel the rest of the press.
    if (event.type !== 'touchstart' && event.type !== 'pointerdown') event.preventDefault();
    // Select when the finger lifts: iOS fires click only on clickable elements.
    if (event.type !== 'pointerup') return;
    let target = null;
    try {
      for (const element of document.elementsFromPoint(event.clientX, event.clientY)) {
        if (element === zapper.host || element === document.documentElement || element === document.body) continue;
        target = element; break;
      }
    } catch (_) {}
    select(target, true);
  }

  function startZapper() {
    if (zapper.active || !top || !document.documentElement) return false;
    zapper.active = true;
    zapper.host = document.createElement('fm-shield-picker');
    const root = zapper.host.attachShadow({ mode: 'closed' });
    zapper.box = document.createElement('div');
    zapper.box.style.cssText = 'position:fixed;display:none;pointer-events:none;z-index:2147483647;box-sizing:border-box;' +
      'border:2px solid rgb(88,86,214);border-radius:6px;background:rgba(88,86,214,0.16)';
    root.appendChild(zapper.box);
    zapper.host.style.cssText = 'all:initial;position:fixed;inset:0;pointer-events:none;z-index:2147483647';
    document.documentElement.appendChild(zapper.host);
    for (const type of ['pointerdown', 'pointerup', 'mousedown', 'mouseup', 'touchstart', 'touchend', 'click']) window.addEventListener(type, zapperPress, { capture: true, passive: false });
    window.addEventListener('scroll', redraw, true);
    window.addEventListener('resize', redraw);
    return true;
  }

  function stopZapper() {
    if (!zapper.active) return;
    zapper.active = false;
    for (const type of ['pointerdown', 'pointerup', 'mousedown', 'mouseup', 'touchstart', 'touchend', 'click']) window.removeEventListener(type, zapperPress, { capture: true });
    window.removeEventListener('scroll', redraw, true);
    window.removeEventListener('resize', redraw);
    if (zapper.host) zapper.host.remove();
    zapper.host = zapper.box = zapper.selected = null;
    zapper.trail = [];
  }

  function hideSelected(selector) {
    let nodes = [];
    try { nodes = Array.from(document.querySelectorAll(selector)); } catch (_) { return 0; }
    for (const node of nodes) { try { node.style.setProperty('display', 'none', 'important'); } catch (_) {} }
    zapper.selected = null;
    redraw();
    return nodes.length;
  }

  // MARK: Anti-adblock walls (main frame)
  // A wall is a positioned layer over the middle of the page whose text asks to disable the ad blocker,
  // usually with a backdrop and scrolling locked. It is reported once; removing it takes the layer, its
  // backdrop, scroll locks and blur away.

  const wallOptions = options.wall && typeof options.wall === 'object' ? options.wall : {};
  const wallText = new RegExp([
    '\\bad[\\s-]?block', '\\bads?[\\s-]blocker', '\\bdisable (?:your |the )?(?:ad|content)', 'whitelist (?:us|this|our)', 'allow ?list (?:us|this|our)',
    'turn off (?:your |the )?ad', 'pause (?:your |the )?ad', 'bloqueur de pub', 'bloqueur d.annonces', 'werbe-?blocker', 'bloqueador de anuncios',
    'blocco degli annunci', 'blocco pubblicit', 'блокировщик рекламы', 'reklam engelleyici', 'مانع الإعلانات', 'مانع الاعلانات',
    'حاجب الإعلانات', 'حاجب الاعلانات', 'حجب الإعلانات', 'حجب الاعلانات', 'تعطيل (?:مانع|حاجب)', 'desactiv\\w* (?:tu|el|su) bloqueador', 'bloqueador de (?:publicidad|an[uú]ncios)',
    'reklamblock', 'annonsblock', 'blokowani[ea] reklam', '広告ブロック', '广告(?:拦截|屏蔽)', '廣告(?:攔截|封鎖)', '광고 ?차단', '\\ballow ads (?:on|to)', 'advertising blocker'
  ].join('|'), 'i');
  let wall = null, wallReported = false, wallChecks = 0;

  function positioned(style) { return style.position === 'fixed' || style.position === 'absolute' || style.position === 'sticky'; }

  /// The page itself in a positioned box, far too much for a wall: found out without laying all of its text out.
  function holdsMuch(node) {
    const walker = document.createTreeWalker(node, NodeFilter.SHOW_TEXT);
    for (let length = 0, seen = 0; walker.nextNode();) if ((length += walker.currentNode.data.length) > 40000 || ++seen > 3000) return true;
    return false;
  }

  function findWall() {
    if (!top || !document.body) return null;
    let stack = [];
    try { stack = document.elementsFromPoint(innerWidth / 2, innerHeight / 2); } catch (_) { return null; }
    const looked = new Set(); // What lies in the middle mostly has the same elements around it.
    for (const hit of stack.slice(0, 12)) {
      let node = hit;
      for (let depth = 0; node && depth < 8 && node !== document.body && node !== document.documentElement; depth++, node = node.parentElement) {
        if (node === zapper.host) break;
        if (looked.has(node)) continue;
        looked.add(node);
        let style;
        try { style = getComputedStyle(node); } catch (_) { break; }
        if (!positioned(style) || style.display === 'none' || style.visibility === 'hidden') continue;
        if (coverage(node.getBoundingClientRect()) < 0.2 || holdsMuch(node)) continue;
        const text = (node.innerText || node.textContent || '') + (node.shadowRoot ? node.shadowRoot.textContent : '');
        if (text.length > 6000 || text.length < 12) continue;
        if (wallText.test(text)) return node;
      }
    }
    return null;
  }

  function unlockPage() {
    for (const element of [document.documentElement, document.body]) {
      if (!element) continue;
      try {
        const style = getComputedStyle(element);
        if (style.overflow === 'hidden' || style.overflowY === 'hidden') element.style.setProperty('overflow', 'auto', 'important');
        if (element === document.body && style.position === 'fixed') element.style.setProperty('position', 'static', 'important');
      } catch (_) {}
    }
    for (const element of Array.from(document.body ? document.body.children : []).slice(0, 64)) {
      try {
        const style = getComputedStyle(element);
        if (/blur\(/.test(style.filter)) element.style.setProperty('filter', 'none', 'important');
        if (style.pointerEvents === 'none' && !positioned(style)) element.style.setProperty('pointer-events', 'auto', 'important');
      } catch (_) {}
    }
  }

  function removeWall() {
    const layer = wall && wall.isConnected ? wall : findWall();
    if (!layer) return false;
    let removed = 0;
    try { layer.remove(); removed++; } catch (_) {}
    // Backdrops: empty, positioned layers still covering the middle.
    for (let round = 0; round < 3; round++) {
      let backdrop = null;
      try {
        for (const element of document.elementsFromPoint(innerWidth / 2, innerHeight / 2)) {
          if (element === document.body || element === document.documentElement) break;
          const style = getComputedStyle(element);
          if (style.position === 'fixed' && coverage(element.getBoundingClientRect()) >= 0.6 && (element.textContent || '').trim().length < 2
              && !element.querySelector('img,video,canvas,iframe,input,button')) { backdrop = element; break; }
        }
      } catch (_) {}
      if (!backdrop) break;
      try { backdrop.remove(); removed++; } catch (_) { break; }
    }
    unlockPage();
    wall = null;
    return removed > 0;
  }

  /// Sites put a wall back, or lock scrolling again: it is taken away for as long as they keep trying (a while).
  function keepOpen() {
    let rounds = 0;
    const again = () => { if (++rounds > 12) return; if (findWall()) removeWall(); else if (rounds < 4) unlockPage(); setTimeout(again, rounds < 6 ? 700 : 3000); };
    setTimeout(again, 400);
  }

  function checkWall() {
    if (wallReported || !wallOptions.detect || !top) return;
    wallChecks++;
    const found = findWall();
    if (!found) return;
    wall = found;
    wallReported = true;
    const removed = wallOptions.remove === true && removeWall();
    if (removed) keepOpen();
    // What the app needs to choose between taking the wall away and loading the page again: is there a page
    // under it, has something been typed that a reload would lose, and how old is the page.
    const fields = Array.from(document.querySelectorAll('textarea,input:not([type=hidden]):not([type=checkbox]):not([type=radio]):not([type=submit]):not([type=button])')).slice(0, 200);
    post({ type: 'wall', removed, age: Math.round(performance.now()), typed: fields.some(field => field.value && field.value !== field.defaultValue),
      content: (document.body.innerText || '').length - (found.innerText || '').length > 600 || !!document.querySelector('video,article,main img') });
  }

  if (wallOptions.detect && top) {
    let wallTimer = 0, last = 0, observer = null, stopping = 0;
    const scheduleWall = () => {
      if (wallReported || wallTimer || wallChecks > 60) return;
      wallTimer = setTimeout(() => { wallTimer = 0; checkWall(); }, wallChecks < 6 ? 150 : 500);
    };
    // Walls appear within seconds of loading; after 30 only the person's own taps and new pages look again.
    const watchWall = () => {
      checkWall();
      if (observer) observer.disconnect();
      observer = new MutationObserver(scheduleWall);
      observer.observe(document.documentElement, { childList: true, subtree: true, attributes: true, attributeFilter: ['class', 'style'] });
      clearTimeout(stopping);
      stopping = setTimeout(() => observer.disconnect(), 30000);
      for (const delay of [700, 1500, 4000, 9000, 20000]) setTimeout(checkWall, delay);
    };
    const look = () => { const now = performance.now(); if (now - last > 3000) { last = now; setTimeout(checkWall, 400); } };
    window.addEventListener('pointerup', look, { capture: true, passive: true });
    // A site that changes pages without loading starts over.
    let address = location.pathname;
    const moved = () => { if (address === location.pathname) return; address = location.pathname; wallReported = false; wallChecks = 0; watchWall(); };
    if (globalThis.navigation && navigation.addEventListener) navigation.addEventListener('currententrychange', moved);
    window.addEventListener('popstate', moved);
    if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', watchWall, { once: true }); else watchWall();
  }

  // How many elements each selector matches now (-1 when the selector is not valid CSS), for the inspector.
  function countSelectors(list) {
    if (!Array.isArray(list)) return [];
    const output = [];
    for (const selector of list.slice(0, 25000)) {
      let count = -1;
      if (typeof selector === 'string') { try { count = document.querySelectorAll(selector).length; } catch (_) {} }
      output.push(count);
    }
    return output;
  }

  window.__fmShield = Object.freeze({
    hide: hideSelectors,
    count: countSelectors,
    removeWall: () => { const removed = removeWall(); if (removed) keepOpen(); return removed; },
    zapper(command, value) {
      switch (command) {
        case 'start': return startZapper();
        case 'stop': stopZapper(); return true;
        case 'parent': {
          const element = zapper.selected;
          if (element && element.parentElement && element.parentElement !== document.body) { zapper.trail.push(element); select(element.parentElement, false); }
          return true;
        }
        case 'child': {
          const element = zapper.trail.pop() || (zapper.selected && zapper.selected.firstElementChild);
          if (element) select(element, false);
          return true;
        }
        case 'hide': return typeof value === 'string' ? hideSelected(value) : 0;
        default: return false;
      }
    }
  });
})
