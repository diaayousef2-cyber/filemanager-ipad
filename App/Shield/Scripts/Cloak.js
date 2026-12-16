// File Manager anti-adblock cloak. Runs in the page's own JavaScript world at document start, only where the
// "Cloak" anti-adblock method is chosen.
//
// Ad-blocker detectors insert bait elements named like ad slots (`div.adsbox`, `#ad-banner`, `.pub_300x250`)
// and measure them: a zero height, `display: none`, an empty client-rect list or a failed visibility check
// means an ad blocker hid them. Here, a hidden element that looks like such bait (an ad-like class or id and
// no real content) reports believable values instead. Real page content is never affected, and nothing is
// changed for elements that are visible. Measurements of anything else go straight to the browser.
(function () {
  'use strict';
  const win = window;
  const ObjectDefine = Object.defineProperty, ObjectDescriptor = Object.getOwnPropertyDescriptor, ReflectApply = Reflect.apply;

  const natives = new WeakMap();
  const FunctionToString = Function.prototype.toString;
  try {
    const current = Function.prototype.toString;
    const toString = new Proxy(current, {
      apply(target, self, args) { return natives.has(self) ? natives.get(self) : ReflectApply(target, self, args); }
    });
    natives.set(toString, ReflectApply(FunctionToString, current, []));
    Function.prototype.toString = toString;
  } catch (_) {}
  const disguise = (replacement, original) => { try { natives.set(replacement, ReflectApply(FunctionToString, original, [])); } catch (_) {} return replacement; };

  const baitName = /(?:^|[\s_-])(?:ads?|adv|advert(?:s|ising|isement)?|adsbox|adsbygoogle|ad-?(?:banner|slot|unit|container|wrapper|zone|placement|box|frame|text|space|block|label|area)|banners?-?ads?|pub_\d+x\d+|textads?|sponsor(?:ed)?|doubleclick|google-?ads?|afs_ads|adsense|ad\d+|adbanner|adbox|adzone|advertisement)(?:$|[\s_-])/i;
  const nativeComputed = win.getComputedStyle;

  // Bait: an element with an ad-like class or id, little or no content, hidden by a stylesheet.
  function isBait(element) {
    if (!(element instanceof Element) || element === document.documentElement || element === document.body) return false;
    const name = (typeof element.id === 'string' ? element.id : '') + ' ' + (typeof element.className === 'string' ? element.className : '');
    if (name.length < 3 || !baitName.test(name)) return false;
    if (element.children.length > 3 || (element.textContent || '').trim().length > 60) return false;
    if (element.querySelector('img[src],video,iframe[src],canvas,picture')) return false;
    return true;
  }

  function hidden(element) {
    try {
      for (let node = element, depth = 0; node && node.nodeType === 1 && depth < 4; node = node.parentElement, depth++) {
        const style = ReflectApply(nativeComputed, win, [node]);
        if (style.display === 'none' || style.visibility === 'hidden') return true;
      }
    } catch (_) {}
    return false;
  }

  const cloaked = element => isBait(element) && hidden(element);

  // A plausible size: the element's own declared size, or a small box.
  function size(element, axis) {
    const declared = parseFloat(axis === 'height' ? element.style.height : element.style.width);
    return Number.isFinite(declared) && declared > 0 ? Math.round(declared) : (axis === 'height' ? 10 : 10);
  }

  function patchGetter(proto, name, fake) {
    const descriptor = proto && ObjectDescriptor(proto, name);
    if (!descriptor || typeof descriptor.get !== 'function' || !descriptor.configurable) return;
    const original = descriptor.get;
    const get = disguise(function () {
      const value = ReflectApply(original, this, []);
      return (value === 0 || value === null) && cloaked(this) ? fake(this) : value;
    }, original);
    try { ObjectDefine(proto, name, { ...descriptor, get }); } catch (_) {}
  }

  const HTMLProto = win.HTMLElement && win.HTMLElement.prototype, ElementProto = win.Element && win.Element.prototype;
  patchGetter(HTMLProto, 'offsetHeight', element => size(element, 'height'));
  patchGetter(HTMLProto, 'offsetWidth', element => size(element, 'width'));
  patchGetter(HTMLProto, 'offsetParent', () => document.body);
  patchGetter(ElementProto, 'clientHeight', element => size(element, 'height'));
  patchGetter(ElementProto, 'clientWidth', element => size(element, 'width'));
  patchGetter(ElementProto, 'scrollHeight', element => size(element, 'height'));

  function fakeRect(element) {
    const width = size(element, 'width'), height = size(element, 'height');
    const rect = { x: 0, y: 0, left: 0, top: 0, width, height, right: width, bottom: height };
    try { return typeof DOMRect === 'function' ? new DOMRect(0, 0, width, height) : rect; } catch (_) { return rect; }
  }

  function patchMethod(proto, name, replace) {
    const original = proto && proto[name];
    if (typeof original !== 'function') return;
    try { proto[name] = disguise(replace(original), original); } catch (_) {}
  }

  patchMethod(ElementProto, 'getBoundingClientRect', original => function () {
    const rect = ReflectApply(original, this, arguments);
    return rect && rect.width === 0 && rect.height === 0 && cloaked(this) ? fakeRect(this) : rect;
  });
  patchMethod(ElementProto, 'getClientRects', original => function () {
    const rects = ReflectApply(original, this, arguments);
    if (!rects || rects.length > 0 || !cloaked(this)) return rects;
    const list = [fakeRect(this)];
    list.item = index => list[index] || null;
    return list;
  });
  patchMethod(ElementProto, 'checkVisibility', original => function () {
    const visible = ReflectApply(original, this, arguments);
    return visible || cloaked(this);
  });

  // getComputedStyle: display and visibility of cloaked bait read as shown.
  if (typeof nativeComputed === 'function') {
    const replacement = disguise(function (element, pseudo) {
      const style = ReflectApply(nativeComputed, this === undefined ? win : this, arguments);
      if (pseudo || !(element instanceof Element) || !style || (style.display !== 'none' && style.visibility !== 'hidden') || !cloaked(element)) return style;
      const shown = { display: 'block', visibility: 'visible', opacity: '1', height: size(element, 'height') + 'px', width: size(element, 'width') + 'px' };
      return new Proxy(style, {
        get(target, key) {
          if (typeof key === 'string' && Object.prototype.hasOwnProperty.call(shown, key)) return shown[key];
          if (key === 'getPropertyValue') {
            return name => Object.prototype.hasOwnProperty.call(shown, name) ? shown[name] : ReflectApply(target.getPropertyValue, target, [name]);
          }
          const value = Reflect.get(target, key, target);
          return typeof value === 'function' ? value.bind(target) : value;
        }
      });
    }, nativeComputed);
    try { win.getComputedStyle = replacement; } catch (_) {}
  }
})();
