// File Manager anti-adblock defense. Runs in the page's own JavaScript world at document start, in every frame
// where request blocking is on, before any page script. Joined with the page kit and the stand-ins.
//
// When a list blocks an ad or analytics script, the page receives its normal `load` event and a harmless
// stand-in for the script's interface. Blocked bait requests (fetch, XMLHttpRequest, beacons, images) succeed
// with a plausible answer. Nothing here acts unless a load actually failed, so pages where ads are allowed,
// and requests that work, are untouched. `config.redirects` are the lists' own `$redirect` rules for this page.
(function (kit, standIns, config) {
  'use strict';
  const win = window, apply = kit.apply;
  const SetTimeout = win.setTimeout.bind(win);
  let redirects = null;

  const baitRequest = /(?:googlesyndication|googleadservices|doubleclick\.net|adservice\.google|amazon-adsystem|adnxs\.com|pagead2?|2mdn\.net|imasdk\.googleapis|fundingchoicesmessages|googletagservices|securepubads|google-analytics|googletagmanager|taboola|outbrain|criteo|popads|propellerads|exoclick|adsterra|adblockanalytics|\/ads?(?:[-_.]\w+)?\.js|adsbygoogle|prebid|[/._-]ad(?:s|vert(?:s|ising|isements?)?|frame|banner|server|unit)?[/.?_-])/i;
  const baitImage = /(?:pagead|doubleclick|googlesyndication|adservice|\/ads?\/|\/adv?erts?\/|\/banners?\/|[/_-]ad(?:s|vert)?[_-]?(?:banner|image|unit|choices)?)[^?#]*\.(?:gif|png|jpe?g|webp|svg)(?:[?#]|$)/i;
  /// The resource a list answers this address with. Asked only about loads that failed.
  function listed(url, kind) {
    if (!redirects) {
      redirects = [];
      for (const [pattern, resource, kinds] of Array.isArray(config && config.redirects) ? config.redirects : []) { try { redirects.push([new RegExp(pattern, 'i'), String(resource), String(kinds || '')]); } catch (_) {} }
    }
    for (const [pattern, resource, kinds] of redirects) if ((!kinds || kinds.includes(kind)) && pattern.test(url)) return resource;
    return '';
  }
  const known = (url, kind) => { const resource = listed(url, kind); return resource || baitRequest.test(url) ? { resource } : null; };
  /// A failure the network explains (the iPad is offline) stays a failure.
  const online = () => win.navigator.onLine !== false;
  const absolute = value => { try { return new URL(String(value), document.baseURI).href; } catch (_) { return String(value); } };

  // MARK: What a blocked address answers

  function answer(url, resource) {
    const path = url.split(/[?#]/, 1)[0].toLowerCase();
    if (/noopvast|noopvmap/.test(resource) || standIns.sources.vast.test(path) && !/\.js$/.test(path))
      return ['text/xml; charset=UTF-8', /vmap/.test(resource + path) ? '<vmap:VMAP xmlns:vmap="http://www.iab.net/videosuite/vmap" version="1.0"></vmap:VMAP>' : '<?xml version="1.0" encoding="UTF-8"?><VAST version="3.0"></VAST>'];
    if (/json/.test(resource) || /\.json$/.test(path)) return ['application/json; charset=UTF-8', '{}'];
    if (/\.(?:gif|png|jpe?g|webp)$/.test(path)) return ['image/gif', 'GIF89a\x01\x00\x01\x00\x80\x00\x00\x00\x00\x00\xff\xff\xff!\xf9\x04\x01\x00\x00\x00\x00,\x00\x00\x00\x00\x01\x00\x01\x00\x00\x02\x01D\x00;'];
    if (/\.html?$/.test(path)) return ['text/html; charset=UTF-8', '<!doctype html><html><head></head><body></body></html>'];
    if (/\.js$/.test(path) || /\/(?:js|gtag)\/?$/.test(path) || standIns.find(url)) {
      // Detectors measure the file and look for its own words.
      const name = path.split('/').pop() || 'script.js', word = standIns.sources.adsbygoogle.test(path) ? 'adsbygoogle googlesyndication google_ad_client' : name.replace(/\W+/g, ' ');
      let body = '(function(sttc){"use strict";/* ' + word + ' */';
      for (let i = 0; body.length < 24000; i++) body += 'var a' + i.toString(36) + '=function(a){return a&&a.' + (word.split(' ')[i % 3] || 'x') + '||' + (i * 7919 % 100003) + '};';
      return ['text/javascript; charset=UTF-8', body + '}).call(this,"");'];
    }
    return ['text/plain; charset=UTF-8', ''];
  }

  // MARK: Scripts, stylesheets and images

  const answered = new WeakSet();
  function loaded(target) { SetTimeout(() => { try { target.dispatchEvent(new Event('load')); } catch (_) {} }, 0); }

  win.addEventListener('error', event => {
    const target = event.target;
    if (!target || target === win || !online()) return;
    if (target instanceof HTMLScriptElement) {
      const url = target.src, resource = url && listed(url, 's'), maker = url && (standIns.find(url) || standIns.named(resource.replace(/(?:\.js)?(?::\d+)?$/, '')));
      if (!url || !maker && !resource) return;
      // Page listeners (on window after this one, and on the element) never see the failure.
      event.stopImmediatePropagation();
      standIns.install(maker);
      try { target.dispatchEvent(new Event('load')); } catch (_) {}
    } else if (target instanceof HTMLLinkElement) {
      if (!baitRequest.test(target.href) && !listed(target.href, 'c')) return;
      event.stopImmediatePropagation(); loaded(target);
    }
  }, true);

  const pictures = new WeakSet();
  function standForImage(event) {
    const image = event.target, url = image && image.src || '';
    if (!url || !online() || !baitImage.test(url) && !baitRequest.test(url) && !listed(url, 'i')) return;
    event.stopImmediatePropagation();
    if (answered.has(event)) return;
    answered.add(event); pictures.add(image);
    try { image.dispatchEvent(new Event('load')); } catch (_) {}
  }

  // MARK: Requests, in this window and in the blank frames a page opens to reach untouched ones

  kit.everywhere(realm => {
    // An image outside the document reports its errors to nobody else: this listener is there before the page's.
    const watchImage = image => { try { image.addEventListener('error', standForImage, true); } catch (_) {} };
    kit.constructor(realm, 'Image', watchImage);
    const watched = new WeakSet();
    kit.setter(realm.HTMLImageElement.prototype, 'src', (write, self, value) => { if (!watched.has(self)) { watched.add(self); watchImage(self); } return write(value); });
    for (const name of ['naturalWidth', 'naturalHeight']) kit.getter(realm.HTMLImageElement.prototype, name, (read, self) => { const value = read(); return value === 0 && pictures.has(self) ? 1 : value; });

    if (typeof realm.fetch === 'function') {
      const faces = new WeakMap();
      for (const name of ['url', 'type', 'status', 'ok', 'statusText', 'redirected', 'body'])
        kit.getter(realm.Response.prototype, name, (read, self) => { const face = faces.get(self); return face && name in face ? face[name] : read(); });
      kit.method(realm, 'fetch', (original, self, args) => {
        const result = apply(original, self, args);
        return result.catch(error => {
          if (error && error.name === 'AbortError' || !online()) throw error;
          const init = args[1] || {}, request = args[0] instanceof realm.Request ? args[0] : null, url = absolute(request ? request.url : args[0]), ad = known(url, 'x');
          if (!ad) throw error;
          const resource = ad.resource;
          const mode = init.mode || request && request.mode || 'cors', head = String(init.method || request && request.method || 'GET').toUpperCase() === 'HEAD';
          const [type, text] = answer(url, resource), opaque = mode === 'no-cors' && new URL(url).origin !== location.origin;
          const headers = opaque ? {} : { 'content-type': type, 'cache-control': 'private, max-age=3600', 'date': new Date().toUTCString() };
          if (!opaque && head) headers['content-length'] = String(text.length);
          const response = new realm.Response(opaque || head ? null : text, { status: 200, headers });
          faces.set(response, opaque ? { url: '', type: 'opaque', status: 0, ok: false, statusText: '', body: null, redirected: false }
            : { url, type: new URL(url).origin === location.origin ? 'basic' : 'cors', statusText: '', redirected: false });
          return response;
        });
      });
    }

    if (typeof realm.XMLHttpRequest === 'function') {
      const proto = realm.XMLHttpRequest.prototype, requests = new WeakMap(), faces = new WeakMap(), ours = new WeakSet();
      const settle = xhr => {
        const { url, method } = requests.get(xhr), { resource } = known(url, 'x'), [type, text] = answer(url, resource), body = method === 'HEAD' ? '' : text;
        const headers = { 'content-type': type, 'content-length': String(text.length), 'cache-control': 'private, max-age=3600', 'date': new Date().toUTCString() };
        let value = body;
        try {
          if (xhr.responseType === 'json') value = JSON.parse(body || 'null');
          else if (xhr.responseType === 'arraybuffer') value = new TextEncoder().encode(body).buffer;
          else if (xhr.responseType === 'blob') value = new Blob([body], { type });
          else if (xhr.responseType === 'document') value = new DOMParser().parseFromString(body, /xml/.test(type) ? 'text/xml' : 'text/html');
        } catch (_) { value = null; }
        faces.set(xhr, { readyState: 4, status: 200, statusText: '', responseURL: url, response: value, responseText: body, responseXML: xhr.responseType === 'document' ? value : null, headers });
      };
      const guard = event => {
        const xhr = event.target;
        if (ours.has(event) || !requests.has(xhr)) return;
        if (!faces.has(xhr)) {
          const failed = event.type === 'error' || event.type === 'readystatechange' && xhr.readyState === 4 && xhr.status === 0;
          if (!failed || !online() || !requests.get(xhr).sent || !known(requests.get(xhr).url, 'x')) return;
          settle(xhr);
          SetTimeout(() => {
            const total = faces.has(xhr) ? faces.get(xhr).responseText.length : 0;
            for (const type of ['readystatechange', 'load', 'loadend']) {
              const event = type === 'readystatechange' ? new realm.Event(type) : new realm.ProgressEvent(type, { lengthComputable: true, loaded: total, total });
              ours.add(event);
              try { xhr.dispatchEvent(event); } catch (_) {}
            }
          }, 0);
        }
        // Once answered, the real failure never reaches the page.
        event.stopImmediatePropagation();
      };
      // Listening from the start: a page may set its own `onerror` before it calls `open`.
      kit.constructor(realm, 'XMLHttpRequest', xhr => { for (const type of ['readystatechange', 'error', 'loadend']) xhr.addEventListener(type, guard); });
      kit.method(proto, 'open', (original, self, args) => {
        faces.delete(self);
        requests.set(self, { url: absolute(args[1]), method: String(args[0]).toUpperCase(), sync: args[2] === false, sent: false });
        return apply(original, self, args);
      });
      kit.method(proto, 'send', (original, self, args) => {
        const request = requests.get(self);
        if (!request) return apply(original, self, args);
        request.sent = true;
        if (!request.sync) return apply(original, self, args);
        try { return apply(original, self, args); } catch (error) { if (!online() || !known(request.url, 'x')) throw error; settle(self); return undefined; }
      });
      for (const name of ['readyState', 'status', 'statusText', 'responseURL', 'response', 'responseText', 'responseXML'])
        kit.getter(proto, name, (read, self) => { const face = faces.get(self); return face ? face[name] : read(); });
      kit.method(proto, 'getResponseHeader', (original, self, args) => { const face = faces.get(self); return face ? face.headers[String(args[0]).toLowerCase()] || null : apply(original, self, args); });
      kit.method(proto, 'getAllResponseHeaders', (original, self, args) => { const face = faces.get(self); return face ? Object.entries(face.headers).map(([name, value]) => name + ': ' + value + '\r\n').join('') : apply(original, self, args); });
    }

    // A blocked beacon answers false; one that was sent never does (unless its body is over the limit).
    if (realm.Navigator && realm.Navigator.prototype.sendBeacon) kit.method(realm.Navigator.prototype, 'sendBeacon', (original, self, args) => {
      const sent = apply(original, self, args), body = args[1], size = body ? body.size || body.byteLength || body.length || 0 : 0;
      return sent || online() && /^https?:/i.test(absolute(args[0])) && size <= 65536;
    });
  });
  kit.watchFrames();

  // Workers a page builds from its own text can ask for bait too, and no script of ours runs in them. Where a
  // stronger method is in use, their `fetch` gets the same guard.
  if (config && config.strong && typeof win.Worker === 'function' && win.URL && URL.createObjectURL) {
    const texts = new Map();
    kit.method(URL, 'createObjectURL', (original, self, args) => {
      const url = apply(original, self, args), blob = args[0];
      if (blob instanceof Blob && blob.size < 4194304 && !/^(?:image|video|audio|font)\//.test(blob.type)) { if (texts.size >= 32) texts.delete(texts.keys().next().value); texts.set(url, blob); }
      return url;
    });
    const guard = function (source) {
      const bait = new RegExp(source, 'i');
      self.fetch = new Proxy(self.fetch, { apply(target, owner, args) {
        const result = Reflect.apply(target, owner, args);
        let url = '';
        try { url = args[0] instanceof Request ? args[0].url : String(args[0]); } catch (_) {}
        return bait.test(url) ? result.catch(error => { if (error && error.name === 'AbortError') throw error; return new Response('', { status: 200 }); }) : result;
      } });
    };
    kit.constructor(win, 'Worker', null, args => {
      const blob = texts.get(String(args[0]));
      if (!blob) return args;
      return [URL.createObjectURL(new Blob(['(' + guard + ')(' + JSON.stringify(baitRequest.source) + ');', blob], { type: blob.type || 'text/javascript' })), ...args.slice(1)];
    });
  }
})
