// File Manager anti-adblock cloak. Runs in the page's own JavaScript world at document start, only where the
// "Cloak" anti-adblock method is chosen or was needed. Joined with the page kit.
//
// Ad-blocker detectors insert bait elements named like ad slots (`div.adsbox`, `#ad-banner`, `.pub_300x250`)
// and measure them: a zero height, `display: none`, an empty client-rect list or a failed visibility check
// means an ad blocker hid them. Here, a hidden element that looks like such bait (an ad-like class or id and
// no real content) reports believable values instead. Real page content is never affected, and nothing is
// changed for elements that are visible. Measurements of anything else go straight to the browser.
(function (kit) {
  'use strict';
  const apply = kit.apply, HasOwn = Object.prototype.hasOwnProperty;
  const baitName = /(?:^|[\s_-])(?:ads?|adv|advert(?:s|ising|isement)?|adsbox|adsbygoogle|ad-?(?:banner|slot|unit|container|wrapper|zone|placement|box|frame|text|space|block|label|area|content|holder|sense)|banners?-?ads?|pub_\d+x\d+m?|textads?|sponsor(?:ed)?|doubleclick|google-?ads?|afs_ads|ad\d+|adbanner|adbox|adzone|advertisement|carbon-?ads?|dfp|gpt-ad)(?:$|[\s_-])/i;
  const camelName = /(?:^|\s)(?:ad(?:Box|Banner|Slot|Unit|Container|Wrapper|Zone|Space|Text|Block|Content|Sense|Holder|Link|Image|Header|Top|Bottom|Left|Right)|(?:banner|text|google|top|header|footer|side)Ads?)(?=$|[\sA-Z_\d-])/;

  kit.everywhere(realm => {
    const nativeComputed = realm.getComputedStyle, doc = realm.document;
    /// Bait: an element with an ad-like class or id and little or no content, hidden by a stylesheet.
    function isBait(element) {
      if (!element || element.nodeType !== 1 || element === doc.documentElement || element === doc.body) return false;
      const name = (typeof element.id === 'string' ? element.id : '') + ' ' + (typeof element.className === 'string' ? element.className : '');
      if (name.length < 3 || !baitName.test(name) && !camelName.test(name)) return false;
      if (element.children.length > 3 || (element.textContent || '').trim().length > 60) return false;
      return !element.querySelector('img[src],video,iframe[src],canvas,picture');
    }
    /// Hidden by the shield, not by the page itself: an inline `display: none` is the page's own.
    function hidden(element) {
      try {
        if (element.style && (element.style.display === 'none' || element.style.visibility === 'hidden')) return false;
        for (let node = element, depth = 0; node && node.nodeType === 1 && depth < 4; node = node.parentElement, depth++) {
          const style = apply(nativeComputed, realm, [node]);
          if (style.display === 'none' || style.visibility === 'hidden') return true;
        }
      } catch (_) {}
      return false;
    }
    const cloaked = element => isBait(element) && element.isConnected && hidden(element);
    /// A plausible size: the element's own declared one, else a line of text by the page's width.
    function size(element, axis) {
      const declared = parseFloat(axis === 'height' ? element.style.height : element.style.width);
      if (Number.isFinite(declared) && declared > 0) return Math.round(declared);
      const named = /(\d{2,4})x(\d{2,4})/.exec(element.className || '');
      if (named) return Number(axis === 'height' ? named[2] : named[1]);
      return axis === 'height' ? 18 : Math.max(1, Math.min(300, realm.innerWidth || 300));
    }
    const box = realm.HTMLElement.prototype, element = realm.Element.prototype;
    const measure = (proto, name, axis) => kit.getter(proto, name, (read, self) => { const value = read(); return value === 0 && cloaked(self) ? size(self, axis) : value; });
    measure(box, 'offsetHeight', 'height'); measure(box, 'offsetWidth', 'width');
    for (const name of ['clientHeight', 'scrollHeight']) measure(element, name, 'height');
    for (const name of ['clientWidth', 'scrollWidth']) measure(element, name, 'width');
    kit.getter(box, 'offsetParent', (read, self) => { const value = read(); return value === null && cloaked(self) ? doc.body : value; });
    const rect = self => new realm.DOMRect(0, 0, size(self, 'width'), size(self, 'height'));
    kit.method(element, 'getBoundingClientRect', (original, self, args) => { const value = apply(original, self, args); return value.width === 0 && value.height === 0 && cloaked(self) ? rect(self) : value; });
    kit.method(element, 'getClientRects', (original, self, args) => {
      const value = apply(original, self, args);
      if (value.length > 0 || !cloaked(self)) return value;
      const list = Object.create(Object.getPrototypeOf(value), { 0: { value: rect(self), enumerable: true }, length: { value: 1 }, item: { value: index => index === 0 ? list[0] : null } });
      return list;
    });
    kit.method(element, 'checkVisibility', (original, self, args) => apply(original, self, args) || cloaked(self));
    // getComputedStyle: display and visibility of cloaked bait read as shown.
    kit.method(realm, 'getComputedStyle', (original, self, args) => {
      const style = apply(original, self === undefined ? realm : self, args), target = args[0];
      if (args[1] || !style || style.display !== 'none' && style.visibility !== 'hidden' || !cloaked(target)) return style;
      const shown = { display: 'block', visibility: 'visible', opacity: '1', height: size(target, 'height') + 'px', width: size(target, 'width') + 'px' };
      return new Proxy(style, {
        get(inner, key) {
          if (typeof key === 'string' && HasOwn.call(shown, key)) return shown[key];
          if (key === 'getPropertyValue') return name => HasOwn.call(shown, name) ? shown[name] : apply(inner.getPropertyValue, inner, [name]);
          const value = Reflect.get(inner, key, inner);
          return typeof value === 'function' ? value.bind(inner) : value;
        }
      });
    });
    // A hidden element never intersects anything: bait watched this way is reported as in view.
    if (typeof realm.IntersectionObserver === 'function') {
      const face = new WeakMap();
      for (const name of ['isIntersecting', 'intersectionRatio', 'boundingClientRect', 'intersectionRect'])
        kit.getter(realm.IntersectionObserverEntry && realm.IntersectionObserverEntry.prototype, name, (read, self) => {
          const value = read();
          if (!face.has(self)) face.set(self, cloaked(self.target));
          return !face.get(self) ? value : name === 'isIntersecting' ? true : name === 'intersectionRatio' ? 1 : rect(self.target);
        });
    }
  });
  kit.watchFrames();
})
