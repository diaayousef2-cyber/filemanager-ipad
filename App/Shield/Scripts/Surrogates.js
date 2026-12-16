// File Manager anti-adblock defense. Runs in the page's own JavaScript world at document start, in every
// frame where request blocking is on, before any page script.
//
// When a known ad or analytics script fails to load (because a list blocked it), the page receives a normal
// `load` event instead of `error`, and a harmless stand-in for that script's API, as uBlock Origin's
// redirect resources do. Blocked bait requests (fetch, XMLHttpRequest) succeed with an empty answer. Common
// ad-blocker detector libraries are replaced by versions that never detect anything. Nothing here runs
// unless a script or request actually failed, so pages where ads are allowed are untouched.
(function () {
  'use strict';
  const win = window, Doc = document;
  const ObjectDefine = Object.defineProperty, ObjectDescriptor = Object.getOwnPropertyDescriptor, ReflectApply = Reflect.apply;
  const HasOwn = Object.prototype.hasOwnProperty;
  const SetTimeout = win.setTimeout.bind(win);
  const noop = function () {};
  const later = fn => { if (typeof fn === 'function') SetTimeout(() => { try { fn(); } catch (_) {} }, 1); };

  // Functions this script replaces report the original source, so `Function.prototype.toString` checks pass.
  const natives = new WeakMap();
  const FunctionToString = Function.prototype.toString;
  try {
    const toString = new Proxy(FunctionToString, {
      apply(target, self, args) { return natives.has(self) ? natives.get(self) : ReflectApply(target, self, args); }
    });
    natives.set(toString, ReflectApply(FunctionToString, FunctionToString, []));
    Function.prototype.toString = toString;
  } catch (_) {}
  function disguise(replacement, original) {
    try { natives.set(replacement, ReflectApply(FunctionToString, original, [])); } catch (_) {}
    return replacement;
  }

  // A chainable no-op: every method returns the stub itself, so `a.b().c(x).d()` never throws.
  function stub(fields) {
    const own = fields || {};
    const method = function () { return proxy; };
    const proxy = new Proxy(method, {
      get(target, key) {
        if (HasOwn.call(own, key)) return own[key];
        if (key === 'then') return undefined;
        if (key === Symbol.toPrimitive || key === 'toString' || key === 'valueOf') return () => '';
        if (key === Symbol.iterator) return function* () {};
        if (key === 'length') return 0;
        return method;
      },
      set(target, key, value) { own[key] = value; return true; },
      apply() { return proxy; },
      construct() { return proxy; }
    });
    return proxy;
  }

  function define(name, value) {
    try { win[name] = value; } catch (_) {}
    if (win[name] !== value) { try { ObjectDefine(win, name, { value, configurable: true, writable: true }); } catch (_) {} }
  }

  // MARK: Stand-ins

  function adsbygoogle() {
    const fill = () => {
      const slots = Doc.querySelectorAll('ins.adsbygoogle');
      for (let i = 0; i < slots.length && i < 64; i++) {
        const slot = slots[i];
        if (slot.hasAttribute('data-adsbygoogle-status')) continue;
        slot.setAttribute('data-adsbygoogle-status', 'done');
        slot.setAttribute('data-ad-status', 'unfilled');
        const frame = Doc.createElement('iframe');
        frame.id = 'aswift_' + i;
        frame.setAttribute('style', 'width:1px!important;height:1px!important;max-width:1px!important;max-height:1px!important;border:0!important');
        frame.setAttribute('aria-hidden', 'true');
        frame.tabIndex = -1;
        slot.appendChild(frame);
      }
    };
    define('adsbygoogle', { loaded: true, push() { try { fill(); } catch (_) {} return 1; } });
    if (Doc.readyState === 'loading') Doc.addEventListener('DOMContentLoaded', () => { try { fill(); } catch (_) {} }, { once: true });
    else try { fill(); } catch (_) {}
  }

  function gpt() {
    const existing = win.googletag;
    const queue = existing && Array.isArray(existing.cmd) ? existing.cmd.slice() : [];
    const run = fn => { if (typeof fn === 'function') { try { fn(); } catch (_) {} } };
    const slot = id => stub({ getSlotElementId: () => id, getAdUnitPath: () => '', getTargeting: () => [], getTargetingKeys: () => [],
      getSizes: () => [], getResponseInformation: () => null, getHtml: () => '' });
    const pubads = stub({ getSlots: () => [], getTargeting: () => [], getTargetingKeys: () => [], isInitialLoadDisabled: () => false, refresh: noop });
    const tag = {
      apiReady: true, pubadsReady: true, _loaded_: true,
      cmd: { push() { for (const fn of arguments) run(fn); return 1; }, length: 0 },
      pubads: () => pubads,
      defineSlot: (path, size, id) => slot(id),
      defineOutOfPageSlot: (path, id) => slot(typeof id === 'string' ? id : ''),
      display: noop, enableServices: noop, disablePublisherConsole: noop, openConsole: noop, setAdIframeTitle: noop, setConfig: noop,
      destroySlots: () => true, getConfig: () => ({}), getVersion: () => '', sizeMapping: () => stub({ build: () => [] }),
      companionAds: () => stub(), content: () => stub()
    };
    define('googletag', tag);
    for (const fn of queue) run(fn);
  }

  function analytics() {
    const name = typeof win.GoogleAnalyticsObject === 'string' && /^[A-Za-z_$][\w$]{0,31}$/.test(win.GoogleAnalyticsObject) ? win.GoogleAnalyticsObject : 'ga';
    const old = win[name];
    const tracker = stub({ get: () => undefined });
    const ga = function () {
      const args = arguments;
      if (typeof args[0] === 'function') { const ready = args[0]; later(() => ready(tracker)); return; }
      for (let i = 0; i < args.length; i++) {
        const fields = args[i];
        if (fields && typeof fields === 'object' && typeof fields.hitCallback === 'function') later(fields.hitCallback);
      }
    };
    ga.create = () => tracker; ga.getByName = () => tracker; ga.getAll = () => [tracker]; ga.remove = noop; ga.loaded = true;
    define(name, ga);
    if (old && Array.isArray(old.q)) for (const queued of old.q) { try { ReflectApply(ga, null, Array.from(queued)); } catch (_) {} }
  }

  function tagManager() {
    const layer = win.dataLayer;
    const callback = item => {
      if (!item || typeof item !== 'object') return;
      if (typeof item.eventCallback === 'function') later(item.eventCallback);
      // gtag('event', name, { event_callback })
      if (item[0] === 'event' && item[2] && typeof item[2].event_callback === 'function') later(item[2].event_callback);
    };
    if (layer && typeof layer.push === 'function') {
      // The anti-flicker snippet keeps the page invisible until the tag manager loads.
      try { if (layer.hide && typeof layer.hide.end === 'function') { const end = layer.hide.end; layer.hide.end = noop; end(); } } catch (_) {}
      try { for (const item of Array.from(layer)) callback(item); } catch (_) {}
      const push = layer.push;
      try {
        layer.push = disguise(function () {
          for (let i = 0; i < arguments.length; i++) callback(arguments[i]);
          return ReflectApply(push, this, arguments);
        }, push);
      } catch (_) {}
    }
    try { Doc.documentElement.classList.remove('async-hide'); } catch (_) {}
    if (!win.google_tag_manager) define('google_tag_manager', stub());
  }

  function apstag() {
    define('apstag', {
      _Q: [], init: noop, setDisplayBids: noop, dpa: noop, rpa: noop, upa: noop, targetingKeys: () => [],
      fetchBids(config, done) { if (typeof done === 'function') later(() => done([])); }
    });
  }

  function bait() {
    for (const [name, value] of [['canRunAds', true], ['canShowAds', true], ['isAdBlockActive', false], ['adblockDetected', false]]) {
      if (!(name in win)) define(name, value);
    }
  }

  // MARK: Detector defusers (FuckAdBlock, BlockAdBlock, SniffAdBlock)

  const Detector = function () {};
  Detector.prototype = {
    onDetected() { return this; },
    onNotDetected(fn) { later(fn); return this; },
    on(detected, fn) { if (!detected) later(fn); return this; },
    check() { return true; },
    emitEvent() { return this; },
    clearEvent: noop,
    setOption() { return this; }
  };
  const detector = new Detector();
  function defuseDetectors() {
    for (const name of ['fuckAdBlock', 'blockAdBlock', 'sniffAdBlock']) {
      try { ObjectDefine(win, name, { configurable: true, get: () => detector, set: noop }); } catch (_) {}
    }
    for (const name of ['FuckAdBlock', 'BlockAdBlock', 'SniffAdBlock']) {
      try { ObjectDefine(win, name, { configurable: true, get: () => Detector, set: noop }); } catch (_) {}
    }
  }
  defuseDetectors();

  // MARK: Failed scripts become loaded ones

  const catalog = [
    [/googlesyndication\.com\/pagead\/js\/(?:adsbygoogle|show_ads(?:_impl)?)\.js|\/adsbygoogle\.js/i, adsbygoogle],
    [/(?:googletagservices\.com|securepubads\.g\.doubleclick\.net)\/tag\/js\/gpt\.js/i, gpt],
    [/google-analytics\.com\/(?:analytics|ga)\.js/i, analytics],
    [/googletagmanager\.com\/(?:gtm\.js|gtag\/js)/i, tagManager],
    [/amazon-adsystem\.com\/aax2\/apstag\.js/i, apstag],
    [/(?:fuck|block|sniff)adblock[^/?#]*\.js/i, defuseDetectors],
    [/\/(?:ads?|adframe|advert(?:isement|ising|s)?|banners?|pagead|show_ads|prebid[^/?#]*)\.js(?:[?#]|$)/i, bait]
  ];
  const standIn = url => { for (const [pattern, install] of catalog) if (pattern.test(url)) return install; return null; };

  // Ad images detectors load to see whether they fail.
  const baitImage = /(?:pagead|doubleclick|googlesyndication|adservice|\/ads?\/|\/adv?erts?\/|\/banners?\/|[/_-]ad[_-]?(?:banner|image|unit)?)[^?#]*\.(?:gif|png|jpe?g|webp)(?:[?#]|$)/i;

  const imageGuard = event => {
    const target = event.target;
    if (!(target instanceof HTMLImageElement) || !baitImage.test(target.src || '')) return;
    event.stopImmediatePropagation();
    try { target.dispatchEvent(new Event('load')); } catch (_) {}
  };
  // Detectors often use detached images (new Image()), whose errors never reach window: a capture listener on
  // the image itself runs before the page's own error handlers.
  const imageSource = win.HTMLImageElement && ObjectDescriptor(HTMLImageElement.prototype, 'src');
  if (imageSource && imageSource.set && imageSource.configurable) {
    const guarded = new WeakSet();
    const set = disguise(function (value) {
      try { if (!guarded.has(this) && baitImage.test(String(value))) { guarded.add(this); this.addEventListener('error', imageGuard, true); } } catch (_) {}
      return ReflectApply(imageSource.set, this, [value]);
    }, imageSource.set);
    try { ObjectDefine(HTMLImageElement.prototype, 'src', { ...imageSource, set }); } catch (_) {}
  }

  win.addEventListener('error', event => {
    const target = event.target;
    if (target instanceof HTMLImageElement) { imageGuard(event); return; }
    if (!(target instanceof HTMLScriptElement)) return;
    const url = target.src;
    const install = url && standIn(url);
    if (!install) return;
    // Page listeners (on window after this one, and on the element) never see the failure.
    event.stopImmediatePropagation();
    try { install(); } catch (_) {}
    try { target.dispatchEvent(new Event('load')); } catch (_) {}
  }, true);

  // MARK: Bait requests that fail succeed instead

  const baitRequest = /(?:googlesyndication|googleadservices|doubleclick\.net|adservice\.google|amazon-adsystem|adnxs\.com|pagead2|\/ads?\.js|adsbygoogle|\/ad(?:s|vert(?:ising|isement)?|frame|banner)[/.?-])/i;

  const nativeFetch = win.fetch;
  if (typeof nativeFetch === 'function') {
    try {
      win.fetch = disguise(function (resource) {
        const result = ReflectApply(nativeFetch, this, arguments);
        let url = '';
        try { url = resource instanceof Request ? resource.url : String(resource); } catch (_) {}
        if (!baitRequest.test(url)) return result;
        return result.catch(error => {
          if (error && error.name === 'AbortError') throw error;
          return new Response('', { status: 200, statusText: 'OK' });
        });
      }, nativeFetch);
    } catch (_) {}
  }

  const XHR = win.XMLHttpRequest;
  if (XHR && XHR.prototype && typeof XHR.prototype.open === 'function') {
    const open = XHR.prototype.open;
    const watched = new WeakSet(), synthetic = new WeakSet();
    const watch = xhr => {
      if (watched.has(xhr)) return;
      watched.add(xhr);
      let faked = false;
      const guard = event => {
        if (synthetic.has(event)) return;
        if (!faked) {
          const failed = event.type === 'error' || (event.type === 'readystatechange' && xhr.readyState === 4 && xhr.status === 0);
          if (!failed) return;
          faked = true;
          const values = { readyState: 4, status: 200, statusText: 'OK', responseText: '', response: xhr.responseType === 'json' ? null : '' };
          for (const key of Object.keys(values)) { try { ObjectDefine(xhr, key, { configurable: true, get: () => values[key] }); } catch (_) {} }
          SetTimeout(() => {
            for (const type of ['readystatechange', 'load', 'loadend']) {
              const replacement = new Event(type);
              synthetic.add(replacement);
              try { xhr.dispatchEvent(replacement); } catch (_) {}
            }
          }, 0);
        }
        // Once faked, the real failure events never reach the page.
        event.stopImmediatePropagation();
      };
      for (const type of ['readystatechange', 'error', 'loadend', 'timeout']) xhr.addEventListener(type, guard);
    };
    try {
      XHR.prototype.open = disguise(function (method, url) {
        try { if (baitRequest.test(String(url))) watch(this); } catch (_) {}
        return ReflectApply(open, this, arguments);
      }, open);
    } catch (_) {}
  }
})();
