(function (browser) {
  'use strict';

  if (globalThis.__wblockVideoSnifferContentInstalled) return;
  globalThis.__wblockVideoSnifferContentInstalled = true;

  if (!browser || !browser.runtime || typeof browser.runtime.sendMessage !== 'function') return;

  // Never touch Cloudflare managed-challenge or Turnstile frames.
  const isCloudflareChallengeFrameNow = () => {
    try {
      const host = window.location && typeof window.location.hostname === 'string' ? window.location.hostname : '';
      const path = window.location && typeof window.location.pathname === 'string' ? window.location.pathname : '';
      return host === 'challenges.cloudflare.com' || host.endsWith('.challenges.cloudflare.com') || path.startsWith('/cdn-cgi/challenge');
    } catch (_) {
      return false;
    }
  };
  if (isCloudflareChallengeFrameNow()) return;

  const CHANNEL = '__wblockVideoSniffer';
  const MAX_VIDEOS = 30;
  const MAX_POSTER_DATA_URL_LEN = 48000;
  const MAX_COOKIE_LEN = 8192;
  const MAX_SHADOW_WALK_NODES = 2500;
  const POSTER_DATA_URL_RE = /^data:image\/(?:jpeg|png|webp);base64,[A-Za-z0-9+/=]+$/;
  const PLAYER_WRAPPER_SELECTOR = [
    '.html5-video-player', '#player-control-overlay', '.bpx-player-video-area',
    '.playerFlvContainer', '[data-testid="videoPlayer"]', 'shreddit-player',
    'shreddit-player-2', '#videodetails .video-container'
  ].join(', ');
  const OVERLAY_CSS = `
    :host { all: initial; font-family: -apple-system, system-ui, sans-serif; }
    .backdrop { position: fixed; inset: 0; background: rgba(0,0,0,0.45); -webkit-backdrop-filter: blur(10px); backdrop-filter: blur(10px); display: flex; align-items: flex-end; justify-content: center; padding: 16px; box-sizing: border-box; }
    .sheet { width: 100%; max-width: 360px; border-radius: 18px; overflow: hidden; background: rgba(255,255,255,0.96); color: #1c1c1e; box-shadow: 0 12px 36px rgba(0,0,0,0.25); }
    @media (prefers-color-scheme: dark) { .sheet { background: rgba(44,44,46,0.96); color: #f2f2f7; } .item { border-top-color: rgba(255,255,255,0.12) !important; } .sub { color: #aeaeb2 !important; } }
    .head { padding: 14px 16px 10px; }
    .title { font-size: 15px; font-weight: 600; line-height: 1.3; display: -webkit-box; -webkit-line-clamp: 2; -webkit-box-orient: vertical; overflow: hidden; }
    .sub { font-size: 12px; color: #636366; margin-top: 3px; }
    .item { display: flex; align-items: center; justify-content: space-between; width: 100%; padding: 13px 16px; border: 0; border-top: 0.5px solid rgba(0,0,0,0.12); background: transparent; color: inherit; font-size: 15px; font-weight: 500; cursor: pointer; text-align: left; box-sizing: border-box; }
    .item:active { opacity: 0.65; }
    .badge { font-size: 11px; font-weight: 600; color: #007aff; }
    .cancel { display: block; width: 100%; padding: 13px 16px; border: 0; border-top: 0.5px solid rgba(0,0,0,0.12); background: transparent; color: #007aff; font-size: 15px; font-weight: 600; text-align: center; cursor: pointer; }
  `;

  let latestVideos = [];
  let lastReportedDigest = '';
  let pageHookReady = false;
  let fallbackInjectionRequested = false;
  let longPressEnabled = false;
  let longPressBound = false;

  const isHttpUrl = (raw) => typeof raw === 'string' && /^https?:\/\//i.test(raw.trim()) && raw.trim().length <= 8192;
  const isValidPosterDataUrl = (raw) => typeof raw === 'string' && raw.length > 0 && raw.length <= MAX_POSTER_DATA_URL_LEN && POSTER_DATA_URL_RE.test(raw);

  const readPageCookieHeader = () => {
    try {
      const cleaned = (typeof document.cookie === 'string' ? document.cookie : '').replace(/[\r\n]+/g, ' ').trim();
      return cleaned && cleaned.length <= MAX_COOKIE_LEN ? cleaned : '';
    } catch (_) {
      return '';
    }
  };

  const collectShadowVideos = (root, allowDeepShadow = false) => {
    const found = [];
    const seen = new Set();
    const visit = (node, depth) => {
      if (!node || typeof node.querySelectorAll !== 'function') return;
      try {
        const vids = node.querySelectorAll('video') || [];
        for (let i = 0; i < vids.length; i += 1) {
          if (vids[i] && !seen.has(vids[i])) { seen.add(vids[i]); found.push(vids[i]); }
        }
      } catch (_) {}
      if (!allowDeepShadow || depth >= 4) return;
      try {
        const all = node.querySelectorAll('*') || [];
        const limit = Math.min(all.length, MAX_SHADOW_WALK_NODES);
        for (let i = 0; i < limit; i += 1) {
          if (all[i] && all[i].shadowRoot) visit(all[i].shadowRoot, depth + 1);
        }
      } catch (_) {}
    };
    visit(root, 0);
    return found;
  };

  const findBestVideoElement = () => {
    const videos = collectShadowVideos(document, true);
    let best = null;
    let bestScore = -1;
    for (let i = 0; i < videos.length; i += 1) {
      const v = videos[i];
      let score = 0;
      try {
        if (!v.paused && !v.ended) score += 10000;
        if ((Number(v.readyState) || 0) >= 2) score += 1000;
        if (typeof v.getBoundingClientRect === 'function') {
          const r = v.getBoundingClientRect();
          if (r && r.width > 0 && r.height > 0) score += Math.min(5000, Math.round((r.width * r.height) / 100));
        }
      } catch (_) {}
      if (score > bestScore) { bestScore = score; best = v; }
    }
    return best;
  };

  const togglePictureInPicture = async (targetVideo) => {
    try {
      if (document.pictureInPictureElement && typeof document.exitPictureInPicture === 'function') {
        await document.exitPictureInPicture();
        return { ok: true, active: false };
      }
      const video = targetVideo || findBestVideoElement();
      if (!video) return { ok: false, error: 'No video element found' };
      if (typeof video.webkitSetPresentationMode === 'function') {
        const nextMode = video.webkitPresentationMode === 'picture-in-picture' ? 'inline' : 'picture-in-picture';
        video.webkitSetPresentationMode(nextMode);
        return { ok: true, active: nextMode === 'picture-in-picture' };
      }
      if (typeof video.requestPictureInPicture === 'function') {
        if (video.disablePictureInPicture) { try { video.disablePictureInPicture = false; } catch (_) {} }
        await video.requestPictureInPicture();
        return { ok: true, active: true };
      }
      return { ok: false, error: 'Picture-in-Picture is not supported on this video' };
    } catch (error) {
      return { ok: false, error: String(error && error.message ? error.message : error) };
    }
  };

  const normalizeQualityList = (rawList) => {
    if (!Array.isArray(rawList)) return [];
    const seen = new Set();
    const out = [];
    for (const item of rawList) {
      if (!item || typeof item !== 'object') continue;
      const downloadUrl = typeof item.downloadUrl === 'string' ? item.downloadUrl.trim() : '';
      if (!isHttpUrl(downloadUrl) || seen.has(downloadUrl)) continue;
      seen.add(downloadUrl);
      out.push({
        label: typeof item.label === 'string' && item.label.trim() ? item.label.trim().slice(0, 32) : 'MP4',
        downloadUrl,
        audioUrl: typeof item.audioUrl === 'string' && isHttpUrl(item.audioUrl) ? item.audioUrl.trim() : '',
        format: typeof item.format === 'string' && item.format.trim() ? item.format.trim().slice(0, 12) : 'MP4'
      });
      if (out.length >= 16) break;
    }
    return out;
  };

  const normalizeVideoList = (rawList) => {
    if (!Array.isArray(rawList)) return [];
    const seen = new Set();
    const out = [];
    for (const item of rawList) {
      if (!item || typeof item !== 'object') continue;
      const downloadUrl = typeof item.downloadUrl === 'string' ? item.downloadUrl.trim() : '';
      if (!isHttpUrl(downloadUrl) || seen.has(downloadUrl)) continue;
      seen.add(downloadUrl);
      const poster = typeof item.poster === 'string' && isHttpUrl(item.poster) ? item.poster.trim() : '';
      const pageUrl = typeof item.pageUrl === 'string' && isHttpUrl(item.pageUrl) ? item.pageUrl.trim() : window.location.href;
      let host = typeof item.host === 'string' ? item.host.trim() : '';
      if (!host) { try { host = new URL(pageUrl).hostname.toLowerCase(); } catch (_) { host = ''; } }
      out.push({
        id: typeof item.id === 'string' && item.id ? item.id.slice(0, 120) : downloadUrl.slice(0, 120),
        title: typeof item.title === 'string' && item.title.trim() ? item.title.trim().slice(0, 160) : (document.title || 'Video').slice(0, 160),
        poster,
        posterDataUrl: !poster && isValidPosterDataUrl(item.posterDataUrl) ? item.posterDataUrl : '',
        downloadUrl,
        audioUrl: typeof item.audioUrl === 'string' && isHttpUrl(item.audioUrl) ? item.audioUrl.trim() : '',
        format: typeof item.format === 'string' && item.format.trim() ? item.format.trim().slice(0, 12) : 'MP4',
        host, pageUrl, referer: window.location.href,
        qualityList: normalizeQualityList(item.qualityList)
      });
      if (out.length >= MAX_VIDEOS) break;
    }
    return out;
  };

  const scanIsolatedDOMVideos = () => {
    const found = [];
    try {
      const nodes = collectShadowVideos(document, false);
      for (let i = 0; i < nodes.length; i += 1) {
        const v = nodes[i];
        const rawSrc = v.currentSrc || v.getAttribute('src') || (v.querySelector('source') && v.querySelector('source').getAttribute('src')) || '';
        if (!rawSrc || /^(?:blob|data):/i.test(rawSrc)) continue;
        let resolved = '';
        try { resolved = new URL(rawSrc, window.location.href).href; } catch (_) {}
        if (!isHttpUrl(resolved)) continue;
        let poster = '';
        const posterRaw = v.getAttribute('poster') || '';
        if (posterRaw) { try { poster = new URL(posterRaw, window.location.href).href; } catch (_) {} }
        found.push({
          id: `iso:${resolved}`, title: (v.getAttribute('title') || document.title || 'Video').trim(),
          poster: isHttpUrl(poster) ? poster : '', downloadUrl: resolved, audioUrl: '',
          format: /\.m3u8(?:$|[?#])/i.test(resolved) ? 'HLS' : (/\.mpd(?:$|[?#])/i.test(resolved) ? 'DASH' : 'MP4'),
          host: (window.location.hostname || '').toLowerCase(), pageUrl: window.location.href,
          referer: window.location.href, qualityList: []
        });
      }
    } catch (_) {}
    return normalizeVideoList(found);
  };

  const mergeVideoLists = (primary, secondary) => {
    const byUrl = new Map();
    for (const item of [...primary, ...secondary]) {
      const existing = byUrl.get(item.downloadUrl);
      if (!existing || item.qualityList.length > existing.qualityList.length) byUrl.set(item.downloadUrl, item);
    }
    return Array.from(byUrl.values()).slice(0, MAX_VIDEOS);
  };

  const reportToBackground = (videos, force = false) => {
    const merged = mergeVideoLists(videos, scanIsolatedDOMVideos());
    latestVideos = merged;
    if (merged.length === 0 && !force && lastReportedDigest === '') return;
    const digest = merged.map((v) => `${v.downloadUrl}|${v.title}|${v.qualityList.length}`).join('\n');
    if (!force && digest === lastReportedDigest) return;
    lastReportedDigest = digest;
    try {
      browser.runtime.sendMessage({
        action: 'wblock:sniffer:reportVideos',
        pageUrl: window.location.href,
        pageTitle: (document.title || '').slice(0, 160),
        isTopFrame: window === window.top,
        videos: merged
      }).catch(() => {});
    } catch (_) {}
  };

  // On-demand fallback injection ONLY if static MAIN-world content script didn't announce readiness.
  const ensurePageHookOnDemand = () => {
    if (pageHookReady || fallbackInjectionRequested) return;
    fallbackInjectionRequested = true;
    try {
      browser.runtime.sendMessage({ action: 'wblock:sniffer:injectPageHook' }).catch(() => {});
    } catch (_) {}
  };

  window.addEventListener('message', (event) => {
    if (!event || event.source !== window || !event.data || event.data[CHANNEL] !== true) return;
    if (event.data.type === 'ready') {
      pageHookReady = true;
    } else if (event.data.type === 'videos') {
      pageHookReady = true;
      reportToBackground(normalizeVideoList(event.data.videos), false);
    }
  });

  if (browser.runtime.onMessage && typeof browser.runtime.onMessage.addListener === 'function') {
    browser.runtime.onMessage.addListener((message, _sender, sendResponse) => {
      if (!message || typeof message !== 'object') return;
      const reply = (payload) => {
        if (typeof sendResponse === 'function') { sendResponse(payload); return true; }
        return Promise.resolve(payload);
      };
      if (message.type === 'wblock:sniffer:scanNow') {
        ensurePageHookOnDemand();
        try { window.postMessage({ [CHANNEL]: true, type: 'scanNow' }, '*'); } catch (_) {}
        latestVideos = mergeVideoLists(latestVideos, scanIsolatedDOMVideos());
        return reply({ ok: true, videos: latestVideos });
      }
      if (message.type === 'wblock:sniffer:setLongPress') {
        longPressEnabled = message.enabled === true;
        if (longPressEnabled) installMobileLongPress();
        return reply({ ok: true });
      }
      if (message.type === 'wblock:sniffer:togglePiP') {
        const resPromise = togglePictureInPicture(null);
        if (typeof sendResponse === 'function') {
          resPromise.then(sendResponse, (err) => sendResponse({ ok: false, error: String(err) }));
          return true;
        }
        return resPromise;
      }
      if (message.type === 'wblock:sniffer:getPageAuth') {
        return reply({
          ok: true,
          cookie: readPageCookieHeader(),
          userAgent: (typeof navigator !== 'undefined' && typeof navigator.userAgent === 'string') ? navigator.userAgent : ''
        });
      }
    });
  }

  // --- Optional Mobile Long-Press Quick Download Overlay ---

  const isMobileTouchDevice = () => {
    try {
      const ua = navigator.userAgent || '';
      return /iPhone|iPad|iPod|Mobile/i.test(ua) || (/Macintosh/i.test(ua) && navigator.maxTouchPoints > 1);
    } catch (_) {
      return false;
    }
  };

  const triggerDownloadFromOverlay = (video, qualityOption) => {
    const cookie = readPageCookieHeader();
    const userAgent = (typeof navigator !== 'undefined' && typeof navigator.userAgent === 'string') ? navigator.userAgent : '';
    const payload = {
      title: video.title,
      downloadUrl: qualityOption ? qualityOption.downloadUrl : video.downloadUrl,
      audioUrl: qualityOption ? (qualityOption.audioUrl || '') : (video.audioUrl || ''),
      poster: video.poster || '',
      host: video.host || (window.location.hostname || ''),
      pageUrl: video.pageUrl || window.location.href,
      referer: video.referer || window.location.href,
      qualityLabel: qualityOption ? qualityOption.label : (video.format || '')
    };
    if (cookie) payload.cookie = cookie;
    if (userAgent) payload.userAgent = userAgent;
    browser.runtime.sendMessage({ action: 'wblock:sniffer:downloadFromPage', video: payload }).catch(() => {});
  };

  const createOverlayActionButton = (label, badgeText, onClick) => {
    const btn = document.createElement('button');
    btn.type = 'button';
    btn.className = 'item';
    const labelSpan = document.createElement('span');
    labelSpan.textContent = label;
    const badge = document.createElement('span');
    badge.className = 'badge';
    badge.textContent = badgeText;
    btn.appendChild(labelSpan);
    btn.appendChild(badge);
    btn.addEventListener('click', onClick);
    return btn;
  };

  const showLongPressOverlay = (video, targetVideoEl = null) => {
    if (!video || !document.body) return;
    const existing = document.getElementById('__wblock-video-overlay-host');
    if (existing) existing.remove();

    const host = document.createElement('div');
    host.id = '__wblock-video-overlay-host';
    host.style.cssText = 'position:fixed;inset:0;z-index:2147483647;';
    const shadow = host.attachShadow({ mode: 'open' });
    const style = document.createElement('style');
    style.textContent = OVERLAY_CSS;

    const backdrop = document.createElement('div');
    backdrop.className = 'backdrop';
    backdrop.addEventListener('click', (e) => { if (e.target === backdrop) host.remove(); });

    const sheet = document.createElement('div');
    sheet.className = 'sheet';
    const head = document.createElement('div');
    head.className = 'head';
    const titleDiv = document.createElement('div');
    titleDiv.className = 'title';
    titleDiv.textContent = video.title || 'Video';
    const subDiv = document.createElement('div');
    subDiv.className = 'sub';
    subDiv.textContent = video.host || window.location.hostname || '';
    head.appendChild(titleDiv);
    head.appendChild(subDiv);
    sheet.appendChild(head);

    const options = Array.isArray(video.qualityList) && video.qualityList.length > 0
      ? video.qualityList
      : [{ label: video.format || 'Download', downloadUrl: video.downloadUrl, audioUrl: video.audioUrl || '', format: video.format || 'MP4' }];
    for (const opt of options) {
      sheet.appendChild(createOverlayActionButton(`Download ${opt.label}`, opt.format || 'MP4', () => {
        triggerDownloadFromOverlay(video, opt);
        host.remove();
      }));
    }

    const pipVideoEl = targetVideoEl || findBestVideoElement();
    if (pipVideoEl && (typeof pipVideoEl.requestPictureInPicture === 'function' || typeof pipVideoEl.webkitSetPresentationMode === 'function')) {
      sheet.appendChild(createOverlayActionButton('Picture in Picture', 'PiP', () => {
        togglePictureInPicture(pipVideoEl);
        host.remove();
      }));
    }

    const cancelBtn = document.createElement('button');
    cancelBtn.type = 'button';
    cancelBtn.className = 'cancel';
    cancelBtn.textContent = 'Cancel';
    cancelBtn.addEventListener('click', () => host.remove());
    sheet.appendChild(cancelBtn);

    backdrop.appendChild(sheet);
    shadow.appendChild(style);
    shadow.appendChild(backdrop);
    document.body.appendChild(host);
  };

  const installMobileLongPress = () => {
    if (longPressBound || !isMobileTouchDevice() || window !== window.top) return;
    longPressBound = true;
    let timer = null;
    let startX = 0;
    let startY = 0;
    const clearTimer = () => { if (timer !== null) { clearTimeout(timer); timer = null; } };

    const findVideoAtPoint = (x, y) => {
      const hitRect = (el) => {
        if (!el || typeof el.getBoundingClientRect !== 'function') return false;
        const r = el.getBoundingClientRect();
        return r.width >= 80 && r.height >= 60 && x >= r.left && x <= r.right && y >= r.top && y <= r.bottom;
      };
      for (const v of collectShadowVideos(document, true)) { if (hitRect(v)) return v; }
      try {
        for (const w of (document.querySelectorAll(PLAYER_WRAPPER_SELECTOR) || [])) {
          if (hitRect(w)) return collectShadowVideos(w, true)[0] || w;
        }
      } catch (_) {}
      return null;
    };

    document.addEventListener('touchstart', (event) => {
      if (!longPressEnabled || !event.touches || event.touches.length !== 1) return;
      const touch = event.touches[0];
      const videoEl = findVideoAtPoint(touch.clientX, touch.clientY);
      if (!videoEl) return;
      startX = touch.clientX;
      startY = touch.clientY;
      clearTimer();
      timer = setTimeout(() => {
        timer = null;
        if (!longPressEnabled) return;
        ensurePageHookOnDemand();
        const candidates = mergeVideoLists(latestVideos, scanIsolatedDOMVideos());
        if (candidates.length > 0) showLongPressOverlay(candidates[0], String(videoEl.tagName || '').toUpperCase() === 'VIDEO' ? videoEl : null);
      }, 650);
    }, { passive: true, capture: true });

    document.addEventListener('touchmove', (event) => {
      if (timer === null || !event.touches || event.touches.length === 0) return;
      if (Math.hypot(event.touches[0].clientX - startX, event.touches[0].clientY - startY) > 12) clearTimer();
    }, { passive: true, capture: true });
    document.addEventListener('touchend', clearTimer, { passive: true, capture: true });
    document.addEventListener('touchcancel', clearTimer, { passive: true, capture: true });
  };

  // Bootstrap: probe static MAIN-world hook via zero-IPC postMessage; read long-press config lazily.
  try { window.postMessage({ [CHANNEL]: true, type: 'ping' }, '*'); } catch (_) {}
  browser.runtime.sendMessage({ action: 'wblock:sniffer:getPageConfig' }).then((resp) => {
    if (resp && resp.longPressEnabled === true) {
      longPressEnabled = true;
      installMobileLongPress();
    }
    if (resp && resp.mainHookRegistered === false) {
      ensurePageHookOnDemand();
    }
  }).catch(() => {});

  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', () => reportToBackground(latestVideos, false), { once: true });
  } else {
    reportToBackground(latestVideos, false);
  }
})(typeof browser !== 'undefined' ? browser : (typeof chrome !== 'undefined' ? chrome : null));
