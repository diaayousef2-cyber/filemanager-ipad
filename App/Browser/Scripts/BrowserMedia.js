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
  const captions = new Map();
  const frame = Math.random().toString(36).slice(2,18);
  let sentCaptions = 0, groups = 0;
  // Each frame has its own DOM counter. Keep the document namespace inside the 20-char bridge key.
  function groupKey(type) { return frame.slice(0,10)+':'+type+(++groups).toString(36); }
  let queued = false, scanning = false, playbackOnly = false, sentPlaybackOnly = false, drm = '', sentDRM = '';

  function fromMIME(value) {
    const type = (value || '').toLowerCase().split(';',1)[0].trim();
    if (type.includes('mpegurl')) return 'hls';
    if (type === 'application/dash+xml' || type === 'application/vnd.ms-sstr+xml') return 'dash';
    if (type.startsWith('video/')) return 'video';
    if (type.startsWith('audio/')) return 'audio';
    if (/^application\/(?:ogg|mp4|webm|x-matroska|vnd\.rn-realmedia)$/.test(type)) return 'media';
    return '';
  }
  function fromPath(path) {
    if (/\.isml?\/manifest(?:\([^/]*\))?$/i.test(path)) return 'dash';
    const ext = /\.([a-z0-9]{2,6})$/i.exec(path)?.[1].toLowerCase() || '';
    if (ext === 'm3u8') return 'hls';
    if (ext === 'mpd') return 'dash';
    if (video.has(ext)) return 'video';
    if (audio.has(ext)) return 'audio';
    return '';
  }
  const formatKeys = new Set(['format','type','ext','filename','file','mime','mime_type']);
  function fromURL(url) {
    const type = fromPath(url.pathname);
    if (type) return type;
    for (const [name,value] of url.searchParams) {
      if (!formatKeys.has(name.toLowerCase()) || !value || value.length > 512) continue;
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
    if (!pending.size && playbackOnly===sentPlaybackOnly && drm===sentDRM && captions.size===sentCaptions) return;
    const items = [...pending.values()];
    pending.clear();
    sentPlaybackOnly = playbackOnly;
    sentDRM = drm;
    const userAgent = navigator.userAgent, batch = {items, playbackOnly, userAgent};
    if (drm) batch.drm = drm;
    if (captions.size!==sentCaptions) { sentCaptions = captions.size; batch.captions = [...captions.values()]; }
    try { send.postMessage(batch); } catch (_) {}
  }
  /// Everything found so far, once more: the app may have let it go (another page came between, or a load that led nowhere).
  function tellAgain() {
    sentCaptions = 0; sentPlaybackOnly = false; sentDRM = '';
    for (const [url,{item}] of known) if (item && !pending.has(url)) { if (pending.size>=48) flush(); pending.set(url,item); }
    schedule();
  }
  function protectedPlayback(system) { if (!drm) { drm = String(system || 'DRM').slice(0,80); schedule(); } }
  /*MEDIA_ADDRESSES*/
  const teaser = /(?:preview|trailer|teaser|thumb|sprite|poster|storyboard|advert|\/ads?\/|vast)/i;
  // One look for the only words that matter spares most text the careful search.
  const mediaWords = /m3u8|mpd|\.isml?[\\/]|mp4|m4v|webm|mov|mkv|m4a|mp3|avi|flv|ogv|3gp|aac|flac|wav|opus|ogg|aHR0c/i;
  const mediaHint = /\.isml?\/manifest|\.(?:m3u8|mpd|[a-z0-9]{2,6})(?:[?#]|$)|[?&](?:format|type|ext|filename|file|mime|mime_type)=/i;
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
  // "1080p", "1920x1080", "hd1080" or 1080 as a height of the picture.
  function lines(...values) {
    for (const value of values) {
      if (Number.isInteger(value) && value>=100 && value<=8640) return value;
      if (typeof value!=='string' || value.length>60) continue;
      if (/^\s*4k\s*$/i.test(value)) return 2160;
      const match = /\d{3,4}\s*[x×]\s*(\d{3,4})|(?:^|[^\d])(\d{3,4})\s*p(?:\d\d)?(?![\w])|(?:hd|sd|p)(\d{3,4})(?!\d)|^\s*(\d{3,4})\s*$/i.exec(value);
      const height = match ? Number(match[1] || match[2] || match[3] || match[4]) : 0;
      if (height>=100 && height<=8640) return height;
    }
    return 0;
  }
  // Subtitles a page offers for its video, at addresses of their own.
  function caption(raw, language, label) {
    if (typeof raw!=='string' || !raw || raw.length>8192 || captions.size>=60) return;
    try {
      const url = new URL(raw, document.baseURI);
      if (!/^https?:$/.test(url.protocol) || captions.has(url.href)) return;
      captions.set(url.href, {url:url.href, language:String(language||'').slice(0,20), label:String(label||'').slice(0,80)});
      schedule();
    } catch (_) {}
  }
  function report(raw, kind='', origin='network', mime='', title='', size=0, more=undefined) {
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
      if (previous && previous.rank >= rank && (!boundedSize || previous.size) && (!mime || previous.mime) && (!more?.height || previous.height)) return;
      if (!previous && known.size>=220) {
        // Always make room for a player or a manifest after noisy prefetches.
        if (rank<5) return;
        const expendable = [...known].find(([,value]) => value.rank<rank);
        if (!expendable) return;
        known.delete(expendable[0]);
      }
      const height = more?.height || previous?.height || 0, group = more?.group || previous?.group || '';
      known.set(url.href, {rank: Math.max(previous?.rank || 0, rank), size: boundedSize || previous?.size || 0, mime: mime || previous?.mime || '', height, group});
      // A content length/format can arrive after the player element has already been reported.
      // Keep its stronger evidence (and title) even on a later scan or native panel reopen.
      const priorPending = pending.get(url.href) || previous?.item;
      if (!pending.has(url.href) && pending.size>=48) flush();
      if (priorPending && previous?.rank > rank) {
        pending.set(url.href, {...priorPending, size: priorPending.size || boundedSize, mime: priorPending.mime || (mime||'').slice(0,120), height, group});
      } else {
        pending.set(url.href, {url:url.href, kind, origin, mime:(mime||priorPending?.mime||previous?.mime||'').slice(0,120),
          title:(title||priorPending?.title||'').slice(0,200), size: boundedSize || priorPending?.size || previous?.size || 0, height, group});
      }
      known.get(url.href).item = pending.get(url.href);
      schedule();
    } catch (_) {}
  }
  function inspectJSON(value, origin) {
    const visit = [{value, depth:0, media:false, group:'', text:false}];
    let fallbackBudget=131072;
    for (let used=0; visit.length && used<320; used++) {
      const {value, depth, media, group, text} = visit.pop();
      if (!value || typeof value!=='object' || depth>7) continue;
      const declared = [value.type,value.mimeType,value.mime_type,value.mime,value.contentType,value.format,value.protocol].find(x=>typeof x==='string') || '';
      const typed = fromMIME(declared) || fromPath('.'+declared) || (/^(?:hls|dash)$/i.test(declared) ? declared.toLowerCase() : '');
      const height = lines(value.height, value.label, value.quality, value.res, value.resolution, value.definition, value.size, value.name);
      const more = height || group ? {height, group} : undefined;
      if (text || /^(?:captions|subtitles)$/i.test(value.kind || '')) {
        const address = [value.file, value.src, value.url, value.uri].find(x=>typeof x==='string');
        if (address) { if (/\.(?:vtt|srt|ttml)(?:[?#]|$)/i.test(address)) caption(address, value.srclang || value.language || value.lang || value.languageCode, value.label || value.name || value.title); continue; }
      }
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
          report(item,hint,origin,'','',0,candidate ? more : undefined);
          if (key==='contenturl' && /(?:VideoObject|AudioObject)/i.test(String(value['@type'] || '')))
            report(item,/AudioObject/i.test(String(value['@type']))?'audio':'video',origin,'',typeof value.name==='string'?value.name:'');
        } else if (item && typeof item==='object' && visit.length<320) {
          // The files of one list are often one video in several sizes; the app decides by their sizes.
          const list = Array.isArray(item) && item.length>1 && item.length<=24 ? groupKey('j') : group;
          visit.push({value:item, depth:depth+1, media:media||candidate||playlist||/^(?:sources|streams|formats|renditions|playlist)$/.test(key), group:list,
            text:text||/^(?:captions|subtitles|texttracks|closedcaptions|tracks)$/.test(key)});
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
      const owner = tag==='source' ? e.parentElement : e;
      if (!owners.has(owner)) owners.set(owner, groupKey('e'));
      const more = {height: lines(...['res','label','size','title','data-res','data-quality','data-label'].map(name=>e.getAttribute(name)).filter(Boolean)), group: owners.get(owner)};
      for (const raw of [e.currentSrc,e.src,e.getAttribute('data-src'),e.getAttribute('data-video-src'),e.getAttribute('data-audio-src')])
        report(raw,kind,'element',e.type || '',e.title||'',0,more);
      for (const name of ['data-hls','data-hls-src','data-hls-url','data-stream','data-stream-url','data-dash','data-mp4','data-file','data-url'])
        if (e.hasAttribute(name)) report(e.getAttribute(name),'','element','',e.title||'');
      if (e.srcObject && !(typeof MediaStream==='function' && e.srcObject instanceof MediaStream)) playerStream();
    } else if (tag==='track') {
      if (/^(?:subtitles|captions|)$/i.test(e.getAttribute('kind') || '')) caption(e.getAttribute('src'), e.srclang, e.label);
    } else if (tag==='meta') {
      const property=(e.getAttribute('property')||e.name||e.getAttribute('itemprop')||'').toLowerCase();
      if (/^(?:og:(?:video|audio)(?::(?:url|secure_url))?|twitter:player:stream|contenturl)$/.test(property))
        report(e.content,property.includes('audio')?'audio':'media','metadata');
    } else if (tag==='link') {
      const as=(e.getAttribute('as')||'').toLowerCase(), type=e.getAttribute('type')||'';
      if (['video','audio'].includes(as)) report(e.href,as,'metadata',type);
      else if (/(?:^|\s)enclosure(?:\s|$)/i.test(e.getAttribute('rel') || '') && fromMIME(type)) report(e.href,'','metadata',type);
    } else if (tag==='a') {
      // The HTML download filename often carries the only format hint for an opaque file URL.
      const offered=e.getAttribute('download') || '', declared=e.getAttribute('type') || '';
      const offeredKind=offered.length<=512 ? fromPath(offered) : '';
      report(e.href,fromMIME(declared) || offeredKind,'link',declared,offeredKind ? offered : '');
    }
    else if (tag==='script' && e.type==='application/ld+json' && e.textContent.length<=96*1024) {
      try { inspectJSON(JSON.parse(e.textContent),'metadata'); } catch (_) {}
    } else if (e.matches(holders)) {
      // Custom player elements and placeholders carry the stream as an attribute.
      for (const {value} of [...e.attributes].slice(0,60))
        if (value.length<65536 && /\.(?:m3u8|mpd|mp4|webm|mkv|mov)/i.test(value)) {
          if (!/[\s{[]/.test(value)) report(value,'','element'); else scanText(value);
        }
    } else if (tag==='script' && !e.src && e.textContent.length>=12 && e.textContent.length<=2097152 && scannedCount<64 && !scannedScripts.has(e)) {
      scannedScripts.add(e); scannedCount++;
      scanText(e.textContent);
    } else if (tag==='iframe' || tag==='embed' || tag==='object') {
      const address = e.src || e.data || '';
      if (/\.(?:m3u8|mpd)(?:[?#]|$)/i.test(address)) report(address,'','element');
    }
  }
  const scannedScripts = new WeakSet(), owners = new WeakMap();
  let scannedCount = 0;
  // Everything is looked at in slices of a few milliseconds, so a long page never waits for this script.
  const everything = 'video,audio,source,track,meta,link[as],link[rel~="enclosure" i],a[href],script,iframe[src],embed[src],object[data],' + holders;
  // A whole document is walked in one pass, which can stop anywhere and stays right when elements leave; asking
  // for this many names at once takes too long on 50,000 elements. Players named by an attribute are asked for.
  const names = holders.split(','), marks = names.filter(name=>name[0]==='['), markParts = [marks.splice(0,4).join(','), marks.splice(0,4).join(','), marks.join(',')];
  const playerTags = new Set(['video','audio','source','track',...names.filter(name=>name[0]!=='[')]);
  const allTags = new Set([...playerTags,'meta','link','a','script','iframe','embed','object']);
  const slice = 4, now = () => performance.now();
  // Most links lead to no media and are passed over at a glance; tags are looked at again when they change.
  const inspected = new WeakMap();
  function glance(e) {
    const tag = e.localName;
    if (tag==='a') {
      const address = e.getAttribute('href');
      if (address && (mediaHint.test(address) || e.hasAttribute('type') || e.hasAttribute('download'))) inspectElement(e);
    } else if (tag==='link' || tag==='meta') {
      const hint = tag==='link' ? [e.getAttribute('href'),e.getAttribute('type'),e.getAttribute('as'),e.getAttribute('rel')] :
          [e.getAttribute('content'),e.getAttribute('property')||e.name||e.getAttribute('itemprop')];
      const previous = inspected.get(e);
      if (previous && hint.every((v,i)=>v===previous[i])) return;
      inspected.set(e,hint); inspectElement(e);
    } else inspectElement(e);
  }
  function* sweep(root, wanted) {
    const walk = document.createNodeIterator(root, NodeFilter.SHOW_ELEMENT);
    for (let count=1, node; (node = walk.nextNode()); count++) {
      if (wanted.has(node.localName)) glance(node);
      if ((count & 63)===0) yield;
    }
    for (const part of markParts) {
      yield;
      const nodes = root.querySelectorAll(part);
      for (let i=0;i<nodes.length;i++) { inspectElement(nodes[i]); if ((i & 7)===7) yield; }
    }
  }
  // An element that came new, with all it holds.
  function* look(node) {
    glance(node);
    if (!node.firstElementChild) return;
    if (node.childElementCount>400) { yield* sweep(node, allTags); return; }
    const nodes = node.querySelectorAll(everything);
    for (let i=0;i<nodes.length;i++) {
      glance(nodes[i]);
      if ((i & 7)===7) yield;
    }
  }
  const waiting = [];
  let spent = 0;
  let working = false, rescanWhenVisible = false;
  function* fresh(changed, nodes) {
    for (const node of changed) { if (node.isConnected) glance(node); yield; }
    if (!nodes.length) return;
    // The first screenful of a page, or a list filled at once, is asked as a whole.
    const parent = nodes[0].parentElement;
    if (nodes.length>16 && parent && nodes.length*2>=parent.childElementCount && nodes.at(-1).parentElement===parent) yield* sweep(parent, allTags);
    else for (const node of nodes) { if (node.isConnected) yield* look(node); yield; }
  }
  /// Works for `time` milliseconds; true when nothing is left.
  function work(time) {
    const begun = now(), end = begun+time;
    while (waiting.length) {
      try { if (waiting[0].next().done) waiting.shift(); } catch (_) { waiting.shift(); }
      if (now()>=end) { spent += now()-begun; return !waiting.length; }
    }
    return true;
  }
  function goOn() {
    if (working) return;
    working = true;
    setTimeout(()=>{
      working = false;
      if (document.hidden) { waiting.length = 0; rescanWhenVisible = true; return; }
      if (!work(slice)) goOn();
    }, 24);
  }
  function later(job) { waiting.push(job); goOn(); }
  let missed = false, slowPage = 0;
  const observer = new MutationObserver(records => {
    if (players.size || current && !current.isConnected) checkPlaying();
    // While the page itself arrives its end is waited for; players that start before tell by themselves.
    if (document?.readyState==='loading') { if (!slowPage) slowPage = setTimeout(()=>{ if (document.readyState==='loading') scheduleScan(); },2000); return; }
    const nodes = new Set(), changed = new Set();
    for (const mutation of records) {
      const target = mutation.target;
      if (mutation.type==='attributes') {
        // Pictures change their address all the time, and never name a video with it.
        if (target.localName!=='img' || mutation.attributeName!=='src') changed.add(target);
      } else if (target.localName==='script') changed.add(target);
      else for (const node of mutation.addedNodes) if (node.nodeType===1) nodes.add(node);
    }
    if (!nodes.size && !changed.size) return;
    // What came inside something new is seen with it.
    const top = [];
    for (const node of nodes) if (!nodes.has(node.parentNode)) top.push(node);
    if (waiting.length>200) { waiting.length = 0; missed = true; scheduleScan(); return; }
    waiting.push(fresh(changed, top));
    if (document.hidden || !working && !work(2)) goOn();
  });
  const observation = {subtree:true,childList:true,attributes:true,attributeFilter:['src','href','type','download','as','rel','property','itemprop','data-src','data-video-src','data-audio-src','data-hls','data-hls-src','data-hls-url','data-stream','data-stream-url','data-video-url','data-dash','data-mp4','data-m3u8','data-file','data-url','data-setup','content']};
  observer.observe(document,observation);
  function* connectedRoots() {
    for (const ref of shadowRoots) {
      const root = ref.deref();
      if (!root) shadowRoots.delete(ref);
      else if (root.host.isConnected) yield root;
    }
  }
  // New elements are looked at as they come. A sweep finds what changed without a sign, such as the source a player
  // took; a page that never rests is swept less and less often, down to every six seconds, and never for more than
  // about one percent of the time.
  let sweeps = 0, lastSweep = -Infinity, planned = false, cost = 0;
  function scheduleScan() {
    if (document.hidden) { rescanWhenVisible = true; return; }
    if (planned) return;
    planned = true;
    if (now()-lastSweep > 12000) sweeps = 0;
    setTimeout(()=>{
      planned = false;
      if (document.hidden) { rescanWhenVisible = true; return; }
      sweeps++; lastSweep = now();
      const wanted = missed ? allTags : playerTags;
      missed = false;
      later(sweepAll(wanted));
    }, Math.max(Math.min(6000, 300 * 2 ** Math.max(0, sweeps - 3)), Math.min(12000, lastSweep + cost*100 - now())));
  }
  function* sweepAll(wanted) {
    spent = 0;
    yield* sweep(document, wanted);
    for (const root of connectedRoots()) yield* sweep(root, wanted);
    cost = spent;
  }
  function scanEverything() { missed = true; scheduleScan(); }
  document.addEventListener('visibilitychange',()=>{
    if (!document.hidden && rescanWhenVisible) { rescanWhenVisible = false; scanEverything(); }
  });
  kit.method(Element.prototype, 'attachShadow', (attach, self, args) => {
    const root=apply(attach,self,args);
    // Infinite scrollers recycle entire component trees. Do not retain a
    // removed DOM/player, or spend all 32 slots on the first screen forever.
    if (shadowRoots.size >= 32) {
      for (const ref of shadowRoots) if (!ref.deref()?.host.isConnected) shadowRoots.delete(ref);
    }
    if (shadowRoots.size < 32) { shadowRoots.add(new WeakRef(root)); observer.observe(root,observation); watchPlayers(root); watchSound(root); }
    return root;
  });
  // Which videos play: the browser offers their speed and controls only then.
  const players = new Set();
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
  document.addEventListener('DOMContentLoaded',scanEverything,{once:true});
  window.addEventListener('pageshow',e=>{
    if (!e.persisted) { scheduleScan(); return; }
    // Back on a page that was kept: the app has forgotten what it was told of it.
    tellAgain(); scanEverything(); checkPlaying();
  });
  // Video speed: applied here and in every frame below; the page's own speed control still works.
  let speed = 0;
  function setSpeed(value) {
    if (!(value >= .25 && value <= 4)) return;
    speed = value;
    for (const root of [document, ...connectedRoots()]) for (const media of root.querySelectorAll('video,audio')) media.playbackRate = value;
    for (let i=0;i<Math.min(48,window.frames.length);i++) tell(window.frames[i],['speed',value]);
  }
  // Sound off for the whole app: every player starts muted, in every frame. One the person turned up, on the page or
  // with the volume buttons, keeps its sound until the page moves on.
  let muted = config.muted === true, heard = new WeakMap(), begun = new WeakMap(), touched = -Infinity;
  const allowed = media => heard.get(media) === location.href;
  function starts(media) {
    if (begun.get(media)?.page !== location.href) begun.set(media, {page: location.href, at: now()});
    if (!allowed(media) && !media.muted) media.muted = true;
  }
  // A page may turn the sound on by itself as it starts: only a touch or key after the start is the person's.
  const turnedUp = media => touched > (begun.get(media)?.at ?? Infinity) + 300 && now() - touched < 2500;
  for (const event of ['pointerdown','keydown','touchend']) window.addEventListener(event, e => { if (e.isTrusted) touched = now(); }, {capture:true, passive:true});
  function hear() {
    for (const media of players) if (!media.paused) { heard.set(media, location.href); media.muted = false; if (!media.volume) media.volume = 1; }
    for (let i=0;i<Math.min(48,window.frames.length);i++) tell(window.frames[i],['hear']);
  }
  function mute(value) {
    muted = !!value; heard = new WeakMap();
    for (const root of [document, ...connectedRoots()]) for (const media of root.querySelectorAll('video,audio')) media.muted = muted;
    for (let i=0;i<Math.min(48,window.frames.length);i++) tell(window.frames[i],['mute',muted]);
  }
  function watchSound(root) {
    for (const event of ['play','loadedmetadata']) root.addEventListener(event,e=>{ if (muted && e.target instanceof HTMLMediaElement) starts(e.target); },true);
    root.addEventListener('volumechange',e=>{
      const media = e.target;
      if (!muted || !(media instanceof HTMLMediaElement) || media.muted || allowed(media)) return;
      if (turnedUp(media)) heard.set(media, location.href); else media.muted = true;
    },true);
  }
  watchSound(document);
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
    else if (action==='hear') hear();
    else control(action,value);
  });
  if (window.parent!==window) tell(window.parent,['speed?']);
  const scanNow = (descendants=false) => {
    tellAgain();
    // At once as far as it goes, the rest right after.
    waiting.unshift(sweepAll(allTags));
    if (!work(8)) { waiting.splice(1, 0, (function* () { flush(); })()); goOn(); }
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
  // What a page says about its video, for the name, the picture and the length of the saved file.
  const clean = value => typeof value==='string' ? value.replace(/\s+/g,' ').trim() : '';
  const meta = name => clean(document.querySelector(`meta[property="${name}"],meta[name="${name}"],meta[itemprop="${name}"]`)?.content);
  const clock = value => {
    const iso = /^P(?:(\d+)D)?T?(?:(\d+)H)?(?:(\d+)M)?(?:([\d.]+)S)?$/i.exec(value || '');
    if (iso) return (Number(iso[1])||0)*86400 + (Number(iso[2])||0)*3600 + (Number(iso[3])||0)*60 + (Number(iso[4])||0);
    const parts = /(?:^|[^\d:])(?:(\d{1,2}):)?(\d{1,2}):(\d{2})(?![\d:])/.exec(value || '');
    return parts ? (Number(parts[1])||0)*3600 + Number(parts[2])*60 + Number(parts[3]) : 0;
  };
  function facts() {
    let stated = {};
    for (const script of document.querySelectorAll('script[type="application/ld+json"]')) {
      if (script.textContent.length>262144) continue;
      try {
        const queue = [JSON.parse(script.textContent)];
        for (let used=0; queue.length && used<200 && !stated.name; used++) {
          const item = queue.shift();
          if (!item || typeof item!=='object') continue;
          if (/VideoObject|AudioObject|Movie|TVEpisode|MusicRecording/i.test(String(item['@type'] || ''))) stated = item;
          else queue.push(...Object.values(item).filter(x=>x && typeof x==='object'));
        }
      } catch (_) {}
    }
    const player = [...document.querySelectorAll('video')].sort((a,b)=>b.clientWidth*b.clientHeight-a.clientWidth*a.clientHeight)[0];
    const first = value => Array.isArray(value) ? first(value[0]) : value && typeof value==='object' ? clean(value.url || value.name || value['@id']) : clean(value);
    const address = value => { try { const url = new URL(value, document.baseURI); return /^https?:$/.test(url.protocol) ? url.href.slice(0,8192) : ''; } catch (_) { return ''; } };
    const picture = first(stated.thumbnailUrl) || first(stated.thumbnail) || meta('og:image:secure_url') || meta('og:image') || meta('twitter:image') || clean(player?.getAttribute('poster'));
    const length = player && Number.isFinite(player.duration) && player.duration>0 ? player.duration : clock(stated.duration) || Number(meta('og:video:duration') || meta('video:duration')) || 0;
    return {
      title: (clean(stated.name) || meta('og:title') || meta('twitter:title') || clean(document.querySelector('h1')?.textContent) || clean(document.title)).slice(0,300),
      author: (first(stated.author) || first(stated.creator) || first(stated.publisher) || meta('author') || meta('og:site_name')).slice(0,200),
      picture: picture ? address(picture) : '', duration: Number.isFinite(length) && length<31622400 ? length : 0
    };
  }
  // The videos a page links to: a picture with a length on it, or an address that reads like a video's own page.
  const videoPage = /\/(?:watch|videos?|v|embed|shorts?|reels?|clips?|episodes?|movies?|film|play|media|stream|e)(?:[\/?._-]|$)|[?&](?:v|video|vid|videoid|clip)=/i;
  function related() {
    const found = new Map(), here = location.href.split('#')[0];
    for (const link of document.querySelectorAll('a[href]')) {
      if (found.size>=500) break;
      const url = link.href.split('#')[0];
      if (!/^https?:/.test(url) || url===here || url.length>8192 || link.origin!==location.origin) continue;
      const image = link.querySelector('img,picture img,video[poster]');
      const near = link.closest('article,li,[class*="card" i],[class*="item" i],[class*="thumb" i],[class*="video" i]') || link;
      const words = near.textContent.length<2000 ? clean(near.textContent) : clean(link.textContent), length = clock(words.slice(0,600));
      const previous = found.get(url);
      if (!previous && !(videoPage.test(url) && (image || length)) && !(image && length)) continue;
      const title = clean(link.title) || clean(link.getAttribute('aria-label')) || clean(image?.alt) || clean(near.querySelector('h1,h2,h3,h4,[class*="title" i]')?.textContent) || clean(link.textContent);
      const picture = image ? image.currentSrc || image.src || image.getAttribute('data-src') || image.poster || '' : '';
      const item = previous || {url, title:'', picture:'', duration:0};
      if (title.length>item.title.length && title.length<=300 && !/^[\d:\s]+$/.test(title)) item.title = title;
      if (!item.picture && /^https?:/.test(picture)) item.picture = picture.slice(0,8192);
      item.duration = item.duration || length;
      found.set(url,item);
    }
    return [...found.values()].filter(item=>item.title);
  }
  Object.defineProperty(window, tools, {value: Object.freeze({
    scan:()=>scanNow(true),
    facts,
    related,
    speed:setSpeed,
    mute,
    hear,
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
