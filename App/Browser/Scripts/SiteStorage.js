// Restores and checkpoints a website's local storage for browsing whose data is kept by the app itself. Runs in
// its own content world at document start. Called with what was saved (by origin, as JSON text), the current
// generation, and the newer generations of sites whose data was erased.
(function (text, base, erased) {
  const saved = JSON.parse(text);
  let last, timer;
  const origin = location.origin;
  if (!/^https?:/.test(origin)) return;
  const hosts = JSON.parse(erased);
  let generation = base;
  for (let host = location.hostname.toLowerCase().replace(/\.$/, ''); host; host = host.includes('.') ? host.slice(host.indexOf('.')+1) : '') {
    if (Object.hasOwn(hosts,host) && BigInt(hosts[host]) > BigInt(generation)) generation = hosts[host];
  }
  globalThis.fmVaultStorageRearm = (expected, epoch) => {
    if (origin !== expected || !/^\d{1,20}$/.test(epoch) || BigInt(epoch) < BigInt(generation)) return false;
    generation = epoch; last = undefined; return true;
  };
  const send = message => window.webkit?.messageHandlers?.vaultStorage?.postMessage({...message, origin, generation});
  try {
    if (Object.hasOwn(saved, origin)) {
      const storage = localStorage;
      if (storage.length === 0) for (const [key, value] of Object.entries(saved[origin])) storage.setItem(key, value);
      send({kind:'seed'});
    } else if (window.top !== window) { send({kind:'ready'}); }
  } catch (_) {}
  const read = () => {
    try {
      const storage = localStorage;
      if (storage.length > 1024) return null;
      const values = Object.create(null);
      let length = 0;
      for (let index = 0; index < storage.length; index++) {
        const key = storage.key(index);
        if (key === null) continue;
        const value = storage.getItem(key);
        if (value === null) continue;
        length += key.length + value.length;
        if (length > 49152) return null;
        values[key] = value;
      }
      return values;
    } catch (_) { return null; }
  };
  globalThis.fmVaultStorage = () => ({origin, generation, values:read()});
  const emit = () => {
    const values = read();
    if (!values) return;
    const text = JSON.stringify(values);
    if (text === last) return;
    last = text;
    send({kind:"snapshot", values});
  };
  const visibility = () => {
    clearInterval(timer);
    if (!document.hidden) timer = setInterval(emit, 6000);
    else emit();
  };
  visibility();
  addEventListener('pagehide', emit);
  addEventListener('storage', emit);
  document.addEventListener('visibilitychange', visibility);
})
