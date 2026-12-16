import Foundation
import JavaScriptCore
import WebKit
import FileManagerCore

enum BrowserMediaScript {
    // Shared by the WebKit detector and the downloader's signed-link refresh.
    static let manifestDiscovery = #"""
    function fmManifestAddresses(text) {
      if (typeof text !== 'string' || text.length < 12) return [];
      const raw = text.slice(0, 2_097_152);
      const manifestPattern = /https?:(?:\\?\/){2}[^\s"'<>()\\]{4,2000}?\.(m3u8|mpd)(?:[?#][^\s"'<>()\\]{0,2000})?/gi;
      function packedPlayer(text) {
        if (text.length > 262144 || !text.includes(".split('|')")) return '';
        const match = /\}\s*\(\s*'((?:\\.|[^'\\])*)'\s*,\s*(\d{1,2})\s*,\s*(\d{1,4})\s*,\s*'([^']*)'\s*\.split\('\|'\)/.exec(text);
        if (!match || !/\|(?:m3u8|mpd)(?:\||$)/i.test(match[4])) return '';
        const radix = Number(match[2]), count = Number(match[3]);
        if (radix < 2 || radix > 62 || count > 4096 || match[1].length > 64000 || match[4].length > 64000) return '';
        const alphabet = '0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ'.slice(0,radix);
        const words = match[4].split('|');
        let budget = 524288;
        return match[1].replace(/\b[\da-z]{1,4}\b/gi, token => {
          let index = 0;
          for (const char of token) {
            const digit = alphabet.indexOf(char);
            if (digit < 0) return token;
            index = index * radix + digit;
          }
          const word = index < count ? words[index] || token : token;
          budget -= word.length;
          return budget > 0 ? word : '';
        });
      }
      const addresses = new Set();
      const decoded = packedPlayer(raw);
      for (const body of [decoded, raw]) {
        for (const match of body.matchAll(manifestPattern)) {
          addresses.add(match[0].replace(/\\\//g,'/').replace(/\\u002[fF]/g,'/').replace(/&amp;/g,'&'));
          if (addresses.size >= 40) return [...addresses];
        }
      }
      return [...addresses];
    }
    """#

    static func refreshedManifest(in html: Data, matching original: URL) -> URL? {
        guard let javascript = JSContext() else { return nil }
        javascript.evaluateScript(manifestDiscovery)
        let text = String(decoding: html, as: UTF8.self)
        let result = javascript.objectForKeyedSubscript("fmManifestAddresses")?.call(withArguments: [text])?.toArray()
        return result?.lazy.compactMap { ($0 as? String).flatMap(URL.init(string:)) }.first {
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
      function scanText(text, origin='script') {
        for (const address of fmManifestAddresses(text)) report(address, '', origin);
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
          if (previous && previous >= rank) return;
          if (!previous && known.size>=220) {
            // Always make room for a player or a manifest after noisy prefetches.
            if (rank<5) return;
            const expendable = [...known].find(([,priority]) => priority<rank);
            if (!expendable) return;
            known.delete(expendable[0]);
          }
          known.set(url.href, rank);
          if (pending.size<48 || pending.has(url.href)) {
            pending.set(url.href, {url:url.href, kind, origin, mime:(mime||'').slice(0,120),
                                    title:(title||'').slice(0,200), size: Number.isSafeInteger(size) && size>0 ? size : 0});
          } else {
            flush();
            pending.set(url.href, {url:url.href, kind, origin, mime:'', title:'', size:0});
          }
          schedule();
        } catch (_) {}
      }
      function inspectJSON(value, origin) {
        const visit = [{value, depth:0, media:false}];
        for (let used=0; visit.length && used<320; used++) {
          const {value, depth, media} = visit.pop();
          if (!value || typeof value!=='object' || depth>7) continue;
          const declared = typeof value.type==='string' ? value.type : (typeof value.mimeType==='string' ? value.mimeType : '');
          const typed = fromMIME(declared) || (/^(?:hls|dash)$/i.test(declared) ? declared.toLowerCase() : '');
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
            } else if (typeof item==='string' && media && candidate && /^\S{1,512}$/.test(item) && fromPath(item.split('?')[0])) {
              report(item,hint,origin);
            }
          }
        }
      }
      function inspectElement(e) {
        if (!(e instanceof Element)) return;
        const tag = e.localName;
        if (tag==='video'||tag==='audio'||(tag==='source' && e.parentElement?.matches('video,audio'))) {
          const kind = tag==='audio'||e.parentElement?.localName==='audio'?'audio':'video';
          for (const raw of [e.currentSrc,e.src,e.getAttribute('data-src'),e.getAttribute('data-video-src'),e.getAttribute('data-audio-src')])
            report(raw,kind,'element',e.type || '',e.title||'');
          if (e.srcObject && !(typeof MediaStream==='function' && e.srcObject instanceof MediaStream)) playerStream();
        } else if (tag==='meta') {
          const property=(e.getAttribute('property')||e.name||e.getAttribute('itemprop')||'').toLowerCase();
          if (/^(?:og:(?:video|audio)(?::(?:url|secure_url))?|twitter:player:stream|contenturl)$/.test(property))
            report(e.content,property.includes('audio')?'audio':'media','metadata');
        } else if (tag==='link' && ['video','audio'].includes(e.as)) report(e.href,e.as,'metadata',e.type||'');
        else if (tag==='a') report(e.href,'','link',e.type || '');
        else if (tag==='script' && e.type==='application/ld+json' && e.textContent.length<=96*1024) {
          try { inspectJSON(JSON.parse(e.textContent),'metadata'); } catch (_) {}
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
      const selectors = 'video,audio,video source,audio source,meta[property],meta[itemprop],meta[name],link[as],a[href],script,iframe[src],embed[src],object[data]';
      function scan(root=document) {
        inspectElement(root);
        if (root.querySelectorAll) {
          const nodes=root.querySelectorAll(selectors);
          for (let i=0;i<Math.min(nodes.length,1800);i++) inspectElement(nodes[i]);
        }
      }
      const observer = new MutationObserver(records => {
        let count=0;
        for (const mutation of records) {
          if (count>=128) { scheduleScan(); return; }
          if (mutation.type==='attributes') { inspectElement(mutation.target); count++; }
          else for (const node of mutation.addedNodes) {
            if (++count>128) { scheduleScan(); return; }
            if (node.nodeType===Node.ELEMENT_NODE) scan(node);
          }
        }
      });
      const observation = {subtree:true,childList:true,attributes:true,attributeFilter:['src','href','data-src','data-video-src','data-audio-src','content']};
      observer.observe(document,observation);
      function scheduleScan() {
        if (scanning) return;
        scanning=true;
        setTimeout(()=>{ scanning=false; scan(); for(const root of shadowRoots) scan(root); }, 160);
      }
      const attach=Element.prototype.attachShadow;
      if (attach) Element.prototype.attachShadow=function(...args) {
        const root=Reflect.apply(attach,this,args);
        if (shadowRoots.size<32) { shadowRoots.add(root); observer.observe(root,observation); }
        return root;
      };
      for (const event of ['play','playing','loadedmetadata','loadstart','durationchange']) document.addEventListener(event,e=>{
        inspectElement(e.target); scheduleScan();
      },true);
      document.addEventListener('DOMContentLoaded',scheduleScan,{once:true});
      window.addEventListener('pageshow',scheduleScan);
      window.addEventListener('message',e=>{
        if (e.source===window.parent && e.data==='__fmScanMedia') scanNow(true);
      });
      const scanNow = (descendants=false) => {
        scan();
        for (const root of shadowRoots) scan(root);
        for (const entry of (performance.getEntriesByType?.('resource') ?? []).slice(-400)) inspectTiming(entry);
        if (descendants) for (let i=0;i<Math.min(48,window.frames.length);i++) window.frames[i].postMessage('__fmScanMedia','*');
        flush();
        return true;
      };
      function inspectTiming(entry) {
        if (entry.responseStatus && (entry.responseStatus<200 || entry.responseStatus>=300)) return;
        const mime=typeof entry.contentType==='string' ? entry.contentType : '';
        const kind=fromMIME(mime) || (entry.initiatorType==='audio' ? 'audio' : '');
        report(entry.name,kind,'network',mime);
      }
      try {
        new PerformanceObserver(list=>{for(const e of list.getEntries()) inspectTiming(e);}).observe({type:'resource',buffered:true});
      } catch (_) {}

      function rememberResponse(response) {
        if (!response || (response.status!==200 && response.status!==206)) return;
        const mime=response.headers.get('content-type') || '', length=Number(response.headers.get('content-length'));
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
            if (method==='json') { inspectJSON(body,'metadata'); try { scanText(JSON.stringify(body).slice(0,2097152)); } catch (_) {} }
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
              report(this.responseURL,fromMIME(mime),'network',mime,'',Number(this.getResponseHeader('content-length')));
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
      const root = document.documentElement;
      if (!root || root.localName !== 'html' || document.contentType !== 'text/html') return;
      const scheme = matchMedia('(prefers-color-scheme: dark)');
      const flag = 'data-fm-dark-page';
      const sheet = new CSSStyleSheet();
      sheet.replaceSync(`
        :root[${flag}] { filter: invert(1) hue-rotate(180deg) !important; }
        :root[${flag}="canvas"] { background-color: #fff !important; }
        :root[${flag}] :is(img, video, canvas, iframe, input[type=image], object, embed) {
          filter: invert(1) hue-rotate(180deg);
        }
        :root[${flag}] :is(video, iframe):fullscreen { filter: none; }
      `);
      document.adoptedStyleSheets = [...document.adoptedStyleSheets, sheet];
      const prefersDark = color => {
        if (color === 'transparent') return undefined;
        const values = color.match(/[\d.]+/g)?.map(Number);
        if (!values || values.length < 3 || values[3] === 0) return undefined;
        return values[0] * .2126 + values[1] * .7152 + values[2] * .0722 < 115;
      };
      let frame;
      function update() {
        frame = undefined;
        // Measure the original colors, including a site's response to the color-scheme media query.
        root.removeAttribute(flag);
        if (!scheme.matches) return;
        if (!document.body) { root.setAttribute(flag, 'canvas'); return; }
        const page = getComputedStyle(root), body = getComputedStyle(document.body || root);
        const canvas = prefersDark(page.backgroundColor), surface = prefersDark(body.backgroundColor);
        if ((surface ?? canvas) === true) return;
        if (surface === undefined && canvas === undefined && [body.colorScheme, page.colorScheme]
            .some(value => value.split(/\s+/).includes('dark'))) return;
        root.setAttribute(flag, canvas === undefined && surface === undefined ? 'canvas' : 'page');
      }
      function schedule() { if (frame === undefined) frame = requestAnimationFrame(update); }
      scheme.addEventListener('change', schedule);
      addEventListener('pageshow', schedule);
      addEventListener('load', event => {
        if (event.target === document || event.target === window || event.target?.rel === 'stylesheet') schedule();
      }, true);
      const observer = new MutationObserver(schedule);
      const options = {attributes:true, attributeFilter:['class','style','data-theme','data-color-mode','data-bs-theme']};
      observer.observe(root, options);
      if (document.body) observer.observe(document.body, options);
      else {
        const parser = new MutationObserver(() => {
          if (!document.body) return;
          parser.disconnect();
          observer.observe(document.body, options);
          update();
        });
        parser.observe(root, {childList:true});
      }
      update();
    })();
    """#
}

/// Progressively joins same-origin pages with an explicit next link. Native "load more" controls
/// keep using the site's own loader; a fetched continuation is inert HTML with ordinary links.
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
      const isNext = /^(next(?: page| results)?|older (?:entries|posts)|suivant(?:e)?|page suivante|siguiente|página siguiente|próxim[ao]|weiter|nächste seite|следующая|التالية|التالي|下一[页頁]|次へ|次のページ|다음|[›»→])$/iu;
      const isMore = /^(?:(?:show|load|see|view) more(?: results| images| posts| items)?|more results|voir plus|afficher plus|cargar más|ver más|mostrar mais|mehr laden|показать ещё|عرض المزيد|加载更多|もっと見る|더 보기)$/iu;
      const skip = 'script, style, link, base, meta, form, iframe, object, embed, svg, math, template, noscript, nav, header, footer, button, dialog, [hidden], ' + pagers;
      const tags = new Set('a article aside b blockquote br caption code dd div dl dt em figcaption figure h1 h2 h3 h4 h5 h6 hr i img li ol p picture pre section small source span strong table tbody td th thead time tr ul'.split(' '));
      const plain = new Set('alt aria-label class colspan datetime dir height lang role rowspan sizes title width'.split(' '));
      let current = location.href, next, busy = false, failures = 0;
      let appended, imageGrid, scroller;
      const safeURL = (raw, base, sameOrigin = false) => {
        if (!raw || raw.length > 8192) return;
        try {
          const url = new URL(raw, base);
          if (!/^https?:$/.test(url.protocol) || url.username || url.password || (sameOrigin && url.origin !== location.origin)) return;
          if (sameOrigin) url.hash = '';
          return url.href;
        } catch (_) {}
      };
      function imageSearch(raw) {
        const url = new URL(raw);
        return /^(?:www\.)?google\.(?:com|[a-z]{2}|(?:co|com)\.[a-z]{2})$/i.test(url.hostname) &&
          url.pathname === '/search' && (url.searchParams.get('udm') === '2' || url.searchParams.get('tbm') === 'isch');
      }
      function imageNextLink(doc, base) {
        const from = new URL(base);
        const start = Number(from.searchParams.get('start') ?? 0);
        if (!imageSearch(base) || !Number.isSafeInteger(start)) return;
        let next, index = Infinity;
        for (const link of doc.querySelectorAll('a[href*="start="]')) {
          const address = safeURL(link.getAttribute('href'), base, true);
          if (!address || chunks.has(address) || !imageSearch(address)) continue;
          const url = new URL(address);
          const offset = Number(url.searchParams.get('start'));
          if (url.searchParams.get('q') !== from.searchParams.get('q') || !Number.isSafeInteger(offset) || offset <= start || offset >= index) continue;
          next = {link, address};
          index = offset;
        }
        return next;
      }
      function nextLink(doc, base) {
        const images = imageNextLink(doc, base);
        if (images) return images.address;
        function usable(link) {
          if (link.closest('[hidden], [aria-disabled="true"]')) return;
          const url = safeURL(link.getAttribute('href'), base, true);
          if (url && url !== safeURL(base, base, true) && !chunks.has(url)) return url;
        }
        for (const link of doc.querySelectorAll('link[rel~=next i], a[rel~=next i]')) {
          const address = usable(link);
          if (address) return address;
        }
        for (const link of doc.querySelectorAll('a[aria-label], a[title], a[data-next-page], a.next, a.next-page, .pagination a, .pager a, .nav-links a, .wp-pagenavi a, [data-pagination] a, nav a')) {
          const label = (link.getAttribute('aria-label') || link.title || link.textContent || '').trim().replace(/\s+/g, ' ');
          if (!link.matches('.next, .next-page, [data-next-page]') && !isNext.test(label) && !isNext.test(label.replace(/\s+[›»→>]+$/u, ''))) continue;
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
            const address = usable(link);
            if (address) return address;
          }
        }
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
          if (!google && !el.matches('[data-load-more]') &&
              !isMore.test((el.getAttribute('aria-label') || el.value || el.textContent || '').trim().replace(/\s+/g, ' '))) continue;
          const rect = el.getBoundingClientRect();
          if (rect.width > 0 && rect.height > 0 && rect.top >= origin && rect.top < origin + Math.max(480, viewport * 2.5) &&
              rect.bottom > bottom - Math.max(300, viewport * .75)) return [el, height];
        }
      }
      function appendImages(doc, base) {
        const cursor = imageNextLink(document, current)?.link;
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
          picture.src = src;
          picture.alt = label || 'Image result';
          picture.loading = 'lazy';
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
        imageGrid.append(results);
        const following = imageNextLink(doc, base);
        if (cursor && following) cursor.href = following.address;
        else if (cursor) cursor.remove();
        return true;
      }
      async function boundedHTML(response) {
        const reader = response.body?.getReader();
        if (!reader || Number(response.headers.get('Content-Length')) > 2_097_152) return;
        const decoder = new TextDecoder();
        let bytes = 0, html = '';
        try {
          while (true) {
            const {value, done} = await reader.read();
            if (done) return html + decoder.decode();
            bytes += value.byteLength;
            if (bytes > 2_097_152) return;
            html += decoder.decode(value, {stream: true});
          }
        } finally { await reader.cancel().catch(() => {}); }
      }
      function appendContent(doc, base) {
        const area = scroller?.deref();
        const nestedSource = area?.id && doc.getElementById(area.id);
        const [selector, region] = getRegion(document);
        const destination = nestedSource?.tagName === area?.tagName && nestedSource ? area : region;
        const source = destination === area ? nestedSource : selector && doc.querySelector(selector);
        if (!source || source.tagName !== destination.tagName) return false;
        const section = document.createElement('section');
        section.setAttribute('aria-label', 'Next page');
        let count = 0;
        function copy(node, into, depth = 0) {
          if (++count > 3500 || depth > 48) return;
          if (node.nodeType === Node.TEXT_NODE) { into.append(document.createTextNode(node.textContent)); return; }
          if (node.nodeType !== Node.ELEMENT_NODE || node.matches(skip)) return;
          const tag = node.localName;
          const item = tags.has(tag) ? document.createElement(tag) : into;
          if (item !== into) {
            for (const {name, value} of node.attributes) {
              if (plain.has(name)) item.setAttribute(name, value);
              else if (name === 'href' && tag === 'a' || name === 'src' && (tag === 'img' || tag === 'source')) {
                const url = safeURL(value, base);
                if (url) item.setAttribute(name, url);
              }
            }
            if (tag === 'img') {
              const lazy = safeURL(node.getAttribute('data-src') || node.getAttribute('data-original'), base);
              if (!item.hasAttribute('src') && lazy) item.src = lazy;
              item.loading = 'lazy';
              item.decoding = 'async';
            }
            into.append(item);
          }
          for (const child of node.childNodes) {
            if (count >= 3500) break;
            copy(child, item, depth + 1);
          }
        }
        for (const child of source.childNodes) {
          if (count >= 3500) break;
          copy(child, section);
        }
        if (!section.textContent.trim() && !section.querySelector('img[src]')) return false;
        if (appended?.parentNode === destination) appended.after(section);
        else {
          const tail = [...destination.children].findLast(child => child.matches('footer, ' + pagers));
          if (tail) tail.before(section);
          else destination.append(section);
        }
        appended = section;
        return true;
      }
      globalThis.fmNextPage = async () => {
        if (busy || document.hidden) return false;
        if (current !== location.href) {
          current = location.href; next = undefined; failures = 0; chunks.clear(); thumbnails.clear();
          appended = undefined; imageGrid?.remove(); imageGrid = undefined;
        }
        if (failures >= 2) return false;
        const more = moreButton();
        if (more) { const [button, height] = more; clicked.set(button, height); button.click(); return true; }
        const address = next === undefined ? nextLink(document, current) : next;
        if (!address) return false;
        const images = imageSearch(address) && (imageSearch(current) || !!imageNextLink(document, current));
        if (!images && !getRegion(document)[1]) return false;
        busy = true;
        const controller = new AbortController();
        const timeout = setTimeout(() => controller.abort(), 8000);
        try {
          const response = await fetch(address, {credentials: 'same-origin', mode: 'same-origin', signal: controller.signal});
          const base = safeURL(response.url, current, true);
          if (!response.ok || !base || base === safeURL(current, current, true) || chunks.has(base) || !/^(text\/html|application\/xhtml\+xml)\b/i.test(response.headers.get('Content-Type') || '')) {
            failures++; return false;
          }
          const html = await boundedHTML(response);
          if (location.href !== current) return false;
          if (!html) { failures++; return false; }
          const doc = new DOMParser().parseFromString(html, 'text/html');
          if (!(images ? appendImages(doc, base) || appendContent(doc, base) : appendContent(doc, base))) { failures++; return false; }
          chunks.add(safeURL(current, current, true)); chunks.add(address); chunks.add(base);
          next = nextLink(doc, base) ?? null;
          failures = 0;
          return true;
        } catch (_) { failures++; return false; }
        finally { clearTimeout(timeout); busy = false; }
      };
      const positions = new WeakMap();
      let lastSignal = -Infinity;
      addEventListener('scroll', event => {
        const area = event.target === document ? document.scrollingElement : event.target;
        if (!area || !(area instanceof Element)) return;
        const offset = area.scrollTop;
        const previous = positions.get(area) ?? 0;
        positions.set(area, offset);
        const viewport = area === document.scrollingElement ? innerHeight : area.clientHeight;
        if (offset <= previous || viewport < 200 || (area !== document.scrollingElement && area.clientWidth < innerWidth * .35)) return;
        scroller = area === document.scrollingElement ? undefined : new WeakRef(area);
        if (area.scrollHeight - offset - viewport > Math.max(480, viewport * 1.5) || busy || document.hidden) return;
        const now = performance.now();
        if (now - lastSignal < 320) return;
        lastSignal = now;
        globalThis.webkit?.messageHandlers.pagination?.postMessage(null);
      }, {capture:true, passive:true});
    })();
    """#
}
