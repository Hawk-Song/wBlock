'use strict';

// Site-specific structured stream & metadata extractors for the Safari Video Sniffer.
// Top-level pure functions receiving injected utilities keep every function concise & testable.

const {
  extractVimeoVideos,
  extractDailymotionVideos,
  extractTwitterVideos,
  extractTikTokDouyinVideos,
  extractTwitchVideos
} = require('./video-sniffer-social-extractors.js');

const SITE_META_RULES = [
  { hosts: ['weibo.cn', 'weibo.com'], titleSel: '.weibo-main .weibo-text, .detail_wbtext_4CRf9' },
  { hosts: ['douyin.com', 'iesdouyin.com'], titleSel: '[data-e2e="detail-video-info"] h2, .desc .multi-line_text', posterSel: '.video-container img.poster', posterAttr: 'src' },
  { hosts: ['tiktok.com'], titleSel: '[data-e2e="browse-video-desc"], h1' },
  { hosts: ['vimeo.com'], titleSel: 'h1, .clip_info-header h1' },
  { hosts: ['dailymotion.com'], titleSel: 'h1' },
  { hosts: ['twitch.tv'], titleSel: '[data-a-target="stream-title"], h1, h2' },
  { hosts: ['xiaohongshu.com'], titleSel: '#detail-title, .author-desc, .title', posterCssSel: '.video-container .video-banner .img-box' },
  { hosts: ['toutiao.com'], titleSel: '.video-title, h1', posterCssSel: '.xgplayer-poster' },
  { hosts: ['v.qq.com'], titleSel: '.video_title, h1', posterSel: '.txp_poster_img', posterAttr: 'src' },
  { hosts: ['jable.tv'], titleSel: '.video-info .info-header .header-left h4, h4' },
  { hosts: ['91porn.com'], posterSel: '#player_one, video[poster]', posterAttr: 'poster' },
  { hosts: ['instagram.com'], titleSel: 'article h1, [role="dialog"] h1' },
  { hosts: ['facebook.com'], titleSel: '[data-ad-preview="message"], h1' }
];

const BILI_QN_NAMES = {
  127: '8K', 126: 'Dolby', 125: 'HDR', 120: '4K', 116: '1080P 60fps',
  112: '1080P+', 80: '1080P', 64: '720P', 32: '480P', 16: '360P'
};

function resolveYouTubePlayerResponse(deps) {
  let currentVideoId = '';
  try {
    const u = new URL(window.location.href);
    const v = u.searchParams.get('v');
    if (v && /^[A-Za-z0-9_-]{6,20}$/.test(v)) currentVideoId = v;
    else {
      const m = u.pathname.match(/^\/(?:shorts|live|embed)\/([A-Za-z0-9_-]{6,20})/);
      if (m && m[1]) currentVideoId = m[1];
    }
  } catch (_) {}

  const candidates = [];
  const latestYT = deps.getLatestYouTubePlayer();
  if (latestYT && latestYT.response) candidates.push(latestYT.response);
  try {
    const playerEl = document.querySelector('#movie_player, .html5-video-player');
    if (playerEl && typeof playerEl.getPlayerResponse === 'function') {
      const liveResp = playerEl.getPlayerResponse();
      if (liveResp) candidates.push(liveResp);
    }
  } catch (_) {}
  if (window.ytplayer && window.ytplayer.bootstrapPlayerResponse) candidates.push(window.ytplayer.bootstrapPlayerResponse);
  if (window.ytInitialPlayerResponse) candidates.push(window.ytInitialPlayerResponse);

  for (const cand of candidates) {
    if (!cand || !cand.videoDetails || !cand.streamingData) continue;
    const candId = typeof cand.videoDetails.videoId === 'string' ? cand.videoDetails.videoId : '';
    if (currentVideoId && candId && candId !== currentVideoId) continue;
    return cand;
  }
  return null;
}

function extractYouTubeVideos(deps) {
  const { isHttpUrl, cleanText, resolveUrl, getHostname, detectFormat } = deps;
  const results = [];
  try {
    const playerResp = resolveYouTubePlayerResponse(deps);
    if (!playerResp) return results;
    const details = playerResp.videoDetails;
    const streaming = playerResp.streamingData;
    const title = cleanText(details.title || document.title.replace(/\s*-\s*YouTube$/i, ''));
    const thumbs = details.thumbnail && Array.isArray(details.thumbnail.thumbnails) ? details.thumbnail.thumbnails : [];
    const poster = thumbs.length ? resolveUrl(thumbs[thumbs.length - 1].url) : '';
    const qualityList = [];
    const seenLabels = new Set();

    if (isHttpUrl(streaming.hlsManifestUrl)) {
      qualityList.push({ label: 'Auto (HLS)', downloadUrl: streaming.hlsManifestUrl, audioUrl: '', format: 'HLS', height: 9999 });
    }
    if (isHttpUrl(streaming.dashManifestUrl)) {
      qualityList.push({ label: 'Auto (DASH)', downloadUrl: streaming.dashManifestUrl, audioUrl: '', format: 'DASH', height: 9998 });
    }
    for (const fmt of (Array.isArray(streaming.formats) ? streaming.formats : [])) {
      if (!fmt || !isHttpUrl(fmt.url)) continue;
      const label = cleanText(fmt.qualityLabel || (fmt.height ? `${fmt.height}p` : 'MP4'), 32);
      if (seenLabels.has(label)) continue;
      seenLabels.add(label);
      qualityList.push({ label, downloadUrl: fmt.url, audioUrl: '', format: detectFormat(fmt.url, fmt.mimeType), height: Number(fmt.height) || 0 });
    }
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
      qualityList.push({ label, downloadUrl: vid.url, audioUrl: bestAudioUrl, format: 'MP4', height: Number(vid.height) || 0 });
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
        qualityList: qualityList.map(({ label, downloadUrl, audioUrl, format }) => ({ label, downloadUrl, audioUrl, format }))
      });
    }
  } catch (_) {}
  return results;
}

function extractBilibiliVideos(deps) {
  const { cleanText, resolveUrl, getHostname, getLatestBilibiliPlayInfo } = deps;
  const results = [];
  try {
    const currentPath = (window.location && window.location.pathname) || '';
    const latestBili = getLatestBilibiliPlayInfo();
    const info = (latestBili && latestBili.pathname === currentPath ? latestBili.data : null)
      || (window.__playinfo__ && window.__playinfo__.data);
    if (!info) return results;
    const titleEl = document.querySelector('h1.video-title, .ep-info-title, .title-name span');
    const title = cleanText((titleEl && titleEl.textContent) || document.title);
    const posterMeta = document.querySelector('meta[property="og:image"], meta[itemprop="image"]');
    const poster = resolveUrl(posterMeta && posterMeta.getAttribute('content'));
    const qualityList = [];

    if (info.dash && Array.isArray(info.dash.video) && info.dash.video.length > 0) {
      const audios = Array.isArray(info.dash.audio) ? [...info.dash.audio].sort((a, b) => (Number(b.bandwidth) || 0) - (Number(a.bandwidth) || 0)) : [];
      const bestAudio = audios.length ? resolveUrl(audios[0].baseUrl || audios[0].base_url || '') : '';
      // Prefer Apple-native H.264 (codecid 7 / avc1) and HEVC (codecid 12 / hev1) over AV1 (13 / av01)
      // so native AVMutableComposition passthrough muxing succeeds without re-encoding.
      const biliCodecScore = (v) => {
        const c = String((v && v.codecs) || '').toLowerCase();
        const cid = Number(v && v.codecid) || 0;
        if (cid === 7 || c.startsWith('avc')) return 3;
        if (cid === 12 || c.startsWith('hev') || c.startsWith('hvc')) return 2;
        if (cid === 13 || c.startsWith('av01')) return 0;
        return 1;
      };
      const sortedVideos = [...info.dash.video].sort((a, b) => {
        const idDiff = (Number(b.id) || 0) - (Number(a.id) || 0);
        if (idDiff !== 0) return idDiff;
        const codecDiff = biliCodecScore(b) - biliCodecScore(a);
        if (codecDiff !== 0) return codecDiff;
        return (Number(b.bandwidth) || 0) - (Number(a.bandwidth) || 0);
      });
      const seenQ = new Set();
      for (const v of sortedVideos) {
        const vUrl = resolveUrl(v.baseUrl || v.base_url || '');
        if (!vUrl) continue;
        const label = BILI_QN_NAMES[v.id] || (v.height ? `${v.height}p` : `Q${v.id}`);
        if (seenQ.has(label)) continue;
        seenQ.add(label);
        qualityList.push({ label, downloadUrl: vUrl, audioUrl: bestAudio, format: 'MP4' });
      }
    } else if (Array.isArray(info.durl) && info.durl.length > 0) {
      const vUrl = resolveUrl(info.durl[0].url || '');
      if (vUrl) qualityList.push({ label: 'MP4', downloadUrl: vUrl, audioUrl: '', format: 'MP4' });
    }
    if (qualityList.length > 0) {
      results.push({
        id: `bili:${currentPath}`, title: title || 'Bilibili Video', poster,
        downloadUrl: qualityList[0].downloadUrl, audioUrl: qualityList[0].audioUrl || '',
        format: qualityList[0].format, host: getHostname(window.location.href),
        pageUrl: window.location.href, qualityList
      });
    }
  } catch (_) {}
  return results;
}

function extractPornhubVideos(deps) {
  const { isHttpUrl, cleanText, resolveUrl, getHostname } = deps;
  const results = [];
  try {
    const show = window.VIDEO_SHOW;
    const parts = show && show.playerId ? String(show.playerId).split('_') : [];
    if (parts.length < 2) return results;
    const flashvars = window[`flashvars_${parts[1]}`];
    const defs = flashvars && Array.isArray(flashvars.mediaDefinitions) ? flashvars.mediaDefinitions : [];
    const qualityList = [];
    const seen = new Set();
    for (const item of defs) {
      if (!item || !isHttpUrl(item.videoUrl) || (item.format !== 'hls' && item.format !== 'mp4')) continue;
      if (typeof item.quality !== 'string' && typeof item.quality !== 'number') continue;
      const label = `${item.quality}p${item.format === 'hls' ? ' (HLS)' : ''}`;
      if (seen.has(label)) continue;
      seen.add(label);
      qualityList.push({ label, downloadUrl: item.videoUrl, audioUrl: '', format: item.format === 'hls' ? 'HLS' : 'MP4', height: Number(item.quality) || 0 });
    }
    qualityList.sort((a, b) => (b.height || 0) - (a.height || 0));
    if (qualityList.length > 0) {
      results.push({
        id: `ph:${show.vkey || window.location.href}`, title: cleanText(show.videoTitle || document.title),
        poster: resolveUrl(show.videoImage || ''), downloadUrl: qualityList[0].downloadUrl, audioUrl: '',
        format: qualityList[0].format, host: getHostname(window.location.href), pageUrl: window.location.href,
        qualityList: qualityList.map(({ label, downloadUrl, audioUrl, format }) => ({ label, downloadUrl, audioUrl, format }))
      });
    }
  } catch (_) {}
  return results;
}

function extractBaiduVideos(deps) {
  const { cleanText, resolveUrl, getHostname, detectFormat } = deps;
  const results = [];
  try {
    const meta = (window.__PRELOADED_STATE__ && window.__PRELOADED_STATE__.curVideoMeta) || (window.jsonData && window.jsonData.curVideoMeta);
    if (!meta) return results;
    const qualityList = [];
    for (const c of (Array.isArray(meta.clarityUrl) ? meta.clarityUrl : [])) {
      const url = resolveUrl(c && c.url);
      if (url) qualityList.push({ label: cleanText(c.title || c.key || 'MP4', 24), downloadUrl: url, audioUrl: '', format: detectFormat(url) });
    }
    const primaryUrl = resolveUrl(meta.playurl) || (qualityList[0] && qualityList[0].downloadUrl) || '';
    if (primaryUrl) {
      results.push({
        id: `baidu:${meta.id || primaryUrl}`, title: cleanText(meta.title || document.title),
        poster: resolveUrl(meta.poster || ''), downloadUrl: primaryUrl, audioUrl: '',
        format: detectFormat(primaryUrl), host: getHostname(window.location.href),
        pageUrl: window.location.href, qualityList
      });
    }
  } catch (_) {}
  return results;
}

function extractRedditPackagedMedia(el, addCandidate) {
  try {
    const rawJson = el.getAttribute('packaged-media-json');
    if (!rawJson || typeof rawJson !== 'string') return;
    const parsed = JSON.parse(rawJson);
    const perms = parsed && parsed.playbackMp4s && Array.isArray(parsed.playbackMp4s.permutations) ? parsed.playbackMp4s.permutations : [];
    const sorted = [...perms].sort((a, b) => (Number(b?.source?.dimensions?.height) || 0) - (Number(a?.source?.dimensions?.height) || 0));
    for (const perm of sorted) {
      const url = perm?.source?.url;
      const h = Number(perm?.source?.dimensions?.height) || 0;
      if (url) addCandidate(url, h > 0 ? `${h}p` : 'MP4');
    }
    if (typeof parsed?.hlsUrl === 'string' && parsed.hlsUrl) addCandidate(parsed.hlsUrl, 'Auto (HLS)');
  } catch (_) {}
}

function extractSiteTitleAndPoster(videoEl, deps) {
  const { cleanText, resolveUrl, matchUrlInCss, captureVideoFramePoster } = deps;
  const host = (window.location.hostname || '').toLowerCase();
  let title = cleanText(videoEl && videoEl.getAttribute && videoEl.getAttribute('title'));
  let poster = resolveUrl(videoEl && videoEl.getAttribute && (videoEl.getAttribute('poster') || videoEl.getAttribute('data-poster')));

  if (host.includes('twitter.com') || host.includes('x.com')) {
    const tweetText = videoEl && videoEl.closest && videoEl.closest('article')?.querySelector('[data-testid="tweetText"]');
    if (tweetText && tweetText.textContent) title = cleanText(tweetText.textContent);
  } else if (host.includes('reddit.com')) {
    const titleEl = document.querySelector('shreddit-title, h1[slot="title"]');
    if (titleEl) title = cleanText(titleEl.getAttribute('title') || titleEl.textContent || '');
    if (!title && videoEl && typeof videoEl.getAttribute === 'function') title = cleanText(videoEl.getAttribute('post-title') || '');
    if (!poster && videoEl && typeof videoEl.getAttribute === 'function') poster = resolveUrl(videoEl.getAttribute('preview') || '');
  } else if (host.includes('web.telegram.org')) {
    try {
      const src = videoEl && (videoEl.currentSrc || videoEl.getAttribute('src') || '');
      const fnMatch = src ? decodeURIComponent(src).match(/"fileName"\s*:\s*"([^"]+)"/) : null;
      if (fnMatch && fnMatch[1]) title = cleanText(fnMatch[1]);
    } catch (_) {}
  } else {
    for (const rule of SITE_META_RULES) {
      if (!rule.hosts.some((h) => host.includes(h))) continue;
      if (rule.titleSel) {
        const el = document.querySelector(rule.titleSel);
        if (el && el.textContent) title = cleanText(el.textContent);
      }
      if (!poster && rule.posterSel) {
        const pEl = document.querySelector(rule.posterSel);
        if (pEl) poster = resolveUrl(pEl.getAttribute(rule.posterAttr || 'src'));
      }
      if (!poster && rule.posterCssSel) {
        const bg = document.querySelector(rule.posterCssSel);
        if (bg) poster = matchUrlInCss(bg.getAttribute('style') || '');
      }
      break;
    }
  }

  if (!poster) {
    const ogImg = document.querySelector('meta[property="og:image"], meta[name="twitter:image"]');
    if (ogImg) poster = resolveUrl(ogImg.getAttribute('content') || '');
  }
  if (!title) {
    const ogTitle = document.querySelector('meta[property="og:title"]');
    title = cleanText((ogTitle && ogTitle.getAttribute('content')) || document.title || '');
  }
  return { title, poster, posterDataUrl: !poster ? captureVideoFramePoster(videoEl) : '' };
}

function createVideoSiteExtractors(deps) {
  return {
    extractStructuredForHost: (host) => {
      if (host.includes('youtube.com')) return extractYouTubeVideos(deps);
      if (host.includes('bilibili.com')) return extractBilibiliVideos(deps);
      if (host.includes('pornhub.com')) return extractPornhubVideos(deps);
      if (host.includes('baidu.com')) return extractBaiduVideos(deps);
      if (host.includes('vimeo.com')) return extractVimeoVideos(deps);
      if (host.includes('dailymotion.com')) return extractDailymotionVideos(deps);
      if (host.includes('twitter.com') || host.includes('x.com')) return extractTwitterVideos(deps);
      if (host.includes('tiktok.com') || host.includes('douyin.com') || host.includes('iesdouyin.com')) return extractTikTokDouyinVideos(deps);
      if (host.includes('twitch.tv')) return extractTwitchVideos(deps);
      return [];
    },
    extractRedditPackagedMedia,
    extractSiteTitleAndPoster: (videoEl) => extractSiteTitleAndPoster(videoEl, deps)
  };
}

if (typeof module !== 'undefined' && module.exports) {
  module.exports = { createVideoSiteExtractors };
}
