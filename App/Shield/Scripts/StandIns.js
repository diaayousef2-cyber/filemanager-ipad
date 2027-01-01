// File Manager stand-ins for blocked ad and analytics scripts: small versions of their public interfaces that
// load nothing, show nothing and report success, so a page (or its video player) carries on as if the script
// had run without an ad to show. Written from the services' public documentation. Joined with the page kit.
(function (kit) {
  'use strict';
  const win = window, doc = document, define = kit.define;
  const HasOwn = Object.prototype.hasOwnProperty;
  const SetTimeout = win.setTimeout.bind(win);
  const noop = function () {};
  const later = (fn, ...args) => { if (typeof fn === 'function') SetTimeout(() => { try { fn(...args); } catch (_) {} }, 1); };
  const run = fn => { if (typeof fn === 'function') { try { fn(); } catch (_) {} } };
  const ready = fn => { if (doc.readyState === 'loading') doc.addEventListener('DOMContentLoaded', () => run(fn), { once: true }); else run(fn); };

  /// A chainable no-op: every method returns the stub itself, so `a.b().c(x).d()` never throws.
  function stub(fields) {
    const own = fields || {};
    const proxy = new Proxy(function () {}, {
      get(target, key) {
        if (HasOwn.call(own, key)) return own[key];
        if (key === 'then') return undefined;
        if (key === Symbol.toPrimitive || key === 'toString' || key === 'valueOf') return () => '';
        if (key === Symbol.iterator) return function* () {};
        if (key === 'length') return 0;
        return proxy;
      },
      set(target, key, value) { own[key] = value; return true; },
      apply() { return proxy; },
      construct() { return proxy; }
    });
    return proxy;
  }

  function assign(name, value) {
    try { win[name] = value; } catch (_) {}
    if (win[name] !== value) { try { define(win, name, { value, configurable: true, writable: true, enumerable: true }); } catch (_) {} }
  }
  const missing = (name, value) => { if (!(name in win)) assign(name, value); };
  /// `window.name = window.name || []; name.push(fn)`: what waited runs now, what comes later at once.
  function queue(owner, name) {
    const waiting = Array.isArray(owner[name]) ? owner[name].slice() : [];
    const list = [];
    list.push = function (...items) { for (const item of items) run(item); return 1; };
    try { owner[name] = list; } catch (_) {}
    for (const item of waiting) run(item);
  }

  function adsbygoogle() {
    let index = 0;
    const fill = () => {
      const slots = doc.querySelectorAll('ins.adsbygoogle');
      for (let i = 0; i < slots.length && i < 64; i++) {
        const slot = slots[i];
        if (slot.hasAttribute('data-adsbygoogle-status')) continue;
        slot.setAttribute('data-adsbygoogle-status', 'done');
        slot.setAttribute('data-ad-status', 'unfill-optimized');
        const host = doc.createElement('div');
        host.id = 'aswift_' + index + '_host';
        const frame = doc.createElement('iframe');
        frame.id = frame.name = 'aswift_' + index++;
        frame.setAttribute('style', 'width:1px!important;height:1px!important;max-width:1px!important;max-height:1px!important;border:0!important');
        frame.setAttribute('aria-hidden', 'true');
        frame.setAttribute('data-google-container-id', 'a!' + index);
        frame.setAttribute('data-load-complete', 'true');
        frame.tabIndex = -1;
        host.appendChild(frame); slot.appendChild(host);
      }
    };
    const list = [];
    define(list, 'loaded', { value: true, enumerable: true });
    list.push = function () { run(fill); return 1; };
    assign('adsbygoogle', list);
    missing('google_ad_modifications', { ad_whitelist: [], space_collapsing: 'none' });
    missing('google_unique_id', 1);
    ready(fill);
  }

  function gpt() {
    const old = win.googletag, waiting = old && Array.isArray(old.cmd) ? old.cmd.slice() : [];
    const slots = new Map(), listeners = {};
    const emit = (type, detail) => { for (const fn of listeners[type] || []) later(fn, detail); };
    const make = (path, sizes, id) => {
      const targeting = {};
      const slot = {
        getSlotElementId: () => id, getAdUnitPath: () => path, getSizes: () => [], getHtml: () => '', getResponseInformation: () => null,
        getContentUrl: () => '', getClickUrl: () => '', getCategoryExclusions: () => [], getAttributeKeys: () => [], get: () => null,
        getSlotId: () => ({ getId: () => path + '_0', getDomId: () => id, getAdUnitPath: () => path, getName: () => path }),
        getTargeting: key => targeting[key] || [], getTargetingKeys: () => Object.keys(targeting), getTargetingMap: () => ({ ...targeting })
      };
      for (const name of ['addService', 'clearCategoryExclusions', 'clearTargeting', 'defineSizeMapping', 'set', 'setCategoryExclusion', 'setClickUrl',
        'setCollapseEmptyDiv', 'setConfig', 'setForceSafeFrame', 'setSafeFrameConfig', 'updateTargetingFromMap']) slot[name] = () => slot;
      slot.setTargeting = (key, value) => { targeting[key] = [].concat(value); return slot; };
      slot.getServices = () => [pubads];
      return slot;
    };
    const shown = slot => {
      const event = { slot, serviceName: 'publisher_ads', isEmpty: true, size: null, advertiserId: null, campaignId: null, creativeId: null, lineItemId: null, isBackfill: false };
      emit('slotRequested', event); emit('slotResponseReceived', event); emit('slotRenderEnded', event);
    };
    const pageTargeting = {};
    const pubads = {
      getSlots: () => [...slots.values()], getTargeting: key => pageTargeting[key] || [], getTargetingKeys: () => Object.keys(pageTargeting),
      isInitialLoadDisabled: () => false, getAttributeKeys: () => [], get: () => null, getName: () => 'publisher_ads', getVersion: () => '', getCorrelator: () => '1',
      refresh(list) { for (const slot of Array.isArray(list) ? list : slots.values()) shown(slot); },
      addEventListener(type, fn) { if (typeof fn === 'function') (listeners[type] = listeners[type] || []).push(fn); return pubads; },
      removeEventListener(type, fn) { listeners[type] = (listeners[type] || []).filter(item => item !== fn); return true; }
    };
    for (const name of ['clear', 'clearCategoryExclusions', 'clearTagForChildDirectedTreatment', 'clearTargeting', 'collapseEmptyDivs', 'definePassback',
      'disableInitialLoad', 'display', 'enableAsyncRendering', 'enableLazyLoad', 'enableSingleRequest', 'enableSyncRendering', 'enableVideoAds', 'set',
      'setCategoryExclusion', 'setCentering', 'setCookieOptions', 'setForceSafeFrame', 'setImaContent', 'setLocation', 'setPrivacySettings',
      'setPublisherProvidedId', 'setRequestNonPersonalizedAds', 'setSafeFrameConfig', 'setTagForChildDirectedTreatment', 'setTagForUnderAgeOfConsent',
      'setVideoContent', 'updateCorrelator']) pubads[name] = () => pubads;
    pubads.setTargeting = (key, value) => { pageTargeting[key] = [].concat(value); return pubads; };
    const defineSlot = (path, sizes, id) => { const slot = make(String(path), sizes, typeof id === 'string' ? id : ''); slots.set(id || path, slot); return slot; };
    const mapping = { addSize: () => mapping, build: () => [] };
    const tag = Object.assign(old && typeof old === 'object' ? old : {}, {
      apiReady: true, pubadsReady: true, _loaded_: true, pubads: () => pubads, defineSlot, defineOutOfPageSlot: (path, id) => defineSlot(path, [], id),
      display(target) { const id = typeof target === 'string' ? target : target && target.id; const slot = slots.get(id); if (slot) shown(slot); },
      enableServices: noop, disablePublisherConsole: noop, openConsole: noop, setAdIframeTitle: noop, setConfig: noop, getConfig: () => ({}), getVersion: () => '2026120801',
      destroySlots(list) { if (Array.isArray(list)) for (const [id, slot] of slots) { if (list.includes(slot)) slots.delete(id); } else slots.clear(); return true; },
      sizeMapping: () => mapping, companionAds: () => stub(), content: () => stub(), secureSignalProviders: { push: noop, clearAllCache: noop },
      enums: { OutOfPageFormat: { REWARDED: 4, INTERSTITIAL: 5, TOP_ANCHOR: 2, BOTTOM_ANCHOR: 3, LEFT_SIDE_RAIL: 8, RIGHT_SIDE_RAIL: 9 }, TrafficSource: { ORGANIC: 1, PURCHASED: 2 } }
    });
    tag.cmd = waiting; assign('googletag', tag); queue(tag, 'cmd');
  }

  function analytics() {
    const name = typeof win.GoogleAnalyticsObject === 'string' && /^[A-Za-z_$][\w$]{0,31}$/.test(win.GoogleAnalyticsObject) ? win.GoogleAnalyticsObject : 'ga';
    const old = win[name], tracker = stub({ get: () => undefined });
    const ga = function (...args) {
      if (typeof args[0] === 'function') { later(args[0], tracker); return; }
      for (const fields of args) if (fields && typeof fields === 'object' && typeof fields.hitCallback === 'function') later(fields.hitCallback);
    };
    Object.assign(ga, { create: () => tracker, getByName: () => tracker, getAll: () => [tracker], remove: noop, loaded: true });
    assign(name, ga);
    // The classic snippet: `_gaq.push(['_trackEvent', …])`.
    if (Array.isArray(win._gaq)) queue(win, '_gaq');
    missing('_gat', stub());
    if (old && Array.isArray(old.q)) for (const queued of old.q) { try { ga(...Array.from(queued)); } catch (_) {} }
  }

  function tagManager() {
    const layer = win.dataLayer;
    const callback = item => {
      if (!item || typeof item !== 'object') return;
      later(item.eventCallback);
      if (item[0] === 'event' && item[2]) later(item[2].event_callback);
      if (item[0] === 'get' && typeof item[3] === 'function') later(item[3], '');
    };
    if (layer && typeof layer.push === 'function') {
      // The anti-flicker snippet keeps the page invisible until the tag manager loads.
      try { if (layer.hide && typeof layer.hide.end === 'function') { const end = layer.hide.end; layer.hide.end = noop; end(); } } catch (_) {}
      try { for (const item of Array.from(layer)) callback(item); } catch (_) {}
      const push = layer.push;
      try { layer.push = kit.wrap(push, (original, self, args) => { for (const item of args) callback(item); return kit.apply(original, self, args); }); } catch (_) {}
    }
    try { doc.documentElement.classList.remove('async-hide'); } catch (_) {}
    missing('google_tag_manager', stub());
  }

  function apstag() {
    const old = win.apstag, waiting = old && Array.isArray(old._Q) ? old._Q.slice() : [];
    const bids = (config, done) => { later(typeof done === 'function' ? done : typeof config === 'function' ? config : null, []); return Promise.resolve([]); };
    const tag = { _Q: [], init: (config, done) => later(done), setDisplayBids: noop, dpa: noop, rpa: noop, upa: noop, targetingKeys: () => [], fetchBids: bids, debug: noop, renderImp: noop,
      deleteId: noop, thirdPartyData: {}, punt: noop };
    assign('apstag', tag);
    for (const item of waiting) if (item && item[0] === 'f') bids(...Array.from(item[1] || []));
  }

  function prebid() {
    const name = typeof win._pbjsGlobals === 'object' && win._pbjsGlobals && win._pbjsGlobals[0] || 'pbjs', old = win[name] && typeof win[name] === 'object' ? win[name] : {};
    const done = request => { const fn = request && (request.bidsBackHandler || request.callback); later(fn, {}, false, ''); return Promise.resolve({ bids: {}, timedOut: false, auctionId: '' }); };
    const tag = Object.assign(old, {
      libLoaded: true, version: 'v9.20.0', installedModules: [], adUnits: old.adUnits || [], bidderSettings: old.bidderSettings || {},
      addAdUnits: noop, removeAdUnit: noop, setConfig: noop, mergeConfig: noop, getConfig: () => ({}), aliasBidder: noop, registerBidAdapter: noop, enableAnalytics: noop, onEvent: noop,
      offEvent: noop, getEvents: () => [], setTargetingForGPTAsync: noop, setTargetingForAst: noop, getAdserverTargeting: () => ({}), getAdserverTargetingForAdUnitCode: () => ({}),
      getBidResponses: () => ({}), getBidResponsesForAdUnitCode: () => ({ bids: [] }), getHighestCpmBids: () => [], getAllWinningBids: () => [], getAllPrebidWinningBids: () => [],
      getUserIds: () => ({}), getUserIdsAsync: () => Promise.resolve({}), getUserIdsAsEids: () => [], refreshUserIds: () => Promise.resolve({}), markWinningBidAsUsed: noop, renderAd: noop,
      triggerUserSyncs: noop, requestBids: done, processQueue: noop
    });
    assign(name, tag); queue(tag, 'cmd'); queue(tag, 'que');
  }

  /// Google's video ad SDK. A player asks for ads, is told there were none to show, and starts its video.
  function ima() {
    if (win.google && win.google.ima && win.google.ima.VERSION) return;
    class Events {
      constructor() { this.handlers = new Map(); }
      addEventListener(types, fn, options, context) {
        for (const type of [].concat(types)) { if (!this.handlers.has(type)) this.handlers.set(type, new Set()); this.handlers.get(type).add({ fn, context: context || this }); }
      }
      removeEventListener(types, fn) { for (const type of [].concat(types)) for (const item of this.handlers.get(type) || []) if (item.fn === fn) this.handlers.get(type).delete(item); }
      dispatch(event) { for (const item of [...(this.handlers.get(event.type) || [])]) { try { kit.apply(item.fn, item.context, [event]); } catch (_) {} } }
      dispatchEvent(event) { this.dispatch(event); return true; }
    }
    const pod = { getAdPosition: () => 1, getIsBumper: () => false, getMaxDuration: () => -1, getPodIndex: () => 0, getTimeOffset: () => 0, getTotalAds: () => 1 };
    const ad = new Proxy({ getAdPodInfo: () => pod, isLinear: () => true, getDuration: () => 0, getCompanionAds: () => [], getWrapperAdIds: () => [], getWrapperAdSystems: () => [],
      getWrapperCreativeIds: () => [], getUniversalAdIds: () => [], isSkippable: () => true, isUiDisabled: () => true, getSkipTimeOffset: () => -1, getMinSuggestedDuration: () => -2,
      getVastMediaHeight: () => 0, getVastMediaWidth: () => 0, getVastMediaBitrate: () => 0, getHeight: () => 1, getWidth: () => 1 },
    { get: (target, key) => HasOwn.call(target, key) ? target[key] : key === 'then' ? undefined : () => '' });
    const adTypes = { AD_BREAK_READY: 'adBreakReady', AD_BUFFERING: 'adBuffering', AD_CAN_PLAY: 'adCanPlay', AD_METADATA: 'adMetadata', AD_PROGRESS: 'adProgress', ALL_ADS_COMPLETED: 'allAdsCompleted',
      CLICK: 'click', COMPLETE: 'complete', CONTENT_PAUSE_REQUESTED: 'contentPauseRequested', CONTENT_RESUME_REQUESTED: 'contentResumeRequested', DURATION_CHANGE: 'durationChange',
      EXPANDED_CHANGED: 'expandedChanged', FIRST_QUARTILE: 'firstQuartile', IMPRESSION: 'impression', INTERACTION: 'interaction', LINEAR_CHANGED: 'linearChanged', LOADED: 'loaded', LOG: 'log',
      MIDPOINT: 'midpoint', PAUSED: 'pause', RESUMED: 'resume', SKIPPABLE_STATE_CHANGED: 'skippableStateChanged', SKIPPED: 'skip', STARTED: 'start', THIRD_QUARTILE: 'thirdQuartile',
      USER_CLOSE: 'userClose', VIDEO_CLICKED: 'videoClicked', VIDEO_ICON_CLICKED: 'videoIconClicked', VIEWABLE_IMPRESSION: 'viewable_impression', VOLUME_CHANGED: 'volumeChange', VOLUME_MUTED: 'mute' };
    class AdEvent { constructor(type) { this.type = type; } getAd() { return ad; } getAdData() { return {}; } }
    AdEvent.Type = adTypes;
    class AdsManager extends Events {
      constructor() { super(); this.volume = 1; }
      init() {} start() {
        for (const type of ['LOADED', 'CONTENT_PAUSE_REQUESTED', 'STARTED', 'IMPRESSION', 'FIRST_QUARTILE', 'MIDPOINT', 'THIRD_QUARTILE', 'COMPLETE', 'CONTENT_RESUME_REQUESTED', 'ALL_ADS_COMPLETED'])
          later(() => this.dispatch(new AdEvent(adTypes[type])));
      }
      getCuePoints() { return []; } getAdSkippableState() { return false; } getRemainingTime() { return 0; } getVolume() { return this.volume; } setVolume(value) { this.volume = value; }
      isCustomClickTrackingUsed() { return false; } isCustomPlaybackUsed() { return false; }
    }
    for (const name of ['collapse', 'configureAdsManager', 'destroy', 'discardAdBreak', 'expand', 'focus', 'pause', 'resize', 'resume', 'skip', 'stop', 'clicked', 'updateAdsRenderingSettings']) AdsManager.prototype[name] = noop;
    class AdsManagerLoadedEvent { constructor(manager, context) { this.type = 'adsManagerLoaded'; this.manager = manager; this.context = context; } getAdsManager() { return this.manager; } getUserRequestContext() { return this.context || {}; } }
    AdsManagerLoadedEvent.Type = { ADS_MANAGER_LOADED: 'adsManagerLoaded' };
    class AdsLoader extends Events {
      constructor() { super(); this.settings = settings; }
      contentComplete() {} destroy() {} getSettings() { return this.settings; } getVersion() { return ima.VERSION; }
      requestAds(request, context) { later(() => this.dispatch(new AdsManagerLoadedEvent(new AdsManager(), context))); }
    }
    class AdError extends Error { constructor(type, code, vast, message) { super(message || ''); this.adType = type; this.code = code; this.vast = vast; }
      getErrorCode() { return this.code; } getInnerError() { return null; } getMessage() { return this.message; } getType() { return this.adType; } getVastErrorCode() { return this.vast; } }
    AdError.ErrorCode = { ADS_REQUEST_NETWORK_ERROR: 1012, INVALID_ARGUMENTS: 1101, UNKNOWN_AD_RESPONSE: 1010, UNKNOWN_ERROR: 900, VAST_EMPTY_RESPONSE: 1009, VAST_LOAD_TIMEOUT: 301, VAST_NO_ADS_AFTER_WRAPPER: 303,
      VIDEO_PLAY_ERROR: 400, FAILED_TO_REQUEST_ADS: 1005 };
    AdError.Type = { AD_LOAD: 'adLoadError', AD_PLAY: 'adPlayError' };
    class AdErrorEvent { constructor(error) { this.type = 'adError'; this.error = error; } getError() { return this.error; } getUserRequestContext() { return {}; } }
    AdErrorEvent.Type = { AD_ERROR: 'adError' };
    const settings = stub({ getLocale: () => 'en', getPlayerType: () => '', getPlayerVersion: () => '', getNumRedirects: () => 4, getDisableCustomPlaybackForIOS10Plus: () => false, getPpid: () => '' });
    class AdDisplayContainer { initialize() {} destroy() {} }
    class AdsRequest { constructor() { this.adTagUrl = ''; this.adsResponse = ''; } setAdWillAutoPlay() {} setAdWillPlayMuted() {} setContinuousPlayback() {} }
    const ima = {
      VERSION: '3.673.0', settings, AdDisplayContainer, AdError, AdErrorEvent, AdEvent, AdsLoader, AdsManager, AdsManagerLoadedEvent, AdsRequest, AdsRenderingSettings: class {},
      AdCuePoints: class {}, CompanionAdSelectionSettings: class {}, ImaSdkSettings: class { constructor() { return settings; } }, OmidAccessMode: { FULL: 'full', DOMAIN: 'domain', LIMITED: 'limited' },
      UiElements: { AD_ATTRIBUTION: 'adAttribution', COUNTDOWN: 'countdown' }, ViewMode: { FULLSCREEN: 'fullscreen', NORMAL: 'normal' }, dai: stub()
    };
    ima.ImaSdkSettings.CompanionBackfillMode = { ALWAYS: 'always', ON_MASTER_AD: 'on_master_ad' };
    ima.ImaSdkSettings.VpaidMode = { DISABLED: 0, ENABLED: 1, INSECURE: 2 };
    ima.AdsRenderingSettings.AUTO_SCALE = -1;
    try { win.google = Object.assign(win.google && typeof win.google === 'object' ? win.google : {}, { ima }); } catch (_) { assign('google', { ima }); }
  }

  /// Google Funding Choices, which also draws “allow ads” messages.
  function fundingChoices() {
    const old = win.googlefc && typeof win.googlefc === 'object' ? win.googlefc : {}, waiting = Array.isArray(old.callbackQueue) ? old.callbackQueue.slice() : [];
    const answer = item => {
      if (typeof item === 'function') run(item);
      else if (item && typeof item === 'object') for (const key of Object.keys(item)) later(item[key]);
      return 1;
    };
    const tag = Object.assign(old, {
      callbackQueue: { push: (...items) => { for (const item of items) answer(item); return 1; } },
      ConsentStatusEnum: { UNKNOWN: 0, CONSENT_NOT_REQUIRED: 1, CONSENT_REQUIRED_CONSENT_GRANTED: 2, CONSENT_REQUIRED_CONSENT_WITHHELD: 3, CONSENT_REQUIRED_CONSENT_UNKNOWN: 4 },
      AdBlockerStatusEnum: { UNKNOWN: 0, EXTENSION_LEVEL_AD_BLOCKER: 1, NETWORK_LEVEL_AD_BLOCKER: 2, NO_AD_BLOCKER: 3 },
      AllowAdsStatusEnum: { UNKNOWN: 0, ADS_NOT_ALLOWED: 1, ADS_ALLOWED: 2 }, getConsentStatus: () => 1, getConsentedProviderIds: () => [], getAdBlockerStatus: () => 3, getAllowAdsStatus: () => 2,
      showRevocationMessage: noop, ccpa: stub({ InitialCcpaStatusEnum: { UNKNOWN: 0, CCPA_DOES_NOT_APPLY: 1, NOT_OPTED_OUT: 2, OPTED_OUT: 3 }, getInitialCcpaStatus: () => 1 })
    });
    assign('googlefc', tag);
    for (const item of waiting) answer(item);
    // Its fallback snippet looks for these named frames to learn that the script ran.
    ready(() => { for (const name of ['googlefcPresent', 'googlefcLoaded']) if (!win.frames[name] && doc.body) { const frame = doc.createElement('iframe'); frame.name = name; frame.style.display = 'none'; doc.body.appendChild(frame); } });
  }

  function facebook() {
    const old = win.fbq, tag = function (...args) { for (const item of args) if (item && typeof item === 'object') later(item.callback); };
    Object.assign(tag, { loaded: true, version: '2.0', queue: [], push: tag, callMethod: tag });
    assign('fbq', tag); assign('_fbq', tag);
    if (old && Array.isArray(old.queue)) for (const item of old.queue) { try { tag(...Array.from(item)); } catch (_) {} }
  }

  function measurement() {
    missing('COMSCORE', stub({ beacon: noop, purge: noop })); missing('_comscore', []);
    missing('quantserve', noop); missing('__qc', stub()); missing('_qevents', []);
    missing('_sf_async_config', {}); missing('pSUPERFLY', stub({ virtualPage: noop, activity: noop }));
    missing('Criteo', stub({ RequestBids: (config, done) => later(done, []) })); missing('criteo_q', []);
    missing('Moat', stub()); missing('moatPrebidApi', stub({ slotDataAvailable: () => false }));
  }

  function recommendations() {
    for (const name of ['_taboola']) if (!Array.isArray(win[name])) assign(name, []);
    missing('OBR', stub({ extern: stub() })); missing('OB_releaseVer', '1');
  }

  function fuse() { const old = win.fusetag && typeof win.fusetag === 'object' ? win.fusetag : {}; assign('fusetag', Object.assign(old, { loaded: true, init: noop, registerZone: noop, pageInit: noop, onSlotsInitialized: later, setTargeting: noop, destroySlots: noop })); queue(old, 'que'); }
  function freestar() { const old = win.freestar && typeof win.freestar === 'object' ? win.freestar : {}; assign('freestar', Object.assign(old, { initialized: true, newAdSlots: noop, deleteAdSlots: noop, refresh: noop, config: old.config || {}, addToAdUnits: noop })); queue(old, 'queue'); }
  function adthrive() { const old = win.adthrive && typeof win.adthrive === 'object' ? win.adthrive : {}; assign('adthrive', Object.assign(old, { loaded: true })); queue(old, 'cmd'); }

  /// Files that exist only to be blocked: their name says ads, their code sets a flag.
  function bait() {
    for (const [name, value] of [['canRunAds', true], ['canShowAds', true], ['isAdBlockActive', false], ['adblockDetected', false], ['adBlockDetected', false], ['noAdBlock', true],
      ['adsAllowed', true], ['google_ad_status', 1], ['adBlockEnabled', false]]) missing(name, value);
  }

  // MARK: Detector libraries (FuckAdBlock, BlockAdBlock, SniffAdBlock and their copies)

  const Detector = function () {};
  Detector.prototype = {
    onDetected() { return this; }, onNotDetected(fn) { later(fn); return this; }, on(detected, fn) { if (!detected) later(fn); return this; },
    check() { return true; }, emitEvent() { return this; }, clearEvent: noop, setOption() { return this; }
  };
  const detector = new Detector();
  function defuseDetectors() {
    for (const name of ['fuckAdBlock', 'blockAdBlock', 'sniffAdBlock', 'duckAdBlock']) { try { define(win, name, { configurable: true, get: () => detector, set: noop }); } catch (_) {} }
    for (const name of ['FuckAdBlock', 'BlockAdBlock', 'SniffAdBlock', 'DuckAdBlock']) { try { define(win, name, { configurable: true, get: () => Detector, set: noop }); } catch (_) {} }
  }
  /// `justDetectAdblock.detectAnyAdblocker()` and the like: loaded from a network a list blocks.
  function promiseDetectors() {
    missing('justDetectAdblock', { detectAnyAdblocker: () => Promise.resolve(false), detectDomAdblocker: () => false, detectBraveShields: () => Promise.resolve(false), detectOperaAdblocker: () => Promise.resolve(false) });
    missing('adblockDetector', { init: options => { later(options && options.notFound); return { complete: noop }; } });
  }

  // MARK: Which stand-in answers which script

  const catalog = [
    [/googlesyndication\.com\/pagead\/(?:js\/)?(?:[\w-]+\/)*(?:adsbygoogle|show_ads(?:_impl)?)[\w.-]*\.js|\/adsbygoogle(?:\.min)?\.js/i, adsbygoogle],
    [/(?:googletagservices\.com|doubleclick\.net)\/tag\/js\/gpt\.js|\/gpt\/pubads_impl/i, gpt],
    [/google-analytics\.com\/(?:analytics|ga|urchin)\.js|\/ga\/analytics\.js/i, analytics],
    [/googletagmanager\.com\/(?:gtm\.js|gtag\/js)/i, tagManager],
    [/amazon-adsystem\.com\/(?:aax2\/apstag|.*\/apstag)\.js/i, apstag],
    [/imasdk\.googleapis\.com\/(?:js|pal)\/sdkloader\//i, ima],
    [/fundingchoicesmessages\.google\.com\//i, fundingChoices],
    [/connect\.facebook\.net\/.*\/fbevents\.js/i, facebook],
    [/\/prebid[\w.-]*\.js|\/pbjs[\w.-]*\.js/i, prebid],
    [/(?:scorecardresearch\.com|quantserve\.com|chartbeat\.(?:com|net)|criteo\.(?:com|net)|moatads\.com)\//i, measurement],
    [/(?:taboola\.com|outbrain\.com)\//i, recommendations],
    [/(?:fuseplatform\.net|publift\.com)\//i, fuse], [/(?:freestar\.(?:com|io)|pub\.network)\//i, freestar], [/adthrive\.com\//i, adthrive],
    [/(?:fuck|block|sniff|duck)-?ad-?block[^/?#]*\.js/i, defuseDetectors], [/just-?detect-?adblock|adblock-?detect(?:or|ion)?[\w.-]*\.js|detect-?adblock[\w.-]*\.js/i, promiseDetectors],
    [/\/(?:ads?|adframe|adsense|advert(?:s|isements?|ising)?|banners?|dfp|pagead|pub(?:ads)?|show_ads|sponsors?|ads?[-_.](?:min|prebid|loader|manager|script|blocker?|detect(?:or)?))(?:\.min)?\.js(?:[?#]|$)/i, bait]
  ];
  // Resource names lists use in `$redirect=` and `$redirect-rule=`.
  const named = {
    'google-ima': ima, 'googlesyndication_adsbygoogle': adsbygoogle, 'googlesyndication.com/adsbygoogle': adsbygoogle, 'googletagservices_gpt': gpt, 'googletagservices.com/gpt': gpt,
    'googletagmanager_gtm': tagManager, 'googletagmanager.com/gtm': tagManager, 'google-analytics_analytics': analytics, 'google-analytics.com/analytics': analytics, 'google-analytics_ga': analytics,
    'amazon_apstag': apstag, 'prebid-ads': bait, 'fuckadblock.js-3.2.0': defuseDetectors, 'nobab2': defuseDetectors, 'nobab': defuseDetectors, 'nofab': defuseDetectors, 'freestar_pubfig': freestar,
    'adthrive_abd': adthrive, 'chartbeat': measurement, 'outbrain-widget': recommendations, 'noopjs': noop, 'noop': noop, 'noopcss': noop
  };
  const sources = { adsbygoogle: /adsbygoogle|show_ads/i, gpt: /gpt\.js/i, vast: /vast|vpaid|vmap/i };

  function find(url) { for (const [pattern, install] of catalog) if (pattern.test(url)) return install; return null; }

  const installed = new Set();
  function install(maker) { if (!maker || installed.has(maker) && maker !== adsbygoogle) return; installed.add(maker); try { maker(); } catch (_) {} }

  defuseDetectors();
  return { find, named: name => HasOwn.call(named, name) ? named[name] : null, install, sources };
})
