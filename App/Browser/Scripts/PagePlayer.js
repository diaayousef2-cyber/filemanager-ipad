// File Manager page player. Runs only in pages the downloader opened for itself, in every frame, before any page
// script. It starts the page's own player without sound, and, when asked to (`config.capture`), hands the app a
// copy of the media the player loads into its buffers (Media Source Extensions), whatever the site. Players of
// encrypted media are left alone: the app refuses them. Knows no site, only what browsers offer every page.
// Reports go to `webkit.messageHandlers.player`, which answers: {seek: seconds} moves the player, {stop: true} ends it.
(function (kit, config) {
  'use strict';
  const send = window.webkit?.messageHandlers?.player;
  if (!send) return;
  const apply = Reflect.apply, frame = Math.random().toString(36).slice(2, 12);
  const piece = 786432, most = 48 * 1048576;
  let stopped = false, waiting = 0, busy = false, counter = 0;
  const queue = [];

  // Bytes to the app -------------------------------------------------------------------------------------------
  function text(bytes) {
    if (typeof bytes.toBase64 === 'function') return bytes.toBase64();
    let raw = '';
    for (let at = 0; at < bytes.length; at += 32768) raw += String.fromCharCode.apply(null, bytes.subarray(at, at + 32768));
    return btoa(raw);
  }
  async function pump() {
    if (busy) return;
    busy = true;
    while (queue.length && !stopped) {
      const next = queue.shift(), {bytes, ...message} = next;
      try {
        if (!bytes) { await send.postMessage(message); continue; }
        for (let at = 0; at < bytes.length && !stopped; at += piece) {
          const part = bytes.subarray(at, at + piece);
          const answer = await send.postMessage({...message, data: text(part)});
          if (answer?.stop) stop();
        }
        // The backing allocation stays alive through the last slice, not just its unsent tail.
        if (!stopped) waiting -= bytes.length;
      } catch (_) { stop(); }
    }
    busy = false;
  }
  function capacity() {
    if (stopped) return;
    stop();
    // Never enqueue this behind the bytes that filled the queue. Native marks the capture
    // incomplete and retains its last durable checkpoint; this cannot look like End of Stream.
    try { Promise.resolve(send.postMessage({frame, event:'capacity'})).catch(() => {}); } catch (_) {}
  }
  function tell(message) {
    if (stopped) return;
    if (queue.length >= 256) { capacity(); return; }
    queue.push({frame, ...message}); pump();
  }
  function stop() {
    stopped = true; queue.length = 0; waiting = 0;
    for (const media of document.querySelectorAll('video,audio')) try { media.pause(); } catch (_) {}
  }

  // What the player loads --------------------------------------------------------------------------------------
  const sources = new WeakMap(), buffers = new WeakMap(), lengths = new WeakMap();
  const number = source => { if (!sources.has(source)) sources.set(source, ++counter); return sources.get(source); };
  const seconds = source => { const value = source?.duration; return Number.isFinite(value) ? value : value === Infinity ? -1 : 0; };
  function copy(value) {
    if (value instanceof ArrayBuffer) return new Uint8Array(value.slice(0));
    if (ArrayBuffer.isView(value)) return new Uint8Array(value.buffer.slice(value.byteOffset, value.byteOffset + value.byteLength));
    return null;
  }
  if (config.capture) {
    for (const name of ['MediaSource', 'ManagedMediaSource', 'WebKitMediaSource']) {
      const Source = window[name];
      if (!Source?.prototype?.addSourceBuffer) continue;
      // A player that works in the page can be read; one in a worker of its own cannot.
      kit.getter(Source, 'canConstructInDedicatedWorker', () => false);
      kit.method(Source.prototype, 'addSourceBuffer', (add, self, args) => {
        const buffer = apply(add, self, args);
        try {
          const entry = {id: ++counter, source: number(self), owner: new WeakRef(self)};
          buffers.set(buffer, entry);
          tell({event: 'buffer', buffer: entry.id, source: entry.source, type: String(args[0]).slice(0, 200)});
        } catch (_) {}
        return buffer;
      });
      kit.method(Source.prototype, 'endOfStream', (end, self, args) => {
        const result = apply(end, self, args);
        if (!args[0]) tell({event: 'end', source: number(self), duration: seconds(self)});
        return result;
      });
    }
    for (const name of ['SourceBuffer', 'ManagedSourceBuffer']) {
      const Buffer = window[name];
      if (!Buffer?.prototype?.appendBuffer) continue;
      for (const method of ['appendBuffer', 'appendBufferAsync']) kit.method(Buffer.prototype, method, (append, self, args) => {
        const entry = buffers.get(self), input = args[0];
        const size = !stopped && entry && (input instanceof ArrayBuffer || ArrayBuffer.isView(input)) ? input.byteLength : 0;
        const full = size > 0 && (size > most - waiting || queue.length >= 256);
        let bytes = null, failedCopy = false;
        // Decide BEFORE copying a large append. Never make the page's own append fail just
        // because this optional capture cannot keep up.
        if (size && !full) try { bytes = copy(input); } catch (_) { failedCopy = true; }
        let offset = 0;
        try { offset = self.timestampOffset; } catch (_) {}
        const result = apply(append, self, args);   // refused bytes are not reported
        if (full || failedCopy) { capacity(); return result; }
        if (bytes?.length) {
          waiting += bytes.length;
          tell({event: 'data', buffer: entry.id, source: entry.source, offset, duration: seconds(entry.owner.deref()), bytes});
        }
        return result;
      });
      kit.method(Buffer.prototype, 'abort', (abort, self, args) => {
        const entry = buffers.get(self);
        if (entry) tell({event: 'abort', buffer: entry.id, source: entry.source});
        return apply(abort, self, args);
      });
      kit.method(Buffer.prototype, 'changeType', (change, self, args) => {
        const result = apply(change, self, args), entry = buffers.get(self);
        if (entry) tell({event: 'type', buffer: entry.id, source: entry.source, type: String(args[0]).slice(0, 200)});
        return result;
      });
    }
  }

  // The player ------------------------------------------------------------------------------------------------
  const roots = new Set();
  kit.method(Element.prototype, 'attachShadow', (attach, self, args) => {
    const root = apply(attach, self, args);
    if (roots.size < 64) roots.add(new WeakRef(root));
    return root;
  });
  function* trees() { yield document; for (const ref of roots) { const root = ref.deref(); if (root?.host.isConnected) yield root; } }
  function all(selector) { const found = []; for (const root of trees()) found.push(...root.querySelectorAll(selector)); return found; }
  const area = element => { const box = element.getBoundingClientRect(); return box.width * box.height; };
  function main() {
    let best = null, score = -1;
    for (const media of all('video,audio')) {
      const value = (Number.isFinite(media.duration) ? Math.min(media.duration, 36000) : media.duration === Infinity ? 36000 : 0) * 1000 + Math.min(area(media), 4e6) / 1000 + (media.currentSrc ? 1 : 0);
      if (value > score) { best = media; score = value; }
    }
    return best;
  }
  const buttons = '.vjs-big-play-button,.jw-display-icon-container,.jw-icon-display,.plyr__control--overlaid,.mejs__overlay-button,.fp-play,.shaka-play-button,' +
    'button[aria-label*="play" i],[role="button"][aria-label*="play" i],button[title*="play" i],button[class*="play" i],[class*="play-button" i],[class*="playbutton" i],[class*="play_button" i],[class*="btn-play" i],[class*="big-play" i]';
  let presses = 0;
  function press() {
    if (presses >= 3) return;
    const candidates = all(buttons).filter(item => !item.closest('a[href^="http"]') && area(item) >= 400 && !/playlist|autoplay|display|replay/i.test(item.className?.baseVal ?? item.className ?? ''));
    candidates.sort((a, b) => area(b) - area(a));
    if (candidates.length) { presses++; try { candidates[Math.min(presses, candidates.length) - 1].click(); } catch (_) {} }
  }
  function begin(media) {
    media.muted = true;
    if (media.paused && !media.ended) media.play()?.catch?.(() => {});
  }

  let placed = false, lastJump = 0, turns = 0, idle = 0, lastEnd = -1;
  function ahead(media) {
    for (let index = 0; index < media.buffered.length; index++)
      if (media.buffered.start(index) <= media.currentTime + .3 && media.buffered.end(index) >= media.currentTime) return media.buffered.end(index);
    return media.currentTime;
  }
  async function turn() {
    if (stopped) return;
    turns++;
    const media = main();
    if (config.capture && waiting >= most * .75) { if (media) media.pause(); return; }
    if (media) begin(media);
    if ((!media || media.paused && !media.ended && media.readyState < 2) && turns % 3 === 0) press();
    if (!config.capture || !media || media.readyState < 1) return;
    const length = media.duration, live = length === Infinity;
    if (!placed) {
      placed = true;
      if (!live && Math.abs(media.currentTime - (config.from || 0)) > 1) media.currentTime = config.from || 0;
      return;
    }
    const end = ahead(media), now = performance.now();
    idle = Math.abs(end - lastEnd) > .05 ? 0 : idle + 1; lastEnd = end;
    let answer = null;
    try { answer = await send.postMessage({frame, event: 'turn', time: media.currentTime, buffered: end, duration: live ? -1 : (length || 0), waiting, idle, height: media.videoHeight || 0}); } catch (_) { stop(); return; }
    if (answer?.stop) { stop(); return; }
    if (live || media.seeking || now - lastJump < 700) return;
    if (Number.isFinite(answer?.seek)) { lastJump = now; media.currentTime = Math.max(0, answer.seek); return; }
    // The player loads what comes next as soon as little is left in front of it: go to the end of what is there.
    if (end - media.currentTime > 3 && end < length - .5) { lastJump = now; media.currentTime = end - 1; }
  }
  let ticking = false;
  function tick() {
    if (stopped || ticking) return;
    ticking = true; void turn().catch(() => {}).finally(() => { ticking = false; });
  }
  const timer = setInterval(() => { if (stopped) clearInterval(timer); else tick(); }, 500);
  for (const event of ['loadedmetadata', 'durationchange']) document.addEventListener(event, () => { if (!placed) tick(); }, true);
  document.addEventListener('DOMContentLoaded', () => { if (!stopped) { const media = main(); if (media) begin(media); } }, {once: true});
})
