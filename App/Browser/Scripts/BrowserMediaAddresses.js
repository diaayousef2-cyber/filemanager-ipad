// Finds media addresses in text: scripts, JSON and pages, also escaped, percent-encoded, base64 or packed ones.
// Used by the page's media script (BrowserMedia.js) and, in JavaScriptCore, by the downloader when a signed
// link has to be found again (`BrowserMediaScript.refreshedManifest`).
function fmMediaAddresses(text, files = false) {
  if (typeof text !== 'string' || text.length < 12) return [];
  const raw = text.slice(0, 2_097_152);
  const wanted = files ? 'm3u8|mpd|mp4|m4v|webm|mov|mkv|m4a|mp3|avi|flv|ogv|3gp|aac|flac|wav|opus|ogg' : 'm3u8|mpd';
  const absolute = new RegExp(`https?:\\/\\/[^\\s"'<>()\\\\\`{}|^]{4,2000}?\\.(?:${wanted})(?:[?#][^\\s"'<>()\\\\\`]{0,4000})?(?=[\\s"'<>()\\\\\`,;&]|$)`, 'gi');
  const encoded = new RegExp(`https?%3A%2F%2F[^\\s"'<>()&\\\\]{4,4000}?\\.(?:${wanted})(?:%3F[^\\s"'<>()&\\\\]{0,4000})?`, 'gi');
  const relative = /["'`]((?:\/{1,2}|\.{1,2}\/)?[\w%~@.,:+-][\w%~@.,:+\/-]{0,1000}\.(?:m3u8|mpd|mp4|m4v|webm|mov|mkv|m4a|mp3|avi|flv|ogv|3gp|aac|flac|wav|opus|ogg)(?:\?[^"'`\s<>\\]{0,4000})?)["'`]/gi;
  // Scripts write addresses as \/, / and \x2F, sometimes escaped twice over.
  const plain = value => !value.includes('\\') ? value : value
    .replace(/\\+(?:\/|u002f|x2f)/gi, '/').replace(/\\+(?:u0026|x26)/gi, '&')
    .replace(/\\+(?:u003d|x3d)/gi, '=').replace(/\\+(?:u003a|x3a)/gi, ':').replace(/\\+(?:u003f|x3f)/gi, '?');
  const decode64 = value => {
    if (typeof atob !== 'function') return '';
    try { return atob(value.replace(/-/g, '+').replace(/_/g, '/')); } catch (_) { return ''; }
  };
  function packedPlayers(text) {
    const found = [];
    if (!/\.split\((['"])\|\1\)/.test(text)) return found;
    const pattern = /\}\s*\(\s*(['"])((?:\\[\s\S]|(?!\1)[^\\])*)\1\s*,\s*(\d{1,2})\s*,\s*(\d{1,5})\s*,\s*(['"])((?:(?!\5)[^\\])*)\5\s*\.split\((['"])\|\7\)/g;
    for (const match of text.slice(0, 1_048_576).matchAll(pattern)) {
      const [, , payload, base, size, , dictionary] = match;
      const radix = Number(base), count = Number(size);
      if (radix < 2 || radix > 62 || count > 20000 || payload.length > 400000 || dictionary.length > 400000) continue;
      const alphabet = '0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ'.slice(0, radix);
      const words = dictionary.split('|');
      let budget = 2_097_152;
      found.push(plain(payload.replace(/\b[\da-z]{1,4}\b/gi, token => {
        let index = 0;
        for (const char of token) {
          const digit = alphabet.indexOf(char);
          if (digit < 0) return token;
          index = index * radix + digit;
        }
        const word = index < count ? words[index] || token : token;
        budget -= word.length;
        return budget > 0 ? word : '';
      })));
      if (found.length >= 8) break;
    }
    return found;
  }
  const addresses = new Set();
  const full = () => addresses.size >= 40;
  const add = address => { if (!full() && address.length <= 8192) addresses.add(address.replace(/&amp;/g, '&')); };
  function collect(body) {
    for (const match of body.matchAll(absolute)) { add(match[0]); if (full()) return; }
    if (/%3A%2F%2F/i.test(body)) for (const match of body.matchAll(encoded)) {
      try { add(decodeURIComponent(match[0])); } catch (_) {}
      if (full()) return;
    }
    for (const match of body.matchAll(relative)) {
      if (!/^https?:/i.test(match[1]) && (files || /\.(?:m3u8|mpd)(?:[?#]|$)/i.test(match[1]))) add(match[1].startsWith('//') ? 'https:' + match[1] : match[1]);
      if (full()) return;
    }
  }
  // Smooth Streaming names its playlist after a folder: "film.ism/Manifest".
  for (const match of plain(raw).matchAll(/https?:\/\/[^\s"'<>()\\`{}|^]{4,2000}?\.isml?\/manifest(?:\([^\s"'<>()]{0,200}\))?(?:\?[^\s"'<>()\\`]{0,4000})?/gi)) add(match[0]);
  for (const body of packedPlayers(raw)) collect(body);
  if (!full()) collect(plain(raw));
  // "aHR0c" is how base64 writes "http": players hide their source this way.
  if (!full() && raw.includes('aHR0c')) {
    let used = 0;
    for (const match of raw.matchAll(/["'`](aHR0c[\w+\/-]{12,6000}={0,2})["'`]/g)) {
      if (++used > 60 || full()) break;
      collect('"' + decode64(match[1]) + '"');
    }
  }
  return [...addresses];
}
const fmManifestAddresses = text => fmMediaAddresses(text);
