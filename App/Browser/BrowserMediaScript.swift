import Foundation
import JavaScriptCore
import WebKit
import FileManagerCore

enum BrowserMediaScript {
    // Shared by the WebKit detector and the downloader's signed-link refresh.
    static let manifestDiscovery = #"""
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
    """#

    static func refreshedManifest(in html: Data, matching original: URL) -> URL? {
        guard let javascript = JSContext() else { return nil }
        javascript.evaluateScript(manifestDiscovery)
        javascript.evaluateScript("globalThis.fmManifestAddresses = fmManifestAddresses")
        let text = String(decoding: html, as: UTF8.self)
        let result = javascript.objectForKeyedSubscript("fmManifestAddresses")?.call(withArguments: [text])?.toArray()
        return result?.lazy.compactMap { ($0 as? String).flatMap { URL(string: $0, relativeTo: original)?.absoluteURL } }.first {
            HTTPPolicy.allowed($0) && HTTPPolicy.sameOrigin($0, original) && $0.path == original.path && $0 != original
        }
    }

    // Run in every document, including embedded players. Reports carry URLs and
    // format hints only; the page never sends credentials or response bytes.
    static let source = #"""
    (() => {
      'use strict';
      if (window.__fmMediaTools) return;
      const send = window.webkit?.messageHandlers?.media;
      if (!send) return;
      const streams = new Set(['hls','dash']);
      const video = new Set('mp4 m4v mov webm mkv avi wmv flv f4v ts mts m2ts mpeg mpg mpe vob ogv 3gp 3g2 asf rm rmvb divx mxf'.split(' '));
      const audio = new Set('m4a m4b mp3 mp2 aac flac wav wave ogg oga opus aif aiff aifc wma ac3 eac3 ec3 dts amr au caf alac ape mka ra m4r mid midi dsf dff wv tta'.split(' '));
      const chunks = /(?:\.(?:m4s|cmfv|cmfa|cmft|key)$|\/(?:seg(?:ment)?[-_]?\d+|chunk[-_](?:stream|[0-9])|init[-_.]|fragment[-_]?\d+))/i;
      const known = new Map(), pending = new Map(), blobs = new Map(), shadowRoots = new Set();
      let queued = false, scanning = false, playbackOnly = false, sentPlaybackOnly = false, drm = '', sentDRM = '';

      function fromMIME(value) {
        const type = (value || '').toLowerCase().split(';',1)[0].trim();
        if (type.includes('mpegurl')) return 'hls';
        if (type === 'application/dash+xml') return 'dash';
        if (type.startsWith('video/')) return 'video';
        if (type.startsWith('audio/')) return 'audio';
        if (/^application\/(?:ogg|mp4|webm|x-matroska|vnd\.rn-realmedia)$/.test(type)) return 'media';
        return '';
      }
      function fromPath(path) {
        const ext = /\.([a-z0-9]{2,6})$/i.exec(path)?.[1].toLowerCase() || '';
        if (ext === 'm3u8') return 'hls';
        if (ext === 'mpd') return 'dash';
        if (video.has(ext)) return 'video';
        if (audio.has(ext)) return 'audio';
        return '';
      }
      function fromURL(url) {
        const type = fromPath(url.pathname);
        if (type) return type;
        for (const name of ['format','type','ext','filename','file','mime','mime_type']) {
          const value = url.searchParams.get(name);
          if (!value || value.length > 512) continue;
          const type = fromMIME(value) || fromPath('.'+value);
          if (type) return type;
        }
        return '';
      }
      function fromText(value) {
        const text = value.slice(0,8192).trimStart();
        if (text.startsWith('#EXTM3U') && text.includes('#EXT-X-')) return 'hls';
        if (text.startsWith('<') && /^([\s\S]*?)(?:<(?:[\w.-]+:)?MPD(?:\s|>))/.test(text) &&
            !/<(?:html|!DOCTYPE)(?:\s|>)/i.test(text.slice(0,512))) return 'dash';
        return '';
      }
      function fromBytes(value) {
        const data = new Uint8Array(value, 0, Math.min(value.byteLength, 8192));
        const code = (start, end) => String.fromCharCode(...data.subarray(start,end));
        if (data.length >= 12) {
          if (code(4,8) === 'ftyp') return 'media';
          if (data[0]===26 && data[1]===69 && data[2]===223 && data[3]===163 || code(0,3)==='FLV') return 'video';
          if (code(0,4)==='fLaC' || code(0,3)==='ID3' || code(0,4)==='RIFF' && code(8,12)==='WAVE') return 'audio';
          if (code(0,4)==='OggS') return 'media';
        }
        return fromText(new TextDecoder().decode(data));
      }
      function flush() {
        queued = false;
        if (!pending.size && playbackOnly===sentPlaybackOnly && drm===sentDRM) return;
        const items = [...pending.values()];
        pending.clear();
        sentPlaybackOnly = playbackOnly;
        sentDRM = drm;
        const userAgent = navigator.userAgent;
        try { send.postMessage(drm ? {items, playbackOnly, drm, userAgent} : {items, playbackOnly, userAgent}); } catch (_) {}
      }
      function protectedPlayback(system) { if (!drm) { drm = String(system || 'DRM').slice(0,80); schedule(); } }
      \#(manifestDiscovery)
      const teaser = /(?:preview|trailer|teaser|thumb|sprite|poster|storyboard|advert|\/ads?\/|vast)/i;
      function scanText(text, origin='script') {
        let files = 0;
        for (const address of fmMediaAddresses(text, true)) {
          const manifest = /\.(?:m3u8|mpd)(?:[?#]|$)/i.test(address);
          // Scripts also list the previews of every related video: keep a few likely files only.
          if (!manifest && (teaser.test(address) || ++files > 12)) continue;
          report(address, '', origin);
        }
      }
      function schedule() { if (!queued) { queued=true; setTimeout(flush,60); } }
      function playerStream() { playbackOnly = true; schedule(); }
      function report(raw, kind='', origin='network', mime='', title='', size=0) {
        if (typeof raw !== 'string' || !raw || raw.length>8192) return;
        try {
          const url = new URL(raw, document.baseURI);
          if (url.protocol === 'blob:') {
            if (blobs.get(url.href)?.source) { if (origin==='element') playerStream(); return; }
            if (!blobs.has(url.href)) return;
            size = blobs.get(url.href).size;
            mime = blobs.get(url.href).mime;
            kind = 'blob';
          } else {
            if (!/^https?:$/.test(url.protocol) || url.username || url.password) return;
            const addressType = fromURL(url), mimeType = fromMIME(mime);
            kind = streams.has(kind) ? kind : (streams.has(mimeType) ? mimeType : (streams.has(addressType) ? addressType : (kind || mimeType || addressType)));
            if (!kind || origin==='network' && !streams.has(kind) && chunks.test(url.pathname)) return;
            url.hash = '';
          }
          const rank = (streams.has(kind) ? 5 : kind==='blob' ? 4 : 0) + (origin==='element' ? 4 : origin==='metadata' ? 2 : 1);
          const previous = known.get(url.href);
          const boundedSize = Number.isSafeInteger(size) && size > 0 ? size : 0;
          if (previous && previous.rank >= rank && (!boundedSize || previous.size) && (!mime || previous.mime)) return;
          if (!previous && known.size>=220) {
            // Always make room for a player or a manifest after noisy prefetches.
            if (rank<5) return;
            const expendable = [...known].find(([,value]) => value.rank<rank);
            if (!expendable) return;
            known.delete(expendable[0]);
          }
          known.set(url.href, {rank: Math.max(previous?.rank || 0, rank), size: boundedSize || previous?.size || 0, mime: mime || previous?.mime || ''});
          const priorPending = pending.get(url.href);
          if (!priorPending && pending.size>=48) flush();
          if (priorPending && previous?.rank > rank) {
            pending.set(url.href, {...priorPending, size: priorPending.size || boundedSize, mime: priorPending.mime || (mime||'').slice(0,120)});
          } else {
            pending.set(url.href, {url:url.href, kind, origin, mime:(mime||priorPending?.mime||previous?.mime||'').slice(0,120),
              title:(title||priorPending?.title||'').slice(0,200), size: boundedSize || priorPending?.size || previous?.size || 0});
          }
          schedule();
        } catch (_) {}
      }
      function inspectJSON(value, origin) {
        const visit = [{value, depth:0, media:false}];
        let fallbackBudget=131072;
        for (let used=0; visit.length && used<320; used++) {
          const {value, depth, media} = visit.pop();
          if (!value || typeof value!=='object' || depth>7) continue;
          const declared = [value.type,value.mimeType,value.mime_type,value.mime,value.contentType,value.format,value.protocol].find(x=>typeof x==='string') || '';
          const typed = fromMIME(declared) || fromPath('.'+declared) || (/^(?:hls|dash)$/i.test(declared) ? declared.toLowerCase() : '');
          let inspected = 0;
          for (const name in value) {
            if (!Object.hasOwn(value,name)) continue;
            if (++inspected > 36) break;
            const item=value[name], key=name.toLowerCase();
            const playlist = /^(?:hls|dash|mpd|m3u8|manifest|master|stream)(?:url|_url|src|_src|uri|link)?$/.test(key) || /(?:hls|dash|manifest|m3u8|mpd)(?:url|_url|src|uri)$/.test(key);
            const candidate = /(?:^|_)(?:contenturl|content_url|playbackurl|playback_url|mediaurl|media_url|videourl|video_url|audiourl|audio_url|manifesturl|manifest_url|progressive|file|src|url|uri|source)$/.test(key);
            const declaredKind = /^(?:video|audio)_?url$/.test(key) ? (key.startsWith('audio') ? 'audio' : 'video') : '';
            const hint = playlist ? (/(?:dash|mpd)/.test(key)?'dash':(/(?:hls|m3u8)/.test(key)?'hls':'')) : (candidate ? typed || declaredKind : '');
            if (typeof item==='string' && item.length<=8192 && /^(?:https?:\/\/|\/\/|\/|\.\.?\/)/i.test(item)) {
              report(item,hint,origin);
              if (key==='contenturl' && /(?:VideoObject|AudioObject)/i.test(String(value['@type'] || '')))
                report(item,/AudioObject/i.test(String(value['@type']))?'audio':'video',origin,'',typeof value.name==='string'?value.name:'');
            } else if (item && typeof item==='object' && visit.length<320) {
              visit.push({value:item, depth:depth+1, media:media||candidate||playlist||/^(?:sources|streams|formats|renditions|playlist)$/.test(key)});
            } else if (typeof item==='string' && media && candidate && /^\S{1,512}$/.test(item) && (hint || fromPath(item.split('?')[0]))) {
              report(item,hint,origin);
            } else if (typeof item==='string' && item.length <= 32768 && fallbackBudget >= item.length &&
                       /(?:https?:|https?%3a|aHR0c|\.(?:m3u8|mpd|mp4|webm))/i.test(item)) {
              fallbackBudget -= item.length; scanText(item, origin);
            }
          }
        }
      }
      const holders = 'shreddit-player,shreddit-player-2,mux-player,mux-video,media-player,hls-video,video-js,amp-video,amp-video-iframe,' +
        '[data-hls],[data-hls-src],[data-hls-url],[data-stream],[data-stream-url],[data-video-src],[data-video-url],[data-mp4],[data-m3u8],[data-setup]';
      function inspectElement(e) {
        if (!(e instanceof Element)) return;
        const tag = e.localName;
        if (tag==='video'||tag==='audio'||(tag==='source' && e.parentElement?.matches('video,audio'))) {
          const kind = tag==='audio'||e.parentElement?.localName==='audio'?'audio':'video';
          for (const raw of [e.currentSrc,e.src,e.getAttribute('data-src'),e.getAttribute('data-video-src'),e.getAttribute('data-audio-src')])
            report(raw,kind,'element',e.type || '',e.title||'');
          for (const name of ['data-hls','data-hls-src','data-hls-url','data-stream','data-stream-url','data-dash','data-mp4','data-file','data-url'])
            if (e.hasAttribute(name)) report(e.getAttribute(name),'','element','',e.title||'');
          if (e.srcObject && !(typeof MediaStream==='function' && e.srcObject instanceof MediaStream)) playerStream();
        } else if (tag==='meta') {
          const property=(e.getAttribute('property')||e.name||e.getAttribute('itemprop')||'').toLowerCase();
          if (/^(?:og:(?:video|audio)(?::(?:url|secure_url))?|twitter:player:stream|contenturl)$/.test(property))
            report(e.content,property.includes('audio')?'audio':'media','metadata');
        } else if (tag==='link' && ['video','audio'].includes(e.as)) report(e.href,e.as,'metadata',e.type||'');
        else if (tag==='a') report(e.href,'','link',e.type || '');
        else if (tag==='script' && e.type==='application/ld+json' && e.textContent.length<=96*1024) {
          try { inspectJSON(JSON.parse(e.textContent),'metadata'); } catch (_) {}
        } else if (e.matches(holders)) {
          // Custom player elements and placeholders carry the stream as an attribute.
          for (const {value} of [...e.attributes].slice(0,60))
            if (value.length<65536 && /\.(?:m3u8|mpd|mp4|webm|mkv|mov)/i.test(value)) {
              if (!/[\s{[]/.test(value)) report(value,'','element'); else scanText(value);
            }
        } else if (tag==='script' && !e.src && e.textContent.length<=2097152 && scannedCount<64 && !scannedScripts.has(e)) {
          scannedScripts.add(e); scannedCount++;
          scanText(e.textContent);
        } else if (tag==='iframe' || tag==='embed' || tag==='object') {
          const address = e.src || e.data || '';
          if (/\.(?:m3u8|mpd)(?:[?#]|$)/i.test(address)) report(address,'','element');
        }
      }
      const scannedScripts = new WeakSet();
      let scannedCount = 0;
      const selectors = 'video,audio,video source,audio source,meta[property],meta[itemprop],meta[name],link[as],a[href],script,iframe[src],embed[src],object[data],' + holders;
      function scan(root=document, limit=1800) {
        inspectElement(root);
        if (!root.querySelectorAll) return 1;
        const nodes=root.querySelectorAll(selectors), count=Math.min(nodes.length,limit);
        for (let i=0;i<count;i++) inspectElement(nodes[i]);
        if (root!==document && limit<128 && nodes.length>count) scheduleScan();
        return count+1;
      }
      const observer = new MutationObserver(records => {
        if (players.size || current && !current.isConnected) checkPlaying();
        let count=0;
        for (const mutation of records) {
          if (!mutation.target.isConnected) continue;
          if (count>=128) { scheduleScan(); return; }
          if (mutation.type==='attributes') { inspectElement(mutation.target); count++; }
          else for (const node of mutation.addedNodes) {
            if (++count>128) { scheduleScan(); return; }
            if (node.nodeType===Node.ELEMENT_NODE) count += scan(node, Math.max(0,128-count));
          }
        }
      });
      const observation = {subtree:true,childList:true,attributes:true,attributeFilter:['src','href','data-src','data-video-src','data-audio-src','data-hls','data-hls-src','data-hls-url','data-stream','data-stream-url','data-video-url','data-dash','data-mp4','data-m3u8','data-file','data-url','data-setup','content']};
      observer.observe(document,observation);
      function* connectedRoots() {
        for (const ref of shadowRoots) {
          const root = ref.deref();
          if (!root) shadowRoots.delete(ref);
          else if (root.host.isConnected) yield root;
        }
      }
      let rescanWhenVisible = false;
      function scheduleScan() {
        if (document.hidden) { rescanWhenVisible = true; return; }
        if (scanning) return;
        scanning=true;
        setTimeout(()=>{
          scanning=false;
          if (document.hidden) { rescanWhenVisible = true; return; }
          scan(); for (const root of connectedRoots()) scan(root,250);
        }, 300);
      }
      document.addEventListener('visibilitychange',()=>{
        if (!document.hidden && rescanWhenVisible) { rescanWhenVisible = false; scheduleScan(); }
      });
      const attach=Element.prototype.attachShadow;
      if (attach) Element.prototype.attachShadow=function(...args) {
        const root=Reflect.apply(attach,this,args);
        // Infinite scrollers recycle entire component trees. Do not retain a
        // removed DOM/player, or spend all 32 slots on the first screen forever.
        if (shadowRoots.size >= 32) {
          for (const ref of shadowRoots) if (!ref.deref()?.host.isConnected) shadowRoots.delete(ref);
        }
        if (shadowRoots.size < 32) { shadowRoots.add(new WeakRef(root)); observer.observe(root,observation); watchPlayers(root); }
        return root;
      };
      // Which videos play: the browser offers their speed and controls only then.
      const frame = Math.random().toString(36).slice(2,18), players = new Set();
      let playing = false, current, loop = false;
      function checkPlaying(gone=false) {
        for (const video of players) if (gone || video.paused || video.ended || !video.isConnected) players.delete(video);
        if (gone || current && !current.isConnected) current = undefined;
        const active = players.size > 0;
        // If the last video paused or disappeared, controls still belong to
        // the most recently active *playing* video, not its paused sibling.
        if (active && !players.has(current)) for (const video of players) current = video;
        if (playing === active) return;
        playing = active;
        try { send.postMessage({items:[], playbackOnly:sentPlaybackOnly, frame, playing}); } catch (_) {}
      }
      function control(action, value) {
        if (current && current.isConnected) {
          if (action==='skip' && Number.isFinite(value)) current.currentTime = Math.max(0, Math.min(Number.isFinite(current.duration) ? current.duration : Infinity, current.currentTime+value));
          else if (action==='loop') current.loop = loop = !!value;
        }
        for (let i=0;i<Math.min(48,window.frames.length);i++) window.frames[i].postMessage({__fmControl:[action,value]},'*');
      }
      // Events of a player in a shadow tree do not reach the document.
      function watchPlayers(root) {
        for (const event of ['play','playing','loadedmetadata','loadstart','durationchange']) root.addEventListener(event,e=>{
          inspectElement(e.target); scheduleScan();
        },true);
        for (const event of ['play','loadeddata']) root.addEventListener(event,e=>{
          if (speed && e.target instanceof HTMLMediaElement && e.target.playbackRate!==speed) e.target.playbackRate=speed;
        },true);
        root.addEventListener('playing',e=>{
          if (!(e.target instanceof HTMLVideoElement)) return;
          current = e.target;
          if (loop) current.loop = true;
          players.delete(current); players.add(current); checkPlaying();
        },true);
        for (const event of ['pause','ended','emptied']) root.addEventListener(event,()=>checkPlaying(),true);
      }
      watchPlayers(document);
      window.addEventListener('pagehide',()=>checkPlaying(true));
      document.addEventListener('DOMContentLoaded',scheduleScan,{once:true});
      window.addEventListener('pageshow',scheduleScan);
      // Video speed: applied here and in every frame below; the page's own speed control still works.
      let speed = 0;
      function setSpeed(value) {
        if (!(value >= .25 && value <= 4)) return;
        speed = value;
        for (const root of [document, ...connectedRoots()]) for (const media of root.querySelectorAll('video,audio')) media.playbackRate = value;
        for (let i=0;i<Math.min(48,window.frames.length);i++) window.frames[i].postMessage({__fmSpeed:value},'*');
      }
      window.addEventListener('message',e=>{
        if (e.source===window.parent && e.data==='__fmScanMedia') scanNow(true);
        else if (e.source===window.parent && typeof e.data?.__fmSpeed==='number') setSpeed(e.data.__fmSpeed);
        else if (e.source===window.parent && Array.isArray(e.data?.__fmControl)) control(...e.data.__fmControl);
        else if (speed && e.data==='__fmSpeed?' && e.source) e.source.postMessage({__fmSpeed:speed},'*');
      });
      if (window.parent!==window) window.parent.postMessage('__fmSpeed?','*');
      const scanNow = (descendants=false) => {
        scan();
        for (const root of connectedRoots()) scan(root);
        for (const entry of (performance.getEntriesByType?.('resource') ?? []).slice(-400)) inspectTiming(entry);
        if (descendants) for (let i=0;i<Math.min(48,window.frames.length);i++) window.frames[i].postMessage('__fmScanMedia','*');
        flush();
        return true;
      };
      function inspectTiming(entry) {
        if (entry.responseStatus && (entry.responseStatus<200 || entry.responseStatus>=300)) return;
        const mime=typeof entry.contentType==='string' ? entry.contentType : '';
        const kind=fromMIME(mime) || (entry.initiatorType==='audio' ? 'audio' : entry.initiatorType==='video' ? 'video' : '');
        report(entry.name,kind,'network',mime);
      }
      try {
        new PerformanceObserver(list=>{for(const e of list.getEntries()) inspectTiming(e);}).observe({type:'resource',buffered:true});
      } catch (_) {}

      function wholeLength(status, headers) {
        if (status===206) {
          const match=/^bytes\s+\d+-\d+\/(\d+)$/i.exec(headers('content-range') || '');
          return match ? Number(match[1]) : 0;
        }
        return Number(headers('content-length'));
      }
      function rememberResponse(response) {
        if (!response || (response.status!==200 && response.status!==206)) return;
        const mime=response.headers.get('content-type') || '', length=wholeLength(response.status, name => response.headers.get(name));
        const kind=fromMIME(mime);
        report(response.url,kind,'network',mime,'',length);
      }
      const fetch=window.fetch;
      if (fetch) window.fetch=function(...args) {
        const result=Reflect.apply(fetch,this,args);
        result.then(rememberResponse,()=>{}).catch(()=>{});
        return result;
      };
      for (const method of (typeof Response === 'function' ? ['json','text','arrayBuffer','blob'] : [])) {
        const original=Response.prototype[method];
        if (!original) continue;
        Response.prototype[method]=function(...args) {
          const result=Reflect.apply(original,this,args);
          const url=this.url;
          if (url) result.then(body=>{
            rememberResponse(this);
            if (method==='json') { inspectJSON(body,'metadata'); }
            else if (method==='text') {
              const kind=fromText(body);
              if(kind) report(url,kind);
              else {
                if(body.length<96*1024 && /^[\s]*[\[{]/.test(body)) try { inspectJSON(JSON.parse(body),'metadata'); } catch (_) {}
                scanText(body);
              }
            } else if (method==='arrayBuffer') report(url,fromBytes(body));
            else if (body?.type) report(url,fromMIME(body.type),'network',body.type,'',body.size);
          },()=>{}).catch(()=>{});
          return result;
        };
      }
      const opened=new WeakSet(), open=XMLHttpRequest.prototype.open;
      XMLHttpRequest.prototype.open=function(...args) {
        const result=Reflect.apply(open,this,args);
        if (!opened.has(this)) {
          opened.add(this);
          this.addEventListener('loadend',()=>{
            try {
              if(this.status!==200 && this.status!==206) return;
              const mime=this.getResponseHeader('content-type')||'';
              report(this.responseURL,fromMIME(mime),'network',mime,'',wholeLength(this.status, name => this.getResponseHeader(name)));
              if(this.responseType==='json') inspectJSON(this.response,'metadata');
              else if(this.responseType==='arraybuffer' && this.response) report(this.responseURL,fromBytes(this.response));
              else if(!this.responseType || this.responseType==='text') {
                const body=this.responseText, kind=fromText(body);
                if(kind) report(this.responseURL,kind);
                else {
                  if(body.length<96*1024 && /^[\s]*[\[{]/.test(body)) try { inspectJSON(JSON.parse(body),'metadata'); } catch (_) {}
                  scanText(body);
                }
              }
            } catch (_) {}
          });
        }
        return result;
      };
      const makeURL=URL.createObjectURL, revokeURL=URL.revokeObjectURL;
      if (makeURL) URL.createObjectURL=function(value) {
        const url=Reflect.apply(makeURL,this,arguments);
        // Track only metadata, so the probe cannot retain large page objects.
        const blob=typeof Blob==='function' && value instanceof Blob;
        if (blobs.size>=128) blobs.delete(blobs.keys().next().value);
        blobs.set(url,blob ? {mime:value.type,size:value.size} : {source:true});
        if (blob && fromMIME(value.type)) report(url,'blob','element',value.type,value.name||'',value.size);
        return url;
      };
      if (revokeURL) URL.revokeObjectURL=function(url) { blobs.delete(url); return Reflect.apply(revokeURL,this,arguments); };
      // DRM: a player that asks for a key system cannot be saved; say so instead of failing later.
      try {
        const request = navigator.requestMediaKeySystemAccess;
        if (request) navigator.requestMediaKeySystemAccess = function(system, ...rest) {
          const result = Reflect.apply(request, this, [system, ...rest]);
          result.then(() => protectedPlayback(system), () => {}).catch(() => {});
          return result;
        };
        const setKeys = HTMLMediaElement.prototype.setMediaKeys;
        if (setKeys) HTMLMediaElement.prototype.setMediaKeys = function(keys) {
          if (keys) protectedPlayback(keys.keySystem || 'DRM');
          return Reflect.apply(setKeys, this, arguments);
        };
        if (typeof window.WebKitMediaKeys === 'function') {
          const Native = window.WebKitMediaKeys;
          window.WebKitMediaKeys = new Proxy(Native, { construct(target, args) { protectedPlayback(args[0] || 'FairPlay'); return Reflect.construct(target, args); } });
        }
        document.addEventListener('encrypted', e => { if (e.target instanceof HTMLMediaElement) protectedPlayback('DRM'); }, true);
        document.addEventListener('webkitneedkey', () => protectedPlayback('FairPlay'), true);
      } catch (_) {}
      // Media Source players build video in memory: note it, so the panel can explain what to do.
      for (const name of ['MediaSource','ManagedMediaSource','WebKitMediaSource']) {
        const Source = window[name];
        const add = Source?.prototype?.addSourceBuffer;
        if (!add) continue;
        Source.prototype.addSourceBuffer = function(type) { playerStream(); return Reflect.apply(add, this, arguments); };
      }
      window.__fmMediaTools = Object.freeze({
        scan:()=>scanNow(true),
        speed:setSpeed,
        control,
        saveBlob:(url,name)=>{
          const blob=blobs.get(url);
          if(!blob || blob.source || !document.documentElement) return false;
          const anchor=document.createElement('a');
          anchor.href=url;
          anchor.download=name;
          anchor.style.display='none';
          document.documentElement.appendChild(anchor);
          anchor.click();
          anchor.remove();
          return true;
        }
      });
    })();
    """#
}

/// Gives light-only sites a dark palette and leaves site-provided dark colors and media intact.
enum BrowserWebAppearance {
    @MainActor static let script = WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true,
                                               in: WKContentWorld.world(name: "BrowserWebAppearance"))

    private static let source = #"""
    (() => {
      if (!['text/html','application/xhtml+xml'].includes(document.contentType)) return;
      const scheme = matchMedia('(prefers-color-scheme: dark)');
      const flag = 'data-fm-dark-page', ready = 'data-fm-appearance-ready';
      const sheet = new CSSStyleSheet();
      // Paint the initial canvas dark even when document-start precedes <html>, <head> or <body>.
      // This is provisional, never a dark-mode claim on behalf of the site.
      sheet.replaceSync(`
        @media (prefers-color-scheme: dark) {
          :root:not([${ready}]) { color-scheme: dark; background-color: #161616 !important; }
          :root:not([${ready}]) > body { background-color: transparent !important; }
        }
        :root[${flag}] { filter: invert(1) hue-rotate(180deg) !important; }
        :root[${flag}="canvas"] { background-color: #fff !important; }
        :root[${flag}] :is(img, video, canvas, iframe, input[type=image], object, embed) {
          filter: invert(1) hue-rotate(180deg);
        }
        :root[${flag}] :is(video, iframe):fullscreen { filter: none; }
      `);
      document.adoptedStyleSheets = [...document.adoptedStyleSheets, sheet];
      function install(root) {
        if (root.localName !== 'html') return;
        const prefersDark = color => {
          if (color === 'transparent') return undefined;
          const wide = /^color\((srgb|display-p3)\s+(.+)\)$/.exec(color);
          if (!wide && !color.startsWith('rgb')) return undefined;
          const values = (wide ? wide[2] : color).match(/-?[\d.]+/g)?.map(Number);
          if (!values || values.length < 3 || values[3] === 0) return undefined;
          return (values[0] * 2126 + values[1] * 7152 + values[2] * 722) * (wide ? 255 : 1) < 1150000;
        };
        let frame, observedBody;
        const theme = {attributes:true, attributeFilter:['class','style','data-theme','data-color-mode','data-bs-theme']};
        const observer = new MutationObserver(schedule);
        function update() {
          frame = undefined;
          const body = document.body;
          if (!body) return;
          if (body !== observedBody) {
            observer.disconnect(); observer.observe(root, {...theme, childList:true}); observer.observe(body, theme); observedBody = body;
          }
          // Inspect and decide in one callback, without painting between the two.
          // Our bootstrap must not be mistaken for an author's own dark palette.
          if (!root.hasAttribute(ready)) root.setAttribute(ready, '');
          root.removeAttribute(flag);
          if (!scheme.matches) return;
          const page = getComputedStyle(root), surfaceStyle = getComputedStyle(body);
          const canvas = prefersDark(page.backgroundColor), surface = prefersDark(surfaceStyle.backgroundColor);
          if ((surface ?? canvas) === true) return;
          if (surface === undefined && canvas === undefined) {
            const declared = [surfaceStyle.colorScheme, page.colorScheme,
              document.querySelector('meta[name="color-scheme" i]')?.content || ''];
            if (declared.some(value => value.split(/\s+/).includes('dark'))) return;
          }
          root.setAttribute(flag, canvas === undefined && surface === undefined ? 'canvas' : 'page');
        }
        function schedule() { if (frame === undefined) frame = requestAnimationFrame(update); }
        observer.observe(root, {...theme, childList:true});
        scheme.addEventListener('change', schedule);
        addEventListener('pageshow', schedule);
        document.addEventListener('DOMContentLoaded', schedule, {once:true});
        addEventListener('load', event => {
          if (event.target === document || event.target === window || event.target?.rel === 'stylesheet') schedule();
        }, true);
        update();
      }
      if (document.documentElement) install(document.documentElement);
      else {
        const firstElement = new MutationObserver(() => {
          if (document.documentElement) { firstElement.disconnect(); install(document.documentElement); }
        });
        firstElement.observe(document, {childList:true});
      }
    })();
    """#
}

/// Joins the pages of a list while it scrolls. A site's own "load more" button or endless scrolling
/// always goes first. Otherwise the next page is fetched and its new entries are added to the list
/// itself, so they look like the others; they are inert HTML with ordinary links. Links to the next
/// article, chapters of another kind and entries already on the page are left alone.
///
/// The next page is a labelled link ("Next", rel=next, the pager's next number), else the nearest later
/// page among the links that differ only in a page number or offset (`?page=3`, `/page/3`, `&start=40`),
/// else, on a page whose own address numbers it (`?page=3`), the page after it. The last two are only
/// guesses: they may only add entries to the page's own list, and the first one that adds none ends it.
///
/// In the overlay mode the browser asks `fmPagingOffer()` whether to show its button once the page is
/// in its lower tenth (reported as `{lower}`), and pages join only after `fmPagingAllow()`, for as long
/// as this document lives.
enum BrowserPagination {
    @MainActor static let world = WKContentWorld.world(name: "BrowserPagination")
    @MainActor static let script = WKUserScript(source: source, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: world)

    static let source = #"""
    (() => {
      if (globalThis.fmNextPage) return;
      const chunks = new Set();
      const clicked = new WeakMap();
      const thumbnails = new Set();
      const pagers = '[data-pagination], .pagination, .pager, .nav-links, .wp-pagenavi, nav[aria-label*="pag" i]';
      const regions = ['[data-results], [data-pagination-content]', 'main, [role="main"]', '#content, #results, #posts, .post-list', 'article:only-of-type', 'body'];
      const getRegion = doc => {
        for (const selector of regions) {
          const node = doc.querySelector(selector);
          if (node) return [selector, node];
        }
        return [];
      };
      const isNext = /^(next(?: page| results)?|older (?:entries|posts)|suivant(?:e)?|page suivante|siguiente|página siguiente|próxim[ao]|weiter|nächste seite|следующая|التالية|التالي|التالى|الصفحة التالية|الصفحه التاليه|下一[页頁]|次へ|次のページ|다음|[›»→])$/iu;
      const isMore = /^(?:(?:show|load|see|view) more(?: results| images| posts| items)?|more results|voir plus|afficher plus|cargar más|ver más|mostrar mais|mehr laden|показать ещё|عرض المزيد|加载更多|もっと見る|더 보기)$/iu;
      const skip = 'script, style, link, base, meta, form, iframe, object, embed, svg, math, template, noscript, nav, header, footer, button, dialog, [hidden], ' + pagers;
      const tags = new Set('a article aside bdi cite del ins kbd label mark q s sub sup u var aside b blockquote br caption code dd div dl dt em figcaption figure h1 h2 h3 h4 h5 h6 hr i img li ol p picture pre section small source span strong table tbody td th thead time tr ul'.split(' '));
      const plain = new Set('alt aria-label class colspan datetime dir height lang role rowspan sizes title width'.split(' '));
      let current = location.href, next, busy = false, failures = 0, allowed = false, dismissed = false, restUntil = 0, joined = 0;
      let active, generation = 0, routeKey = globalThis.navigation?.currentEntry?.key;
      const guessed = new Set();
      let appended, imageGrid, scroller;
      let siteHeight = 0, siteScrolls = false, siteAsked = false;
      const expanders = '[aria-expanded], [aria-haspopup], [aria-controls]';
      const asides = 'article, p, figure, details, aside, nav, header, footer, dialog, form, table';
      const safeURL = (raw, base, sameOrigin = false) => {
        if (!raw || raw.length > 8192) return;
        try {
          const url = new URL(raw, base);
          if (!/^https?:$/.test(url.protocol) || url.username || url.password || (sameOrigin && url.origin !== location.origin)) return;
          if (sameOrigin) url.hash = '';
          return url.href;
        } catch (_) {}
      };
      /** A Google search of any kind (web, images, news…), in any language or country. */
      function googleSearch(raw) {
        const url = new URL(raw);
        return /^(?:www\.)?google\.(?:com|[a-z]{2}|(?:co|com)\.[a-z]{2})$/i.test(url.hostname) && url.pathname === '/search' && !!url.searchParams.get('q');
      }
      const imageSearch = raw => googleSearch(raw) && (new URL(raw).searchParams.get('udm') === '2' || new URL(raw).searchParams.get('tbm') === 'isch');
      /** Google's next page, whatever its labels say: the same search (and kind) at the nearest later offset. */
      function searchNextLink(doc, base) {
        const from = new URL(base);
        const start = Number(from.searchParams.get('start') ?? 0);
        if (!googleSearch(base) || !Number.isSafeInteger(start)) return;
        const kind = url => (url.searchParams.get('udm') ?? '') + '|' + (url.searchParams.get('tbm') ?? '');
        let next, index = Infinity;
        for (const link of doc.querySelectorAll('a[href*="start="]')) {
          const address = safeURL(link.getAttribute('href'), base, true);
          if (!address || chunks.has(address) || !googleSearch(address)) continue;
          const url = new URL(address);
          const offset = Number(url.searchParams.get('start'));
          if (url.searchParams.get('q') !== from.searchParams.get('q') || kind(url) !== kind(from) || !Number.isSafeInteger(offset) || offset <= start || offset >= index) continue;
          next = {link, address};
          index = offset;
        }
        return next;
      }
      // Whether `to` is another page of the same list: only a page number, offset or cursor differs.
      const pageNames = /^(?:p|pg|pn|page|paged|pagenum|pageno|page_?number|pageindex|start|offset|from|skip|first|after|before|cursor|ctoken|continuation|max_id|since_id|until|b|o)$/i;
      // Names whose numbers start at 0 rather than 1, and names that only ever mean a page number.
      const offsetNames = /^(?:start|offset|from|skip|first|b|o)$/i;
      const pageOnly = /^(?:page|paged|pagenum|pageno|page_?number|pagenumber|pageindex|pg)$/i;
      // Search engines and trackers change these between pages of one list.
      const passing = /^(?:ved|ei|sei|sa|sstk|sxsrf|sca_esv|sca_upv|fbs|biw|bih|dpr|oq|gs_lp|gs_lcrp|gs_ssp|sclient|source|sourceid|ie|oe|uact|iflsig|ictx|form|cvid|fbclid|gclid|ref_src|utm_[a-z]+)$/i;
      // The words searched for: two addresses with the same ones are one list, whatever else changes.
      const searchNames = ['q', 'query', 'search_query', 'search', 'text', 'wd', 'keyword', 'keywords', 'k', 'term', 's'];
      const pagePart = /^[\/_.-]*(?:p|pg|page|paged|seite|pagina|página|trang|strona|sida|index|part)?[\/_.=-]*(\d{1,4})?[\/_.-]*$/i;
      /** How many pages `to` lies after `from` when only a page number, offset or cursor differs:
       *  a whole number, Infinity for a cursor (later, by how much unknown), undefined for another list. */
      function pageStep(from, to) {
        const a = new URL(from), b = new URL(to);
        const names = [...new Set([...a.searchParams.keys(), ...b.searchParams.keys()])].filter(name => !passing.test(name));
        if (a.pathname.replace(/\/+$/, '') === b.pathname.replace(/\/+$/, '')) {
          const searched = searchNames.some(name => a.searchParams.get(name)?.trim() && a.searchParams.get(name) === b.searchParams.get(name));
          let step;
          for (const name of names) {
            const before = a.searchParams.get(name), after = b.searchParams.get(name);
            if (before === after) continue;
            if (!pageNames.test(name) && !(/page/i.test(name) && /^\d+$/.test(after ?? ''))) {
              if (searched && !searchNames.includes(name)) continue;
              return;
            }
            // Without its number a list is at its first page.
            if (after === null && /^\d+$/.test(before ?? '')) return;
            if (/^\d+$/.test(after ?? '') && (before === null || /^\d+$/.test(before))) {
              const gap = Number(after) - (before === null ? (offsetNames.test(name) ? 0 : 1) : Number(before));
              if (gap <= 0) return;
              step = Math.min(step ?? Infinity, gap);
            } else step ??= Infinity;
          }
          return step;
        }
        for (const name of names)
          if (a.searchParams.get(name) !== b.searchParams.get(name)) return;
        // What is left of both paths once their common start and end are gone, on whole numbers.
        const strip = path => path.replace(/\/+$/, '').replace(/\.(?:html?|php|aspx?)$/i, '');
        const x = strip(a.pathname), y = strip(b.pathname);
        let start = 0;
        while (start < x.length && start < y.length && x[start] === y[start]) start++;
        // Back to the start of a number cut in two ("1|2" and "1|3"), but not when "-2" was only added.
        if (start < x.length || /\d/.test(y[start] ?? '')) while (start > 0 && /\d/.test(y[start - 1])) start--;
        let end = 0;
        while (end < x.length - start && end < y.length - start && x[x.length - 1 - end] === y[y.length - 1 - end] && !/\d/.test(x[x.length - 1 - end])) end++;
        const before = pagePart.exec(x.slice(start, x.length - end)), after = pagePart.exec(y.slice(start, y.length - end));
        if (!before || !after || after[1] === undefined) return;
        const gap = Number(after[1]) - Number(before[1] ?? 1);
        return Number(after[1]) > Number(before[1] ?? 0) && gap <= 200 ? Math.max(1, gap) : undefined;
      }
      const samePagedList = (from, to) => pageStep(from, to) !== undefined;
      /** A page number in the query, or after a page word at the end of the path (`/page/3`, `/p3`). */
      const numberedAddress = raw => {
        const url = new URL(raw);
        for (const [name, value] of url.searchParams) if (pageNames.test(name) && /^\d{1,7}$/.test(value)) return true;
        return /(?:^|[\/_.-])(?:page|p|pg|seite|pagina|trang|strona|sida|part)[\/_.=-]?\d{1,4}\/?(?:\.(?:html?|php|aspx?))?$/i.test(url.pathname);
      };
      /** The number of the page at an address, when the address says: `?page=4`, `/page/4`, Google's `start`. */
      function pageNumber(raw) {
        const url = new URL(raw);
        for (const [name, value] of url.searchParams) if (pageOnly.test(name) && /^\d{1,6}$/.test(value)) return Number(value);
        const path = /\/(?:page|p|seite|pagina)[\/-]?(\d{1,5})\/?$/i.exec(url.pathname);
        if (path) return Number(path[1]);
        if (googleSearch(raw) && !imageSearch(raw)) {
          const start = Number(url.searchParams.get('start') ?? 0), per = Number(url.searchParams.get('num') ?? 10) || 10;
          if (Number.isSafeInteger(start) && start >= 0) return Math.floor(start / per) + 1;
        }
      }
      /** The page after this one, from its own address: `?page=3` → `?page=4`, `/page/3/` → `/page/4/`. */
      function followingAddress(base) {
        const url = new URL(base);
        for (const [name, value] of url.searchParams) {
          if (!pageOnly.test(name) || !/^\d{1,5}$/.test(value)) continue;
          url.searchParams.set(name, String(Number(value) + 1));
          return url.href;
        }
        const path = url.pathname.replace(/\/(page|p|seite|pagina)\/(\d{1,5})(\/?)$/i, (_, word, number, slash) => `/${word}/${Number(number) + 1}${slash}`);
        if (path === url.pathname) return;
        url.pathname = path;
        return url.href;
      }
      const numbered = link => {
        const pager = link.closest(pagers) ?? link.parentElement?.parentElement;
        return !!pager && [...pager.querySelectorAll('a, span, strong, li, button')].some(item => /^\d{1,5}$/.test(item.textContent.trim()));
      };
      function nextLink(doc, base) {
        const search = searchNextLink(doc, base);
        if (search) return search.address;
        function usable(link, trusted = false) {
          if (link.closest('[hidden], [aria-disabled="true"], .disabled')) return;
          const url = safeURL(link.getAttribute('href'), base, true);
          if (!url || url === safeURL(base, base, true) || chunks.has(url)) return;
          // "Next" under an article leads to another article, not to more of this page.
          if (trusted || link.hasAttribute('data-next-page') || samePagedList(base, url) || numbered(link)) return url;
        }
        for (const link of doc.querySelectorAll('link[rel~=next i], a[rel~=next i]')) {
          const address = usable(link, link.localName === 'link' && !link.hasAttribute('title'));
          if (address) return address;
        }
        for (const link of doc.querySelectorAll('a[aria-label], a[title], a[data-next-page], a.next, a.next-page, a#pnnext, a[id*="next" i], a[class*="next" i], .pagination a, .pager a, .nav-links a, .wp-pagenavi a, [data-pagination] a, nav a')) {
          const label = (link.getAttribute('aria-label') || link.title || link.textContent || '').trim().replace(/\s+/g, ' ');
          // Right-to-left pages point forward with ‹ « ← (and back with › » →).
          const rtl = (doc.documentElement?.dir || doc.body?.dir || '').toLowerCase() === 'rtl';
          const named = !link.matches('.next, .next-page, [data-next-page]');
          if (rtl && named && /^[›»→>]+$/u.test(label)) continue;
          const bare = label.replace(rtl ? /^[‹«←<]+\s*|\s*[‹«←<]+$/gu : /\s+[›»→>]+$/u, '');
          if (named && !isNext.test(label) && !isNext.test(bare) && !(rtl && /^[‹«←]+$/u.test(label))) continue;
          const address = usable(link);
          if (address) return address;
        }
        // When a pager marks the current page, follow its next explicitly numbered link.
        for (const pager of doc.querySelectorAll(pagers)) {
          const selected = pager.querySelector('[aria-current="page"], .current, .active');
          const label = selected?.textContent.trim();
          if (!label || !/^\d{1,7}$/.test(label)) continue;
          for (const link of pager.querySelectorAll('a[href]')) {
            if (link.textContent.trim() !== String(Number(label) + 1)) continue;
            const address = usable(link, true);
            if (address) return address;
          }
        }
        // Pages numbered only in their addresses, as in a pager (at least three of them, so the
        // previous and next article do not count): the nearest later one. Else, on a list whose own
        // address numbers it, the page after it.
        const here = safeURL(base, base, true);
        const siblings = new Set();
        let nearest, distance = Infinity, seen = 0;
        for (const link of doc.querySelectorAll('a[href]')) {
          if (++seen > 4000) break;
          const url = safeURL(link.getAttribute('href'), base, true);
          if (!url || url === here || siblings.has(url) || link.closest('[hidden], [aria-disabled="true"], .disabled') || !numberedAddress(url)) continue;
          const step = pageStep(base, url);
          if (Number.isFinite(step)) {
            siblings.add(url);
            if (step < distance && !chunks.has(url)) { distance = step; nearest = url; }
          } else if (Number.isFinite(pageStep(url, base))) siblings.add(url);
        }
        // A page that shows its own pager has said where the list ends.
        let guess = siblings.size >= 3 ? nearest : undefined;
        if (!siblings.size && !doc.querySelector(pagers)) {
          const following = followingAddress(base);
          if (following && listing(doc)) guess = following;
        }
        if (guess && guess !== here && !chunks.has(guess)) { guessed.add(guess); return guess; }
      }
      function moreButton() {
        const rootScroll = document.scrollingElement || document.documentElement;
        const area = scroller?.deref() || rootScroll;
        const documentScroll = area === rootScroll;
        const viewport = documentScroll ? innerHeight : area.clientHeight;
        const origin = documentScroll ? 0 : area.getBoundingClientRect().top;
        const height = area.scrollHeight;
        const bottom = origin + height - area.scrollTop;
        for (const el of area.querySelectorAll('button, [role=button], input[type=button], input[type=submit], [data-load-more]')) {
          if (height <= (clicked.get(el) ?? -1) || el.disabled || el.closest('[aria-disabled="true"], [hidden]')) continue;
          const google = imageSearch(current) && el.matches('.mye4qd, #islmp input');
          if (!google && el.form && el.type === 'submit') continue;
          // "Show more" inside an article or on a menu unfolds text; it does not load entries.
          if (!google && !el.matches('[data-load-more]') && (el.matches(expanders) || el.closest(asides))) continue;
          if (!google && !el.matches('[data-load-more]') &&
              !isMore.test((el.getAttribute('aria-label') || el.value || el.textContent || '').trim().replace(/\s+/g, ' '))) continue;
          const rect = el.getBoundingClientRect();
          if (rect.width > 0 && rect.height > 0 && rect.top >= origin && rect.top < origin + Math.max(480, viewport * 2.5) &&
              rect.bottom > bottom - Math.max(300, viewport * .75)) return [el, height];
        }
      }
      function appendImages(doc, base) {
        const cursor = searchNextLink(document, current)?.link;
        if (!cursor && !imageGrid?.isConnected) return false;
        function thumbnail(img, address) {
          const src = safeURL(img.getAttribute('data-src') || img.getAttribute('src'), address);
          if (src && /^(?:encrypted-tbn\d*|tbn\d*)\.gstatic\.com$/i.test(new URL(src).hostname)) return src;
        }
        if (!imageGrid?.isConnected) {
          thumbnails.clear();
          for (const img of document.images) {
            const src = thumbnail(img, current);
            if (src) thumbnails.add(src);
          }
        }
        const results = document.createDocumentFragment();
        for (const img of doc.images) {
          const src = thumbnail(img, base);
          const result = img.closest('a[href]');
          const href = safeURL(result?.getAttribute('href'), base);
          if (!src || !href || thumbnails.has(src)) continue;
          const cell = result.closest('td');
          const captionCell = cell?.parentElement?.nextElementSibling?.cells?.[cell.cellIndex];
          const label = img.alt || captionCell?.querySelector('a')?.textContent.trim() || '';
          const card = document.createElement('a');
          card.href = href;
          card.style.cssText = 'display:grid;gap:5px;align-content:start;min-width:0;color:inherit;text-decoration:none';
          const picture = document.createElement('img');
          picture.alt = label || 'Image result';
          picture.dataset.fmSrc = src;
          picture.dataset.fmJoined = '1';
          picture.src = blank;
          picture.decoding = 'async';
          picture.style.cssText = 'width:100%;height:135px;object-fit:contain;border-radius:8px;background:rgba(127,127,127,.11)';
          card.append(picture);
          if (label) {
            const caption = document.createElement('span');
            caption.textContent = label;
            caption.style.cssText = 'overflow:hidden;text-overflow:ellipsis;white-space:nowrap';
            card.append(caption);
          }
          results.append(card);
          thumbnails.add(src);
          if (results.childElementCount >= 120) break;
        }
        if (!results.childElementCount) return false;
        if (!imageGrid?.isConnected) {
          imageGrid = document.createElement('section');
          imageGrid.setAttribute('aria-label', 'More image results');
          imageGrid.style.cssText = 'display:grid;grid-template-columns:repeat(auto-fill,minmax(min(138px,100%),1fr));gap:12px;padding:12px 8px;text-align:start';
          // Google's basic layout keeps the next link in a centered table or footer.
          let before = cursor;
          while (before.parentElement && before.parentElement !== document.body && before.parentElement.children.length <= 4 && !before.parentElement.querySelector('img')) {
            before = before.parentElement;
          }
          before.before(imageGrid);
        }
        const cards = [...results.children];
        imageGrid.append(results);
        for (const card of cards) watchPictures(card);
        const following = searchNextLink(doc, base);
        if (cursor && following) cursor.href = following.address;
        else if (cursor) cursor.remove();
        return true;
      }
      const discardBody = response => { void response?.body?.cancel().catch(() => {}); };
      async function boundedHTML(response, signal) {
        if (signal.aborted || Number(response.headers.get('Content-Length')) > 2_097_152) { discardBody(response); return; }
        const reader = response.body?.getReader();
        if (!reader) return;
        const cancel = () => { void reader.cancel().catch(() => {}); };
        signal.addEventListener('abort', cancel, {once: true});
        const decoder = new TextDecoder();
        let bytes = 0, html = '';
        try {
          while (true) {
            const {value, done} = await reader.read();
            if (signal.aborted) return;
            if (done) return html + decoder.decode();
            bytes += value.byteLength;
            if (bytes > 2_097_152) { cancel(); return; }
            html += decoder.decode(value, {stream: true});
          }
        } finally { signal.removeEventListener('abort', cancel); reader.releaseLock(); }
      }
      const styled = node => node.localName + '.' + [...node.classList].filter(name => !/\d/.test(name)).slice(0, 3).sort().join('.');
      /** The element holding the page's entries: the one with the most content in children of one kind. */
      function listing(doc, kind) {
        let best, score = 0, seen = 0;
        for (const node of (doc.body ?? doc).querySelectorAll('div, ul, ol, section, main, tbody, article, [role=list], [role=feed]')) {
          if (++seen > 5000) break;
          if (node.childElementCount < 3 || node.closest('nav, header, footer, aside, dialog, [hidden], ' + pagers)) continue;
          const groups = new Map();
          for (const child of node.children) {
            if (child.matches('script, style, template, link, meta')) continue;
            const key = styled(child);
            if (kind && key !== kind) continue;
            const group = groups.get(key) ?? groups.set(key, []).get(key);
            group.push(child);
          }
          for (const [key, items] of groups) {
            if (items.length < (kind ? 1 : 3)) continue;
            let worth = 0, linked = 0;
            for (const item of items.slice(0, 40)) {
              worth += Math.min(400, item.textContent.trim().length) + Math.min(3, item.getElementsByTagName('img').length) * 150;
              if (item.matches('a[href]') || item.querySelector('a[href]')) linked++;
            }
            // Entries link somewhere; the paragraphs of an article do not.
            if (linked * 2 < Math.min(items.length, 40)) continue;
            worth *= Math.log2(items.length + 1);
            if (worth > score) { score = worth; best = {node, items, kind: key}; }
          }
        }
        return best;
      }
      /** An entry's own address: its link with the most text (a thread's title, not its author's avatar). */
      const identity = (item, base) => {
        let link, length = -1, seen = 0;
        for (const candidate of item.matches('a[href]') ? [item] : item.querySelectorAll('a[href]')) {
          if (++seen > 24) break;
          const size = candidate.textContent.trim().length;
          if (size > length) { length = size; link = candidate; }
        }
        const href = link && safeURL(link.getAttribute('href'), base);
        return href || item.textContent.trim().replace(/\s+/g, ' ').slice(0, 300);
      };
      const sources = (value, base) => value.split(/,\s+/).slice(0, 12).map(part => {
        const [address, size] = part.trim().split(/\s+/);
        const url = safeURL(address, base);
        return url ? url + (/^[\d.]+[wx]$/.test(size ?? '') ? ' ' + size : '') : '';
      }).filter(Boolean).join(', ');
      // Copied pictures load as they come near the screen. Not with loading="lazy": in some layouts
      // (Google's results) such a picture never starts, even in sight.
      let nearScreen;
      const reveal = picture => {
        if (picture.dataset.fmSrcset) picture.setAttribute('srcset', picture.dataset.fmSrcset);
        if (picture.dataset.fmSrc) picture.setAttribute('src', picture.dataset.fmSrc);
        delete picture.dataset.fmSrcset; delete picture.dataset.fmSrc;
      };
      function showWhenNear(img) {
        if (typeof IntersectionObserver !== 'function') { reveal(img); return; }
        nearScreen ??= new IntersectionObserver(entries => {
          for (const entry of entries) if (entry.isIntersecting) { nearScreen.unobserve(entry.target); reveal(entry.target); }
        }, {rootMargin: '1200px 0px'});
        nearScreen.observe(img);
      }
      /** Copied pictures wait under `data-fm-src`; once on the page they load when near the screen. */
      function watchPictures(root) {
        for (const img of root.querySelectorAll?.('img[data-fm-src], img[data-fm-srcset]') ?? []) showWhenNear(img);
      }
      const blank = 'data:image/gif;base64,R0lGODlhAQABAAAAACH5BAEKAAEALAAAAAABAAEAAAICTAEAOw==';
      /** A picture embedded in its address (jpeg, png, gif, webp only; never svg), within a size. */
      const pictureData = value => /^data:image\/(?:jpeg|png|gif|webp);base64,[a-z0-9+\/=\s]+$/i.test(value ?? '') && value.length <= 600_000 ? value : undefined;
      /** Google fills in its result pictures with inline scripts (embedded pictures, and a list of
       *  addresses for the rest). Those scripts never run in a copy, so their pictures are put in place here. */
      function fillGooglePictures(doc, base) {
        const filled = {embedded: 0, listed: 0};
        if (!googleSearch(base)) return filled;
        const wanted = new Set([...doc.querySelectorAll('img[id^="dimg_"]')].map(img => img.id));
        if (!wanted.size) return filled;
        const set = (id, value, kind) => {
          if (!wanted.has(id) || !value) return;
          const img = doc.getElementById(id);
          img.setAttribute('src', value); img.removeAttribute('data-deferred');
          wanted.delete(id); filled[kind]++;
        };
        const unescape = text => text
          .replace(/\\x([0-9a-f]{2})/gi, (_, hex) => String.fromCharCode(parseInt(hex, 16)))
          .replace(/\\u([0-9a-f]{4})/gi, (_, hex) => String.fromCharCode(parseInt(hex, 16)))
          .replace(/\\\//g, '/');
        const idsIn = text => [...text.matchAll(/['"](dimg_[\w-]{1,120})['"]/g)].map(match => match[1]);
        let seen = 0;
        for (const script of doc.scripts) {
          if (++seen > 400 || !wanted.size) break;
          const text = script.textContent;
          if (text.length > 4_000_000 || !text.includes('dimg_')) continue;
          // Embedded pictures: a data: string, with the list of image ids it is for just after it (or, in
          // some versions, just before it), however the script names or quotes them.
          for (const match of text.matchAll(/(['"])(data:image\/(?:jpeg|png|gif|webp);base64,[A-Za-z0-9+\/=\\]{20,800000})\1/g)) {
            const picture = pictureData(unescape(match[2]));
            if (!picture) continue;
            const end = match.index + match[0].length;
            const after = /\[([^\[\]]{1,4000})\]/.exec(text.slice(end, end + 600));
            let ids = after ? idsIn(after[1]) : [];
            if (!ids.length) {
              const before = [...text.slice(Math.max(0, match.index - 600), match.index).matchAll(/\[([^\[\]]{1,4000})\]/g)].pop();
              ids = before ? idsIn(before[1]) : [];
            }
            for (const id of ids) set(id, picture, 'embedded');
          }
          // Pictures by address: an image id and its address, as in `google.ldi={"dimg_…":"https://…"}`.
          for (const match of text.matchAll(/['"]?(dimg_[\w-]{1,120})['"]?\s*:\s*(['"])(https?:[^'"]{1,2000})\2/g)) {
            set(match[1], safeURL(unescape(match[3]), base), 'listed');
          }
        }
        filled.missing = wanted.size;
        return filled;
      }
      // What happened to the last pages fetched, for the paging report (kept small, never sent anywhere).
      const diagnostics = [];
      const clip = (text, size = 300) => String(text ?? '').slice(0, size);
      function note(entry) {
        diagnostics.push({at: new Date().toISOString(), ...entry});
        if (diagnostics.length > 6) diagnostics.shift();
      }
      /** Regular joins need only counts, not full-document image and script scans. The extra
       *  details explain Google's deferred pictures only on pages that actually use them. */
      function describe(doc, base) {
        if (!googleSearch(base) || !doc.querySelector('img[id^="dimg_"]')) return {images: doc.images.length, scripts: doc.scripts.length};
        const scripts = [];
        for (const script of doc.scripts) { scripts.push(script); if (scripts.length === 400) break; }
        const dimgs = [...doc.querySelectorAll('img[id^="dimg_"]')];
        const sources = [...doc.images].slice(0, 400).map(img => img.getAttribute('src') || '');
        const around = (needle, size = 500) => {
          if (!needle) return '';
          for (const script of scripts) {
            const text = script.textContent, at = text.indexOf(needle);
            if (at >= 0) return clip(text.slice(Math.max(0, at - size / 2), at + size / 2).replace(/(data:image\/[a-z]+;base64,)[A-Za-z0-9+\/=\\]{40,}/g, '$1…'), size + 40);
          }
          return '';
        };
        return {
          images: doc.images.length,
          dataImages: sources.filter(src => src.startsWith('data:')).length,
          googleImages: dimgs.length,
          lazyImages: [...doc.images].filter(img => img.hasAttribute('data-src') || img.hasAttribute('data-srcset') || img.loading === 'lazy').length,
          scripts: scripts.length,
          setSrcScripts: scripts.filter(script => script.textContent.includes('_setImagesSrc')).length,
          listScripts: scripts.filter(script => script.textContent.includes('google.ldi')).length,
          imageSample: dimgs.slice(0, 2).map(img => clip(img.outerHTML)),
          otherImageSample: [...doc.images].filter(img => !img.id.startsWith('dimg_')).slice(0, 2).map(img => clip(img.outerHTML, 200)),
          aroundFirstImage: around(dimgs[0]?.id),
          aroundEmbeddedPicture: around('data:image/jpeg'),
        };
      }
      // Loads and scripts that failed on this page, for the page report.
      const failedLoads = [], pageErrors = [];
      const keep = (list, entry, size) => { list.push({at: new Date().toISOString(), ...entry}); if (list.length > size) list.shift(); };
      addEventListener('error', event => {
        const target = event.target;
        if (target && target !== window && target.localName) {
          keep(failedLoads, {tag: target.localName, address: clip(target.currentSrc || target.src || target.href, 200)}, 40);
        } else if (event.message) {
          keep(pageErrors, {message: clip(event.message, 200), source: clip(event.filename, 160), line: event.lineno}, 25);
        }
      }, true);
      addEventListener('unhandledrejection', event => keep(pageErrors, {message: clip(event.reason?.message ?? event.reason, 200), kind: 'promise'}, 25));
      /** Everything the page itself can tell about how it is doing, for the page report (Site Controls). */
      globalThis.fmPageReport = () => {
        sync();
        const root = document.scrollingElement || document.documentElement;
        const copied = [...document.querySelectorAll('img[data-fm-joined]')];
        const look = img => {
          const box = img.getBoundingClientRect(), style = getComputedStyle(img);
          return {src: clip(img.getAttribute('src'), 80), waiting: clip(img.dataset.fmSrc, 80), complete: img.complete, width: img.naturalWidth,
                  box: [Math.round(box.width), Math.round(box.height), Math.round(box.top)], display: style.display, visibility: style.visibility, opacity: style.opacity};
        };
        const images = [...document.images];
        const navigation = performance.getEntriesByType?.('navigation')?.[0];
        const resources = performance.getEntriesByType?.('resource') ?? [];
        const kinds = {};
        for (const entry of resources) kinds[entry.initiatorType || 'other'] = (kinds[entry.initiatorType || 'other'] ?? 0) + 1;
        const time = value => Number.isFinite(value) ? Math.round(value) : null;
        return JSON.stringify({
          page: {
            address: location.href, title: clip(document.title, 200), language: document.documentElement.lang || null, direction: document.dir || null,
            state: document.readyState, hidden: document.hidden, agent: navigator.userAgent, colorScheme: globalThis.matchMedia?.('(prefers-color-scheme: dark)').matches ? 'dark' : 'light',
            darkened: document.documentElement.hasAttribute('data-fm-dark-page'), viewport: [innerWidth, innerHeight, devicePixelRatio],
            scroll: {top: Math.round(root.scrollTop), height: root.scrollHeight}, elements: document.getElementsByTagName('*').length,
            frames: document.querySelectorAll('iframe').length, scripts: document.scripts.length, forms: document.forms.length,
            videos: document.querySelectorAll('video').length, translated: !!globalThis.fmTranslate,
          },
          images: {total: images.length, loaded: images.filter(img => img.complete && img.naturalWidth > 1).length,
                   broken: images.filter(img => img.complete && img.naturalWidth === 0 && img.getAttribute('src')).length,
                   loading: images.filter(img => !img.complete).length},
          timing: navigation ? {firstByte: time(navigation.responseStart), contentLoaded: time(navigation.domContentLoadedEventEnd), loaded: time(navigation.loadEventEnd),
                                kind: navigation.type, transferred: navigation.transferSize ?? null} : null,
          resources: {count: resources.length, kinds, slowest: [...resources].sort((a, b) => b.duration - a.duration).slice(0, 5)
                        .map(entry => ({address: clip(entry.name, 160), ms: time(entry.duration), kind: entry.initiatorType}))},
          failedLoads, pageErrors,
          paging: {
            observer: typeof IntersectionObserver, allowed, dismissed, joined, failures, next: next ?? null, resting: Math.max(0, Math.round(restUntil - performance.now())),
            offer: globalThis.fmPagingOffer ? (allowed || dismissed ? null : !!(moreButton() || (next === undefined ? nextLink(document, current) : next))) : null,
            pictures: {copied: copied.length, waiting: copied.filter(img => img.dataset.fmSrc).length,
                       loaded: copied.filter(img => img.complete && img.naturalWidth > 1).length,
                       blank: copied.filter(img => img.complete && img.naturalWidth <= 1).length, loading: copied.filter(img => !img.complete).length,
                       sample: copied.slice(0, 4).map(look)},
            fetches: diagnostics,
          },
        });
      };
      function copyInto(root, into, base) {
        let count = 0;
        function copy(node, into, depth) {
          if (++count > 6000 || depth > 48) return;
          if (node.nodeType === Node.TEXT_NODE) { into.append(document.createTextNode(node.textContent)); return; }
          if (node.nodeType !== Node.ELEMENT_NODE || node.matches(skip)) return;
          const tag = node.localName;
          const item = tags.has(tag) ? document.createElement(tag) : into;
          if (item !== into) {
            for (const {name, value} of node.attributes) {
              if (plain.has(name) || name.startsWith('data-') && value.length < 2048) item.setAttribute(name, value);
              else if (name === 'style' && value.length < 2048 && !/position\s*:\s*(?:fixed|sticky)|expression|javascript:/i.test(value)) item.setAttribute(name, value);
              else if (name === 'srcset' && (tag === 'img' || tag === 'source')) {
                const list = sources(value, base);
                if (list) item.setAttribute('srcset', list);
              } else if (name === 'href' && tag === 'a' || name === 'src' && (tag === 'img' || tag === 'source')) {
                const url = safeURL(value, base) ?? (tag === 'img' ? pictureData(value) : undefined);
                if (url) item.setAttribute(name, url);
              }
            }
            if (tag === 'img') {
              // The site's lazy loader never sees these: show the picture it would have put here.
              const lazySet = node.getAttribute('data-srcset') || node.getAttribute('data-lazy-srcset');
              const lazy = ['data-src', 'data-original', 'data-lazy-src', 'data-lazy', 'data-url', 'data-thumb'].map(name => safeURL(node.getAttribute(name), base)).find(Boolean);
              if (lazy) { item.src = lazy; item.removeAttribute('srcset'); }
              if (lazySet) { const list = sources(lazySet, base); if (list) item.setAttribute('srcset', list); }
              item.className = [...item.classList].filter(name => !/lazy|placeholder|skeleton|loading|blur/i.test(name)).join(' ');
              item.style.opacity = '1';
              item.decoding = 'async';
              // Embedded pictures are here already; others wait until near the screen.
              const remote = item.getAttribute('src');
              if (remote && !remote.startsWith('data:')) { item.dataset.fmSrc = remote; item.setAttribute('src', blank); }
              item.dataset.fmJoined = '1';
              const set = item.getAttribute('srcset');
              if (set) { item.dataset.fmSrcset = set; item.removeAttribute('srcset'); }
            }
            into.append(item);
          }
          for (const child of node.childNodes) {
            if (count >= 6000) break;
            copy(child, item, depth + 1);
          }
        }
        copy(root, into, 0);
      }
      /** Adds the next page's new entries to the list. 'known' when every entry is already here. */
      function appendEntries(doc, base) {
        const here = listing(document);
        if (!here) return;
        const there = listing(doc, here.kind);
        if (!there) return;
        // Entries a script places by hand would land on top of each other.
        if (['absolute', 'fixed'].includes(getComputedStyle(here.items[0]).position)) return;
        const have = new Set([...here.node.children].map(item => identity(item, current)));
        const fragment = document.createDocumentFragment();
        for (const item of there.items) {
          const key = identity(item, base);
          if (!key || have.has(key)) continue;
          have.add(key);
          copyInto(item, fragment, base);
        }
        if (!fragment.childElementCount) return 'known';
        const added = [...fragment.children];
        here.items[here.items.length - 1].after(fragment);
        for (const entry of added) watchPictures(entry);
        return 'added';
      }
      function appendContent(doc, base) {
        const entries = appendEntries(doc, base);
        if (entries) return entries;
        const area = scroller?.deref();
        const nestedSource = area?.id && doc.getElementById(area.id);
        const [selector, region] = getRegion(document);
        const destination = nestedSource?.tagName === area?.tagName && nestedSource ? area : region;
        const source = destination === area ? nestedSource : selector && doc.querySelector(selector);
        if (!source || source.tagName !== destination.tagName) return;
        const section = document.createElement('section');
        section.setAttribute('aria-label', 'Next page');
        for (const child of source.childNodes) copyInto(child, section, base);
        if (!section.textContent.trim() && !section.querySelector('img[src]')) return;
        // The same text again: the address changed, the page did not.
        if (section.textContent.trim().length > 40 && destination.textContent.includes(section.textContent.trim())) return 'known';
        if (appended?.parentNode === destination) appended.after(section);
        else {
          const tail = [...destination.children].findLast(child => child.matches('footer, ' + pagers));
          if (tail) tail.before(section);
          else destination.append(section);
        }
        appended = section;
        watchPictures(section);
        return 'added';
      }
      const pageHeight = () => (scroller?.deref() ?? document.scrollingElement ?? document.documentElement).scrollHeight;
      /** Whether the site is adding entries itself near its end; then this stays out of its way. */
      async function siteLoads(owns) {
        // Settled once for a page: this one adds its pages here, so no later wait is needed.
        if (siteAsked && !siteScrolls) return false;
        siteAsked = true;
        const before = pageHeight();
        if (siteScrolls && before > siteHeight + 80) { siteHeight = before; return true; }
        await new Promise(done => setTimeout(done, globalThis.fmPagingPatience ?? 650));
        if (!owns()) return false;
        const after = pageHeight();
        siteScrolls = after > before + 80;
        siteHeight = after;
        return siteScrolls;
      }
      /** A site that changed its address without loading: start over. */
      function sync() {
        const key = globalThis.navigation?.currentEntry?.key;
        if (current === location.href && key === routeKey) return;
        generation++; routeKey = key; active?.abort(); active = undefined; busy = false;
        allowed = false; dismissed = false; restUntil = 0; scroller = undefined;
        current = location.href; next = undefined; failures = 0; joined = 0; chunks.clear(); thumbnails.clear(); guessed.clear();
        appended = undefined; imageGrid?.remove(); imageGrid = undefined; siteScrolls = false; siteAsked = false; siteHeight = 0;
      }
      /** Whether the overlay button has something to load here. */
      globalThis.fmPagingOffer = () => {
        sync();
        if (allowed || dismissed || busy || failures >= 2 || document.hidden) return false;
        if (moreButton()) return true;
        const address = next === undefined ? nextLink(document, current) : next;
        return !!address && (imageSearch(address) || !!getRegion(document)[1]);
      };
      globalThis.fmPagingAllow = async () => {
        sync();
        if (busy) return false;
        allowed = true; dismissed = false;
        const owner = generation, delivered = await globalThis.fmNextPage(true);
        if (owner === generation && !delivered && !joined) allowed = false;
        return delivered;
      };
      globalThis.fmPagingHide = () => { dismissed = true; };
      /** With `consent`, only once the overlay button was pressed on this page. */
      globalThis.fmNextPage = async (consent = false) => {
        sync();
        if (busy || document.hidden || (consent && !allowed)) return false;
        if (failures >= 2 || performance.now() < restUntil) return false;
        const more = moreButton();
        if (more) { const [button, height] = more; clicked.set(button, height); button.click(); return true; }
        let address = next === undefined ? nextLink(document, current) : next;
        if (!address) return false;
        const images = imageSearch(address) && (imageSearch(current) || !!searchNextLink(document, current));
        if (!images && !getRegion(document)[1]) return false;
        busy = true;
        const controller = new AbortController(), owner = generation, origin = current, key = routeKey;
        active = controller;
        const owns = () => active === controller && owner === generation && origin === location.href &&
          key === globalThis.navigation?.currentEntry?.key && !controller.signal.aborted;
        let timeout, release;
        // Fetch or a stream may resolve after the navigation/timeout, even after abort. Settle
        // immediately, and dispose of any late response without changing the replacement page.
        const stopped = new Promise(done => { release = () => done(undefined); });
        controller.signal.addEventListener('abort', release, {once: true});
        try {
          if (!images && await siteLoads(owns)) return false;
          if (!owns()) return false;
          // A site that filled in some pages itself: pass over what is already here.
          for (let hop = 0; hop < 4 && address; hop++) {
            clearTimeout(timeout);
            timeout = setTimeout(() => {
              if (owns()) { note({address: clip(address, 200), error: 'Loading the next page timed out.'}); failures++; }
              controller.abort();
            }, 8000);
            const pending = fetch(address, {credentials: 'same-origin', mode: 'same-origin', signal: controller.signal}).then(response => {
              if (!owns()) { discardBody(response); return; }
              return response;
            });
            const response = await Promise.race([pending, stopped]);
            if (!response || !owns()) { discardBody(response); return false; }
            // Too many requests: wait as long as the site asks (3–60 s), then go on where it stopped.
            if (response.status === 429 || response.status === 503) {
              const asked = Number(response.headers.get('Retry-After'));
              restUntil = performance.now() + 1000 * Math.min(60, Math.max(3, Number.isFinite(asked) && asked > 0 ? asked : 5));
              next = address; discardBody(response);
              return false;
            }
            const base = safeURL(response.url, current, true);
            if (!response.ok || !base || base === safeURL(current, current, true) || chunks.has(base) || !/^(text\/html|application\/xhtml\+xml)\b/i.test(response.headers.get('Content-Type') || '')) {
              failures++; discardBody(response); return false;
            }
            const html = await Promise.race([boundedHTML(response, controller.signal), stopped]);
            if (!owns()) return false;
            if (!html) { failures++; return false; }
            const doc = new DOMParser().parseFromString(html, 'text/html');
            const before = describe(doc, base);
            const filled = fillGooglePictures(doc, base);
            // A guessed address may only add entries to the page's own list.
            const guess = guessed.has(address);
            const result = images && appendImages(doc, base) ? 'added' : guess ? appendEntries(doc, base) : appendContent(doc, base);
            note({address: clip(base, 200), bytes: html.length, way: images ? 'images' : guess ? 'guess' : 'list', result: result ?? 'nothing', ...before, filled});
            if (guess && result !== 'added') { failures = 2; return false; }
            if (!result) { failures++; return false; }
            chunks.add(safeURL(current, current, true)); chunks.add(address); chunks.add(base);
            next = nextLink(doc, base) ?? null;
            if (result === 'added') {
              failures = 0; siteHeight = pageHeight(); joined++;
              // The browser keeps a button with this page's number: it opens the page on its own.
              const number = pageNumber(base) ?? (pageNumber(current) ?? 1) + joined;
              if (!dismissed) globalThis.webkit?.messageHandlers.pagination?.postMessage({joined: number, address: base});
              return true;
            }
            address = next;
          }
          failures++;
          return false;
        } catch (error) {
          if (owns()) { note({address: clip(address, 200), error: clip(error?.message ?? error, 200)}); failures++; }
          return false;
        } finally {
          clearTimeout(timeout); controller.signal.removeEventListener('abort', release);
          if (active === controller) { active = undefined; busy = false; }
        }
      };
      globalThis.navigation?.addEventListener?.('currententrychange', sync);
      addEventListener('popstate', sync);
      addEventListener('pagehide', () => { generation++; active?.abort(); active = undefined; busy = false; });
      const positions = new WeakMap();
      let lastSignal = -Infinity, lower = false;
      const post = value => globalThis.webkit?.messageHandlers.pagination?.postMessage(value);
      // A page back from the back-forward cache starts again for the browser.
      addEventListener('pageshow', event => { if (event.persisted) lower = false; });
      addEventListener('scroll', event => {
        const page = document.scrollingElement || document.documentElement;
        const area = event.target === document ? page : event.target;
        if (!area || !(area instanceof Element)) return;
        const root = area === page;
        const viewport = root ? innerHeight : area.clientHeight;
        if (viewport < 200 || (!root && area.clientWidth < innerWidth * .35)) return;
        const offset = area.scrollTop, previous = positions.get(area) ?? 0;
        positions.set(area, offset);
        if (offset > previous) scroller = root ? undefined : new WeakRef(area);
        const remaining = area.scrollHeight - offset - viewport;
        // The lower tenth of the list being scrolled (the page, or the panel last moved down), with
        // some give on the way back up.
        if (root ? !scroller?.deref() : area === scroller?.deref()) {
          const edge = Math.max(area.scrollHeight * .1, viewport * .25);
          const low = area.scrollHeight > viewport * 1.2 && remaining <= (lower ? edge * 1.5 + 40 : edge);
          if (low !== lower) { lower = low; post({lower: low}); }
        }
        if (offset <= previous) return;
        if (remaining > Math.max(480, viewport * 1.5) || busy || document.hidden) return;
        const now = performance.now();
        if (now - lastSignal < 320) return;
        lastSignal = now;
        post(null);
      }, {capture:true, passive:true});
    })();
    """#
}
