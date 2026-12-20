'use strict';

// Structured extractors for Vimeo, Dailymotion, Twitter/X, TikTok/Douyin, and Twitch.
// Pure, host-scoped helpers that incur zero overhead on unrelated/idle pages.

function parseJsonScriptById(id, maxLen = 1500000) {
  try {
    const el = document && typeof document.getElementById === 'function' ? document.getElementById(id) : null;
    if (!el || typeof el.textContent !== 'string' || el.textContent.length === 0 || el.textContent.length > maxLen) {
      return null;
    }
    return JSON.parse(el.textContent);
  } catch (_) {
    return null;
  }
}

function extractVimeoVideos(deps) {
  const { isHttpUrl, cleanText, resolveUrl, getHostname } = deps;
  const results = [];
  try {
    const captured = deps.getLatestSitePayload('vimeo');
    const cfg = (captured && captured.data)
      || window.playerConfig
      || (window.vimeo && window.vimeo.clip_page_config && window.vimeo.clip_page_config.player)
      || null;
    if (!cfg || typeof cfg !== 'object') return results;

    const files = (cfg.request && cfg.request.files) || cfg.files || {};
    const videoMeta = cfg.video || {};
    const title = cleanText(videoMeta.title || document.title.replace(/\s+on\s+Vimeo$/i, ''));
    const thumbs = videoMeta.thumbs && typeof videoMeta.thumbs === 'object' ? Object.values(videoMeta.thumbs) : [];
    const poster = thumbs.length ? resolveUrl(thumbs[thumbs.length - 1]) : '';
    const qualityList = [];
    const seen = new Set();

    const progressive = Array.isArray(files.progressive) ? [...files.progressive] : [];
    progressive.sort((a, b) => (Number(b && b.height) || 0) - (Number(a && a.height) || 0));
    for (const p of progressive) {
      const url = resolveUrl(p && p.url);
      if (!url || seen.has(url)) continue;
      seen.add(url);
      const label = cleanText((p && p.quality) || (p && p.height ? `${p.height}p` : 'MP4'), 24);
      qualityList.push({ label, downloadUrl: url, audioUrl: '', format: 'MP4', height: Number(p && p.height) || 0 });
    }

    const addAdaptiveCdn = (block, label, format) => {
      if (!block || !block.cdns) return;
      const preferredKey = block.default_cdn;
      const cdn = (preferredKey && block.cdns[preferredKey]) || Object.values(block.cdns)[0];
      const url = resolveUrl(cdn && (cdn.url || cdn.avc_url));
      if (url && !seen.has(url)) {
        seen.add(url);
        qualityList.push({ label, downloadUrl: url, audioUrl: '', format, height: format === 'HLS' ? 9999 : 9998 });
      }
    };
    addAdaptiveCdn(files.hls, 'Auto (HLS)', 'HLS');
    addAdaptiveCdn(files.dash, 'Auto (DASH)', 'DASH');

    if (qualityList.length > 0) {
      results.push({
        id: `vimeo:${videoMeta.id || window.location.pathname}`,
        title: title || 'Vimeo Video',
        poster,
        downloadUrl: qualityList[0].downloadUrl,
        audioUrl: '',
        format: qualityList[0].format,
        host: getHostname(window.location.href),
        pageUrl: window.location.href,
        qualityList: qualityList.map(({ label, downloadUrl, audioUrl, format }) => ({ label, downloadUrl, audioUrl, format }))
      });
    }
  } catch (_) {}
  return results;
}

function extractDailymotionVideos(deps) {
  const { cleanText, resolveUrl, getHostname, detectFormat } = deps;
  const results = [];
  try {
    const captured = deps.getLatestSitePayload('dailymotion');
    const meta = (captured && captured.data) || window.__PLAYER_CONFIG__ || window.dmPlayerConfig || null;
    if (!meta || typeof meta !== 'object' || !meta.qualities || typeof meta.qualities !== 'object') return results;

    const qualityList = [];
    const seen = new Set();
    const keys = Object.keys(meta.qualities);
    for (const qKey of keys) {
      const entries = Array.isArray(meta.qualities[qKey]) ? meta.qualities[qKey] : [];
      for (const entry of entries) {
        const url = resolveUrl(entry && entry.url);
        if (!url || seen.has(url)) continue;
        seen.add(url);
        const fmt = detectFormat(url, (entry && entry.type) || '');
        const numericH = Number(qKey) || 0;
        const label = numericH > 0 ? `${numericH}p` : (fmt === 'HLS' ? 'Auto (HLS)' : fmt);
        qualityList.push({ label, downloadUrl: url, audioUrl: '', format: fmt, height: numericH || (fmt === 'HLS' ? 9999 : 0) });
      }
    }
    qualityList.sort((a, b) => (b.height || 0) - (a.height || 0));
    if (qualityList.length > 0) {
      const posters = meta.posters && typeof meta.posters === 'object' ? Object.values(meta.posters) : [];
      results.push({
        id: `dm:${meta.id || window.location.pathname}`,
        title: cleanText(meta.title || document.title),
        poster: posters.length ? resolveUrl(posters[posters.length - 1]) : '',
        downloadUrl: qualityList[0].downloadUrl,
        audioUrl: '',
        format: qualityList[0].format,
        host: getHostname(window.location.href),
        pageUrl: window.location.href,
        qualityList: qualityList.map(({ label, downloadUrl, audioUrl, format }) => ({ label, downloadUrl, audioUrl, format }))
      });
    }
  } catch (_) {}
  return results;
}

function collectTwitterVideoBlocks(root, out, depth = 0, visited = new Set()) {
  if (!root || typeof root !== 'object' || depth > 14 || out.length >= 6) return;
  if (visited.has(root)) return;
  visited.add(root);
  if (root.video_info && Array.isArray(root.video_info.variants)) {
    out.push(root);
    return;
  }
  if (Array.isArray(root)) {
    for (let i = 0; i < Math.min(root.length, 40); i += 1) {
      collectTwitterVideoBlocks(root[i], out, depth + 1, visited);
    }
    return;
  }
  const keys = Object.keys(root);
  for (let i = 0; i < Math.min(keys.length, 50); i += 1) {
    collectTwitterVideoBlocks(root[keys[i]], out, depth + 1, visited);
  }
}

function extractTwitterVideos(deps) {
  const { cleanText, resolveUrl, getHostname, detectFormat } = deps;
  const results = [];
  try {
    const captured = deps.getLatestSitePayload('twitter');
    if (!captured || !captured.data) return results;
    const mediaBlocks = [];
    collectTwitterVideoBlocks(captured.data, mediaBlocks);
    if (mediaBlocks.length === 0) return results;

    const tweetTextEl = document.querySelector('article [data-testid="tweetText"]');
    const fallbackTitle = cleanText((tweetTextEl && tweetTextEl.textContent) || document.title);

    for (let idx = 0; idx < mediaBlocks.length; idx += 1) {
      const block = mediaBlocks[idx];
      const variants = Array.isArray(block.video_info && block.video_info.variants) ? block.video_info.variants : [];
      const qualityList = [];
      const seen = new Set();
      const mp4s = variants
        .filter((v) => v && /mp4/i.test(v.content_type || '') && resolveUrl(v.url))
        .sort((a, b) => (Number(b.bitrate) || 0) - (Number(a.bitrate) || 0));
      for (const v of mp4s) {
        const url = resolveUrl(v.url);
        if (!url || seen.has(url)) continue;
        seen.add(url);
        const dimMatch = url.match(/\/(\d{3,4})x(\d{3,4})\//);
        const label = dimMatch
          ? `${Math.min(Number(dimMatch[1]), Number(dimMatch[2]))}p`
          : (v.bitrate ? `${Math.round(Number(v.bitrate) / 1000)} kbps` : 'MP4');
        qualityList.push({ label, downloadUrl: url, audioUrl: '', format: 'MP4' });
      }
      for (const v of variants) {
        if (!v || !/mpegurl/i.test(v.content_type || '')) continue;
        const url = resolveUrl(v.url);
        if (url && !seen.has(url)) {
          seen.add(url);
          qualityList.push({ label: 'Auto (HLS)', downloadUrl: url, audioUrl: '', format: 'HLS' });
        }
      }
      if (qualityList.length > 0) {
        results.push({
          id: `x:${block.id_str || idx}:${qualityList[0].downloadUrl}`,
          title: fallbackTitle || 'X Video',
          poster: resolveUrl(block.media_url_https || ''),
          downloadUrl: qualityList[0].downloadUrl,
          audioUrl: '',
          format: detectFormat(qualityList[0].downloadUrl),
          host: getHostname(window.location.href),
          pageUrl: window.location.href,
          qualityList
        });
      }
    }
  } catch (_) {}
  return results;
}

function findTikTokItemStruct() {
  const rehydration = window.__UNIVERSAL_DATA_FOR_REHYDRATION__ || parseJsonScriptById('__UNIVERSAL_DATA_FOR_REHYDRATION__');
  const scope = rehydration && rehydration.__DEFAULT_SCOPE__;
  if (scope && scope['webapp.video-detail'] && scope['webapp.video-detail'].itemInfo) {
    return scope['webapp.video-detail'].itemInfo.itemStruct || null;
  }
  const sigi = window.SIGI_STATE || parseJsonScriptById('SIGI_STATE');
  if (sigi && sigi.ItemModule && typeof sigi.ItemModule === 'object') {
    const first = Object.values(sigi.ItemModule)[0];
    if (first && first.video) return first;
  }
  const router = window._ROUTER_DATA;
  if (router && router.loaderData && typeof router.loaderData === 'object') {
    for (const val of Object.values(router.loaderData)) {
      const detail = val && val.videoInfoRes && Array.isArray(val.videoInfoRes.item_list) ? val.videoInfoRes.item_list[0] : null;
      if (detail && detail.video) return detail;
    }
  }
  return null;
}

function extractTikTokDouyinVideos(deps) {
  const { cleanText, resolveUrl, getHostname, detectFormat } = deps;
  const results = [];
  try {
    const item = findTikTokItemStruct();
    if (!item || !item.video) return results;
    const vid = item.video;
    const qualityList = [];
    const seen = new Set();

    const addUrl = (raw, label) => {
      const url = resolveUrl(raw);
      if (!url || seen.has(url)) return;
      seen.add(url);
      qualityList.push({ label, downloadUrl: url, audioUrl: '', format: detectFormat(url) });
    };

    const bitrates = Array.isArray(vid.bitrateInfo) ? [...vid.bitrateInfo] : [];
    bitrates.sort((a, b) => (Number(b && b.Bitrate) || 0) - (Number(a && a.Bitrate) || 0));
    for (const b of bitrates) {
      const list = b && b.PlayAddr && Array.isArray(b.PlayAddr.UrlList) ? b.PlayAddr.UrlList : [];
      const rawUrl = list.find((u) => typeof u === 'string' && /^https?:\/\//i.test(u));
      if (!rawUrl) continue;
      const h = Number(b && b.PlayAddr && b.PlayAddr.Height) || 0;
      addUrl(rawUrl, cleanText(h > 0 ? `${h}p` : ((b && b.GearName) || 'MP4'), 24));
    }

    const playAddr = vid.playAddr || vid.play_addr;
    if (typeof playAddr === 'string') addUrl(playAddr, 'MP4');
    else if (playAddr && Array.isArray(playAddr.url_list) && playAddr.url_list[0]) addUrl(playAddr.url_list[0], 'MP4');

    const dlAddr = vid.downloadAddr;
    if (typeof dlAddr === 'string') addUrl(dlAddr, 'Download MP4');

    if (qualityList.length > 0) {
      const cover = typeof vid.cover === 'string'
        ? resolveUrl(vid.cover)
        : resolveUrl(vid.cover && Array.isArray(vid.cover.url_list) ? vid.cover.url_list[0] : '');
      results.push({
        id: `tt:${item.id || item.aweme_id || qualityList[0].downloadUrl}`,
        title: cleanText(item.desc || document.title),
        poster: cover,
        downloadUrl: qualityList[0].downloadUrl,
        audioUrl: '',
        format: qualityList[0].format,
        host: getHostname(window.location.href),
        pageUrl: window.location.href,
        qualityList
      });
    }
  } catch (_) {}
  return results;
}

function extractTwitchVideos(deps) {
  const { cleanText, resolveUrl, getHostname } = deps;
  const results = [];
  try {
    const captured = deps.getLatestSitePayload('twitch');
    if (!captured || !captured.data) return results;
    const payloads = Array.isArray(captured.data) ? captured.data : [captured.data];
    for (const entry of payloads) {
      const clip = entry && entry.data && entry.data.clip;
      if (!clip || !Array.isArray(clip.videoQualities) || clip.videoQualities.length === 0) continue;
      const token = clip.playbackAccessToken || {};
      const sig = typeof token.signature === 'string' ? token.signature : '';
      const tokVal = typeof token.value === 'string' ? token.value : '';
      const qualityList = [];
      const seen = new Set();
      const sorted = [...clip.videoQualities].sort((a, b) => (Number(b && b.quality) || 0) - (Number(a && a.quality) || 0));
      for (const q of sorted) {
        let raw = resolveUrl(q && q.sourceURL);
        if (!raw) continue;
        if (sig && tokVal && !raw.includes('sig=')) {
          const sep = raw.includes('?') ? '&' : '?';
          raw = `${raw}${sep}sig=${encodeURIComponent(sig)}&token=${encodeURIComponent(tokVal)}`;
        }
        if (seen.has(raw)) continue;
        seen.add(raw);
        const fps = Number(q && q.frameRate) >= 50 ? `${Math.round(Number(q.frameRate))}` : '';
        const label = cleanText(q && q.quality ? `${q.quality}p${fps}` : 'MP4', 24);
        qualityList.push({ label, downloadUrl: raw, audioUrl: '', format: 'MP4' });
      }
      if (qualityList.length > 0) {
        results.push({
          id: `twitch:${clip.id || clip.slug || window.location.pathname}`,
          title: cleanText(clip.title || document.title),
          poster: resolveUrl(clip.thumbnailURL || ''),
          downloadUrl: qualityList[0].downloadUrl,
          audioUrl: '',
          format: 'MP4',
          host: getHostname(window.location.href),
          pageUrl: window.location.href,
          qualityList
        });
      }
    }
  } catch (_) {}
  return results;
}

if (typeof module !== 'undefined' && module.exports) {
  module.exports = {
    extractVimeoVideos,
    extractDailymotionVideos,
    extractTwitterVideos,
    extractTikTokDouyinVideos,
    extractTwitchVideos
  };
}
