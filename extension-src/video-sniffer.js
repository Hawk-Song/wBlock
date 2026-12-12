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
      if (host === 'challenges.cloudflare.com' || host.endsWith('.challenges.cloudflare.com')) return true;
      if (path.startsWith('/cdn-cgi/challenge')) return true;
    } catch (_) {}
    return false;
  };
  if (isCloudflareChallengeFrameNow()) return;

  const CHANNEL = '__wblockVideoSniffer';
  const MAX_VIDEOS = 30;
  let latestVideos = [];
  let lastReportedDigest = '';
  let longPressEnabled = false;
  let longPressBound = false;

  const isHttpUrl = (raw) => typeof raw === 'string' && /^https?:\/\//i.test(raw.trim()) && raw.trim().length <= 8192;

  const normalizeQualityList = (rawList) => {
    if (!Array.isArray(rawList)) return [];
    const seen = new Set();
    const out = [];
    for (const item of rawList) {
      if (!item || typeof item !== 'object') continue;
      const downloadUrl = typeof item.downloadUrl === 'string' ? item.downloadUrl.trim() : '';
      if (!isHttpUrl(downloadUrl) || seen.has(downloadUrl)) continue;
      seen.add(downloadUrl);
      const audioUrl = typeof item.audioUrl === 'string' && isHttpUrl(item.audioUrl) ? item.audioUrl.trim() : '';
      out.push({
        label: typeof item.label === 'string' && item.label.trim() ? item.label.trim().slice(0, 32) : 'MP4',
        downloadUrl,
        audioUrl,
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
      const audioUrl = typeof item.audioUrl === 'string' && isHttpUrl(item.audioUrl) ? item.audioUrl.trim() : '';
      const poster = typeof item.poster === 'string' && isHttpUrl(item.poster) ? item.poster.trim() : '';
      const pageUrl = typeof item.pageUrl === 'string' && isHttpUrl(item.pageUrl) ? item.pageUrl.trim() : window.location.href;
      let host = typeof item.host === 'string' ? item.host.trim() : '';
      if (!host) {
        try { host = new URL(pageUrl).hostname.toLowerCase(); } catch (_) { host = ''; }
      }
      out.push({
        id: typeof item.id === 'string' && item.id ? item.id.slice(0, 120) : downloadUrl.slice(0, 120),
        title: typeof item.title === 'string' && item.title.trim() ? item.title.trim().slice(0, 160) : (document.title || 'Video').slice(0, 160),
        poster,
        downloadUrl,
        audioUrl,
        format: typeof item.format === 'string' && item.format.trim() ? item.format.trim().slice(0, 12) : 'MP4',
        host,
        pageUrl,
        referer: window.location.href,
        qualityList: normalizeQualityList(item.qualityList)
      });
      if (out.length >= MAX_VIDEOS) break;
    }
    return out;
  };

  // Isolated-world DOM fallback scan in case page-world injection is unavailable.
  const scanIsolatedDOMVideos = () => {
    const found = [];
    try {
      const nodes = document.querySelectorAll('video');
      for (let i = 0; i < nodes.length; i += 1) {
        const v = nodes[i];
        const rawSrc = v.currentSrc || v.getAttribute('src')
          || (v.querySelector('source') && v.querySelector('source').getAttribute('src')) || '';
        if (!rawSrc || /^(?:blob|data):/i.test(rawSrc)) continue;
        let resolved = '';
        try { resolved = new URL(rawSrc, window.location.href).href; } catch (_) {}
        if (!isHttpUrl(resolved)) continue;
        const posterRaw = v.getAttribute('poster') || '';
        let poster = '';
        if (posterRaw) {
          try { poster = new URL(posterRaw, window.location.href).href; } catch (_) {}
        }
        const isHls = /\.m3u8(?:$|[?#])/i.test(resolved);
        found.push({
          id: `iso:${resolved}`,
          title: (v.getAttribute('title') || document.title || 'Video').trim(),
          poster: isHttpUrl(poster) ? poster : '',
          downloadUrl: resolved,
          audioUrl: '',
          format: isHls ? 'HLS' : 'MP4',
          host: (window.location.hostname || '').toLowerCase(),
          pageUrl: window.location.href,
          referer: window.location.href,
          qualityList: []
        });
      }
    } catch (_) {}
    return normalizeVideoList(found);
  };

  const mergeVideoLists = (primary, secondary) => {
    const byUrl = new Map();
    for (const item of [...primary, ...secondary]) {
      const existing = byUrl.get(item.downloadUrl);
      if (!existing || (item.qualityList.length > existing.qualityList.length)) {
        byUrl.set(item.downloadUrl, item);
      }
    }
    return Array.from(byUrl.values()).slice(0, MAX_VIDEOS);
  };

  const reportToBackground = (videos, force = false) => {
    const merged = mergeVideoLists(videos, scanIsolatedDOMVideos());
    latestVideos = merged;
    const digest = JSON.stringify(merged);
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

  // Request MAIN-world injection from background via scripting.executeScript (bypasses strict page CSP).
  const requestPageHookInjection = () => {
    try {
      browser.runtime.sendMessage({ action: 'wblock:sniffer:injectPageHook' }).catch(() => {});
    } catch (_) {}
  };

  window.addEventListener('message', (event) => {
    if (!event || event.source !== window || !event.data || event.data[CHANNEL] !== true) return;
    if (event.data.type === 'videos') {
      const normalized = normalizeVideoList(event.data.videos);
      reportToBackground(normalized, false);
    }
  });

  if (browser.runtime.onMessage && typeof browser.runtime.onMessage.addListener === 'function') {
    browser.runtime.onMessage.addListener((message, _sender, sendResponse) => {
      if (!message || typeof message !== 'object') return;
      if (message.type === 'wblock:sniffer:scanNow') {
        try {
          window.postMessage({ [CHANNEL]: true, type: 'scanNow' }, '*');
        } catch (_) {}
        const snapshot = mergeVideoLists(latestVideos, scanIsolatedDOMVideos());
        latestVideos = snapshot;
        if (typeof sendResponse === 'function') {
          sendResponse({ ok: true, videos: snapshot });
          return true;
        }
        return Promise.resolve({ ok: true, videos: snapshot });
      }
      if (message.type === 'wblock:sniffer:setLongPress') {
        longPressEnabled = message.enabled === true;
        if (longPressEnabled) installMobileLongPress();
        if (typeof sendResponse === 'function') {
          sendResponse({ ok: true });
          return true;
        }
        return Promise.resolve({ ok: true });
      }
    });
  }

  // --- Optional Mobile Long-Press Quick Download Overlay (Shadow DOM, zero external URLs) ---

  const isMobileTouchDevice = () => {
    try {
      const ua = navigator.userAgent || '';
      if (/iPhone|iPad|iPod|Mobile/i.test(ua)) return true;
      if (/Macintosh/i.test(ua) && navigator.maxTouchPoints > 1) return true;
    } catch (_) {}
    return false;
  };

  const triggerDownloadFromOverlay = (video, qualityOption) => {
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
    browser.runtime.sendMessage({
      action: 'wblock:sniffer:downloadFromPage',
      video: payload
    }).catch(() => {});
  };

  const showLongPressOverlay = (video) => {
    if (!video || !document.body) return;
    const existing = document.getElementById('__wblock-video-overlay-host');
    if (existing) existing.remove();

    const host = document.createElement('div');
    host.id = '__wblock-video-overlay-host';
    host.style.cssText = 'position:fixed;inset:0;z-index:2147483647;';
    const shadow = host.attachShadow({ mode: 'open' });

    const options = Array.isArray(video.qualityList) && video.qualityList.length > 0
      ? video.qualityList
      : [{ label: video.format || 'Download', downloadUrl: video.downloadUrl, audioUrl: video.audioUrl || '', format: video.format || 'MP4' }];

    const style = document.createElement('style');
    style.textContent = `
      :host { all: initial; font-family: -apple-system, system-ui, sans-serif; }
      .backdrop {
        position: fixed; inset: 0; background: rgba(0, 0, 0, 0.45);
        -webkit-backdrop-filter: blur(10px); backdrop-filter: blur(10px);
        display: flex; align-items: flex-end; justify-content: center; padding: 16px;
        box-sizing: border-box;
      }
      .sheet {
        width: 100%; max-width: 360px; border-radius: 18px; overflow: hidden;
        background: rgba(255, 255, 255, 0.96); color: #1c1c1e;
        box-shadow: 0 12px 36px rgba(0, 0, 0, 0.25);
      }
      @media (prefers-color-scheme: dark) {
        .sheet { background: rgba(44, 44, 46, 0.96); color: #f2f2f7; }
        .item { border-top-color: rgba(255, 255, 255, 0.12) !important; }
        .sub { color: #aeaeb2 !important; }
      }
      .head { padding: 14px 16px 10px; }
      .title { font-size: 15px; font-weight: 600; line-height: 1.3; display: -webkit-box; -webkit-line-clamp: 2; -webkit-box-orient: vertical; overflow: hidden; }
      .sub { font-size: 12px; color: #636366; margin-top: 3px; }
      .item {
        display: flex; align-items: center; justify-content: space-between;
        width: 100%; padding: 13px 16px; border: 0; border-top: 0.5px solid rgba(0, 0, 0, 0.12);
        background: transparent; color: inherit; font-size: 15px; font-weight: 500;
        cursor: pointer; text-align: left; box-sizing: border-box;
      }
      .item:active { opacity: 0.65; }
      .badge { font-size: 11px; font-weight: 600; color: #007aff; }
      .cancel {
        display: block; width: 100%; padding: 13px 16px; border: 0;
        border-top: 0.5px solid rgba(0, 0, 0, 0.12); background: transparent;
        color: #007aff; font-size: 15px; font-weight: 600; text-align: center; cursor: pointer;
      }
    `;

    const backdrop = document.createElement('div');
    backdrop.className = 'backdrop';
    backdrop.addEventListener('click', (e) => {
      if (e.target === backdrop) host.remove();
    });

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

    for (const opt of options) {
      const btn = document.createElement('button');
      btn.type = 'button';
      btn.className = 'item';
      const labelSpan = document.createElement('span');
      labelSpan.textContent = `Download ${opt.label}`;
      const badge = document.createElement('span');
      badge.className = 'badge';
      badge.textContent = opt.format || 'MP4';
      btn.appendChild(labelSpan);
      btn.appendChild(badge);
      btn.addEventListener('click', () => {
        triggerDownloadFromOverlay(video, opt);
        host.remove();
      });
      sheet.appendChild(btn);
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

    const clearTimer = () => {
      if (timer !== null) {
        clearTimeout(timer);
        timer = null;
      }
    };

    const findVideoAtPoint = (x, y) => {
      const videos = document.querySelectorAll('video');
      for (let i = 0; i < videos.length; i += 1) {
        const rect = videos[i].getBoundingClientRect();
        if (rect.width >= 80 && rect.height >= 60
            && x >= rect.left && x <= rect.right
            && y >= rect.top && y <= rect.bottom) {
          return videos[i];
        }
      }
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
        const candidates = mergeVideoLists(latestVideos, scanIsolatedDOMVideos());
        if (candidates.length > 0) {
          showLongPressOverlay(candidates[0]);
        }
      }, 650);
    }, { passive: true, capture: true });

    document.addEventListener('touchmove', (event) => {
      if (timer === null || !event.touches || event.touches.length === 0) return;
      const touch = event.touches[0];
      if (Math.hypot(touch.clientX - startX, touch.clientY - startY) > 12) {
        clearTimer();
      }
    }, { passive: true, capture: true });

    document.addEventListener('touchend', clearTimer, { passive: true, capture: true });
    document.addEventListener('touchcancel', clearTimer, { passive: true, capture: true });
  };

  // Bootstrap: inject page hook + read mobile long-press preference.
  requestPageHookInjection();
  browser.runtime.sendMessage({ action: 'wblock:sniffer:getPageConfig' }).then((resp) => {
    if (resp && resp.longPressEnabled === true) {
      longPressEnabled = true;
      installMobileLongPress();
    }
  }).catch(() => {});

  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', () => reportToBackground(latestVideos, false), { once: true });
  } else {
    reportToBackground(latestVideos, false);
  }
})(typeof browser !== 'undefined' ? browser : (typeof chrome !== 'undefined' ? chrome : null));
