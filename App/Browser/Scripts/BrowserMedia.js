// File Manager media detection. Runs in the page's own JavaScript world in every document, embedded players
// included, before any page script. Joined with the page kit, so the functions it listens to read as the
// browser's own. Reports carry addresses and format hints only; the page never sends credentials or bytes.
// `config.tools` names the one (not enumerable) property the app calls; `config.muted` starts silent.
(function (kit, config) {
  'use strict';
  const tools = config.tools;
  if (Object.prototype.hasOwnProperty.call(window, tools)) return;
  const send = window.webkit?.messageHandlers?.media;
  if (!send) return;
  const apply = Reflect.apply;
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
  /*MEDIA_ADDRESSES*/
  const teaser = /(?:preview|trailer|teaser|thumb|sprite|poster|storyboard|advert|\/ads?\/|vast)/i;
  // One look for the only words that matter spares most text the careful search.
  const mediaWords = /m3u8|mpd|mp4|m4v|webm|mov|mkv|m4a|mp3|avi|flv|ogv|3gp|aac|flac|wav|opus|ogg|aHR0c/i;
  const mediaHint = /\.(?:m3u8|mpd|[a-z0-9]{2,6})(?:[?#]|$)|[?&](?:format|type|ext|filename|file|mime|mime_type)=/i;
  function scanText(text, origin='script') {
    if (typeof text !== 'string' || text.length < 12 || !mediaWords.test(text)) return;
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
    if (!kind && !mime && !raw.startsWith('blob:') && !mediaHint.test(raw)) return;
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
  // Links and tags are looked at once, until their address changes: a later sweep costs a table lookup each.
  const inspected = new WeakMap();
  function unchanged(e) {
    const tag = e.localName;
    if (tag!=='a' && tag!=='link' && tag!=='meta') return false;
    const address = e.getAttribute(tag==='meta' ? 'content' : 'href') || '';
    if (inspected.get(e)===address) return true;
    inspected.set(e,address);
    return false;
  }
  function scan(root=document, limit=2400) {
    inspectElement(root);
    if (!root.querySelectorAll) return 1;
    const nodes=root.querySelectorAll(selectors);
    let count=0, i=0;
    for (;i<nodes.length && count<limit;i++) if (!unchanged(nodes[i])) { inspectElement(nodes[i]); count++; }
    if (i<nodes.length) scheduleScan();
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
  // A page that never stops changing (a feed, a chat, a live player) is swept less and less often, down to
  // every six seconds; one that rested starts over. New elements themselves are looked at as they come.
  let sweeps = 0, lastSweep = -Infinity;
  function scheduleScan() {
    if (document.hidden) { rescanWhenVisible = true; return; }
    if (scanning) return;
    scanning=true;
    if (performance.now()-lastSweep > 12000) sweeps = 0;
    setTimeout(()=>{
      scanning=false;
      if (document.hidden) { rescanWhenVisible = true; return; }
      sweeps++; lastSweep = performance.now();
      scan(); for (const root of connectedRoots()) scan(root,250);
    }, Math.min(6000, 300 * 2 ** Math.max(0, sweeps - 3)));
  }
  document.addEventListener('visibilitychange',()=>{
    if (!document.hidden && rescanWhenVisible) { rescanWhenVisible = false; scheduleScan(); }
  });
  kit.method(Element.prototype, 'attachShadow', (attach, self, args) => {
    const root=apply(attach,self,args);
    // Infinite scrollers recycle entire component trees. Do not retain a
    // removed DOM/player, or spend all 32 slots on the first screen forever.
    if (shadowRoots.size >= 32) {
      for (const ref of shadowRoots) if (!ref.deref()?.host.isConnected) shadowRoots.delete(ref);
    }
    if (shadowRoots.size < 32) { shadowRoots.add(new WeakRef(root)); observer.observe(root,observation); watchPlayers(root); }
    return root;
  });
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
    for (let i=0;i<Math.min(48,window.frames.length);i++) tell(window.frames[i],[action,value]);
  }
  // Events of a player in a shadow tree do not reach the document.
  const sources = new WeakMap();
  function watchPlayers(root) {
    // A live player announces a new duration with every part: only a new source is worth a sweep.
    for (const event of ['play','playing','loadedmetadata','loadstart','durationchange']) root.addEventListener(event,e=>{
      const media = e.target, address = media.currentSrc || media.src || '';
      inspectElement(media);
      if (sources.get(media) !== address) { sources.set(media, address); scheduleScan(); }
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
    for (let i=0;i<Math.min(48,window.frames.length);i++) tell(window.frames[i],['speed',value]);
  }
  // Sound off for the whole app: players are muted as they start, in every frame.
  let muted = config.muted === true;
  function mute(value) {
    muted = !!value;
    for (const root of [document, ...connectedRoots()]) for (const media of root.querySelectorAll('video,audio')) media.muted = muted;
    for (let i=0;i<Math.min(48,window.frames.length);i++) tell(window.frames[i],['mute',muted]);
  }
  for (const event of ['play','loadedmetadata','volumechange']) document.addEventListener(event,e=>{ if (muted && e.target instanceof HTMLMediaElement && !e.target.muted) e.target.muted=true; },true);
  // Frames talk through messages only this script reads (their name changes with every launch).
  function tell(frame, message) { try { frame.postMessage({[tools]:message},'*'); } catch (_) {} }
  window.addEventListener('message',e=>{
    const message = e.data && typeof e.data==='object' ? e.data[tools] : undefined;
    if (!Array.isArray(message)) return;
    e.stopImmediatePropagation();
    const [action,value] = message;
    if (action==='speed?') { if (e.source) { if (speed) tell(e.source,['speed',speed]); if (muted) tell(e.source,['mute',true]); } }
    else if (e.source!==window.parent) return;
    else if (action==='scan') scanNow(true);
    else if (action==='speed') setSpeed(value);
    else if (action==='mute') mute(value);
    else control(action,value);
  });
  if (window.parent!==window) tell(window.parent,['speed?']);
  const scanNow = (descendants=false) => {
    scan();
    for (const root of connectedRoots()) scan(root);
    for (const entry of (performance.getEntriesByType?.('resource') ?? []).slice(-400)) inspectTiming(entry);
    if (descendants) for (let i=0;i<Math.min(48,window.frames.length);i++) tell(window.frames[i],['scan']);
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
  kit.method(window, 'fetch', (fetch, self, args) => {
    const result=apply(fetch,self,args);
    result.then(rememberResponse,()=>{}).catch(()=>{});
    return result;
  });
  for (const method of (typeof Response === 'function' ? ['json','text','arrayBuffer','blob'] : [])) {
    kit.method(Response.prototype, method, (original, self, args) => {
      const result=apply(original,self,args);
      const url=self.url;
      if (url) result.then(body=>{
        rememberResponse(self);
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
    });
  }
  const opened=new WeakSet();
  kit.method(XMLHttpRequest.prototype, 'open', (open, request, args) => {
    const result=apply(open,request,args);
    if (!opened.has(request)) {
      opened.add(request);
      request.addEventListener('loadend',()=>{
        try {
          if(request.status!==200 && request.status!==206) return;
          const mime=request.getResponseHeader('content-type')||'';
          report(request.responseURL,fromMIME(mime),'network',mime,'',wholeLength(request.status, name => request.getResponseHeader(name)));
          if(request.responseType==='json') inspectJSON(request.response,'metadata');
          else if(request.responseType==='arraybuffer' && request.response) report(request.responseURL,fromBytes(request.response));
          else if(!request.responseType || request.responseType==='text') {
            const body=request.responseText, kind=fromText(body);
            if(kind) report(request.responseURL,kind);
            else {
              if(body.length<96*1024 && /^[\s]*[\[{]/.test(body)) try { inspectJSON(JSON.parse(body),'metadata'); } catch (_) {}
              scanText(body);
            }
          }
        } catch (_) {}
      });
    }
    return result;
  });
  kit.method(URL, 'createObjectURL', (make, self, args) => {
    const url=apply(make,self,args), value=args[0];
    // Track only metadata, so the probe cannot retain large page objects.
    const blob=typeof Blob==='function' && value instanceof Blob;
    if (blobs.size>=128) blobs.delete(blobs.keys().next().value);
    blobs.set(url,blob ? {mime:value.type,size:value.size} : {source:true});
    if (blob && fromMIME(value.type)) report(url,'blob','element',value.type,value.name||'',value.size);
    return url;
  });
  kit.method(URL, 'revokeObjectURL', (revoke, self, args) => { blobs.delete(args[0]); return apply(revoke,self,args); });
  // DRM: a player that asks for a key system cannot be saved; say so instead of failing later.
  try {
    kit.method(navigator, 'requestMediaKeySystemAccess', (request, self, args) => {
      const result = apply(request, self, args);
      result.then(() => protectedPlayback(args[0]), () => {}).catch(() => {});
      return result;
    });
    kit.method(HTMLMediaElement.prototype, 'setMediaKeys', (setKeys, self, args) => {
      if (args[0]) protectedPlayback(args[0].keySystem || 'DRM');
      return apply(setKeys, self, args);
    });
    kit.constructor(window, 'WebKitMediaKeys', (keys, args) => protectedPlayback(args[0] || 'FairPlay'));
    document.addEventListener('encrypted', e => { if (e.target instanceof HTMLMediaElement) protectedPlayback('DRM'); }, true);
    document.addEventListener('webkitneedkey', () => protectedPlayback('FairPlay'), true);
  } catch (_) {}
  // Media Source players build video in memory: note it, so the panel can explain what to do.
  for (const name of ['MediaSource','ManagedMediaSource','WebKitMediaSource']) {
    const Source = window[name];
    if (Source?.prototype?.addSourceBuffer) kit.method(Source.prototype, 'addSourceBuffer', (add, self, args) => { playerStream(); return apply(add, self, args); });
  }
  Object.defineProperty(window, tools, {value: Object.freeze({
    scan:()=>scanNow(true),
    speed:setSpeed,
    mute,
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
  })});
})
