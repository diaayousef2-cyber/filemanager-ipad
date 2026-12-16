// File Manager shield scriptlets. Runs in the page's own JavaScript world at document start, in every
// frame, before any page script. The app passes only data — scriptlet names and string arguments from
// filter lists, keyed by host — and every behavior is implemented here; lists never supply code.
// Each scriptlet is independent and wrapped so a failure can only disable that one rule.
(function (rules) {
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
    else if (regex) { try { pattern = new RegExp(regex[1], regex[2].replace('g', '')); } catch (_) { pattern = /(?!)/; } }
    else pattern = new RegExp(text.replace(/[.*+?^${}()|[\]\\]/g, '\\$&'));
    return { invert, empty: text === '', test(value) { return ReflectApply(RegExpTest, pattern, [String(value)]) !== invert; } };
  }

  function constant(raw) {
    switch (raw) {
      case 'undefined': return { value: undefined };
      case 'false': return { value: false };
      case 'true': return { value: true };
      case 'null': return { value: null };
      case "''": case '""': case 'emptyStr': return { value: '' };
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

  // Waits for each object along `chain` ("a.b.c") to exist, then hands the last owner and name to `apply`.
  function trapChain(chain, apply) {
    const step = (owner, path) => {
      const dot = path.indexOf('.');
      if (dot === -1) { apply(owner, path); return; }
      const name = path.slice(0, dot), rest = path.slice(dot + 1);
      let current;
      try { current = owner[name]; } catch (_) { return; }
      if (current !== null && (typeof current === 'object' || typeof current === 'function')) { step(current, rest); return; }
      const descriptor = ObjectDescriptor(owner, name);
      if (descriptor && descriptor.configurable === false) return;
      let stored = current;
      try {
        ObjectDefine(owner, name, {
          configurable: true, enumerable: true,
          get() { return stored; },
          set(value) {
            stored = value;
            if (value !== null && (typeof value === 'object' || typeof value === 'function')) step(value, rest);
          }
        });
      } catch (_) {}
    };
    if (typeof chain === 'string' && chain !== '' && chain.length <= 512) step(win, chain);
  }

  function defineConstant(owner, name, value) {
    const descriptor = ObjectDescriptor(owner, name);
    if (descriptor && descriptor.configurable === false) return;
    try { ObjectDefine(owner, name, { configurable: true, enumerable: true, get() { return value; }, set() {} }); } catch (_) {}
  }

  function abort() { throw new ReferenceError(magic); }

  function wrap(owner, name, make) {
    const original = owner && owner[name];
    if (typeof original !== 'function') return;
    const replacement = make(original);
    try {
      ObjectDefine(replacement, 'toString', { value: function () { return source(original); }, configurable: true });
      owner[name] = replacement;
    } catch (_) {}
  }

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

  function prune(object, path) {
    const parts = path.split('.');
    const visit = (value, index) => {
      if (value === null || typeof value !== 'object') return;
      const part = parts[index];
      const keys = part === '[]' || part === '*' ? Object.keys(value) : [part];
      for (const key of keys) {
        if (!Object.prototype.hasOwnProperty.call(value, key)) continue;
        if (index === parts.length - 1) { try { delete value[key]; } catch (_) {} }
        else visit(value[key], index + 1);
      }
    };
    if (parts.length > 0 && parts.length <= 32) visit(object, 0);
  }

  function has(object, path) {
    const parts = path.split('.');
    let values = [object];
    for (const part of parts) {
      const next = [];
      for (const value of values) {
        if (value === null || typeof value !== 'object') continue;
        if (part === '[]' || part === '*') { for (const key of Object.keys(value)) next.push(value[key]); }
        else if (Object.prototype.hasOwnProperty.call(value, part)) next.push(value[part]);
      }
      values = next;
      if (values.length === 0) return false;
    }
    return true;
  }

  // "url:/x/ method:POST" or a plain needle matched against the URL.
  function requestMatcher(raw) {
    const text = typeof raw === 'string' ? raw.trim() : '';
    if (text === '' || text === '*') return () => true;
    const conditions = [];
    if (/^[a-zA-Z]+:/.test(text) && !/^https?:/.test(text)) {
      for (const part of text.split(/\s+/)) {
        const colon = part.indexOf(':');
        if (colon <= 0) continue;
        conditions.push([part.slice(0, colon), needle(part.slice(colon + 1))]);
      }
    } else conditions.push(['url', needle(text)]);
    return details => conditions.every(([key, test]) => test.test(details[key] === undefined ? '' : details[key]));
  }

  function responseBody(raw) {
    if (raw === 'emptyObj') return '{}';
    if (raw === 'emptyArr') return '[]';
    if (raw === 'emptyStr' || raw === undefined || raw === '') return '';
    return '';
  }

  const cookieValues = new Set(['', 'true', 'false', 'yes', 'y', 'no', 'n', 'ok', 'on', 'off', 'accept', 'accepted', 'notaccepted', 'reject',
    'rejected', 'allow', 'allowed', 'disallow', 'deny', 'denied', 'enable', 'enabled', 'disable', 'disabled', 'necessary', 'required',
    'hide', 'hidden', 'essential', 'nonessential', 'checked', 'unchecked', 'forbidden', 'forever', 'dismiss', 'dismissed', 'closed', 'done']);

  const storageValues = new Set(['undefined', 'false', 'true', 'null', '', 'emptyArr', 'emptyObj', 'yes', 'no', 'on', 'off',
    'accept', 'accepted', 'reject', 'rejected', 'allow', 'allowed', 'deny', 'denied', 'ok', '$remove$']);

  const scriptlets = {
    'set-constant'(chain, raw) {
      const resolved = constant(raw);
      if (resolved) trapChain(chain, (owner, name) => defineConstant(owner, name, resolved.value));
    },
    'abort-on-property-read'(chain) {
      trapChain(chain, (owner, name) => {
        const descriptor = ObjectDescriptor(owner, name);
        if (descriptor && descriptor.configurable === false) return;
        try { ObjectDefine(owner, name, { configurable: true, get: abort, set() {} }); } catch (_) {}
      });
    },
    'abort-on-property-write'(chain) {
      trapChain(chain, (owner, name) => {
        const descriptor = ObjectDescriptor(owner, name);
        if (descriptor && descriptor.configurable === false) return;
        let value = owner[name];
        try { ObjectDefine(owner, name, { configurable: true, get() { return value; }, set: abort }); } catch (_) {}
      });
    },
    'abort-current-script'(chain, search, context) {
      const text = needle(search), scope = needle(context);
      trapChain(chain, (owner, name) => {
        const descriptor = ObjectDescriptor(owner, name);
        if (descriptor && descriptor.configurable === false) return;
        let value = owner[name];
        const check = () => {
          const script = Doc.currentScript;
          if (!(script instanceof HTMLScriptElement)) return;
          const body = script.src ? script.src : script.textContent;
          if (text.test(body) && scope.test(body)) abort();
        };
        try {
          ObjectDefine(owner, name, {
            configurable: true,
            get() { check(); return value; },
            set(next) { check(); value = next; }
          });
        } catch (_) {}
      });
    },
    'abort-on-stack-trace'(chain, search) {
      const text = needle(search);
      trapChain(chain, (owner, name) => {
        const descriptor = ObjectDescriptor(owner, name);
        if (descriptor && descriptor.configurable === false) return;
        let value = owner[name];
        const check = () => { let stack = ''; try { stack = String(new Error().stack); } catch (_) {} if (text.test(stack)) abort(); };
        try { ObjectDefine(owner, name, { configurable: true, get() { check(); return value; }, set(next) { check(); value = next; } }); } catch (_) {}
      });
    },
    'prevent-addEventListener'(type, handler) {
      const kind = needle(type), body = needle(handler);
      wrap(EventTarget.prototype, 'addEventListener', original => function (event, listener, ...rest) {
        try {
          const code = listener && typeof listener === 'object' && typeof listener.handleEvent === 'function' ? source(listener.handleEvent) : source(listener);
          if (kind.test(event) && body.test(code)) return undefined;
        } catch (_) {}
        return ReflectApply(original, this, [event, listener, ...rest]);
      });
    },
    'prevent-setTimeout'(search, delay) { scriptlets.__timer('setTimeout', search, delay); },
    'prevent-setInterval'(search, delay) { scriptlets.__timer('setInterval', search, delay); },
    __timer(name, search, delay) {
      const text = needle(search);
      let wanted = null, invertDelay = false;
      if (typeof delay === 'string' && delay !== '') {
        invertDelay = delay.startsWith('!');
        const value = Number(invertDelay ? delay.slice(1) : delay);
        if (Number.isFinite(value)) wanted = value;
      }
      wrap(win, name, original => function (callback, wait, ...rest) {
        const matchesDelay = wanted === null || ((Number(wait) || 0) === wanted) !== invertDelay;
        if (matchesDelay && text.test(source(callback))) return ReflectApply(original, this, [function () {}, wait]);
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
      }, behavior === 'stay');
    },
    'remove-class'(classes, selector, behavior) {
      const names = String(classes || '').split(/\s*\|\s*/).filter(name => name !== '');
      if (names.length === 0) return;
      const query = selector || names.map(name => '.' + CSS.escape(name)).join(',');
      observe(() => {
        let nodes;
        try { nodes = Doc.querySelectorAll(query); } catch (_) { return; }
        for (const node of nodes) node.classList.remove(...names);
      }, behavior === 'stay');
    },
    'json-prune'(prunePaths, needlePaths) {
      const removals = String(prunePaths || '').split(/ +/).filter(Boolean);
      const required = String(needlePaths || '').split(/ +/).filter(Boolean);
      if (removals.length === 0) return;
      const clean = object => {
        if (object === null || typeof object !== 'object') return object;
        if (required.every(path => has(object, path))) for (const path of removals) prune(object, path);
        return object;
      };
      wrap(JSON, 'parse', original => function (...args) { return clean(ReflectApply(original, this, args)); });
      if (win.Response && Response.prototype) {
        wrap(Response.prototype, 'json', original => function (...args) { return ReflectApply(original, this, args).then(clean); });
      }
    },
    'prevent-fetch'(properties, body) {
      const matches = requestMatcher(properties);
      wrap(win, 'fetch', original => function (resource, init) {
        let details;
        try {
          const request = resource instanceof Request ? resource : null;
          details = { url: request ? request.url : String(resource), method: (init && init.method) || (request && request.method) || 'GET' };
        } catch (_) { return ReflectApply(original, this, [resource, init]); }
        if (!matches(details)) return ReflectApply(original, this, [resource, init]);
        return Promise.resolve(new Response(responseBody(body), { status: 200, statusText: 'OK', headers: { 'Content-Type': 'text/plain' } }));
      });
    },
    'prevent-xhr'(properties, body) {
      const matches = requestMatcher(properties);
      const proto = XMLHttpRequest.prototype;
      const blocked = new WeakMap();
      wrap(proto, 'open', original => function (method, url, ...rest) {
        try { if (matches({ method: String(method), url: String(url) })) blocked.set(this, String(url)); else blocked.delete(this); } catch (_) {}
        return ReflectApply(original, this, [method, url, ...rest]);
      });
      wrap(proto, 'send', original => function (...args) {
        if (!blocked.has(this)) return ReflectApply(original, this, args);
        const xhr = this, text = responseBody(body), url = blocked.get(this);
        const values = { readyState: 4, status: 200, statusText: 'OK', responseText: text, response: xhr.responseType === 'json' ? JSON.parse(text || 'null') : text, responseURL: url };
        for (const key of Object.keys(values)) { try { ObjectDefine(xhr, key, { configurable: true, get: () => values[key] }); } catch (_) {} }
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
    'remove-node-text'(nodeName, search) {
      const name = needle(nodeName), text = needle(search);
      if (text.empty) return;
      const scrub = node => {
        if (!name.test(node.nodeName.toLowerCase())) return;
        if (node.nodeType === 3 ? text.test(node.nodeValue) : text.test(node.textContent)) node.textContent = '';
      };
      const observer = new MutationObserver(records => {
        for (const record of records) for (const node of record.addedNodes) {
          scrub(node);
          if (node.nodeType === 1 && node.childNodes.length <= 8) for (const child of node.childNodes) if (child.nodeType === 3) scrub(child);
        }
      });
      observer.observe(Doc, { childList: true, subtree: true });
      win.addEventListener('load', () => SetTimeout(() => observer.disconnect(), 5000), { once: true });
    },
    'set-local-storage-item'(key, value) { scriptlets.__storage('localStorage', key, value); },
    'set-session-storage-item'(key, value) { scriptlets.__storage('sessionStorage', key, value); },
    __storage(kind, key, raw) {
      if (typeof key !== 'string' || key === '' || key.length > 256 || !storageValues.has(raw === undefined ? '' : raw)) return;
      let value = raw;
      if (raw === 'emptyArr') value = '[]';
      else if (raw === 'emptyObj') value = '{}';
      try {
        const storage = win[kind];
        if (raw === '$remove$') storage.removeItem(key); else storage.setItem(key, value);
      } catch (_) {}
    },
    'remove-cookie'(search) {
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
    },
    // Consent and "seen the notice" cookies, with the same safe values uBlock Origin allows.
    'set-cookie'(name, value, path) { scriptlets.__cookie(name, value, path, false); },
    'trusted-set-cookie'(name, value, path) { scriptlets.__cookie(name, value, path, true); },
    __cookie(name, raw, path, anyValue) {
      if (typeof name !== 'string' || !/^[\w.$%-]{1,128}$/.test(name)) return;
      let value = typeof raw === 'string' ? raw : '';
      if (anyValue) { if (value.length > 256 || /[;\r\n\x00-\x1f]/.test(value)) return; }
      else if (!cookieValues.has(value.toLowerCase()) && !/^\d{1,5}$/.test(value)) return;
      const where = path === 'none' ? '' : '; path=/';
      try {
        const current = '; ' + Doc.cookie + ';';
        if (current.indexOf('; ' + name + '=' + encodeURIComponent(value) + ';') !== -1) return;
        Doc.cookie = name + '=' + encodeURIComponent(value) + where + '; SameSite=Lax';
      } catch (_) {}
    },
    'trusted-set-local-storage-item'(key, value) {
      if (typeof key !== 'string' || key === '' || key.length > 256 || typeof value !== 'string' || value.length > 1024) return;
      try { if (value === '$remove$') win.localStorage.removeItem(key); else win.localStorage.setItem(key, value); } catch (_) {}
    },
    // Links that go through a redirector: point them at the real address found in their text or an attribute.
    'href-sanitizer'(selector, source) {
      if (typeof selector !== 'string' || selector === '') return;
      const from = typeof source === 'string' && source !== '' ? source : 'text';
      const sanitize = () => {
        let links;
        try { links = Doc.querySelectorAll(selector); } catch (_) { return; }
        for (const link of links) {
          if (!(link instanceof HTMLAnchorElement)) continue;
          let text = '';
          if (from === 'text') text = (link.textContent || '').trim();
          else if (/^\[[\w:-]+\]$/.test(from)) text = link.getAttribute(from.slice(1, -1)) || '';
          else if (from === '?url' || /^\?[\w-]+$/.test(from)) { try { text = new URL(link.href).searchParams.get(from.slice(1)) || ''; } catch (_) {} }
          try {
            const url = new URL(text, Doc.baseURI);
            if (/^https?:$/.test(url.protocol) && link.href !== url.href) link.setAttribute('href', url.href);
          } catch (_) {}
        }
      };
      observe(sanitize, true);
    },
    // JSON answers to matching requests lose the given paths (ad payloads in player configs).
    'json-prune-fetch-response'(prunePaths, needlePaths, properties) {
      const removals = String(prunePaths || '').split(/ +/).filter(Boolean);
      const required = String(needlePaths || '').split(/ +/).filter(Boolean);
      if (removals.length === 0 || typeof win.fetch !== 'function') return;
      const matches = requestMatcher(properties);
      wrap(win, 'fetch', original => function (resource, init) {
        const result = ReflectApply(original, this, [resource, init]);
        let details;
        try { details = { url: resource instanceof Request ? resource.url : String(resource), method: (init && init.method) || (resource instanceof Request && resource.method) || 'GET' }; }
        catch (_) { return result; }
        if (!matches(details)) return result;
        return result.then(response => response.clone().text().then(text => {
          let object;
          try { object = JSON.parse(text); } catch (_) { return response; }
          if (object === null || typeof object !== 'object' || !required.every(path => has(object, path))) return response;
          for (const path of removals) prune(object, path);
          return new Response(JSON.stringify(object), { status: response.status, statusText: response.statusText, headers: response.headers });
        }).catch(() => response));
      });
    },
    'json-prune-xhr-response'(prunePaths, needlePaths, properties) {
      const removals = String(prunePaths || '').split(/ +/).filter(Boolean);
      const required = String(needlePaths || '').split(/ +/).filter(Boolean);
      if (removals.length === 0 || !win.XMLHttpRequest) return;
      const matches = requestMatcher(properties);
      const proto = XMLHttpRequest.prototype;
      const nativeText = ObjectDescriptor(proto, 'responseText'), nativeResponse = ObjectDescriptor(proto, 'response');
      if (!nativeText || !nativeResponse) return;
      wrap(proto, 'open', original => function (method, url, ...rest) {
        try {
          if (matches({ method: String(method), url: String(url) })) {
            const xhr = this;
            let cache = null;
            const pruned = () => {
              if (cache !== null) return cache;
              const text = ReflectApply(nativeText.get, xhr, []);
              cache = text;
              if (xhr.readyState !== 4) { cache = null; return text; }
              try {
                const object = JSON.parse(text);
                if (object !== null && typeof object === 'object' && required.every(path => has(object, path))) {
                  for (const path of removals) prune(object, path);
                  cache = JSON.stringify(object);
                }
              } catch (_) {}
              return cache;
            };
            ObjectDefine(xhr, 'responseText', { configurable: true, get: pruned });
            ObjectDefine(xhr, 'response', { configurable: true, get() {
              const type = xhr.responseType;
              if (type === '' || type === 'text') return pruned();
              if (type === 'json') { try { return JSON.parse(pruned()); } catch (_) { return null; } }
              return ReflectApply(nativeResponse.get, xhr, []);
            } });
          }
        } catch (_) {}
        return ReflectApply(original, this, [method, url, ...rest]);
      });
    },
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

  for (const call of calls.slice(0, 256)) {
    if (!Array.isArray(call) || typeof call[0] !== 'string' || call[0].startsWith('__')) continue;
    const scriptlet = Object.prototype.hasOwnProperty.call(scriptlets, call[0]) ? scriptlets[call[0]] : null;
    if (typeof scriptlet !== 'function') continue;
    try { scriptlet(...call.slice(1, 11).map(value => (typeof value === 'string' ? value : ''))); } catch (_) {}
  }
})
