(function () {
  'use strict';

  if (window.__wblockVideoSnifferPageInstalled) return;
  window.__wblockVideoSnifferPageInstalled = true;

  const CHANNEL = '__wblockVideoSniffer';
  const MAX_NETWORK_URLS = 40;
  const MAX_REPORTED_VIDEOS = 30;
  const MEDIA_URL_RE = /(?:^|[/?#&=.])(?:m3u8|mp4|m4v|mov|webm)(?:[?#&]|$)/i;
  const DIRECT_EXT_RE = /\.(m3u8|mp4|m4v|mov|webm)(?:$|[?#])/i;
  const SEGMENT_NOISE_RE = /(?:\.(?:ts|m4s|vtt|srt|jpg|jpeg|png|webp|gif|svg|css|js|json|woff2?)(?:$|[?#])|\/(?:seg|chunk|frag|init)[-_]?\d+\.(?:m4s|mp4|ts))/i;

  const networkMediaMap = new Map();
  let lastDigest = '';
  let scheduledScanTimer = null;

  const isHttpUrl = (raw) => {
    if (typeof raw !== 'string') return false;
    const trimmed = raw.trim();
    if (!trimmed || trimmed.length > 8192) return false;
    return /^https?:\/\//i.test(trimmed);
  };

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

  const detectFormat = (url, mimeType = '') => {
    const lowerUrl = (url || '').toLowerCase();
    const lowerMime = (mimeType || '').toLowerCase();
    if (lowerMime.includes('mpegurl') || /\.m3u8(?:$|[?#])/i.test(lowerUrl) || /[?&](?:format|type|ext)=m3u8/i.test(lowerUrl)) {
      return 'HLS';
    }
    if (lowerMime.includes('webm') || /\.webm(?:$|[?#])/i.test(lowerUrl)) return 'WEBM';
    if (lowerMime.includes('quicktime') || /\.mov(?:$|[?#])/i.test(lowerUrl)) return 'MOV';
    if (/\.m4v(?:$|[?#])/i.test(lowerUrl)) return 'M4V';
    return 'MP4';
  };

  const looksLikeMediaUrl = (url, contentType = '') => {
    if (!isHttpUrl(url)) return false;
    if (SEGMENT_NOISE_RE.test(url)) return false;
    const ct = (contentType || '').toLowerCase();
    if (ct.includes('mpegurl') || ct.includes('video/mp4') || ct.includes('video/quicktime') || ct.includes('video/webm')) {
      return true;
    }
    if (DIRECT_EXT_RE.test(url)) return true;
    if (MEDIA_URL_RE.test(url) && /video|stream|hls|media|play|manifest/i.test(url)) return true;
    return false;
  };

  const cleanText = (text, maxLen = 140) => {
    if (typeof text !== 'string') return '';
    return text.replace(/\s+/g, ' ').trim().slice(0, maxLen);
  };

  const matchUrlInCss = (cssText) => {
    if (typeof cssText !== 'string') return '';
    const match = cssText.match(/url\(["']?([^"')]+)["']?\)/i);
    return match ? resolveUrl(match[1]) : '';
  };

  const getHostname = (url) => {
    try {
      return new URL(url || window.location.href).hostname.toLowerCase();
    } catch (_) {
      return (window.location.hostname || '').toLowerCase();
    }
  };

  const filenameFromUrl = (url) => {
    try {
      const parts = new URL(url).pathname.split('/').filter(Boolean);
      const last = parts.pop() || '';
      return decodeURIComponent(last).replace(/\.[^.]+$/, '').slice(0, 100);
    } catch (_) {
      return '';
    }
  };

  const recordNetworkMedia = (rawUrl, contentType = '') => {
    const url = resolveUrl(rawUrl);
    if (!url || !looksLikeMediaUrl(url, contentType)) return;
    const isHls = detectFormat(url, contentType) === 'HLS';
    // Ignore tiny preview/range requests on googlevideo when structured YT player data exists.
    if (/googlevideo\.com\/videoplayback/i.test(url)) return;
    if (!networkMediaMap.has(url)) {
      if (networkMediaMap.size >= MAX_NETWORK_URLS) {
        const firstKey = networkMediaMap.keys().next().value;
        if (firstKey) networkMediaMap.delete(firstKey);
      }
      networkMediaMap.set(url, {
        url,
        format: detectFormat(url, contentType),
        isHls,
        discoveredAt: Date.now()
      });
      scheduleScan(180);
    }
  };

  // Hook fetch non-invasively to capture HLS (.m3u8) and direct video requests.
  try {
    if (typeof window.fetch === 'function') {
      const origFetch = window.fetch;
      window.fetch = function wblockSnifferFetch(input, init) {
        try {
          const reqUrl = typeof input === 'string'
            ? input
            : (input && typeof input.url === 'string' ? input.url : '');
          if (reqUrl) recordNetworkMedia(reqUrl);
        } catch (_) {}
        const result = origFetch.apply(this, arguments);
        if (result && typeof result.then === 'function') {
          result.then((resp) => {
            try {
              if (!resp) return;
              const ct = resp.headers && typeof resp.headers.get === 'function'
                ? (resp.headers.get('content-type') || '')
                : '';
              const finalUrl = resp.url || (typeof input === 'string' ? input : input?.url || '');
              if (finalUrl && looksLikeMediaUrl(finalUrl, ct)) {
                recordNetworkMedia(finalUrl, ct);
              }
            } catch (_) {}
          }, () => {});
        }
        return result;
      };
    }
  } catch (_) {}

  // Hook XMLHttpRequest.prototype.open & load to capture HLS.js / Video.js requests.
  try {
    if (typeof XMLHttpRequest !== 'undefined' && XMLHttpRequest.prototype) {
      const origOpen = XMLHttpRequest.prototype.open;
      XMLHttpRequest.prototype.open = function wblockSnifferXHROpen(method, url) {
        try {
          if (typeof url === 'string') {
            this.__wblockReqUrl = url;
            recordNetworkMedia(url);
          }
        } catch (_) {}
        return origOpen.apply(this, arguments);
      };
      const origSend = XMLHttpRequest.prototype.send;
      XMLHttpRequest.prototype.send = function wblockSnifferXHRSend() {
        try {
          this.addEventListener('readystatechange', function () {
            try {
              if (this.readyState === 2 || this.readyState === 4) {
                const ct = typeof this.getResponseHeader === 'function'
                  ? (this.getResponseHeader('content-type') || '')
                  : '';
                const finalUrl = this.responseURL || this.__wblockReqUrl || '';
                if (finalUrl && looksLikeMediaUrl(finalUrl, ct)) {
                  recordNetworkMedia(finalUrl, ct);
                }
              }
            } catch (_) {}
          });
        } catch (_) {}
        return origSend.apply(this, arguments);
      };
    }
  } catch (_) {}

  const collectPerformanceResources = () => {
    try {
      if (!window.performance || typeof window.performance.getEntriesByType !== 'function') return;
      const entries = window.performance.getEntriesByType('resource') || [];
      for (let i = 0; i < entries.length; i += 1) {
        const name = entries[i] && entries[i].name;
        if (typeof name === 'string') {
          recordNetworkMedia(name);
        }
      }
    } catch (_) {}
  };

  // --- Site-Specific Structured Extractors (inspired by Stay, modernized) ---

  const extractYouTubeVideos = () => {
    const results = [];
    try {
      const playerResp = (window.ytplayer && window.ytplayer.bootstrapPlayerResponse)
        || window.ytInitialPlayerResponse
        || null;
      if (!playerResp || !playerResp.videoDetails || !playerResp.streamingData) {
        return results;
      }
      const details = playerResp.videoDetails;
      const streaming = playerResp.streamingData;
      const title = cleanText(details.title || document.title.replace(/\s*-\s*YouTube$/i, ''));
      const thumbs = details.thumbnail && Array.isArray(details.thumbnail.thumbnails)
        ? details.thumbnail.thumbnails
        : [];
      const poster = thumbs.length ? resolveUrl(thumbs[thumbs.length - 1].url) : '';
      const qualityList = [];
      const seenLabels = new Set();

      // 1. HLS manifest URL (when available on iOS/mobile Safari).
      if (isHttpUrl(streaming.hlsManifestUrl)) {
        qualityList.push({
          label: 'Auto (HLS)',
          downloadUrl: streaming.hlsManifestUrl,
          audioUrl: '',
          format: 'HLS',
          height: 9999
        });
      }

      // 2. Progressive formats (muxed video + audio).
      const formats = Array.isArray(streaming.formats) ? streaming.formats : [];
      for (const fmt of formats) {
        if (!fmt || !isHttpUrl(fmt.url)) continue;
        const label = cleanText(fmt.qualityLabel || (fmt.height ? `${fmt.height}p` : 'MP4'), 32);
        if (seenLabels.has(label)) continue;
        seenLabels.add(label);
        qualityList.push({
          label,
          downloadUrl: fmt.url,
          audioUrl: '',
          format: detectFormat(fmt.url, fmt.mimeType),
          height: Number(fmt.height) || 0
        });
      }

      // 3. Adaptive MP4 video + best M4A audio (native AVFoundation passthrough mux).
      const adaptive = Array.isArray(streaming.adaptiveFormats) ? streaming.adaptiveFormats : [];
      const mp4Audios = adaptive
        .filter((f) => f && isHttpUrl(f.url) && /audio\/mp4/i.test(f.mimeType || ''))
        .sort((a, b) => (Number(b.bitrate) || 0) - (Number(a.bitrate) || 0));
      const bestAudioUrl = mp4Audios.length ? mp4Audios[0].url : '';

      const mp4Videos = adaptive
        .filter((f) => f && isHttpUrl(f.url) && /video\/mp4/i.test(f.mimeType || '') && !/av01/i.test(f.mimeType || ''))
        .sort((a, b) => (Number(b.height) || 0) - (Number(a.height) || 0));

      for (const vid of mp4Videos) {
        const label = cleanText(vid.qualityLabel || (vid.height ? `${vid.height}p` : 'MP4'), 32);
        if (!label || seenLabels.has(label)) continue;
        seenLabels.add(label);
        qualityList.push({
          label,
          downloadUrl: vid.url,
          audioUrl: bestAudioUrl,
          format: 'MP4',
          height: Number(vid.height) || 0
        });
      }

      qualityList.sort((a, b) => (b.height || 0) - (a.height || 0));
      if (qualityList.length > 0) {
        results.push({
          id: `yt:${details.videoId || window.location.href}`,
          title: title || 'YouTube Video',
          poster,
          downloadUrl: qualityList[0].downloadUrl,
          audioUrl: qualityList[0].audioUrl || '',
          format: qualityList[0].format,
          host: getHostname(window.location.href),
          pageUrl: window.location.href,
          qualityList: qualityList.map(({ label, downloadUrl, audioUrl, format }) => ({
            label,
            downloadUrl,
            audioUrl,
            format
          }))
        });
      }
    } catch (_) {}
    return results;
  };

  const extractBilibiliVideos = () => {
    const results = [];
    try {
      const info = window.__playinfo__ && window.__playinfo__.data;
      if (!info) return results;
      const titleEl = document.querySelector('h1.video-title, .ep-info-title, .title-name span');
      const title = cleanText((titleEl && titleEl.textContent) || document.title);
      const posterMeta = document.querySelector('meta[property="og:image"], meta[itemprop="image"]');
      const poster = resolveUrl(posterMeta && posterMeta.getAttribute('content'));

      const qualityList = [];
      const qnNames = {
        127: '8K', 126: 'Dolby', 125: 'HDR', 120: '4K', 116: '1080P 60fps',
        112: '1080P+', 80: '1080P', 64: '720P', 32: '480P', 16: '360P'
      };

      if (info.dash && Array.isArray(info.dash.video) && info.dash.video.length > 0) {
        const audios = Array.isArray(info.dash.audio)
          ? [...info.dash.audio].sort((a, b) => (Number(b.bandwidth) || 0) - (Number(a.bandwidth) || 0))
          : [];
        const bestAudio = audios.length ? resolveUrl(audios[0].baseUrl || audios[0].base_url || '') : '';
        const seenQ = new Set();
        const sortedVideos = [...info.dash.video].sort((a, b) => (Number(b.id) || 0) - (Number(a.id) || 0));
        for (const v of sortedVideos) {
          const vUrl = resolveUrl(v.baseUrl || v.base_url || '');
          if (!vUrl) continue;
          // Prefer H.264/HEVC over AV1 for Apple native playback.
          const label = qnNames[v.id] || (v.height ? `${v.height}p` : `Q${v.id}`);
          if (seenQ.has(label)) continue;
          seenQ.add(label);
          qualityList.push({
            label,
            downloadUrl: vUrl,
            audioUrl: bestAudio,
            format: 'MP4'
          });
        }
      } else if (Array.isArray(info.durl) && info.durl.length > 0) {
        const vUrl = resolveUrl(info.durl[0].url || '');
        if (vUrl) {
          qualityList.push({ label: 'MP4', downloadUrl: vUrl, audioUrl: '', format: 'MP4' });
        }
      }

      if (qualityList.length > 0) {
        results.push({
          id: `bili:${window.location.pathname}`,
          title: title || 'Bilibili Video',
          poster,
          downloadUrl: qualityList[0].downloadUrl,
          audioUrl: qualityList[0].audioUrl || '',
          format: qualityList[0].format,
          host: getHostname(window.location.href),
          pageUrl: window.location.href,
          qualityList
        });
      }
    } catch (_) {}
    return results;
  };

  const extractPornhubVideos = () => {
    const results = [];
    try {
      const show = window.VIDEO_SHOW;
      if (!show || !show.playerId) return results;
      const parts = String(show.playerId).split('_');
      if (parts.length < 2) return results;
      const flashvars = window[`flashvars_${parts[1]}`];
      const defs = flashvars && Array.isArray(flashvars.mediaDefinitions) ? flashvars.mediaDefinitions : [];
      const qualityList = [];
      const seen = new Set();
      for (const item of defs) {
        if (!item || !isHttpUrl(item.videoUrl)) continue;
        if (item.format !== 'hls' && item.format !== 'mp4') continue;
        if (typeof item.quality !== 'string' && typeof item.quality !== 'number') continue;
        const qNum = Number(item.quality) || 0;
        const label = `${item.quality}p${item.format === 'hls' ? ' (HLS)' : ''}`;
        if (seen.has(label)) continue;
        seen.add(label);
        qualityList.push({
          label,
          downloadUrl: item.videoUrl,
          audioUrl: '',
          format: item.format === 'hls' ? 'HLS' : 'MP4',
          height: qNum
        });
      }
      qualityList.sort((a, b) => (b.height || 0) - (a.height || 0));
      if (qualityList.length > 0) {
        results.push({
          id: `ph:${show.vkey || window.location.href}`,
          title: cleanText(show.videoTitle || document.title),
          poster: resolveUrl(show.videoImage || ''),
          downloadUrl: qualityList[0].downloadUrl,
          audioUrl: '',
          format: qualityList[0].format,
          host: getHostname(window.location.href),
          pageUrl: window.location.href,
          qualityList: qualityList.map(({ label, downloadUrl, audioUrl, format }) => ({
            label,
            downloadUrl,
            audioUrl,
            format
          }))
        });
      }
    } catch (_) {}
    return results;
  };

  const extractBaiduVideos = () => {
    const results = [];
    try {
      const meta = (window.__PRELOADED_STATE__ && window.__PRELOADED_STATE__.curVideoMeta)
        || (window.jsonData && window.jsonData.curVideoMeta);
      if (meta && (isHttpUrl(meta.playurl) || (Array.isArray(meta.clarityUrl) && meta.clarityUrl.length))) {
        const qualityList = [];
        if (Array.isArray(meta.clarityUrl)) {
          for (const c of meta.clarityUrl) {
            const url = resolveUrl(c && c.url);
            if (!url) continue;
            qualityList.push({
              label: cleanText(c.title || c.key || 'MP4', 24),
              downloadUrl: url,
              audioUrl: '',
              format: detectFormat(url)
            });
          }
        }
        const primaryUrl = resolveUrl(meta.playurl) || (qualityList[0] && qualityList[0].downloadUrl) || '';
        if (primaryUrl) {
          results.push({
            id: `baidu:${meta.id || primaryUrl}`,
            title: cleanText(meta.title || document.title),
            poster: resolveUrl(meta.poster || ''),
            downloadUrl: primaryUrl,
            audioUrl: '',
            format: detectFormat(primaryUrl),
            host: getHostname(window.location.href),
            pageUrl: window.location.href,
            qualityList
          });
        }
      }
    } catch (_) {}
    return results;
  };

  const extractSiteTitleAndPoster = (videoEl) => {
    const host = (window.location.hostname || '').toLowerCase();
    let title = cleanText(videoEl && videoEl.getAttribute('title'));
    let poster = resolveUrl(videoEl && (videoEl.getAttribute('poster') || videoEl.getAttribute('data-poster')));

    if (host.includes('twitter.com') || host.includes('x.com')) {
      const article = videoEl && videoEl.closest && videoEl.closest('article');
      const tweetText = article && article.querySelector('[data-testid="tweetText"]');
      if (tweetText && tweetText.textContent) title = cleanText(tweetText.textContent);
    } else if (host.includes('weibo.cn') || host.includes('weibo.com')) {
      const el = document.querySelector('.weibo-main .weibo-text, .detail_wbtext_4CRf9');
      if (el && el.textContent) title = cleanText(el.textContent);
    } else if (host.includes('douyin.com') || host.includes('iesdouyin.com')) {
      const titleEl = document.querySelector('[data-e2e="detail-video-info"] h2, .desc .multi-line_text');
      if (titleEl && titleEl.textContent) title = cleanText(titleEl.textContent);
      const posterEl = document.querySelector('.video-container img.poster');
      if (!poster && posterEl) poster = resolveUrl(posterEl.getAttribute('src'));
    } else if (host.includes('xiaohongshu.com')) {
      const titleEl = document.querySelector('#detail-title, .author-desc, .title');
      if (titleEl && titleEl.textContent) title = cleanText(titleEl.textContent);
      const bg = document.querySelector('.video-container .video-banner .img-box');
      if (!poster && bg) poster = matchUrlInCss(bg.getAttribute('style') || '');
    } else if (host.includes('toutiao.com')) {
      const titleEl = document.querySelector('.video-title, h1');
      if (titleEl && titleEl.textContent) title = cleanText(titleEl.textContent);
      const posterEl = document.querySelector('.xgplayer-poster');
      if (!poster && posterEl) poster = matchUrlInCss(posterEl.getAttribute('style') || '');
    } else if (host.includes('v.qq.com')) {
      const titleEl = document.querySelector('.video_title, h1');
      if (titleEl && titleEl.textContent) title = cleanText(titleEl.textContent);
      const posterEl = document.querySelector('.txp_poster_img');
      if (!poster && posterEl) poster = resolveUrl(posterEl.getAttribute('src'));
    } else if (host.includes('reddit.com')) {
      const titleEl = document.querySelector('shreddit-title, h1[slot="title"]');
      if (titleEl) title = cleanText(titleEl.getAttribute('title') || titleEl.textContent || '');
    } else if (host.includes('jable.tv')) {
      const titleEl = document.querySelector('.video-info .info-header .header-left h4, h4');
      if (titleEl && titleEl.textContent) title = cleanText(titleEl.textContent);
    }

    if (!poster) {
      const ogImg = document.querySelector('meta[property="og:image"], meta[name="twitter:image"]');
      if (ogImg) poster = resolveUrl(ogImg.getAttribute('content') || '');
    }
    if (!title) {
      const ogTitle = document.querySelector('meta[property="og:title"]');
      title = cleanText((ogTitle && ogTitle.getAttribute('content')) || document.title || '');
    }
    return { title, poster };
  };

  const scanDOMVideos = () => {
    const items = [];
    const mediaElements = document.querySelectorAll('video, shreddit-player');
    for (let i = 0; i < mediaElements.length; i += 1) {
      const el = mediaElements[i];
      if (!el || typeof el.getAttribute !== 'function') continue;

      const candidateUrls = [];
      const addCandidate = (raw, label) => {
        const resolved = resolveUrl(raw);
        if (!resolved || SEGMENT_NOISE_RE.test(resolved)) return;
        if (!candidateUrls.some((c) => c.downloadUrl === resolved)) {
          candidateUrls.push({
            label: label || detectFormat(resolved),
            downloadUrl: resolved,
            audioUrl: '',
            format: detectFormat(resolved)
          });
        }
      };

      addCandidate(el.currentSrc || '', '');
      addCandidate(el.getAttribute('src') || '', '');
      if (typeof el.getAttribute === 'function') {
        addCandidate(el.getAttribute('packaged-media-json') ? '' : (el.getAttribute('src') || ''), '');
      }
      const sources = el.querySelectorAll ? el.querySelectorAll('source') : [];
      for (let j = 0; j < sources.length; j += 1) {
        const srcEl = sources[j];
        const srcUrl = srcEl.getAttribute('src') || '';
        const qLabel = cleanText(srcEl.getAttribute('label') || srcEl.getAttribute('res') || srcEl.getAttribute('size') || '', 24);
        addCandidate(srcUrl, qLabel);
      }

      if (candidateUrls.length === 0) continue;
      const meta = extractSiteTitleAndPoster(el);
      const primary = candidateUrls[0];
      items.push({
        id: `dom:${primary.downloadUrl}`,
        title: meta.title || filenameFromUrl(primary.downloadUrl) || 'Video',
        poster: meta.poster || '',
        downloadUrl: primary.downloadUrl,
        audioUrl: '',
        format: primary.format,
        host: getHostname(window.location.href),
        pageUrl: window.location.href,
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
      if (!video || !isHttpUrl(video.downloadUrl)) return;
      if (seenUrls.has(video.downloadUrl)) return;
      seenUrls.add(video.downloadUrl);
      collected.push(video);
    };

    if (host.includes('youtube.com')) {
      extractYouTubeVideos().forEach(pushUnique);
    } else if (host.includes('bilibili.com')) {
      extractBilibiliVideos().forEach(pushUnique);
    } else if (host.includes('pornhub.com')) {
      extractPornhubVideos().forEach(pushUnique);
    } else if (host.includes('baidu.com')) {
      extractBaiduVideos().forEach(pushUnique);
    }

    scanDOMVideos().forEach(pushUnique);

    // Merge network-intercepted HLS / MP4 streams not already covered by structured/DOM results.
    const pageMeta = extractSiteTitleAndPoster(document.querySelector('video'));
    const networkEntries = Array.from(networkMediaMap.values()).sort((a, b) => {
      if (a.isHls !== b.isHls) return a.isHls ? -1 : 1;
      return b.discoveredAt - a.discoveredAt;
    });
    for (const entry of networkEntries) {
      if (collected.length >= MAX_REPORTED_VIDEOS) break;
      if (seenUrls.has(entry.url)) continue;
      seenUrls.add(entry.url);
      collected.push({
        id: `net:${entry.url}`,
        title: pageMeta.title || filenameFromUrl(entry.url) || 'Video',
        poster: pageMeta.poster || '',
        downloadUrl: entry.url,
        audioUrl: '',
        format: entry.format,
        host: getHostname(window.location.href),
        pageUrl: window.location.href,
        qualityList: []
      });
    }

    return collected.slice(0, MAX_REPORTED_VIDEOS);
  };

  const publishVideos = (force = false) => {
    try {
      const videos = buildVideoSnapshot();
      const digest = JSON.stringify(videos);
      if (!force && digest === lastDigest) return;
      lastDigest = digest;
      window.postMessage({
        [CHANNEL]: true,
        type: 'videos',
        pageUrl: window.location.href,
        pageTitle: cleanText(document.title),
        videos
      }, '*');
    } catch (_) {}
  };

  const scheduleScan = (delayMs = 250) => {
    if (scheduledScanTimer !== null) return;
    scheduledScanTimer = window.setTimeout(() => {
      scheduledScanTimer = null;
      publishVideos(false);
    }, delayMs);
  };

  // Listen for explicit scan requests from the isolated-world content script.
  window.addEventListener('message', (event) => {
    if (!event || event.source !== window || !event.data || event.data[CHANNEL] !== true) return;
    if (event.data.type === 'scanNow') {
      publishVideos(true);
    }
  });

  // Observe DOM additions/src changes for dynamically mounted video players.
  const startObserver = () => {
    try {
      if (typeof MutationObserver === 'undefined' || !document.documentElement) return;
      const observer = new MutationObserver((mutations) => {
        for (let i = 0; i < mutations.length; i += 1) {
          const m = mutations[i];
          if (m.type === 'attributes' && (m.target.nodeName === 'VIDEO' || m.target.nodeName === 'SOURCE')) {
            scheduleScan(150);
            return;
          }
          if (m.addedNodes && m.addedNodes.length > 0) {
            for (let j = 0; j < m.addedNodes.length; j += 1) {
              const node = m.addedNodes[j];
              if (node && node.nodeType === 1) {
                if (node.nodeName === 'VIDEO' || node.nodeName === 'SOURCE'
                    || (typeof node.querySelector === 'function' && node.querySelector('video'))) {
                  scheduleScan(200);
                  return;
                }
              }
            }
          }
        }
      });
      observer.observe(document.documentElement, {
        childList: true,
        subtree: true,
        attributes: true,
        attributeFilter: ['src', 'poster']
      });
    } catch (_) {}
  };

  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', () => {
      startObserver();
      publishVideos(false);
    }, { once: true });
  } else {
    startObserver();
    publishVideos(false);
  }
  window.addEventListener('load', () => scheduleScan(200), { once: true });
})();
