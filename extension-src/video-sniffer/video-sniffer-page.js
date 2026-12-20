(function () {
  'use strict';

  if (window.__wblockVideoSnifferPageInstalled) return;
  window.__wblockVideoSnifferPageInstalled = true;

  // Never touch Cloudflare managed-challenge or Turnstile frames.
  try {
    const cfHost = window.location && typeof window.location.hostname === 'string' ? window.location.hostname : '';
    const cfPath = window.location && typeof window.location.pathname === 'string' ? window.location.pathname : '';
    if (cfHost === 'challenges.cloudflare.com' || cfHost.endsWith('.challenges.cloudflare.com') || cfPath.startsWith('/cdn-cgi/challenge')) {
      return;
    }
  } catch (_) {}

  const { createVideoSiteExtractors } = require('./video-sniffer-extractors.js');
  const { createMSERecognizer } = require('./video-sniffer-mse.js');

  const CHANNEL = '__wblockVideoSniffer';
  const MAX_NETWORK_URLS = 40;
  const MAX_REPORTED_VIDEOS = 30;
  const MAX_POSTER_DATA_URL_LEN = 48000;
  const MAX_SHADOW_WALK_NODES = 2500;
  const MEDIA_URL_RE = /(?:^|[/?#&=.])(?:m3u8|mpd|mp4|m4v|mov|webm)(?:[?#&]|$)/i;
  const DIRECT_EXT_RE = /\.(m3u8|mpd|mp4|m4v|mov|webm)(?:$|[?#])/i;
  const XHR_PREFILTER_RE = /\.(?:m3u8|mpd|mp4|m4v|mov|webm)(?:$|[?#])|\/youtubei\/v1\/player|\/x\/player\/(?:wbi\/)?playurl|\/player\/metadata\/video\/|\/graphql\/[^/]+\/(?:TweetDetail|TweetResultByRestId)|player\.vimeo\.com\/video\/\d+\/config|usher\.ttvnw\.net\/|gql\.twitch\.tv\/gql|(?:m3u8|mpd|hls|dash|stream|video|media|manifest|playlist)/i;
  const SEGMENT_NOISE_RE = /(?:\.(?:ts|m4s|vtt|srt|jpg|jpeg|png|webp|gif|svg|css|js|json|woff2?)(?:$|[?#])|\/(?:seg|chunk|frag|init)[-_]?\d+\.(?:m4s|mp4|ts))/i;
  const POSTER_DATA_URL_RE = /^data:image\/(?:jpeg|png|webp);base64,[A-Za-z0-9+/=]+$/;
  const YT_PLAYER_API_RE = /\/youtubei\/v1\/player(?:\?|$)/i;
  const BILI_PLAYURL_API_RE = /\/x\/player\/(?:wbi\/)?playurl(?:\?|$)/i;
  const VIMEO_CONFIG_API_RE = /player\.vimeo\.com\/video\/\d+\/config(?:\?|$)/i;
  const DM_META_API_RE = /\/player\/metadata\/video\//i;
  const TWITTER_GQL_API_RE = /\/graphql\/[^/]+\/(?:TweetDetail|TweetResultByRestId)(?:\?|$)/i;
  const TWITCH_GQL_API_RE = /gql\.twitch\.tv\/gql(?:\?|$)/i;

  const networkMediaMap = new Map();
  const trackedShadowRoots = new Set();
  const latestSitePayloads = new Map();
  let latestYouTubePlayer = null;
  let latestBilibiliPlayInfo = null;
  let lastTrackedHref = (window.location && window.location.href) || '';
  let lastPerfIndex = 0;
  let lastDigest = '';
  let scheduledScanTimer = null;

  const isHttpUrl = (raw) => typeof raw === 'string' && raw.trim().length > 0 && raw.trim().length <= 8192 && /^https?:\/\//i.test(raw.trim());
  const isValidPosterDataUrl = (raw) => typeof raw === 'string' && raw.length > 0 && raw.length <= MAX_POSTER_DATA_URL_LEN && POSTER_DATA_URL_RE.test(raw);
  const cleanText = (text, maxLen = 140) => (typeof text === 'string' ? text.replace(/\s+/g, ' ').trim().slice(0, maxLen) : '');

  const resolveUrl = (raw) => {
    if (typeof raw !== 'string') return '';
    const trimmed = raw.trim();
    if (!trimmed || /^(?:blob|data|javascript|about):/i.test(trimmed)) return '';
    try {
      const resolved = new URL(trimmed, window.location.href).href;
      return isHttpUrl(resolved) ? resolved : '';
    } catch (_) {
      return '';
    }
  };

  const matchUrlInCss = (cssText) => {
    if (typeof cssText !== 'string') return '';
    const match = cssText.match(/url\(["']?([^"')]+)["']?\)/i);
    return match ? resolveUrl(match[1]) : '';
  };

  const getHostname = (url) => {
    try { return new URL(url || window.location.href).hostname.toLowerCase(); }
    catch (_) { return (window.location.hostname || '').toLowerCase(); }
  };

  const filenameFromUrl = (url) => {
    try {
      const last = new URL(url).pathname.split('/').filter(Boolean).pop() || '';
      return decodeURIComponent(last).replace(/\.[^.]+$/, '').slice(0, 100);
    } catch (_) {
      return '';
    }
  };

  const detectFormat = (url, mimeType = '') => {
    const lowerUrl = (url || '').toLowerCase();
    const lowerMime = (mimeType || '').toLowerCase();
    if (lowerMime.includes('mpegurl') || /\.m3u8(?:$|[?#])/i.test(lowerUrl) || /[?&](?:format|type|ext)=m3u8/i.test(lowerUrl)) return 'HLS';
    if (lowerMime.includes('dash+xml') || lowerMime.includes('vnd.mpeg.dash') || /\.mpd(?:$|[?#])/i.test(lowerUrl) || /[?&](?:format|type|ext)=mpd/i.test(lowerUrl)) return 'DASH';
    if (lowerMime.includes('webm') || /\.webm(?:$|[?#])/i.test(lowerUrl)) return 'WEBM';
    if (lowerMime.includes('quicktime') || /\.mov(?:$|[?#])/i.test(lowerUrl)) return 'MOV';
    if (/\.m4v(?:$|[?#])/i.test(lowerUrl)) return 'M4V';
    return 'MP4';
  };

  const looksLikeMediaUrl = (url, contentType = '') => {
    if (!isHttpUrl(url) || SEGMENT_NOISE_RE.test(url)) return false;
    const ct = (contentType || '').toLowerCase();
    if (ct.includes('mpegurl') || ct.includes('dash+xml') || ct.includes('vnd.mpeg.dash') || ct.includes('video/mp4') || ct.includes('video/quicktime') || ct.includes('video/webm')) return true;
    if (DIRECT_EXT_RE.test(url)) return true;
    return MEDIA_URL_RE.test(url) && /video|stream|hls|dash|media|play|manifest/i.test(url);
  };

  const captureVideoFramePoster = (videoEl) => {
    try {
      if (!videoEl || String(videoEl.tagName || videoEl.nodeName || '').toUpperCase() !== 'VIDEO') return '';
      if (typeof document.createElement !== 'function') return '';
      const vw = Number(videoEl.videoWidth) || 0;
      const vh = Number(videoEl.videoHeight) || 0;
      if ((Number(videoEl.readyState) || 0) < 2 || vw <= 0 || vh <= 0) return '';
      const targetW = Math.min(320, vw);
      const canvas = document.createElement('canvas');
      if (!canvas || typeof canvas.getContext !== 'function' || typeof canvas.toDataURL !== 'function') return '';
      canvas.width = targetW;
      canvas.height = Math.max(1, Math.round((vh * targetW) / vw));
      const ctx = canvas.getContext('2d');
      if (!ctx || typeof ctx.drawImage !== 'function') return '';
      ctx.drawImage(videoEl, 0, 0, canvas.width, canvas.height);
      const dataUrl = canvas.toDataURL('image/jpeg', 0.72);
      return isValidPosterDataUrl(dataUrl) ? dataUrl : '';
    } catch (_) {
      return '';
    }
  };

  const siteExtractors = createVideoSiteExtractors({
    isHttpUrl,
    cleanText,
    resolveUrl,
    matchUrlInCss,
    getHostname,
    detectFormat,
    captureVideoFramePoster,
    getLatestYouTubePlayer: () => latestYouTubePlayer,
    getLatestBilibiliPlayInfo: () => latestBilibiliPlayInfo,
    getLatestSitePayload: (site) => latestSitePayloads.get(site) || null
  });

  const mseRecognizer = createMSERecognizer({
    resolveUrl,
    detectFormat,
    getHostname,
    onDiscovered: () => scheduleScan(180)
  });

  const recordNetworkMedia = (rawUrl, contentType = '') => {
    const url = resolveUrl(rawUrl);
    if (!url) return;
    mseRecognizer.recordNetworkCandidate(url, contentType);
    if (!looksLikeMediaUrl(url, contentType)) return;
    if (/googlevideo\.com\/videoplayback/i.test(url)) return;
    if (!networkMediaMap.has(url)) {
      if (networkMediaMap.size >= MAX_NETWORK_URLS) {
        const firstKey = networkMediaMap.keys().next().value;
        if (firstKey) networkMediaMap.delete(firstKey);
      }
      const format = detectFormat(url, contentType);
      networkMediaMap.set(url, { url, format, isManifest: format === 'HLS' || format === 'DASH', discoveredAt: Date.now() });
      scheduleScan(180);
    }
  };

  const matchStructuredApiSite = (url) => {
    if (!url) return '';
    if (YT_PLAYER_API_RE.test(url)) return 'youtube';
    if (BILI_PLAYURL_API_RE.test(url)) return 'bilibili';
    if (VIMEO_CONFIG_API_RE.test(url)) return 'vimeo';
    if (DM_META_API_RE.test(url)) return 'dailymotion';
    if (TWITTER_GQL_API_RE.test(url)) return 'twitter';
    if (TWITCH_GQL_API_RE.test(url)) return 'twitch';
    return '';
  };

  const ingestStructuredApiPayload = (site, payload) => {
    try {
      if (!payload || typeof payload !== 'object') return;
      if (site === 'youtube') {
        if (!payload.videoDetails || !payload.streamingData) return;
        latestYouTubePlayer = {
          videoId: typeof payload.videoDetails.videoId === 'string' ? payload.videoDetails.videoId : '',
          response: payload,
          capturedAt: Date.now()
        };
      } else if (site === 'bilibili') {
        const data = payload.data || payload.result;
        if (!data || typeof data !== 'object' || (!data.dash && !Array.isArray(data.durl))) return;
        latestBilibiliPlayInfo = {
          pathname: (window.location && window.location.pathname) || '',
          data,
          capturedAt: Date.now()
        };
      } else {
        latestSitePayloads.set(site, { data: payload, capturedAt: Date.now() });
      }
      scheduleScan(120);
    } catch (_) {}
  };

  // Hook fetch non-invasively.
  try {
    if (typeof window.fetch === 'function') {
      const origFetch = window.fetch;
      window.fetch = function wblockSnifferFetch(input) {
        const reqUrl = typeof input === 'string' ? input : (input && typeof input.url === 'string' ? input.url : '');
        if (reqUrl && XHR_PREFILTER_RE.test(reqUrl)) recordNetworkMedia(reqUrl);
        else if (reqUrl && /\.m4a(?:$|[?#])/i.test(reqUrl)) mseRecognizer.recordNetworkCandidate(reqUrl, 'audio/mp4');
        const result = origFetch.apply(this, arguments);
        if (result && typeof result.then === 'function') {
          result.then((resp) => {
            try {
              if (!resp) return;
              const ct = resp.headers && typeof resp.headers.get === 'function' ? (resp.headers.get('content-type') || '') : '';
              const finalUrl = resp.url || reqUrl;
              if (finalUrl && looksLikeMediaUrl(finalUrl, ct)) recordNetworkMedia(finalUrl, ct);
              else if (finalUrl && ct && (/audio\/mp4|video\/mp4|mpegurl|dash\+xml/i.test(ct))) {
                mseRecognizer.recordNetworkCandidate(finalUrl, ct);
              }
              const apiSite = matchStructuredApiSite(finalUrl);
              if (apiSite && typeof resp.clone === 'function') {
                resp.clone().json().then((j) => ingestStructuredApiPayload(apiSite, j), () => {});
              }
            } catch (_) {}
          }, () => {});
        }
        return result;
      };
    }
  } catch (_) {}

  // Hook XMLHttpRequest with cheap URL pre-filtering so non-media XHRs attach 0 listeners.
  try {
    if (typeof XMLHttpRequest !== 'undefined' && XMLHttpRequest.prototype) {
      const origOpen = XMLHttpRequest.prototype.open;
      XMLHttpRequest.prototype.open = function wblockSnifferXHROpen(method, url) {
        try {
          if (typeof url === 'string') {
            this.__wblockReqUrl = url;
            this.__wblockWatch = XHR_PREFILTER_RE.test(url);
            if (this.__wblockWatch) recordNetworkMedia(url);
          } else {
            this.__wblockWatch = false;
          }
        } catch (_) {}
        return origOpen.apply(this, arguments);
      };
      const origSend = XMLHttpRequest.prototype.send;
      XMLHttpRequest.prototype.send = function wblockSnifferXHRSend() {
        if (this.__wblockWatch) {
          try {
            this.addEventListener('readystatechange', function () {
              try {
                if (this.readyState !== 2 && this.readyState !== 4) return;
                const ct = typeof this.getResponseHeader === 'function' ? (this.getResponseHeader('content-type') || '') : '';
                const finalUrl = this.responseURL || this.__wblockReqUrl || '';
                if (finalUrl && looksLikeMediaUrl(finalUrl, ct)) recordNetworkMedia(finalUrl, ct);
              else if (finalUrl && ct && (/audio\/mp4|video\/mp4|mpegurl|dash\+xml/i.test(ct))) {
                mseRecognizer.recordNetworkCandidate(finalUrl, ct);
              }
                const apiSite = matchStructuredApiSite(finalUrl);
                if (this.readyState === 4 && apiSite && typeof this.responseText === 'string'
                    && this.responseText.length > 0 && this.responseText.length < 4000000) {
                  try { ingestStructuredApiPayload(apiSite, JSON.parse(this.responseText)); } catch (_) {}
                }
              } catch (_) {}
            });
          } catch (_) {}
        }
        return origSend.apply(this, arguments);
      };
    }
  } catch (_) {}

  // Track dynamically attached shadow roots in O(1) without querying '*'.
  try {
    if (typeof Element !== 'undefined' && Element.prototype && typeof Element.prototype.attachShadow === 'function') {
      const origAttachShadow = Element.prototype.attachShadow;
      Element.prototype.attachShadow = function wblockTrackShadow() {
        const root = origAttachShadow.apply(this, arguments);
        if (root && trackedShadowRoots.size < 64) trackedShadowRoots.add(root);
        return root;
      };
    }
  } catch (_) {}

  // Lightweight media-element lifecycle triggers (replaces global subtree MutationObserver).
  try {
    if (typeof HTMLMediaElement !== 'undefined' && HTMLMediaElement.prototype) {
      for (const method of ['load', 'play']) {
        if (typeof HTMLMediaElement.prototype[method] === 'function') {
          const orig = HTMLMediaElement.prototype[method];
          HTMLMediaElement.prototype[method] = function wblockMediaTrigger() {
            scheduleScan(120);
            return orig.apply(this, arguments);
          };
        }
      }
    }
    if (document && typeof document.addEventListener === 'function') {
      document.addEventListener('loadedmetadata', () => scheduleScan(120), true);
      document.addEventListener('play', () => scheduleScan(120), true);
    }
  } catch (_) {}

  // Incremental Performance resource cursor: each resource entry is inspected at most once.
  const collectPerformanceResources = () => {
    try {
      if (!window.performance || typeof window.performance.getEntriesByType !== 'function') return;
      const entries = window.performance.getEntriesByType('resource') || [];
      if (entries.length < lastPerfIndex) lastPerfIndex = 0;
      if (entries.length === lastPerfIndex) return;
      for (let i = lastPerfIndex; i < entries.length; i += 1) {
        const name = entries[i] && entries[i].name;
        if (typeof name === 'string') recordNetworkMedia(name);
      }
      lastPerfIndex = entries.length;
    } catch (_) {}
  };

  const collectMediaElements = (root, host) => {
    const found = [];
    const seen = new Set();
    const addFrom = (node) => {
      if (!node || typeof node.querySelectorAll !== 'function') return;
      try {
        const direct = node.querySelectorAll('video, shreddit-player, shreddit-player-2') || [];
        for (let i = 0; i < direct.length; i += 1) {
          const el = direct[i];
          if (el && !seen.has(el)) { seen.add(el); found.push(el); }
        }
      } catch (_) {}
    };
    addFrom(root);
    trackedShadowRoots.forEach(addFrom);
    if (found.length > 0 || host.includes('reddit.com')) {
      const walkShadow = (node, depth) => {
        if (!node || depth >= 4 || typeof node.querySelectorAll !== 'function') return;
        try {
          const all = node.querySelectorAll('*') || [];
          const limit = Math.min(all.length, MAX_SHADOW_WALK_NODES);
          for (let i = 0; i < limit; i += 1) {
            const sr = all[i] && all[i].shadowRoot;
            if (sr) { addFrom(sr); walkShadow(sr, depth + 1); }
          }
        } catch (_) {}
      };
      walkShadow(root, 0);
    }
    return found;
  };

  const scanDOMVideos = (mediaElements) => {
    const items = [];
    for (let i = 0; i < mediaElements.length; i += 1) {
      const el = mediaElements[i];
      if (!el || typeof el.getAttribute !== 'function') continue;
      const candidateUrls = [];
      const addCandidate = (raw, label) => {
        const resolved = resolveUrl(raw);
        if (!resolved || SEGMENT_NOISE_RE.test(resolved) || candidateUrls.some((c) => c.downloadUrl === resolved)) return;
        candidateUrls.push({ label: label || detectFormat(resolved), downloadUrl: resolved, audioUrl: '', format: detectFormat(resolved) });
      };
      siteExtractors.extractRedditPackagedMedia(el, addCandidate);
      addCandidate(el.currentSrc || '', '');
      addCandidate(el.getAttribute('src') || '', '');
      const sources = el.querySelectorAll ? el.querySelectorAll('source') : [];
      for (let j = 0; j < sources.length; j += 1) {
        const s = sources[j];
        addCandidate(s.getAttribute('src') || '', cleanText(s.getAttribute('label') || s.getAttribute('res') || s.getAttribute('size') || '', 24));
      }
      if (candidateUrls.length === 0) continue;
      const meta = siteExtractors.extractSiteTitleAndPoster(el);
      const primary = candidateUrls[0];
      items.push({
        id: `dom:${primary.downloadUrl}`, title: meta.title || filenameFromUrl(primary.downloadUrl) || 'Video',
        poster: meta.poster || '', posterDataUrl: meta.posterDataUrl || '',
        downloadUrl: primary.downloadUrl, audioUrl: '', format: primary.format,
        host: getHostname(window.location.href), pageUrl: window.location.href,
        qualityList: candidateUrls.length > 1 ? candidateUrls : []
      });
    }
    return items;
  };

  const buildVideoSnapshot = () => {
    collectPerformanceResources();
    const host = (window.location.hostname || '').toLowerCase();
    const collected = [];
    const seenUrls = new Set();
    const pushUnique = (video) => {
      if (!video || !isHttpUrl(video.downloadUrl) || seenUrls.has(video.downloadUrl)) return;
      seenUrls.add(video.downloadUrl);
      collected.push(video);
    };

    siteExtractors.extractStructuredForHost(host).forEach(pushUnique);
    const mediaElements = collectMediaElements(document, host);
    scanDOMVideos(mediaElements).forEach(pushUnique);
    mseRecognizer.collectIdentifiedVideos(mediaElements, siteExtractors.extractSiteTitleAndPoster).forEach(pushUnique);

    if (networkMediaMap.size > 0) {
      const firstVideoEl = mediaElements.find((el) => el && String(el.tagName || el.nodeName || '').toUpperCase() === 'VIDEO') || document.querySelector('video');
      const pageMeta = siteExtractors.extractSiteTitleAndPoster(firstVideoEl);
      const networkEntries = Array.from(networkMediaMap.values()).sort((a, b) => (a.isManifest !== b.isManifest ? (a.isManifest ? -1 : 1) : b.discoveredAt - a.discoveredAt));
      for (const entry of networkEntries) {
        if (collected.length >= MAX_REPORTED_VIDEOS) break;
        if (seenUrls.has(entry.url)) continue;
        seenUrls.add(entry.url);
        collected.push({
          id: `net:${entry.url}`, title: pageMeta.title || filenameFromUrl(entry.url) || 'Video',
          poster: pageMeta.poster || '', posterDataUrl: pageMeta.posterDataUrl || '',
          downloadUrl: entry.url, audioUrl: '', format: entry.format,
          host: getHostname(window.location.href), pageUrl: window.location.href, qualityList: []
        });
      }
    }
    return collected.slice(0, MAX_REPORTED_VIDEOS);
  };

  const computeDigest = (videos) => {
    if (videos.length === 0) return '';
    let key = '';
    for (let i = 0; i < videos.length; i += 1) {
      const v = videos[i];
      key += `${v.downloadUrl}|${v.audioUrl || ''}|${v.title}|${v.qualityList ? v.qualityList.length : 0}\n`;
    }
    return key;
  };

  const publishVideos = (force = false) => {
    try {
      const videos = buildVideoSnapshot();
      const digest = computeDigest(videos);
      if (!force && digest === lastDigest) return;
      lastDigest = digest;
      window.postMessage({ [CHANNEL]: true, type: 'videos', pageUrl: window.location.href, pageTitle: cleanText(document.title), videos }, '*');
    } catch (_) {}
  };

  const scheduleScan = (delayMs = 250) => {
    if (scheduledScanTimer !== null) return;
    let firedSync = false;
    const handle = window.setTimeout(() => {
      firedSync = true;
      scheduledScanTimer = null;
      publishVideos(false);
    }, delayMs);
    scheduledScanTimer = firedSync ? null : handle;
  };

  const resetOnSpaNavigationIfNeeded = () => {
    try {
      const currentHref = (window.location && window.location.href) || '';
      if (!currentHref || currentHref === lastTrackedHref) return;
      lastTrackedHref = currentHref;
      networkMediaMap.clear();
      latestSitePayloads.clear();
      mseRecognizer.reset();
      lastDigest = '';
      scheduleScan(260);
    } catch (_) {}
  };

  try {
    window.addEventListener('popstate', resetOnSpaNavigationIfNeeded);
    window.addEventListener('hashchange', resetOnSpaNavigationIfNeeded);
    window.addEventListener('yt-navigate-finish', () => { resetOnSpaNavigationIfNeeded(); scheduleScan(200); });
    window.addEventListener('yt-page-data-updated', () => scheduleScan(200));
    if (window.history) {
      for (const method of ['pushState', 'replaceState']) {
        if (typeof window.history[method] === 'function') {
          const orig = window.history[method];
          window.history[method] = function wblockSnifferHistory() {
            const ret = orig.apply(this, arguments);
            resetOnSpaNavigationIfNeeded();
            return ret;
          };
        }
      }
    }
  } catch (_) {}

  window.addEventListener('message', (event) => {
    if (!event || event.source !== window || !event.data || event.data[CHANNEL] !== true) return;
    if (event.data.type === 'scanNow') publishVideos(true);
    else if (event.data.type === 'ping') {
      try { window.postMessage({ [CHANNEL]: true, type: 'ready' }, '*'); } catch (_) {}
    }
  });

  try { window.postMessage({ [CHANNEL]: true, type: 'ready' }, '*'); } catch (_) {}
  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', () => publishVideos(false), { once: true });
  } else {
    publishVideos(false);
  }
  window.addEventListener('load', () => scheduleScan(200), { once: true });
})();
