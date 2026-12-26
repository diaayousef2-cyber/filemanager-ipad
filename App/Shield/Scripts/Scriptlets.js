// File Manager shield scriptlets. Runs in the page's own JavaScript world at document start, in every
// frame, before any page script. The app passes only data — scriptlet names and string arguments from
// filter lists, keyed by host — and every behavior is implemented here; lists never supply code.
// Each scriptlet is independent and wrapped so a failure can only disable that one rule. Built-in functions
// are replaced through the page kit, so a page that checks them reads the originals.
(function (rules, kit) {
  'use strict';
  const calls = rules && Object.prototype.hasOwnProperty.call(rules, location.hostname) ? rules[location.hostname] : null;
  if (!Array.isArray(calls) || calls.length === 0) return;

  const win = window;
  const magic = 'fm-shield-' + Math.random().toString(36).slice(2);
  const ObjectDefine = Object.defineProperty;
  const ObjectDescriptor = Object.getOwnPropertyDescriptor;
  const ReflectApply = Reflect.apply;
  const FunctionToString = Function.prototype.toString;
  const RegExpTest = RegExp.prototype.test;
  const SetTimeout = win.setTimeout;
  const Doc = win.document;

  // Errors thrown on purpose to stop a page script are hidden from the page's error reporting.
  win.addEventListener('error', function (event) {
    const message = event && (event.message || (event.error && event.error.message));
    if (typeof message === 'string' && message.indexOf(magic) !== -1) event.preventDefault();
  }, true);

  function source(fn) {
    if (typeof fn === 'function') { try { return ReflectApply(FunctionToString, fn, []); } catch (_) { return ''; } }
    return String(fn);
  }

  // A needle: "" matches everything, "/re/flags" is a regular expression, otherwise a literal substring.
  // A leading "!" inverts the match.
  function needle(raw) {
    let text = typeof raw === 'string' ? raw : '';
    let invert = false;
    if (text.startsWith('!')) { invert = true; text = text.slice(1); }
    let pattern;
    const regex = /^\/(.+)\/([gimsuy]*)$/.exec(text);
    if (text === '') pattern = /^/;
    else if (regex) { try { pattern = new RegExp(regex[1], regex[2].replace(/[gy]/g, '')); } catch (_) { pattern = /(?!)/; } }
    else pattern = new RegExp(text.replace(/[.*+?^${}()|[\]\\]/g, '\\$&'));
    return { invert, empty: text === '', test(value) { return ReflectApply(RegExpTest, pattern, [String(value)]) !== invert; } };
  }

  /// The name of a node: exactly, not a part of it (`p` is no `script`).
  function nodeNamed(raw) {
    if (/^\/.+\/[a-z]*$/.test(raw || '')) { const pattern = needle(raw); return node => pattern.test(node.nodeName.toLowerCase()); }
    const name = String(raw || '').toLowerCase();
    return node => node.nodeName.toLowerCase() === name;
  }

  /// `$now$` and its like in a value to be saved.
  const stamped = raw => raw === '$now$' ? String(Date.now()) : raw === '$currentDate$' ? Date() : raw === '$currentISODate$' ? new Date().toISOString() : raw;
  /// What any list may save: a word or a small number says "seen" or "refused", never more.
  const harmless = raw => /^(?:[a-z]{0,20}|-?\d{1,9})$/i.test(raw);

  function constant(raw) {
    switch (raw) {
      case 'undefined': return { value: undefined };
      case 'false': return { value: false };
      case 'true': return { value: true };
      case 'null': return { value: null };
      case '': case "''": case '""': case 'emptyStr': return { value: '' };
      case 'noopFunc': return { value: function () {} };
      case 'trueFunc': return { value: function () { return true; } };
      case 'falseFunc': return { value: function () { return false; } };
      case 'throwFunc': return { value: function () { throw new TypeError(magic); } };
      case 'emptyArr': case '[]': return { value: [] };
      case 'emptyObj': case '{}': return { value: {} };
      case 'noopPromiseResolve': return { value: function () { return Promise.resolve(); } };
      case 'yes': case 'no': return { value: raw };
      default:
        if (/^-?\d{1,5}$/.test(raw) && Math.abs(Number(raw)) <= 32767) return { value: Number(raw) };
        return null;
    }
  }

  /// A value as trusted lists write it: a constant, `json:…`, a quoted string, `{"value": …}` or plain text.
  function literal(raw) {
    const text = typeof raw === 'string' ? raw : '', known = constant(text);
    if (known) return known;
    if (text.startsWith('json:')) { try { return { value: JSON.parse(text.slice(5)) }; } catch (_) { return null; } }
    if (/^\{.*\}$/s.test(text)) { try { const parsed = JSON.parse(text); return { value: 'value' in parsed ? parsed.value : parsed }; } catch (_) { return null; } }
    const quoted = /^(['"])(.*)\1$/s.exec(text);
    return { value: quoted ? quoted[2] : text };
  }

  /// `name, value` pairs after a scriptlet's fixed arguments: `condition, x, includes, y`.
  function extras(list) {
    const out = {};
    for (let i = 0; i + 1 < list.length; i += 2) if (/^[\w-]{1,24}$/.test(list[i])) out[list[i]] = list[i + 1];
    return out;
  }

  /// What a rule replaces: `/pattern/flags` with `$1` groups, plain text, or everything (`*`).
  function replacer(pattern, replacement) {
    if (!pattern) return null;
    const regex = /^\/(.+)\/([gimsuy]*)$/s.exec(pattern);
    let find;
    try { find = regex ? new RegExp(regex[1], regex[2]) : pattern === '*' ? /^[\s\S]*$/ : pattern; } catch (_) { return null; }
    return text => {
      if (typeof find === 'string') return text.split(find).join(replacement || '');
      find.lastIndex = 0;
      return text.replace(find, replacement || '');
    };
  }

  function details(resource, init) {
    const request = resource instanceof Request ? resource : null, out = { ...(init && typeof init === 'object' ? init : null) };
    for (const key of ['method', 'mode', 'credentials', 'cache', 'redirect', 'referrer']) if (out[key] === undefined && request) out[key] = request[key];
    out.url = request ? request.url : String(resource); out.method = String(out.method || 'GET').toUpperCase(); out.mode = out.mode || 'cors';
    return out;
  }
  /// Films, sounds and streams without an end are never read whole to look for text in them.
  const readable = response => !/^(?:image|font|text\/event-stream|(?:video|audio)\/(?!.*mpegurl))/i.test(response.headers.get('Content-Type') || '') || /svg/i.test(response.headers.get('Content-Type') || '');

  /// Runs `edit(text, url)` over the answers of matching requests, fetched either way. `edit` returns the same
  /// text when it changes nothing, and the page then gets the original answer.
  function editResponses(properties, edit, useFetch, useXHR) {
    const matches = requestMatcher(properties);
    if (useFetch && typeof win.fetch === 'function') wrap(win, 'fetch', original => function (resource, init) {
      const result = ReflectApply(original, this, arguments);
      let info;
      try { info = details(resource, init); } catch (_) { return result; }
      if (!matches(info)) return result;
      return result.then(response => !readable(response) ? response : response.clone().text().then(text => {
        const next = edit(text, info.url);
        if (next === text) return response;
        const copy = new Response(next, { status: response.status, statusText: response.statusText, headers: response.headers });
        for (const name of ['url', 'type', 'redirected']) { try { ObjectDefine(copy, name, { value: response[name], configurable: true }); } catch (_) {} }
        return copy;
      }).catch(() => response));
    });
    if (!useXHR || !win.XMLHttpRequest) return;
    const proto = XMLHttpRequest.prototype, targets = new WeakMap(), done = new WeakMap();
    wrap(proto, 'open', original => function (method, url) {
      done.delete(this);
      try { if (matches({ method: String(method), url: String(url) })) targets.set(this, String(url)); else targets.delete(this); } catch (_) {}
      return ReflectApply(original, this, arguments);
    });
    const edited = (xhr, read) => {
      if (xhr.readyState !== 4) return read();
      if (!done.has(xhr)) { const text = read(); let next = text; try { next = edit(text, targets.get(xhr)); } catch (_) {} done.set(xhr, next); }
      return done.get(xhr);
    };
    kit.getter(proto, 'responseText', (read, self) => targets.has(self) ? edited(self, read) : read());
    kit.getter(proto, 'response', (read, self) => {
      if (!targets.has(self)) return read();
      if (self.responseType === '' || self.responseType === 'text') return edited(self, read);
      if (self.responseType !== 'json' || self.readyState !== 4) return read();
      if (!done.has(self)) {
        const value = read();
        let next = value;
        try { const text = JSON.stringify(value), changed = edit(text, targets.get(self)); if (changed !== text) next = JSON.parse(changed); } catch (_) {}
        done.set(self, next);
      }
      return done.get(self);
    });
  }

  // MARK: JSON paths (uBlock Origin's syntax): `.a.b`, `..name`, `.*`, `[?.key=="x"]`, then `=value` to set or
  // `+={…}` to add; without either, what the path names is removed.

  function jsonPath(source) {
    const text = String(source || '').trim();
    let at = text[0] === '$' ? 1 : 0;
    const take = pattern => { const found = pattern.exec(text.slice(at)); if (found) at += found[0].length; return found; };
    const name = () => { const quoted = take(/^(["'])((?:\\.|(?!\1).)*)\1/); if (quoted) return quoted[2]; const regex = take(/^\/((?:\\.|[^/\\])+)\/([a-z]*)/); if (regex) { try { return new RegExp(regex[1], regex[2].replace(/[gy]/g, '')); } catch (_) { return null; } } const plain = take(/^(?:\*|[\w$@-]+)/); return plain ? plain[0] : null; };
    function steps(nested) {
      const list = [];
      while (at < text.length && list.length < 24) {
        const deep = text.startsWith('..', at);
        if (deep || text[at] === '.') {
          at += deep ? 2 : 1;
          if (text[at] === '[' && text[at + 1] !== '?') { at++; const key = name(); if (key === null || text[at++] !== ']') return null; list.push({ deep, key }); continue; }
          if (text[at] === '[') { if (deep) list.push({ deep, key: '*' }); continue; }
          const key = name();
          if (key === null) return null;
          list.push({ deep, key }); continue;
        }
        if (text.startsWith('[?', at)) {
          at += 2;
          const inner = steps(true);
          if (!inner) return null;
          const operator = take(/^(?:==|!=|\*=|\^=|\$=|<=|>=|<|>)/);
          let value;
          if (operator) {
            const raw = take(/^(?:"(?:\\.|[^"])*"|'(?:\\.|[^'])*'|\/(?:\\.|[^/])+\/[a-z]*|[\w.+-]+)/);
            if (!raw) return null;
            const word = raw[0], close = word.lastIndexOf('/');
            try { value = word[0] === "'" ? word.slice(1, -1) : word[0] === '/' ? new RegExp(word.slice(1, close), word.slice(close + 1).replace('g', '')) : JSON.parse(word); } catch (_) { value = word; }
          }
          if (text[at++] !== ']') return null;
          list.push({ test: inner, operator: operator && operator[0], value }); continue;
        }
        if (text[at] === '[') { at++; const key = name(); if (key === null || text[at++] !== ']') return null; list.push({ key }); continue; }
        if (nested || text[at] === '=' || text[at] === '+') break;
        return null;
      }
      return list;
    }
    const path = steps(false);
    if (!path || !path.length) return null;
    if (at >= text.length) return { path, change: { kind: 'delete' } };
    const add = text.startsWith('+=', at);
    if (!add && text[at] !== '=') return null;
    try { return { path, change: { kind: add ? 'add' : 'set', value: JSON.parse(text.slice(at + (add ? 2 : 1))) } }; } catch (_) { return null; }
  }

  /// Every `[owner, key, value]` a path names.
  function jsonSelect(root, path, budget) {
    let found = [[null, null, root]];
    for (const step of path) {
      const next = [];
      for (const place of found) {
        const value = place[2];
        if (step.test) { if (jsonTest(value, step, budget)) next.push(place); continue; }
        if (value === null || typeof value !== 'object') continue;
        const pending = [value];
        while (pending.length && budget.left-- > 0) {
          const object = pending.pop();
          for (const key of Object.keys(object)) {
            if (step.key === '*' || step.key === key || step.key instanceof RegExp && step.key.test(key)) next.push([object, key, object[key]]);
            if (step.deep && object[key] !== null && typeof object[key] === 'object') pending.push(object[key]);
          }
        }
      }
      found = next;
      if (!found.length) break;
    }
    return found;
  }

  function jsonTest(value, step, budget) {
    const found = step.test.length ? jsonSelect(value, step.test, budget) : [[null, null, value]];
    if (!step.operator) return found.length > 0;
    const want = step.value;
    return found.some(([, , item]) => {
      if (want instanceof RegExp) return want.test(String(item)) === (step.operator !== '!=');
      switch (step.operator) {
        case '==': return item === want;
        case '!=': return item !== want;
        case '*=': return String(item).includes(want);
        case '^=': return String(item).startsWith(want);
        case '$=': return String(item).endsWith(want);
        case '<': return item < want;
        case '>': return item > want;
        case '<=': return item <= want;
        default: return item >= want;
      }
    });
  }

  /// Applies an edit in place; true when something changed.
  function jsonEdit(object, rule) {
    if (object === null || typeof object !== 'object') return false;
    let changed = false;
    // From the end, so removing an array's entries keeps the places of the others.
    for (const [owner, key, value] of jsonSelect(object, rule.path, { left: 200000 }).reverse()) {
      if (rule.change.kind === 'add') { if (value && typeof value === 'object') { Object.assign(value, rule.change.value); changed = true; } continue; }
      if (!owner) continue;
      if (rule.change.kind === 'set') owner[key] = rule.change.value;
      else if (Array.isArray(owner)) owner.splice(Number(key), 1);
      else delete owner[key];
      changed = true;
    }
    return changed;
  }

  const jsonText = rule => text => { let object; try { object = JSON.parse(text); } catch (_) { return text; } return jsonEdit(object, rule) ? JSON.stringify(object) : text; };
  const jsonLines = rule => text => text.split('\n').map(line => /^\s*[{[]/.test(line) ? jsonText(rule)(line) : line).join('\n');
  /// `propsToMatch, x` after a rule's own arguments; older rules give the match alone.
  const propsOf = list => { const at = list.indexOf('propsToMatch'); return at === -1 ? list.length === 1 ? list[0] : '' : list[at + 1]; };

  // Waits for each object along `chain` ("a.b.c") to exist, then hands the last owner and name to `apply`.
  function trapChain(chain, apply) {
    const applied = new WeakMap();
    const step = (owner, path, late) => {
      const dot = path.indexOf('.');
      if (dot === -1) {
        // The same object assigned again (`a = a || {}`) is under the rule already.
        const names = applied.get(owner) || new Set();
        if (names.has(path)) return;
        applied.set(owner, names.add(path)); apply(owner, path); return;
      }
      const name = path.slice(0, dot), rest = path.slice(dot + 1);
      let current;
      try { current = owner[name]; } catch (_) { return; }
      if (current !== null && (typeof current === 'object' || typeof current === 'function')) { step(current, rest); return; }
      const old = ObjectDescriptor(owner, name);
      if (old && old.configurable === false) return;
      // The browser's own (`document.body`) comes by itself: a trap in its place would hide it for good.
      if (!old && name in owner) { if (!late) onReady(() => step(owner, path, true)); return; }
      let stored = current;
      try {
        ObjectDefine(owner, name, {
          configurable: true, enumerable: true,
          // Another rule may wait for the same object (`a.b` and `a.c`).
          get() { return old && old.get ? ReflectApply(old.get, this, []) : stored; },
          set(value) {
            if (old && old.set) ReflectApply(old.set, this, [value]);
            stored = value;
            if (value !== null && (typeof value === 'object' || typeof value === 'function')) step(value, rest);
          }
        });
      } catch (_) {}
    };
    if (typeof chain === 'string' && chain !== '' && chain.length <= 512) step(win, chain);
  }

  /// Watches a property and leaves it working: `read()` and `write(value)` run before it is read or written, and `write`
  /// may give another value. What stood there goes on, also a getter of the browser (`document.cookie`) or of another rule.
  function guard(owner, name, read, write) {
    let old = null, value;
    for (let at = owner, depth = 0; at && !old && depth < 8; at = Object.getPrototypeOf(at), depth++) old = ObjectDescriptor(at, name) || null;
    const own = ObjectDescriptor(owner, name);
    if (own && own.configurable === false) return;
    const live = old && (old.get || old.set);
    if (!live) { try { value = owner[name]; } catch (_) { return; } }
    try {
      ObjectDefine(owner, name, {
        configurable: true, enumerable: own ? own.enumerable : true,
        get() { if (read) read(); return !live ? value : old.get ? ReflectApply(old.get, this, []) : undefined; },
        set(next) { if (write) next = write(next); if (!live) value = next; else if (old.set) ReflectApply(old.set, this, [next]); }
      });
    } catch (_) {}
  }

  /// Where a call came from, written as uBlock Origin writes it: `name address:line:1`, this page's own code as `inlineScript`.
  function trace() {
    let stack = '';
    try { stack = String(new Error().stack); } catch (_) {}
    const here = location.href.split('#')[0], lines = [];
    for (const raw of stack.split(/[\n\r]+/)) {
      const line = raw.trim(), found = /(.*?@)?(\S+)(:\d+):\d+\)?$/.exec(line);
      if (!found || /user-script:/.test(line)) continue; // The shield's own.
      let url = found[2].replace(/^\(/, '');
      if (url === here) url = 'inlineScript'; else if (/^<anonymous>/.test(url)) url = 'injectedScript';
      const name = found[1] !== undefined ? found[1].slice(0, -1) : line.slice(0, found.index).replace(/^at\s*/, '').trim();
      lines.push((' ' + name + ' ' + url + found[3] + ':1').trimEnd());
    }
    return ['stackDepth:' + lines.length, ...lines].join('\t');
  }

  function defineConstant(owner, name, value) {
    const descriptor = ObjectDescriptor(owner, name);
    if (descriptor && descriptor.configurable === false) return;
    try { ObjectDefine(owner, name, { configurable: true, enumerable: true, get() { return value; }, set() {} }); } catch (_) {}
  }

  function abort() { throw new ReferenceError(magic); }

  /// Replaces a built-in: `make(original)` gives an ordinary function that uses `this` and its arguments.
  function wrap(owner, name, make) {
    if (!owner) return;
    let replacement;
    kit.method(owner, name, (original, self, args) => ReflectApply(replacement || (replacement = make(original)), self, args));
  }

  /// The same for a function named by a path ("JSON.stringify"), once the page has it.
  function wrapChain(chain, make) { trapChain(chain, (owner, name) => { if (typeof owner[name] === 'function') wrap(owner, name, make); }); }

  function onReady(run) {
    if (Doc.readyState === 'loading') Doc.addEventListener('DOMContentLoaded', run, { once: true });
    else run();
  }

  // Calls `run` now, when the DOM is ready, and (throttled) after DOM changes.
  function observe(run, keepWatching) {
    let pending = false;
    const later = () => { if (pending) return; pending = true; SetTimeout(() => { pending = false; run(); }, 50); };
    onReady(() => {
      run();
      if (!keepWatching && Doc.readyState === 'complete') return;
      const observer = new MutationObserver(later);
      observer.observe(Doc.documentElement || Doc, { childList: true, subtree: true, attributes: true });
      if (!keepWatching) win.addEventListener('load', () => SetTimeout(() => observer.disconnect(), 5000), { once: true });
    });
  }

  /// Removes what `path` names (`a.[].b`; `a.[-].b` removes the entries of `a` that have a `b`). True when something went.
  function prune(object, path) {
    const parts = path.split('.');
    let changed = false;
    const visit = (value, index) => {
      if (value === null || typeof value !== 'object') return;
      const part = parts[index], last = index === parts.length - 1;
      if (part === '[-]' || part === '{-}') {
        const rest = parts.slice(index + 1).join('.');
        for (const key of Object.keys(value).reverse()) {
          if (last || !has(value[key], rest)) continue;
          if (Array.isArray(value)) value.splice(Number(key), 1); else delete value[key];
          changed = true;
        }
        return;
      }
      for (const key of every.has(part) ? Object.keys(value) : [part]) {
        if (!Object.prototype.hasOwnProperty.call(value, key)) continue;
        if (!last) visit(value[key], index + 1);
        else try { changed = delete value[key] || changed; } catch (_) {}
      }
    };
    if (parts.length > 0 && parts.length <= 32) visit(object, 0);
    return changed;
  }
  const every = new Set(['[]', '{}', '*', '[-]', '{-}']);

  /// `json-prune` and its like: edits an object in place, true when something went.
  function pruner(prunePaths, needlePaths) {
    const list = raw => String(raw || '').split(/ +/).filter(Boolean), removals = list(prunePaths), required = list(needlePaths);
    if (removals.length === 0) return null;
    return object => {
      if (object === null || typeof object !== 'object' || !required.every(path => has(object, path))) return false;
      let changed = false;
      for (const path of removals) changed = prune(object, path) || changed;
      return changed;
    };
  }
  const prunedText = clean => text => { let object; try { object = JSON.parse(text); } catch (_) { return text; } return clean(object) ? JSON.stringify(object) : text; };

  function has(object, path) {
    const parts = path.split('.');
    let values = [object];
    for (const part of parts) {
      const next = [];
      for (const value of values) {
        if (value === null || typeof value !== 'object') continue;
        if (every.has(part)) { for (const key of Object.keys(value)) next.push(value[key]); }
        else if (Object.prototype.hasOwnProperty.call(value, part)) next.push(value[part]);
      }
      values = next;
      if (values.length === 0) return false;
    }
    return true;
  }

  // `ads method:POST`: every part must fit; a part without a name means the address, as the page wrote it or in full.
  function requestMatcher(raw) {
    const text = typeof raw === 'string' ? raw.trim() : '';
    if (text === '' || text === '*') return () => true;
    const named = /^(url|method|mode|body|credentials|cache|redirect|referrer):(.*)$/s, conditions = [];
    for (const part of /^\/.*\/[a-z]*$/s.test(text) && !/\s\w+:\S+$/.test(text) ? [text] : text.split(/\s+/)) {
      const [, key, value] = named.exec(part) || [null, 'url', part];
      conditions.push([key, needle(value)]);
    }
    return info => conditions.every(([key, test]) => {
      if (key !== 'url') return test.test(info[key] === undefined || info[key] === null ? '' : info[key]);
      const both = [info.url];
      try { both.push(new URL(info.url, Doc.baseURI).href); } catch (_) {}
      return test.invert ? both.every(url => test.test(url)) : both.some(url => test.test(url));
    });
  }

  function responseBody(raw) {
    if (raw === 'emptyObj') return '{}';
    if (raw === 'emptyArr') return '[]';
    if (raw === 'emptyStr' || raw === undefined || raw === '') return '';
    const filler = count => 'var a=function(b){return b};'.repeat(Math.ceil(count / 28)).slice(0, count);
    const size = /^length:(\d{1,7})(?:-(\d{1,7}))?$/.exec(raw);
    if (size) return filler(Math.min(1048576, Math.max(Number(size[1]), Math.floor((Number(size[1]) + Number(size[2] || size[1])) / 2))));
    if (raw.startsWith('war:')) return '/* ' + raw.slice(4, 80) + ' google_ad_client */' + filler(24000);
    // Only trusted lists get here with other text (checked when a list is compiled).
    return raw;
  }

  /// Loads the page again for a cookie that is there now. Once: a site that refuses it must not reload for ever.
  function reloadOnce(name) {
    if (win !== win.top) return;
    try { if (win.sessionStorage.getItem('fm-reloaded') !== name) { win.sessionStorage.setItem('fm-reloaded', name); location.reload(); } } catch (_) {}
  }

  /// `includes, x, excludes, y` of the rules for text in the page, and how long they watch.
  function watchText(nodeName, options, edit) {
    const named = nodeNamed(nodeName), wanted = options.includes || options.condition, has = wanted ? needle(wanted) : null, without = options.excludes ? needle(options.excludes) : null;
    let left = Number(options.sedCount) || Infinity;
    const visit = node => {
      if (left <= 0 || !named(node)) return;
      const before = node.textContent;
      if (has && !has.test(before) || without && without.test(before)) return;
      const after = edit(before);
      if (after !== before) { node.textContent = after; left--; }
    };
    const observer = new MutationObserver(records => {
      for (const record of records) for (const node of record.addedNodes) {
        visit(node);
        // The parser adds a script first and its text after.
        if (node.nodeType === 3 && node.parentNode && node.parentNode.childNodes.length === 1) visit(node.parentNode);
      }
      if (left <= 0) observer.disconnect();
    });
    observer.observe(Doc, { childList: true, subtree: true });
    if (Doc.documentElement) for (const node of Doc.documentElement.getElementsByTagName('*')) visit(node);
    if (options.stay === undefined) win.addEventListener('load', () => SetTimeout(() => observer.disconnect(), 5000), { once: true });
  }

  const scriptlets = {
    'set-constant'(chain, raw = '', ...rest) {
      const resolved = constant(raw), when = extras(rest).runAt || rest[0];
      if (!resolved) return;
      const run = () => trapChain(chain, (owner, name) => defineConstant(owner, name, resolved.value));
      if (when === 'interactive' || when === '2') onReady(run);
      else if ((when === 'complete' || when === 'idle' || when === '3') && Doc.readyState !== 'complete') win.addEventListener('load', run, { once: true });
      else run();
    },
    'abort-on-property-read'(chain) {
      trapChain(chain, (owner, name) => {
        const descriptor = ObjectDescriptor(owner, name);
        if (descriptor && descriptor.configurable === false) return;
        try { ObjectDefine(owner, name, { configurable: true, get: abort, set() {} }); } catch (_) {}
      });
    },
    'abort-on-property-write'(chain) { trapChain(chain, (owner, name) => guard(owner, name, null, abort)); },
    'abort-current-script'(chain, search, context) {
      const text = needle(search), scope = needle(context);
      const check = () => {
        const script = Doc.currentScript;
        if (!(script instanceof HTMLScriptElement) || !scope.test(script.src)) return;
        let body = script.textContent;
        // A script can be its own address.
        const inline = body.trim() === '' && /^data:([^,]*),(.*)$/s.exec(script.src);
        if (inline) { try { body = /;\s*base64/i.test(inline[1]) ? atob(decodeURIComponent(inline[2])) : decodeURIComponent(inline[2]); } catch (_) {} }
        if (text.test(body)) abort();
      };
      trapChain(chain, (owner, name) => guard(owner, name, check, next => { check(); return next; }));
    },
    'abort-on-stack-trace'(chain, search) {
      const text = needle(search), check = () => { if (text.test(trace())) abort(); };
      trapChain(chain, (owner, name) => guard(owner, name, check, next => { check(); return next; }));
    },
    'prevent-addEventListener'(type, handler, ...rest) {
      const kind = needle(type), body = needle(handler), target = extras(rest).elements;
      if (kind.empty && body.empty) return;
      const meant = self => !target || (target === 'window' ? self === win || self === undefined : target === 'document' ? self === Doc : self instanceof Element && self.matches(target));
      wrap(EventTarget.prototype, 'addEventListener', original => function (event, listener, ...rest) {
        try {
          const code = listener && typeof listener === 'object' && typeof listener.handleEvent === 'function' ? source(listener.handleEvent) : source(listener);
          if (kind.test(event) && body.test(code) && meant(this)) return undefined;
        } catch (_) {}
        return ReflectApply(original, this, [event, listener, ...rest]);
      });
    },
    'prevent-setTimeout'(search, delay) { scriptlets.__timer('setTimeout', search, delay); },
    'prevent-setInterval'(search, delay) { scriptlets.__timer('setInterval', search, delay); },
    __timer(name, search, delay) {
      const text = needle(search), given = /^(!?)(\d*)(-?)(\d*)$/.exec(delay || '');
      // `5000`, `!5000`, `3000-6000`, `3200-`.
      const least = given && given[2] !== '' ? Number(given[2]) : -Infinity, most = given && given[3] ? given[4] === '' ? Infinity : Number(given[4]) : least;
      const any = !given || given[2] === '' && given[4] === '';
      if (text.empty && any) return;
      wrap(win, name, original => function (callback, wait, ...rest) {
        const time = Number(wait) || 0, fits = any || (time >= least && time <= most) !== (given[1] === '!');
        if (fits && text.test(source(callback))) return ReflectApply(original, this, [function () {}, wait]);
        return ReflectApply(original, this, [callback, wait, ...rest]);
      });
    },
    'prevent-window-open'(pattern) {
      const text = needle(pattern === '1' || pattern === '0' ? '' : pattern);
      wrap(win, 'open', original => function (url, ...rest) {
        if (!text.test(url === undefined ? '' : url)) return ReflectApply(original, this, [url, ...rest]);
        // A harmless stand-in so pages that check the result keep working.
        const decoy = { closed: false, opener: win, location: { href: '' } };
        for (const method of ['close', 'focus', 'blur', 'postMessage', 'moveTo', 'resizeTo', 'scrollTo', 'print', 'stop']) decoy[method] = function () { if (method === 'close') decoy.closed = true; };
        return decoy;
      });
    },
    'nowebrtc'() {
      const Stub = function () { return { close() {}, createDataChannel() { return {}; }, createOffer() { return Promise.reject(new DOMException('', 'NotAllowedError')); },
        setLocalDescription() { return Promise.resolve(); }, setRemoteDescription() { return Promise.resolve(); }, addEventListener() {}, removeEventListener() {} }; };
      for (const name of ['RTCPeerConnection', 'webkitRTCPeerConnection']) {
        if (typeof win[name] === 'function') { try { win[name] = Stub; } catch (_) {} }
      }
    },
    'remove-attr'(attributes, selector, behavior) {
      const names = String(attributes || '').split(/\s*\|\s*/).filter(name => /^[\w:-]+$/.test(name));
      if (names.length === 0) return;
      const query = selector || names.map(name => '[' + name + ']').join(',');
      observe(() => {
        let nodes;
        try { nodes = Doc.querySelectorAll(query); } catch (_) { return; }
        for (const node of nodes) for (const name of names) node.removeAttribute(name);
      }, /\bstay\b/.test(behavior || ''));
    },
    'remove-class'(classes, selector, behavior) {
      const names = String(classes || '').split(/\s*\|\s*/).filter(name => name !== '');
      if (names.length === 0) return;
      const query = selector || names.map(name => '.' + CSS.escape(name)).join(',');
      observe(() => {
        let nodes;
        try { nodes = Doc.querySelectorAll(query); } catch (_) { return; }
        for (const node of nodes) node.classList.remove(...names);
      }, /\bstay\b/.test(behavior || ''));
    },
    'json-prune'(prunePaths, needlePaths) {
      const clean = pruner(prunePaths, needlePaths);
      if (!clean) return;
      const cleaned = object => { clean(object); return object; };
      wrap(JSON, 'parse', original => function (...args) { return cleaned(ReflectApply(original, this, args)); });
      if (win.Response && Response.prototype) wrap(Response.prototype, 'json', original => function (...args) { return ReflectApply(original, this, args).then(cleaned); });
    },
    'prevent-fetch'(properties, body, shape) {
      if (!properties) return;
      const matches = requestMatcher(properties);
      let headers = { 'Content-Type': 'text/plain' }, type = /^(?:cors|opaque)$/.test(shape || '') ? shape : 'basic';
      if (/^\{/.test(shape || '')) { try { const given = JSON.parse(shape); headers = given.headers || headers; type = given.type || type; } catch (_) {} }
      wrap(win, 'fetch', original => function (resource, init) {
        let info;
        try { info = details(resource, init); } catch (_) { return ReflectApply(original, this, arguments); }
        if (!matches(info)) return ReflectApply(original, this, arguments);
        const response = new Response(responseBody(body), { status: 200, statusText: 'OK', headers });
        try { for (const [name, value] of [['url', new URL(info.url, Doc.baseURI).href], ['type', type]]) ObjectDefine(response, name, { value, configurable: true }); } catch (_) {}
        return Promise.resolve(response);
      });
    },
    'prevent-xhr'(properties, body) {
      if (!properties) return;
      const matches = requestMatcher(properties), proto = XMLHttpRequest.prototype, opened = new WeakMap(), answered = new WeakMap();
      wrap(proto, 'open', original => function (method, url, ...rest) {
        // Used again for another request: the answer given before goes.
        for (const key of answered.get(this) || []) delete this[key];
        answered.delete(this);
        try { opened.set(this, { method: String(method).toUpperCase(), url: String(url) }); } catch (_) {}
        return ReflectApply(original, this, [method, url, ...rest]);
      });
      wrap(proto, 'send', original => function (...args) {
        const xhr = this, info = opened.get(this);
        if (!info || !matches({ ...info, body: args[0] })) return ReflectApply(original, this, args);
        const text = responseBody(body);
        let response = text, address = info.url;
        if (xhr.responseType === 'json') { try { response = JSON.parse(text); } catch (_) { response = null; } }
        try { address = new URL(info.url, Doc.baseURI).href; } catch (_) {}
        const values = { readyState: 4, status: 200, statusText: 'OK', responseText: text, response, responseURL: address };
        for (const key of Object.keys(values)) { try { ObjectDefine(xhr, key, { configurable: true, get: () => values[key] }); } catch (_) {} }
        answered.set(xhr, Object.keys(values));
        SetTimeout(() => {
          for (const type of ['readystatechange', 'load', 'loadend']) {
            try { xhr.dispatchEvent(new Event(type)); } catch (_) {}
          }
        }, 1);
        return undefined;
      });
    },
    'noeval'() {
      wrap(win, 'eval', () => function () { return undefined; });
    },
    'noeval-if'(search) {
      const text = needle(search);
      wrap(win, 'eval', original => function (code) {
        if (text.test(code)) return undefined;
        return ReflectApply(original, this, [code]);
      });
    },
    'nano-setInterval-booster'(search, delay, boost) { scriptlets.__boost('setInterval', search, delay, boost); },
    'nano-setTimeout-booster'(search, delay, boost) { scriptlets.__boost('setTimeout', search, delay, boost); },
    __boost(name, search, delay, boost) {
      const text = needle(search);
      const wanted = delay === '*' ? null : (Number.isFinite(Number(delay)) && delay !== '' && delay !== undefined ? Number(delay) : 1000);
      let factor = Number(boost);
      if (!Number.isFinite(factor) || factor === 0) factor = 0.05;
      factor = Math.min(50, Math.max(0.001, factor));
      wrap(win, name, original => function (callback, wait, ...rest) {
        let next = wait;
        if ((wanted === null || Number(wait) === wanted) && text.test(source(callback))) next = Number(wait) * factor;
        return ReflectApply(original, this, [callback, next, ...rest]);
      });
    },
    'remove-node-text'(nodeName, search, ...rest) {
      const text = needle(search);
      if (!text.empty) watchText(nodeName, extras(rest), before => text.test(before) ? '' : before);
    },
    'set-local-storage-item'(key, value) { scriptlets.__storage('localStorage', key, value, false); },
    'set-session-storage-item'(key, value) { scriptlets.__storage('sessionStorage', key, value, false); },
    'trusted-set-local-storage-item'(key, value) { scriptlets.__storage('localStorage', key, value, true); },
    'set-session-value'(key, value) { scriptlets.__storage('sessionStorage', key, value, true); },
    __storage(kind, key, raw = '', anyValue) {
      if (typeof key !== 'string' || key === '' || key.length > 256 || raw.length > 4096) return;
      if (!anyValue && raw !== '$remove$' && !['{}', '[]', '""'].includes(raw) && !harmless(raw)) return;
      try {
        const storage = win[kind];
        if (raw === '$remove$') {
          const wanted = /^\/.+\/[a-z]*$/.test(key) ? needle(key) : null;
          for (const name of wanted ? Object.keys(storage).filter(name => wanted.test(name)) : [key]) storage.removeItem(name);
        } else storage.setItem(key, raw === 'emptyArr' ? '[]' : raw === 'emptyObj' ? '{}' : stamped(raw));
      } catch (_) {}
    },
    'remove-cookie'(search, ...rest) {
      const text = needle(search);
      const remove = () => {
        let cookies;
        try { cookies = Doc.cookie.split(';'); } catch (_) { return; }
        for (const cookie of cookies) {
          const name = cookie.split('=')[0].trim();
          if (name === '' || !text.test(name)) continue;
          const host = location.hostname, parts = host.split('.');
          const domains = ['', host];
          for (let i = 1; i < parts.length - 1; i++) domains.push('.' + parts.slice(i).join('.'));
          for (const domain of domains) {
            try { Doc.cookie = name + '=; Max-Age=0; path=/' + (domain ? '; domain=' + domain : ''); } catch (_) {}
          }
        }
      };
      remove();
      win.addEventListener('beforeunload', remove);
      onReady(remove);
      // `when, scroll keydown`: those the site sets while it is used.
      let last = 0;
      for (const type of (extras(rest).when || '').split(/\s+/).filter(Boolean)) Doc.addEventListener(type, () => { const now = Date.now(); if (now - last > 500) { last = now; remove(); } }, { capture: true, passive: true });
    },
    // Consent and "seen the notice" cookies, with the same safe values uBlock Origin allows.
    'set-cookie'(name, value, path, ...rest) { scriptlets.__cookie(name, value, { ...extras(rest), path }, false); },
    'trusted-set-cookie'(name, value, expires, path, ...rest) { scriptlets.__cookie(name, value, { ...extras(rest), path, expires }, true); },
    __cookie(name, raw = '', options, anyValue) {
      if (typeof name !== 'string' || name === '' || name.length > 128 || raw.length > 1024 || !anyValue && !harmless(raw)) return;
      // Written as it is: a value that is encoded already must not be encoded again.
      const key = /[^!#$%&'*+\-.0-9A-Z[\]^_`a-z|~]/.test(name) ? encodeURIComponent(name) : name;
      let value = stamped(raw);
      if (/[^ -:<-[\]-~]/.test(value)) value = encodeURIComponent(value);
      const age = { '1day': 86400, '1year': 31536000 }[options.expires] || Number(options.expires) || 0;
      const domain = /^[\w.-]+$/.test(options.domain || '') ? options.domain : '';
      const there = () => ('; ' + Doc.cookie + ';').includes('; ' + key + '=' + value + ';');
      try {
        if (there()) return;
        Doc.cookie = key + '=' + value + (options.path === 'none' ? '' : '; path=' + (/^\/[^;]*$/.test(options.path || '') ? options.path : '/')) + (age ? '; max-age=' + age : '')
          + (domain ? '; domain=' + domain : '') + '; SameSite=Lax' + (/^__(?:Host|Secure)-/.test(name) ? '; Secure' : '');
        if (options.reload === '1' && there()) reloadOnce(name);
      } catch (_) {}
    },
    // Links that go through a redirector: point them at the real address found in their text or an attribute.
    'href-sanitizer'(selector, source) {
      if (typeof selector !== 'string' || selector === '') return;
      const steps = (source || 'text').match(/\/(?:\\.|[^/\\])+\/|\S+/g) || [];
      // Each step takes from what the one before found: `?url -base64`.
      const target = link => {
        let text = link.href;
        for (const step of steps) {
          if (step === 'text') text = (link.textContent || '').replace(/^[^\x21-\x7e]+|[^\x21-\x7e]+$/g, '');
          else if (/^\[[\w:-]+\]$/.test(step)) text = link.getAttribute(step.slice(1, -1)) || '';
          else if (step[0] === '?') text = new URL(text, Doc.baseURI).searchParams.get(step.slice(1)) || '';
          else if (step === '-base64' || step === '-safebase64') text = atob(text.replace(/-/g, '+').replace(/_/g, '/'));
          else if (step === '-uricomponent') text = decodeURIComponent(text);
          else if (step[0] === '/') { const found = new RegExp(step.slice(1, -1)).exec(text); text = found ? found[1] || found[0] : ''; }
          else return '';
        }
        return text;
      };
      const sanitize = () => {
        let links;
        try { links = Doc.querySelectorAll(selector); } catch (_) { return; }
        for (const link of links) {
          if (!(link instanceof HTMLAnchorElement)) continue;
          try {
            // Words that are no address must not become one: the link would lead nowhere.
            const text = target(link), url = /^(?:https?:)?\/\/./i.test(text) || steps[0] !== 'text' && /^\/./.test(text) ? new URL(text, Doc.baseURI) : null;
            if (url && /^https?:$/.test(url.protocol) && link.href !== url.href) link.setAttribute('href', url.href);
          } catch (_) {}
        }
      };
      observe(sanitize, true);
    },
    // JSON answers to matching requests lose the given paths (ad payloads in player configs).
    'json-prune-fetch-response'(prunePaths, needlePaths, ...rest) { const clean = pruner(prunePaths, needlePaths); if (clean) editResponses(propsOf(rest), prunedText(clean), true, false); },
    'json-prune-xhr-response'(prunePaths, needlePaths, ...rest) { const clean = pruner(prunePaths, needlePaths); if (clean) editResponses(propsOf(rest), prunedText(clean), false, true); },
    // FuckAdBlock / BlockAdBlock: detectors that never detect.
    'defuse-detectors'() {
      const Detector = function () {};
      Detector.prototype = { onDetected() { return this; }, onNotDetected(fn) { if (typeof fn === 'function') SetTimeout(fn, 1); return this; },
        on(detected, fn) { if (!detected && typeof fn === 'function') SetTimeout(fn, 1); return this; }, check() { return true; },
        emitEvent() { return this; }, clearEvent() {}, setOption() { return this; } };
      const instance = new Detector();
      for (const name of ['fuckAdBlock', 'blockAdBlock', 'sniffAdBlock']) { try { ObjectDefine(win, name, { configurable: true, get: () => instance, set() {} }); } catch (_) {} }
      for (const name of ['FuckAdBlock', 'BlockAdBlock', 'SniffAdBlock']) { try { ObjectDefine(win, name, { configurable: true, get: () => Detector, set() {} }); } catch (_) {} }
    },
    'popads-dummy'() {
      for (const name of ['PopAds', 'popns']) { try { delete win[name]; ObjectDefine(win, name, { value: {}, configurable: false, writable: false }); } catch (_) {} }
    },
    // A meta refresh that sends the page elsewhere is stopped when it would fire.
    'refresh-defuser'(delay) {
      onReady(() => {
        const meta = Doc.querySelector('meta[http-equiv="refresh" i][content]');
        if (!meta) return;
        const seconds = Math.max(parseFloat(typeof delay === 'string' && delay !== '' ? delay : meta.getAttribute('content')) || 0, 0);
        SetTimeout(() => { try { win.stop(); } catch (_) {} }, Math.min(seconds * 1000, 600000));
      });
    },
    // Text inside inline scripts and styles, changed before they run.
    'replace-node-text'(nodeName, pattern, replacement, ...rest) { const change = replacer(pattern, replacement); if (change) watchText(nodeName, extras(rest), change); },
    'replace-argument'(chain, position, raw, ...rest) {
      const index = parseInt(position, 10), options = extras(rest), when = options.condition ? needle(options.condition) : null;
      const swap = /^repl:\/(.+)\/(.*)\/([a-z]*)$/s.exec(raw || ''), value = swap ? null : literal(raw);
      if (!(index >= 0 && index < 16) || !swap && !value) return;
      const change = swap && replacer('/' + swap[1] + '/' + swap[3], swap[2]);
      wrapChain(chain, original => function (...args) {
        const old = args[index];
        let match = true;
        try { match = !when || when.test(typeof old === 'function' ? source(old) : typeof old === 'object' ? JSON.stringify(old) : old); } catch (_) { match = false; }
        if (match) args[index] = change ? change(String(old)) : value.value;
        return ReflectApply(original, this, args);
      });
    },
    'replace-outbound-text'(chain, pattern, replacement, ...rest) {
      const change = replacer(pattern, replacement), options = extras(rest), when = options.condition ? needle(options.condition) : null;
      if (!change) return;
      wrapChain(chain, original => function () { const out = ReflectApply(original, this, arguments); return typeof out === 'string' && (!when || when.test(out)) ? change(out) : out; });
    },
    // A page that fetches untouched functions from a frame it makes finds this window's guards there too.
    'prevent-dom-bypass'(chain) {
      wrapChain(chain, original => function (...args) {
        const result = ReflectApply(original, this, args);
        for (const node of args) {
          if (!(node instanceof Element)) continue;
          for (const frame of node.localName === 'iframe' ? [node] : node.getElementsByTagName('iframe')) { try { kit.enter(frame.contentWindow); } catch (_) {} }
        }
        return result;
      });
    },
    'suppress-native-method'(chain, signature, how, stack) {
      const wanted = String(signature || '').split(/\s*\|\s*/).map(part => { const quoted = /^"(.*)"$/s.exec(part); return part === '' ? null : needle(quoted ? quoted[1] : part); });
      const origin = stack ? needle(stack) : null;
      wrapChain(chain, original => function (...args) {
        const matches = wanted.every((test, index) => { try { return !test || index < args.length && test.test(typeof args[index] === 'object' ? JSON.stringify(args[index]) : args[index]); } catch (_) { return false; } });
        if (matches && (!origin || origin.test(trace()))) { if (how === 'prevent') return undefined; abort(); }
        return ReflectApply(original, this, args);
      });
    },
    'set-value'(chain, raw) { const value = literal(raw); if (value) trapChain(chain, (owner, name) => defineConstant(owner, name, value.value)); },
    'replace-fetch-response'(pattern, replacement, properties, ...rest) {
      const change = replacer(pattern, replacement), options = extras(rest), when = options.includes ? needle(options.includes) : null;
      if (change) editResponses(properties, text => !when || when.test(text) ? change(text) : text, true, false);
    },
    'replace-xhr-response'(pattern, replacement, properties) { const change = replacer(pattern, replacement); if (change) editResponses(properties, change, false, true); },
    'json-edit'(path) {
      const rule = jsonPath(path);
      if (!rule) return;
      const clean = object => { try { jsonEdit(object, rule); } catch (_) {} return object; };
      wrap(JSON, 'parse', original => function () { return clean(ReflectApply(original, this, arguments)); });
      if (win.Response) wrap(Response.prototype, 'json', original => function () { return ReflectApply(original, this, arguments).then(clean); });
    },
    'json-edit-fetch-response'(path, ...rest) { const rule = jsonPath(path); if (rule) editResponses(propsOf(rest), jsonText(rule), true, false); },
    'json-edit-xhr-response'(path, ...rest) { const rule = jsonPath(path); if (rule) editResponses(propsOf(rest), jsonText(rule), false, true); },
    'jsonl-edit-xhr-response'(path, ...rest) { const rule = jsonPath(path); if (rule) editResponses(propsOf(rest), jsonLines(rule), false, true); },
    'jsonl-edit-fetch-response'(path, ...rest) { const rule = jsonPath(path); if (rule) editResponses(propsOf(rest), jsonLines(rule), true, false); },
    'edit-inbound-object'(chain, position, path) {
      const rule = jsonPath(path), index = parseInt(position, 10);
      if (!rule || !(index >= 0 && index < 16)) return;
      wrapChain(chain, original => function (...args) { try { if (args[index] && typeof args[index] === 'object') jsonEdit(args[index], rule); } catch (_) {} return ReflectApply(original, this, args); });
    },
    'edit-object-on-setter'(chain, path) {
      const rule = jsonPath(String(path || '').replace(/^v2:/, ''));
      if (!rule) return;
      const edit = next => { try { jsonEdit(next, rule); } catch (_) {} return next; };
      trapChain(chain, (owner, name) => { edit(owner[name]); guard(owner, name, null, edit); });
    },
    // Ads joined into a stream: their parts leave the manifest.
    'xml-prune'(selector, check, url) {
      if (!selector) return;
      const xpath = /^xpath\((.*)\)$/s.exec(selector);
      editResponses(url, text => {
        if (!/^\s*</.test(text)) return text;
        const xml = new DOMParser().parseFromString(text, 'text/xml');
        if (xml.getElementsByTagName('parsererror').length) return text;
        let nodes = [];
        try {
          if (check && !/^xpath\(/.test(check) && !xml.querySelector(check)) return text;
          if (xpath) { const found = xml.evaluate(xpath[1], xml, null, XPathResult.ORDERED_NODE_SNAPSHOT_TYPE, null); for (let i = 0; i < found.snapshotLength; i++) nodes.push(found.snapshotItem(i)); }
          else nodes = Array.from(xml.querySelectorAll(selector));
        } catch (_) { return text; }
        if (!nodes.length) return text;
        for (const node of nodes) { if (node.nodeType === 2) node.ownerElement.removeAttribute(node.nodeName); else node.remove(); }
        return new XMLSerializer().serializeToString(xml);
      }, true, true);
    },
    'm3u-prune'(pattern, url) {
      if (!pattern) return;
      const regex = /^\/(.+)\/([gimsuy]*)$/s.exec(pattern), wanted = needle(pattern);
      editResponses(url, text => {
        if (!/^\s*#EXTM3U/.test(text)) return text;
        if (regex && /[ms]/.test(regex[2])) { try { return text.replace(new RegExp(regex[1], regex[2].includes('g') ? regex[2] : regex[2] + 'g'), ''); } catch (_) { return text; } }
        const lines = text.split(/\r?\n/), kept = [];
        for (let i = 0; i < lines.length; i++) {
          // A segment is its tags and the address after them.
          if (/^#EXTINF/.test(lines[i])) {
            let end = i + 1;
            while (end < lines.length && (lines[end] === '' || lines[end][0] === '#')) end++;
            if (end < lines.length && wanted.test(lines[end])) { i = end; continue; }
          }
          kept.push(lines[i]);
        }
        return kept.join('\n');
      }, true, true);
    },
    'prevent-requestAnimationFrame'(search) {
      const text = needle(search);
      if (text.empty) return;
      wrap(win, 'requestAnimationFrame', original => function (callback) { return ReflectApply(original, this, [text.test(source(callback)) ? function () {} : callback]); });
    },
    'prevent-innerHTML'(selector, pattern) {
      const text = needle(pattern);
      kit.setter(Element.prototype, 'innerHTML', (write, self, value) => { let match = false; try { match = (!selector || self.matches(selector)) && text.test(value); } catch (_) {} return match ? undefined : write(value); });
    },
    'prevent-canvas'(type) {
      const kind = needle(type);
      if (win.HTMLCanvasElement) wrap(HTMLCanvasElement.prototype, 'getContext', original => function (name) { return kind.test(name) ? null : ReflectApply(original, this, arguments); });
    },
    'set-attr'(selector, name, value) {
      if (/^(?:\[[\w:-]+\]|[a-z]{0,20}|-?\d{1,5}|unfill-optimized?|[\d,*%\s-]+)$/i.test(value || '')) scriptlets['set-attr-value'](selector, name, value);
    },
    'set-attr-value'(selector, name, value) {
      if (!selector || !/^[\w:-]{1,64}$/.test(name || '') || /^on/i.test(name)) return;
      const copy = /^\[([\w:-]+)\]$/.exec(value || ''), plain = value || '';
      observe(() => {
        let nodes;
        try { nodes = Doc.querySelectorAll(selector); } catch (_) { return; }
        for (const node of nodes) {
          const next = copy ? node.getAttribute(copy[1]) : plain;
          if (next !== null && node.getAttribute(name) !== next && !/^\s*javascript:/i.test(next)) node.setAttribute(name, next);
        }
      }, true);
    },
    // What a page reads back about an element's style: detectors compare it with what they set.
    'spoof-css'(selector, ...pairs) {
      const shown = {};
      for (let i = 0; i + 1 < pairs.length; i += 2) if (/^[\w-]{1,40}$/.test(pairs[i])) { shown[pairs[i]] = pairs[i + 1]; shown[pairs[i].replace(/-(\w)/g, (_, letter) => letter.toUpperCase())] = pairs[i + 1]; }
      if (!selector || !Object.keys(shown).length) return;
      const own = Object.prototype.hasOwnProperty, match = element => { try { return element.matches(selector); } catch (_) { return false; } };
      wrap(win, 'getComputedStyle', original => function (element) {
        const style = ReflectApply(original, this, arguments);
        if (!element || !match(element)) return style;
        return new Proxy(style, { get(target, key) {
          if (typeof key === 'string' && own.call(shown, key)) return shown[key];
          if (key === 'getPropertyValue') return name => own.call(shown, name) ? shown[name] : target.getPropertyValue(name);
          const value = Reflect.get(target, key, target);
          return typeof value === 'function' ? value.bind(target) : value;
        } });
      });
      const height = parseFloat(shown.height), width = parseFloat(shown.width);
      if (height > 0 || width > 0) wrap(Element.prototype, 'getBoundingClientRect', original => function () {
        const rect = ReflectApply(original, this, arguments);
        return match(this) ? new DOMRect(rect.x, rect.y, width > 0 ? width : rect.width, height > 0 ? height : rect.height) : rect;
      });
    },
    'set-cookie-reload'(name, value, path) { scriptlets.__cookie(name, value, { path, reload: '1' }, false); },
    'click-element'(selectors, condition, delay) {
      const steps = String(selectors || '').split(/\s*,\s*(?![^([]*[)\]])/).filter(Boolean).slice(0, 8);
      if (!steps.length) return;
      for (const item of String(condition || '').split(',')) {
        const [, not, kind, key] = /^\s*(!?)(cookie|localStorage):([^=]+)/.exec(item) || [];
        if (!kind) continue;
        let has = false;
        try { has = kind === 'cookie' ? ('; ' + Doc.cookie).includes('; ' + key + '=') : win.localStorage.getItem(key) !== null; } catch (_) {}
        if (has === (not === '!')) return;
      }
      const until = Date.now() + 10000;
      let at = 0;
      const tick = () => {
        let target = null;
        try { target = Doc.querySelector(steps[at]); } catch (_) { return; }
        if (target) { target.click(); at++; }
        if (at < steps.length && Date.now() < until) SetTimeout(tick, 200);
      };
      onReady(() => SetTimeout(tick, Math.min(10000, Math.max(0, Number(delay) || 1))));
    },
    'override-element-method'(chain, selector, how) {
      wrapChain(chain, original => function () {
        let match = false;
        try { match = !selector || this.matches(selector); } catch (_) {}
        if (!match) return ReflectApply(original, this, arguments);
        if (how === 'throw') abort();
        return undefined;
      });
    },
    'alert-buster'() { wrap(win, 'alert', () => function () { return undefined; }); },
    'window-close-if'(pattern) { const text = needle(pattern); if (win === win.top && text.test(location.pathname + location.search)) { try { win.close(); } catch (_) {} } },
    'disable-newtab-links'() {
      Doc.addEventListener('click', event => {
        let target = event.target;
        while (target && target !== Doc) {
          if (target.localName === 'a' && target.hasAttribute('target')) { event.stopPropagation(); event.preventDefault(); return; }
          target = target.parentNode;
        }
      }, { capture: true });
    }
  };

  for (const call of calls.slice(0, 400)) {
    if (!Array.isArray(call) || typeof call[0] !== 'string' || call[0].startsWith('__')) continue;
    const scriptlet = Object.prototype.hasOwnProperty.call(scriptlets, call[0]) ? scriptlets[call[0]] : null;
    if (typeof scriptlet !== 'function') continue;
    try { scriptlet(...call.slice(1, 13).map(value => (typeof value === 'string' ? value : ''))); } catch (_) {}
  }
})
