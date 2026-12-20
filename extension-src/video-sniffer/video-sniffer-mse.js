'use strict';

// Zero-copy MSE (MediaSource / ManagedMediaSource) stream recognition.
// Never copies appendBuffer bytes (0 MB media RAM overhead); correlates
// addSourceBuffer() codec activity with recent bounded network requests
// to recover downloadable manifest or fMP4 stream URLs behind `blob:` players.

const MAX_MSE_EVENTS = 16;
const MAX_NET_RING = 48;
const MAX_IDENTIFIED = 8;
const CORRELATION_WINDOW_MS = 15000;
const CHUNK_PATH_RE = /\/(?:seg|chunk|frag)[-_]?\d+\.(?:m4s|mp4|ts)(?:$|[?#])/i;

function stripRangeQueryParams(rawUrl) {
  try {
    const u = new URL(rawUrl);
    if (!u.searchParams.has('range') && !u.searchParams.has('bytestart') && !u.searchParams.has('byteend')) {
      return rawUrl;
    }
    u.searchParams.delete('range');
    u.searchParams.delete('bytestart');
    u.searchParams.delete('byteend');
    return u.href;
  } catch (_) {
    return rawUrl;
  }
}

function inferMimeRole(mime) {
  const lower = String(mime || '').toLowerCase();
  if (lower.startsWith('video/') || /avc1|hvc1|hev1|vp09|av01/.test(lower)) return 'video';
  if (lower.startsWith('audio/') || /mp4a|opus|ac-3|ec-3/.test(lower)) return 'audio';
  return '';
}

function storeIdentifiedStream(identifiedByUrl, entry, onDiscovered) {
  const existing = identifiedByUrl.get(entry.downloadUrl);
  if (existing) {
    if (!existing.audioUrl && entry.audioUrl) {
      existing.audioUrl = entry.audioUrl;
      if (typeof onDiscovered === 'function') onDiscovered();
    }
    return;
  }
  if (identifiedByUrl.size >= MAX_IDENTIFIED) {
    const oldest = identifiedByUrl.keys().next().value;
    if (oldest) identifiedByUrl.delete(oldest);
  }
  identifiedByUrl.set(entry.downloadUrl, entry);
  if (typeof onDiscovered === 'function') onDiscovered();
}

function correlateMSEState(state, deps) {
  if (!state.mseActive || state.netRing.length === 0) return;
  const now = Date.now();
  const recent = state.netRing.filter((e) => (now - e.at) <= CORRELATION_WINDOW_MS);
  if (recent.length === 0) return;

  for (let i = recent.length - 1; i >= 0; i -= 1) {
    const entry = recent[i];
    if (entry.format === 'HLS' || entry.format === 'DASH') {
      storeIdentifiedStream(
        state.identifiedByUrl,
        { downloadUrl: entry.url, audioUrl: '', format: entry.format, discoveredAt: now },
        deps.onDiscovered
      );
      return;
    }
  }

  let bestVideo = null;
  let bestAudio = null;
  for (let i = recent.length - 1; i >= 0; i -= 1) {
    const entry = recent[i];
    if (CHUNK_PATH_RE.test(entry.url) || /\.m4s(?:$|[?#])/i.test(entry.url)) continue;
    if (/googlevideo\.com\/videoplayback/i.test(entry.url)) continue;
    if (!bestVideo && entry.role === 'video') bestVideo = entry;
    else if (!bestAudio && entry.role === 'audio') bestAudio = entry;
  }
  if (!bestVideo) return;

  const cleanedVideo = stripRangeQueryParams(bestVideo.url);
  const cleanedAudio = bestAudio ? stripRangeQueryParams(bestAudio.url) : '';
  storeIdentifiedStream(
    state.identifiedByUrl,
    {
      downloadUrl: cleanedVideo,
      audioUrl: cleanedAudio,
      format: deps.detectFormat(cleanedVideo, bestVideo.contentType),
      discoveredAt: now
    },
    deps.onDiscovered
  );
}

function installMSEPrototypes(state, deps) {
  const ctors = [
    typeof window !== 'undefined' ? window.MediaSource : null,
    typeof window !== 'undefined' ? window.ManagedMediaSource : null
  ];
  for (const Ctor of ctors) {
    try {
      if (!Ctor || !Ctor.prototype || typeof Ctor.prototype.addSourceBuffer !== 'function') continue;
      if (Ctor.prototype.addSourceBuffer.__wblockMSEHooked) continue;
      const origAdd = Ctor.prototype.addSourceBuffer;
      const wrapped = function wblockAddSourceBuffer(mimeType) {
        try {
          state.mseActive = true;
          state.mseEvents.push({ mimeType: String(mimeType || ''), role: inferMimeRole(mimeType), at: Date.now() });
          if (state.mseEvents.length > MAX_MSE_EVENTS) state.mseEvents.shift();
          correlateMSEState(state, deps);
        } catch (_) {}
        return origAdd.apply(this, arguments);
      };
      wrapped.__wblockMSEHooked = true;
      Ctor.prototype.addSourceBuffer = wrapped;
    } catch (_) {}
  }
}

function createMSERecognizer(deps) {
  const state = { mseEvents: [], netRing: [], identifiedByUrl: new Map(), mseActive: false };
  installMSEPrototypes(state, deps);

  return {
    recordNetworkCandidate(rawUrl, contentType = '') {
      const url = deps.resolveUrl(rawUrl);
      if (!url) return;
      const ct = String(contentType || '').toLowerCase();
      const format = deps.detectFormat(url, ct);
      let role = inferMimeRole(ct);
      if (!role) {
        if (format === 'HLS' || format === 'DASH') role = 'manifest';
        else if (/\.(?:mp4|m4v|mov|webm)(?:$|[?#])/i.test(url)) role = 'video';
        else if (/\.(?:m4a|aac|mp3)(?:$|[?#])/i.test(url)) role = 'audio';
      }
      if (!role) return;
      state.netRing.push({ url, contentType: ct, format, role, at: Date.now() });
      if (state.netRing.length > MAX_NET_RING) state.netRing.shift();
      if (state.mseActive) correlateMSEState(state, deps);
    },

    collectIdentifiedVideos(mediaElements, extractSiteMeta) {
      if (state.identifiedByUrl.size === 0) return [];
      const blobVideoEl = Array.isArray(mediaElements)
        ? mediaElements.find((el) => el && /^blob:/i.test(String(el.currentSrc || (el.getAttribute && el.getAttribute('src')) || '')))
        : null;
      const meta = extractSiteMeta(blobVideoEl || (Array.isArray(mediaElements) ? mediaElements[0] : null));
      const out = [];
      for (const entry of state.identifiedByUrl.values()) {
        out.push({
          id: `mse:${entry.downloadUrl}`,
          title: (meta && meta.title) || (document && document.title) || 'Video',
          poster: (meta && meta.poster) || '',
          posterDataUrl: (meta && meta.posterDataUrl) || '',
          downloadUrl: entry.downloadUrl,
          audioUrl: entry.audioUrl || '',
          format: entry.format || 'MP4',
          host: deps.getHostname(window.location.href),
          pageUrl: window.location.href,
          qualityList: []
        });
      }
      return out;
    },

    reset() {
      state.mseEvents.length = 0;
      state.netRing.length = 0;
      state.identifiedByUrl.clear();
      state.mseActive = false;
    }
  };
}

if (typeof module !== 'undefined' && module.exports) {
  module.exports = { createMSERecognizer };
}
