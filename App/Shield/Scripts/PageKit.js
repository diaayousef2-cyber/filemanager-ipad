// File Manager page kit: how the browser's page-world scripts replace a built-in function without the page
// being able to tell. A replacement is a Proxy of the original, so its name, length, properties and errors
// stay the original's; its descriptor keeps its flags, and `Function.prototype.toString` reads the original.
// The app joins this with the scripts that need it into one user script, so nothing is left on `window`.
(function () {
  'use strict';
  const apply = Reflect.apply, construct = Reflect.construct, define = Object.defineProperty, describe = Object.getOwnPropertyDescriptor;
  const originals = new WeakMap();

  function wrap(original, handler) {
    const replacement = new Proxy(original, { apply: handler });
    originals.set(replacement, original);
    return replacement;
  }

  /// The object of the prototype chain that holds `name` itself.
  function holder(owner, name) {
    for (let at = owner, depth = 0; at && depth < 8; at = Object.getPrototypeOf(at), depth++) if (describe(at, name)) return at;
    return null;
  }

  /// Replaces a method: `handler(original, self, args)`. False when there is nothing (or nothing that may be) replaced.
  function method(owner, name, handler) {
    try {
      const at = holder(owner, name), old = at && describe(at, name);
      if (!old || typeof old.value !== 'function' || (!old.configurable && !old.writable)) return false;
      define(at, name, { ...old, value: wrap(old.value, handler) });
      return true;
    } catch (_) { return false; }
  }

  /// Replaces a property's getter: `handler(read, self)`, where `read()` gives the real value.
  function getter(owner, name, handler) {
    try {
      const at = holder(owner, name), old = at && describe(at, name);
      if (!old || typeof old.get !== 'function' || !old.configurable) return false;
      define(at, name, { ...old, get: wrap(old.get, (original, self, args) => handler(() => apply(original, self, args), self)) });
      return true;
    } catch (_) { return false; }
  }

  /// Replaces a property's setter: `handler(write, self, value)`.
  function setter(owner, name, handler) {
    try {
      const at = holder(owner, name), old = at && describe(at, name);
      if (!old || typeof old.set !== 'function' || !old.configurable) return false;
      define(at, name, { ...old, set: wrap(old.set, (original, self, args) => handler(value => apply(original, self, [value]), self, args[0])) });
      return true;
    } catch (_) { return false; }
  }

  /// Sees every object a constructor makes before the page does; `edit` may change what it is made from.
  function constructor(owner, name, made, edit) {
    try {
      const old = describe(owner, name);
      if (!old || typeof old.value !== 'function' || (!old.configurable && !old.writable)) return false;
      const original = old.value;
      const replacement = new Proxy(original, {
        construct(target, args, self) {
          let given = args;
          if (edit) { try { given = edit(args) || args; } catch (_) {} }
          const value = construct(target, given, self === replacement ? target : self);
          try { if (made) made(value, args); } catch (_) {}
          return value;
        }
      });
      originals.set(replacement, original);
      define(owner, name, { ...old, value: replacement });
      const back = original.prototype && describe(original.prototype, 'constructor');
      if (back && back.configurable) define(original.prototype, 'constructor', { ...back, value: replacement });
      return true;
    } catch (_) { return false; }
  }

  const seen = new WeakSet();
  const installers = [];
  function enter(realm) {
    if (!realm || seen.has(realm)) return;
    seen.add(realm);
    method(realm.Function.prototype, 'toString', (original, self, args) => {
      let real = self;
      while (originals.has(real)) real = originals.get(real);
      return apply(original, real, args);
    });
    for (const install of installers) { try { install(realm); } catch (_) {} }
  }

  /// Runs `install(realm)` for this window, and for the blank frames the page makes to reach untouched
  /// built-ins (a frame's own scripts are only injected once it loads a document).
  function everywhere(install) { installers.push(install); try { install(window); } catch (_) {} }

  let watching = false;
  function watchFrames() {
    if (watching || typeof HTMLIFrameElement !== 'function') return;
    watching = true;
    const blank = child => {
      try { return !!child && child !== window && /^about:(?:blank|srcdoc)?$/.test(child.document.URL) && typeof child.Function === 'function'; } catch (_) { return false; }
    };
    getter(HTMLIFrameElement.prototype, 'contentWindow', read => { const child = read(); if (blank(child)) enter(child); return child; });
    getter(HTMLIFrameElement.prototype, 'contentDocument', read => {
      const inner = read();
      try { if (inner && blank(inner.defaultView)) enter(inner.defaultView); } catch (_) {}
      return inner;
    });
  }

  enter(window);
  return { wrap, method, getter, setter, constructor, everywhere, enter, watchFrames, apply, define, describe };
})
