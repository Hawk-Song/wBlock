// Regression tests for the Safari Video Sniffer & Downloader extension integration:
// - video-sniffer-page.js (DOM, fetch/XHR, performance resources, YouTube/Bilibili/Pornhub extractors)
// - video-sniffer.js (Cloudflare bail-out, page-hook injection, URL sanitization, DOM fallback)
// - background.js (dynamic script registration with Cloudflare excludes, 1-IPC startup, multi-frame merge, cleanup, native download handoff)
// - popup.js (Video Downloader UI rendering, quality/folder selection, sniffer toggle, download & open-downloads actions)
//
// Run: node scripts/test_video_sniffer.mjs

import { readFileSync } from "node:fs";
import path from "node:path";
import vm from "node:vm";
import {
  BACKGROUND_FILES,
  createFakeTimers,
  createSuite,
  makeBackgroundHarness,
  makeFakeElement,
  readRepo,
  repoRoot,
  resDir,
  settle,
} from "./helpers/extension-harness.mjs";

const suite = createSuite("Video Sniffer & Downloader extension checks");
const { check } = suite;

function makeExtractorRequire(ctx) {
  const cache = new Map();
  const reqFn = (id) => {
    if (typeof id === "string" && /^\.\/video-sniffer-[a-z-]+\.js$/.test(id)) {
      if (cache.has(id)) return cache.get(id);
      const src = readFileSync(path.join(repoRoot, "extension-src", "video-sniffer", id.slice(2)), "utf8");
      const mod = { exports: {} };
      const fn = vm.runInContext(`(function(module, exports, require){ ${src}\n return module.exports; })`, ctx);
      const out = fn(mod, mod.exports, reqFn);
      cache.set(id, out);
      return out;
    }
    throw new Error(`Unexpected require: ${id}`);
  };
  return reqFn;
}

const PAGE_SNIFFER_FILES = [
  ["extension-src/video-sniffer/video-sniffer-page.js", path.join(repoRoot, "extension-src", "video-sniffer", "video-sniffer-page.js")],
  ["Resources/video-sniffer-page.js", path.join(resDir, "video-sniffer-page.js")],
];

const CONTENT_SNIFFER_FILES = [
  ["extension-src/video-sniffer/video-sniffer.js", path.join(repoRoot, "extension-src", "video-sniffer", "video-sniffer.js")],
  ["Resources/video-sniffer.js", path.join(resDir, "video-sniffer.js")],
];

function makeFakeVideoNode({ src = "", currentSrc = "", poster = "", title = "", sources = [] } = {}) {
  const attrs = new Map();
  if (src) attrs.set("src", src);
  if (poster) attrs.set("poster", poster);
  if (title) attrs.set("title", title);
  const sourceEls = sources.map((s) => ({
    getAttribute: (name) => (name === "src" ? s.src : name === "type" ? (s.type || "") : null),
  }));
  return {
    tagName: "VIDEO",
    currentSrc,
    src,
    poster,
    getAttribute: (name) => (attrs.has(name) ? attrs.get(name) : null),
    querySelector: (sel) => (sel === "source" ? (sourceEls[0] || null) : null),
    querySelectorAll: (sel) => (sel === "source" ? sourceEls : []),
  };
}

function runPageSniffer(source, {
  href = "https://example.com/watch/demo",
  title = "Demo Page Title",
  videos = [],
  perfEntries = [],
  extras = {},
  onRun = null,
} = {}) {
  const urlObj = new URL(href);
  const posted = [];
  const listeners = new Map();
  const timers = createFakeTimers();

  class FakeXHR {
    open(method, url) {
      this._url = url;
    }
    addEventListener(type, fn) {
      if (type === "load") this._onLoad = fn;
    }
    getResponseHeader() { return ""; }
    send() {}
  }

  const sandbox = {
    console: { log() {}, warn() {}, error() {}, info() {} },
    URL,
    URLSearchParams,
    Map,
    Set,
    Array,
    Object,
    String,
    Number,
    Boolean,
    RegExp,
    JSON,
    Promise,
    Date: timers.Date,
    setTimeout: timers.setTimeout,
    clearTimeout: timers.clearTimeout,
    XMLHttpRequest: FakeXHR,
    fetch: async () => ({
      ok: true,
      url: "",
      headers: { get: () => "" },
    }),
    performance: {
      getEntriesByType: (type) => (type === "resource" ? perfEntries : []),
    },
    location: {
      href: urlObj.href,
      hostname: urlObj.hostname,
      pathname: urlObj.pathname,
      protocol: urlObj.protocol,
      origin: urlObj.origin,
    },
    document: {
      title,
      readyState: "complete",
      documentElement: {},
      body: {},
      querySelector: (sel) => (sel && sel.includes("video") ? (videos[0] || null) : null),
      querySelectorAll: (sel) => (sel && sel.includes("video") ? videos : []),
      addEventListener() {},
      removeEventListener() {},
    },
    postMessage(msg) {
      posted.push(msg);
    },
    addEventListener(type, fn) {
      if (!listeners.has(type)) listeners.set(type, []);
      listeners.get(type).push(fn);
    },
    removeEventListener() {},
    ...extras,
  };
  sandbox.window = sandbox;
  sandbox.self = sandbox;
  sandbox.top = sandbox;
  sandbox.globalThis = sandbox;

  const ctx = vm.createContext(sandbox);
  sandbox.require = makeExtractorRequire(ctx);
  vm.runInContext(source, ctx);
  timers.advance(500);
  if (onRun) {
    onRun(sandbox, timers);
    timers.advance(500);
  }
  const latest = posted.filter((m) => m && m.__wblockVideoSniffer === true && m.type === "videos").pop();
  return { posted, videos: latest ? latest.videos : [], sandbox };
}

// 1. video-sniffer-page.js: DOM + fetch/XHR + performance + site extractors
for (const [label, filePath] of PAGE_SNIFFER_FILES) {
  const source = readFileSync(filePath, "utf8");

  // 1a. Generic DOM <video>, fetch .m3u8, XHR .mp4, performance resource, and noise filtering
  {
    const domVideo = makeFakeVideoNode({
      src: "/media/clip.mp4",
      poster: "/thumbs/clip.jpg",
      title: "Sample Clip",
    });
    const res = runPageSniffer(source, {
      href: "https://media.example.org/watch/1",
      title: "Media Example",
      videos: [domVideo],
      perfEntries: [
        { name: "https://cdn.example.org/hls/perf-stream.m3u8?token=1" },
        { name: "https://cdn.example.org/hls/seg_001.ts" },
        { name: "https://cdn.example.org/subtitles/en.vtt" },
        { name: "https://cdn.example.org/thumbs/frame.jpg" },
      ],
      onRun: (sb) => {
        sb.fetch("https://cdn.example.org/live/master.m3u8");
        sb.fetch("https://cdn.example.org/live/chunk_12.ts");
        const xhr = new sb.XMLHttpRequest();
        xhr.open("GET", "https://cdn.example.org/files/xhr-video.mp4");
        xhr.send();
      },
    });
    const urls = res.videos.map((v) => v.downloadUrl);
    check(
      `[${label}] detects DOM MP4, fetch HLS, XHR MP4, and performance HLS while ignoring .ts/.vtt/.jpg noise`,
      urls.includes("https://media.example.org/media/clip.mp4")
        && urls.includes("https://cdn.example.org/live/master.m3u8")
        && urls.includes("https://cdn.example.org/files/xhr-video.mp4")
        && urls.includes("https://cdn.example.org/hls/perf-stream.m3u8?token=1")
        && !urls.some((u) => u.endsWith(".ts") || u.endsWith(".vtt") || u.endsWith(".jpg")),
      `got urls: ${JSON.stringify(urls)}`,
    );
  }

  // 1b. YouTube ytInitialPlayerResponse extractor (muxed + adaptive video/audio pair)
  {
    const ytRes = runPageSniffer(source, {
      href: "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
      title: "YouTube Test",
      extras: {
        ytInitialPlayerResponse: {
          videoDetails: {
            videoId: "dQw4w9WgXcQ",
            title: "Test YouTube Video",
            thumbnail: { thumbnails: [{ url: "https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg" }] },
          },
          streamingData: {
            formats: [
              { qualityLabel: "720p", mimeType: 'video/mp4; codecs="avc1.64001F, mp4a.40.2"', url: "https://rr1.googlevideo.com/videoplayback?itag=22" },
            ],
            adaptiveFormats: [
              { qualityLabel: "1080p", mimeType: 'video/mp4; codecs="avc1.640028"', url: "https://rr1.googlevideo.com/videoplayback?itag=137" },
              { mimeType: 'audio/mp4; codecs="mp4a.40.2"', bitrate: 128000, url: "https://rr1.googlevideo.com/videoplayback?itag=140" },
            ],
          },
        },
      },
    });
    const ytVideo = ytRes.videos.find((v) => v.title === "Test YouTube Video");
    const q1080 = ytVideo?.qualityList?.find((q) => q.label === "1080p");
    const q720 = ytVideo?.qualityList?.find((q) => q.label === "720p");
    check(
      `[${label}] YouTube extractor pairs 1080p adaptive video with M4A audio and keeps 720p muxed`,
      !!ytVideo
        && ytVideo.poster === "https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg"
        && q1080?.downloadUrl === "https://rr1.googlevideo.com/videoplayback?itag=137"
        && q1080?.audioUrl === "https://rr1.googlevideo.com/videoplayback?itag=140"
        && q720?.downloadUrl === "https://rr1.googlevideo.com/videoplayback?itag=22"
        && !q720?.audioUrl,
      `got ytVideo: ${JSON.stringify(ytVideo)}`,
    );
  }

  // 1c. Bilibili __playinfo__ DASH extractor
  {
    const biliRes = runPageSniffer(source, {
      href: "https://www.bilibili.com/video/BV1xx411c7mD",
      title: "Bilibili Clip - bilibili",
      extras: {
        __playinfo__: {
          data: {
            dash: {
              video: [
                { id: 80, height: 1080, codecid: 13, codecs: "av01.0.08M.08", baseUrl: "https://upos.bilivideo.com/v1080_av1.m4s" },
                { id: 80, height: 1080, codecid: 7, codecs: "avc1.640028", baseUrl: "https://upos.bilivideo.com/v1080.m4s" },
                { id: 64, height: 720, codecid: 7, codecs: "avc1.64001F", baseUrl: "https://upos.bilivideo.com/v720.m4s" },
              ],
              audio: [
                { id: 30280, bandwidth: 192000, baseUrl: "https://upos.bilivideo.com/a192.m4s" },
              ],
            },
          },
        },
      },
    });
    const biliVideo = biliRes.videos[0];
    check(
      `[${label}] Bilibili extractor prefers Apple-native H.264 over AV1 and pairs DASH top audio`,
      !!biliVideo
        && biliVideo.downloadUrl === "https://upos.bilivideo.com/v1080.m4s"
        && biliVideo.audioUrl === "https://upos.bilivideo.com/a192.m4s"
        && biliVideo.qualityList.length >= 2,
      `got biliVideo: ${JSON.stringify(biliVideo)}`,
    );
  }

  // 1c2. MPEG-DASH (.mpd) network & content-type detection while filtering .m4s segments
  {
    const dashRes = runPageSniffer(source, {
      href: "https://stream.example.com/watch/dash-demo",
      title: "DASH Stream Demo",
      perfEntries: [
        { name: "https://cdn.example.com/dash/seg-001.m4s" },
        { name: "https://cdn.example.com/dash/manifest.mpd?token=xyz" },
      ],
      onRun: (ctx) => {
        ctx.fetch("https://cdn.example.com/dash/alt_stream", { method: "GET" });
        ctx.fetch("https://cdn.example.com/dash/alt.mpd");
      },
    });
    const mpdItem = dashRes.videos.find((v) => v.downloadUrl.includes("manifest.mpd"));
    const altItem = dashRes.videos.find((v) => v.downloadUrl.includes("alt.mpd"));
    const leakedM4S = dashRes.videos.some((v) => v.downloadUrl.includes(".m4s"));
    check(
      `[${label}] detects MPEG-DASH (.mpd) streams as DASH while ignoring .m4s segment noise`,
      !!mpdItem && mpdItem.format === "DASH" && !!altItem && altItem.format === "DASH" && !leakedM4S,
      `got videos: ${JSON.stringify(dashRes.videos)}`,
    );
  }

  // 1c3. MSE zero-copy stream correlation (blob: video + MediaSource.addSourceBuffer + ranged fMP4 fetch)
  {
    class FakeMediaSource {
      addSourceBuffer(mime) { return { mime }; }
    }
    const mseRes = runPageSniffer(source, {
      href: "https://player.example.com/mse-demo",
      title: "MSE Stream Title",
      videos: [makeFakeVideoNode({ currentSrc: "blob:https://player.example.com/0000-1111" })],
      extras: { MediaSource: FakeMediaSource },
      onRun: (ctx) => {
        const ms = new ctx.MediaSource();
        ms.addSourceBuffer('video/mp4; codecs="avc1.640028"');
        ms.addSourceBuffer('audio/mp4; codecs="mp4a.40.2"');
        ctx.fetch("https://cdn.example.com/mse/video_track.mp4?range=0-65535");
        ctx.fetch("https://cdn.example.com/mse/audio_track.m4a?range=0-16384");
      },
    });
    const mseItem = mseRes.videos.find((v) => v.downloadUrl === "https://cdn.example.com/mse/video_track.mp4");
    check(
      `[${label}] correlates MSE addSourceBuffer with ranged video/audio URLs without byte copying`,
      !!mseItem && mseItem.audioUrl === "https://cdn.example.com/mse/audio_track.m4a",
      `got mse videos: ${JSON.stringify(mseRes.videos)}`,
    );
  }

  // 1d. Pornhub VIDEO_SHOW + flashvars extractor
  {
    const phRes = runPageSniffer(source, {
      href: "https://www.pornhub.com/view_video.php?viewkey=ph123456",
      title: "PH Test",
      extras: {
        VIDEO_SHOW: {
          playerId: "player_123456",
          vkey: "ph123456",
          videoTitle: "PH Sample Title",
          videoImage: "https://ci.phncdn.com/poster.jpg",
        },
        flashvars_123456: {
          video_title: "PH Sample Title",
          image_url: "https://ci.phncdn.com/poster.jpg",
          mediaDefinitions: [
            { format: "hls", quality: "1080", videoUrl: "https://ev-h.phncdn.com/hls/1080p.m3u8" },
            { format: "mp4", quality: "720", videoUrl: "https://ev.phncdn.com/mp4/720p.mp4" },
          ],
        },
      },
    });
    const phVideo = phRes.videos.find((v) => v.title === "PH Sample Title");
    check(
      `[${label}] Pornhub extractor reads VIDEO_SHOW and flashvars mediaDefinitions`,
      !!phVideo
        && phVideo.poster === "https://ci.phncdn.com/poster.jpg"
        && phVideo.qualityList.some((q) => q.downloadUrl === "https://ev-h.phncdn.com/hls/1080p.m3u8" && q.format === "HLS")
        && phVideo.qualityList.some((q) => q.downloadUrl === "https://ev.phncdn.com/mp4/720p.mp4"),
      `got phVideo: ${JSON.stringify(phVideo)}`,
    );
  }

  // 1e. Reddit packaged-media-json parser + Shadow DOM <video> discovery + Canvas poster fallback
  {
    const redditJson = JSON.stringify({
      hlsUrl: "https://v.redd.it/abc123/HLSPlaylist.m3u8",
      playbackMp4s: {
        permutations: [
          { source: { url: "https://v.redd.it/abc123/DASH_480.mp4", dimensions: { width: 854, height: 480 } } },
          { source: { url: "https://v.redd.it/abc123/DASH_1080.mp4", dimensions: { width: 1920, height: 1080 } } },
        ],
      },
    });
    const shredditPlayer = {
      tagName: "SHREDDIT-PLAYER",
      getAttribute: (name) => {
        if (name === "packaged-media-json") return redditJson;
        if (name === "post-title") return "Reddit Demo Clip";
        if (name === "preview") return "https://preview.redd.it/thumb.jpg";
        return null;
      },
      querySelectorAll: () => [],
    };
    const shadowVideo = {
      ...makeFakeVideoNode({ src: "https://cdn.example.org/shadow-clip.mp4", title: "Shadow Clip" }),
      readyState: 3,
      videoWidth: 640,
      videoHeight: 360,
    };
    const shadowHost = {
      shadowRoot: {
        querySelectorAll: (sel) => (sel && sel.includes("video") ? [shadowVideo] : []),
      },
    };
    const sampleDataUrl = "data:image/jpeg;base64,/9j/4AAQSkZJRgABAQAAAQABAAD/";
    const res = runPageSniffer(source, {
      href: "https://www.reddit.com/r/swift/comments/xyz/demo/",
      title: "Reddit Thread",
      videos: [shredditPlayer],
      extras: {
        document: {
          title: "Reddit Thread",
          readyState: "complete",
          documentElement: {},
          body: {},
          createElement: (tag) => {
            if (tag !== "canvas") return {};
            return {
              width: 0,
              height: 0,
              getContext: () => ({ drawImage() {} }),
              toDataURL: () => sampleDataUrl,
            };
          },
          querySelector: (sel) => (sel && sel.includes("video") ? shredditPlayer : null),
          querySelectorAll: (sel) => {
            if (sel === "*") return [shadowHost];
            if (sel && sel.includes("video")) return [shredditPlayer];
            return [];
          },
          addEventListener() {},
          removeEventListener() {},
        },
      },
    });
    const redditVid = res.videos.find((v) => v.title === "Reddit Demo Clip");
    const shadowVid = res.videos.find((v) => v.downloadUrl === "https://cdn.example.org/shadow-clip.mp4");
    check(
      `[${label}] parses Reddit packaged-media-json qualities, traverses Shadow DOM videos, and captures canvas poster`,
      !!redditVid
        && redditVid.downloadUrl === "https://v.redd.it/abc123/DASH_1080.mp4"
        && redditVid.poster === "https://preview.redd.it/thumb.jpg"
        && redditVid.qualityList.some((q) => q.label === "1080p")
        && redditVid.qualityList.some((q) => q.downloadUrl === "https://v.redd.it/abc123/HLSPlaylist.m3u8" && q.format === "HLS")
        && !!shadowVid
        && shadowVid.posterDataUrl === sampleDataUrl,
      `videos=${JSON.stringify(res.videos)}`,
    );
  }

  // 1f. YouTube SPA navigation ignores stale ytInitialPlayerResponse and picks up fresh /youtubei/v1/player response
  {
    const freshPayload = {
      videoDetails: {
        videoId: "NEWVIDEO123",
        title: "Fresh SPA Video",
        thumbnail: { thumbnails: [{ url: "https://i.ytimg.com/vi/NEWVIDEO123/hqdefault.jpg" }] },
      },
      streamingData: {
        formats: [
          { qualityLabel: "720p", mimeType: 'video/mp4; codecs="avc1.64001F"', url: "https://rr2.googlevideo.com/videoplayback?id=new720" },
        ],
      },
    };
    const posted = [];
    const timers = createFakeTimers();
    const sb = {
      console: { log() {}, warn() {}, error() {}, info() {} },
      URL, URLSearchParams, Map, Set, Array, Object, String, Number, Boolean, RegExp, JSON, Promise,
      Date: timers.Date,
      setTimeout: timers.setTimeout,
      clearTimeout: timers.clearTimeout,
      XMLHttpRequest: class { open() {} addEventListener() {} getResponseHeader() { return ""; } send() {} },
      fetch: async (url) => ({
        ok: true,
        url,
        headers: { get: () => "application/json" },
        clone: () => ({ json: async () => freshPayload }),
      }),
      performance: { getEntriesByType: () => [] },
      location: {
        href: "https://www.youtube.com/watch?v=NEWVIDEO123",
        hostname: "www.youtube.com",
        pathname: "/watch",
        protocol: "https:",
        origin: "https://www.youtube.com",
      },
      ytInitialPlayerResponse: {
        videoDetails: { videoId: "OLDVIDEO999", title: "Stale Old Video" },
        streamingData: {
          formats: [{ qualityLabel: "720p", mimeType: "video/mp4", url: "https://rr1.googlevideo.com/videoplayback?id=old720" }],
        },
      },
      document: {
        title: "Fresh SPA Video - YouTube",
        readyState: "complete",
        documentElement: {},
        body: {},
        querySelector: () => null,
        querySelectorAll: () => [],
        addEventListener() {},
        removeEventListener() {},
      },
      postMessage(msg) { posted.push(msg); },
      addEventListener() {},
      removeEventListener() {},
    };
    sb.window = sb; sb.self = sb; sb.top = sb; sb.globalThis = sb;
    const ytCtx = vm.createContext(sb);
    sb.require = makeExtractorRequire(ytCtx);
    vm.runInContext(source, ytCtx);
    timers.advance(300);
    const beforeApi = posted.filter((m) => m && m.__wblockVideoSniffer === true && m.type === "videos").pop();
    const staleRejected = !(beforeApi?.videos || []).some((v) => v.title === "Stale Old Video");

    await sb.fetch("https://www.youtube.com/youtubei/v1/player?prettyPrint=false");
    await settle(20);
    timers.advance(300);
    const afterApi = posted.filter((m) => m && m.__wblockVideoSniffer === true && m.type === "videos").pop();
    const freshFound = (afterApi?.videos || []).find((v) => v.title === "Fresh SPA Video");
    check(
      `[${label}] YouTube ignores stale ytInitialPlayerResponse on SPA video mismatch and captures /youtubei/v1/player`,
      staleRejected && !!freshFound && freshFound.downloadUrl === "https://rr2.googlevideo.com/videoplayback?id=new720",
      `staleRejected=${staleRejected} afterApi=${JSON.stringify(afterApi?.videos)}`,
    );
  }
}

// 2. video-sniffer.js: Cloudflare bail-out, page hook injection, URL sanitization
for (const [label, filePath] of CONTENT_SNIFFER_FILES) {
  const source = readFileSync(filePath, "utf8");

  const runContentSniffer = async ({ href, domVideos = [] }) => {
    const u = new URL(href);
    const messages = [];
    const windowListeners = new Map();
    const runtimeListeners = [];
    const timers = createFakeTimers();

    const sb = {
      console: { log() {}, warn() {}, error() {}, info() {} },
      URL,
      Map,
      Set,
      Array,
      Object,
      String,
      Number,
      Boolean,
      JSON,
      Promise,
      Date: timers.Date,
      setTimeout: timers.setTimeout,
      clearTimeout: timers.clearTimeout,
      location: { href: u.href, hostname: u.hostname, pathname: u.pathname, protocol: u.protocol },
      document: {
        title: "Test Video Page",
        readyState: "complete",
        documentElement: { appendChild() {}, removeChild() {} },
        body: { appendChild() {}, removeChild() {} },
        querySelector: () => null,
        querySelectorAll: (sel) => (sel && sel.includes("video") ? domVideos : []),
        addEventListener() {},
        removeEventListener() {},
      },
      addEventListener(type, fn) {
        if (!windowListeners.has(type)) windowListeners.set(type, []);
        windowListeners.get(type).push(fn);
      },
      removeEventListener() {},
      postMessage() {},
      browser: {
        runtime: {
          sendMessage: (msg) => {
            messages.push(msg);
            if (msg.action === "wblock:sniffer:getPageConfig") {
              return Promise.resolve({ ok: true, enabled: true, longPressEnabled: false });
            }
            return Promise.resolve({ ok: true });
          },
          onMessage: { addListener: (fn) => runtimeListeners.push(fn) },
        },
      },
    };
    sb.window = sb;
    sb.self = sb;
    sb.top = sb;
    sb.globalThis = sb;

    const ctx = vm.createContext(sb);
    vm.runInContext(source, ctx);
    await settle(15);
    return { messages, windowListeners, runtimeListeners, win: vm.runInContext("window", ctx) };
  };

  const cf = await runContentSniffer({ href: "https://challenges.cloudflare.com/cdn-cgi/challenge-platform/h/b" });
  check(`[${label}] skips Cloudflare challenge frames completely`, cf.messages.length === 0);

  const normal = await runContentSniffer({
    href: "https://watch.example.com/v/42",
    domVideos: [makeFakeVideoNode({ src: "https://cdn.example.com/fallback.mp4", title: "Fallback DOM" })],
  });
  const msgHandlers = normal.windowListeners.get("message") || [];
  for (const fn of msgHandlers) {
    fn({
      source: normal.win,
      data: {
        __wblockVideoSniffer: true,
        type: "videos",
        videos: [
          { title: "Bad JS", downloadUrl: "javascript:alert(1)", format: "MP4" },
          { title: "Bad Blob", downloadUrl: "blob:https://watch.example.com/123", format: "MP4" },
          {
            title: "Good Stream",
            downloadUrl: "https://cdn.example.com/master.m3u8",
            poster: "javascript:evil()",
            format: "HLS",
            qualityList: [
              { label: "1080p", downloadUrl: "https://cdn.example.com/1080.m3u8", format: "HLS" },
              { label: "Bad", downloadUrl: "data:text/plain,evil", format: "MP4" },
            ],
          },
        ],
      },
    });
  }
  await settle(15);
  const eagerInjectMsg = normal.messages.find((m) => m.action === "wblock:sniffer:injectPageHook");
  const reportMsg = normal.messages.filter((m) => m.action === "wblock:sniffer:reportVideos").pop();
  const good = reportMsg?.videos?.find((v) => v.downloadUrl === "https://cdn.example.com/master.m3u8");
  const fallback = reportMsg?.videos?.find((v) => v.downloadUrl === "https://cdn.example.com/fallback.mp4");
  check(
    `[${label}] avoids eager per-frame injectPageHook IPC, strips non-HTTP URLs, and merges isolated DOM fallback`,
    !eagerInjectMsg
      && !!good
      && good.poster === ""
      && good.qualityList.length === 1
      && !reportMsg.videos.some((v) => v.downloadUrl.startsWith("javascript:") || v.downloadUrl.startsWith("blob:"))
      && !!fallback,
    `eagerInject=${!!eagerInjectMsg} reportMsg: ${JSON.stringify(reportMsg)}`,
  );

  // When MAIN hook hasn't announced readiness, scanNow triggers on-demand fallback injection.
  const fallbackEnv = await runContentSniffer({ href: "https://watch.example.com/v/fallback" });
  const fallbackScanResp = await new Promise((resolve) => {
    for (const fn of fallbackEnv.runtimeListeners) fn({ type: "wblock:sniffer:scanNow" }, {}, resolve);
  });
  await settle(10);
  check(
    `[${label}] requests on-demand MAIN hook injection on scanNow when static MAIN script is absent`,
    fallbackScanResp?.ok === true && fallbackEnv.messages.some((m) => m.action === "wblock:sniffer:injectPageHook"),
    `messages: ${JSON.stringify(fallbackEnv.messages)}`,
  );

  // PiP toggle and page auth cookie/UA handoff on explicit request
  let pipModeSet = "";
  const pipVideo = {
    ...makeFakeVideoNode({ src: "https://cdn.example.com/pip.mp4" }),
    paused: false,
    ended: false,
    readyState: 3,
    webkitPresentationMode: "inline",
    webkitSetPresentationMode(mode) { pipModeSet = mode; },
    getBoundingClientRect: () => ({ width: 640, height: 360, left: 0, top: 0, right: 640, bottom: 360 }),
  };
  const pipEnv = await runContentSniffer({
    href: "https://watch.example.com/v/pip",
    domVideos: [pipVideo],
  });
  pipEnv.win.document.cookie = "sid=abc123; theme=dark";
  pipEnv.win.navigator = { userAgent: "SafariTest/17.0" };
  let pipResp = null;
  let authResp = null;
  for (const fn of pipEnv.runtimeListeners) {
    fn({ type: "wblock:sniffer:togglePiP" }, {}, (r) => { pipResp = r; });
    fn({ type: "wblock:sniffer:getPageAuth" }, {}, (r) => { authResp = r; });
  }
  await settle(15);
  check(
    `[${label}] handles togglePiP via Safari presentation mode and returns cookie/UA only on getPageAuth`,
    pipResp?.ok === true
      && pipResp?.active === true
      && pipModeSet === "picture-in-picture"
      && authResp?.ok === true
      && authResp?.cookie === "sid=abc123; theme=dark"
      && authResp?.userAgent === "SafariTest/17.0",
    `pipResp=${JSON.stringify(pipResp)} pipModeSet=${pipModeSet} authResp=${JSON.stringify(authResp)}`,
  );
}

// 3. background.js: dynamic registration, startup 1-IPC budget, multi-frame merge, tab cleanup, native download handoff
for (const [label, filePath] of BACKGROUND_FILES) {
  const nativeCalls = [];
  const h = makeBackgroundHarness({
    source: readFileSync(filePath, "utf8"),
    withWebRequest: true,
    tabsGet: (id) => ({ id, url: "https://stream.example.com/watch/1" }),
    nativeHandler: (msg) => {
      nativeCalls.push(msg);
      if (msg.action === "getExtensionStartupState") {
        return {
          ok: true,
          globalPrivacyControl: { enabled: false },
          noAutoplay: { active: false },
          removeParamDNR: { ok: true, version: "1", rules: [], totalRules: 0, hasMore: false },
          blockedCountDNR: { ok: true, enabled: false, version: "1", rules: [], totalRules: 0, hasMore: false },
          dynamicScripts: { ok: true, userScriptsActive: false, zapperActive: false, zapperHosts: [], zapperPaused: false, hasAnyZapperHostState: false },
          videoSniffer: { enabled: true, longPressEnabled: false },
        };
      }
      if (msg.action === "enqueueVideoDownload") {
        return { ok: true, opened: false, appUrl: "wblockapp://download-video?payload=abc" };
      }
      if (msg.action === "openApp") {
        return { ok: true };
      }
      return { ok: true };
    },
  });
  await settle(30);

  const snifferReg = h.getRegistered().find((s) => s.id === "wblock-video-sniffer");
  const snifferPageReg = h.getRegistered().find((s) => s.id === "wblock-video-sniffer-page");
  const startupNativeActions = nativeCalls.map((c) => c.action);
  check(
    `[${label}] registers wblock-video-sniffer & static MAIN wblock-video-sniffer-page on startup with Cloudflare excludes and zero extra video IPCs`,
    !!snifferReg
      && snifferReg.excludeMatches?.includes("*://challenges.cloudflare.com/*")
      && snifferReg.excludeMatches?.includes("*://*/cdn-cgi/challenge*")
      && !!snifferPageReg
      && snifferPageReg.world === "MAIN"
      && snifferPageReg.excludeMatches?.includes("*://challenges.cloudflare.com/*")
      && startupNativeActions.includes("getExtensionStartupState")
      && !startupNativeActions.includes("getVideoSnifferState"),
    `reg=${JSON.stringify(snifferReg)} pageReg=${JSON.stringify(snifferPageReg)} nativeActions=${JSON.stringify(startupNativeActions)}`,
  );

  // Frame 0 + Frame 2 report different videos for tab 55; non-HTTP URLs are filtered out
  await h.onMessage(
    {
      action: "wblock:sniffer:reportVideos",
      pageUrl: "https://stream.example.com/watch/1",
      videos: [
        { title: "Main Video", downloadUrl: "https://cdn.example.com/main.mp4", format: "MP4" },
        { title: "Blocked", downloadUrl: "javascript:alert(1)", format: "MP4" },
      ],
    },
    { tab: { id: 55, url: "https://stream.example.com/watch/1" }, frameId: 0 },
  );
  await h.onMessage(
    {
      action: "wblock:sniffer:reportVideos",
      pageUrl: "https://player.example.com/embed/9",
      videos: [
        { title: "Embedded HLS", downloadUrl: "https://cdn.example.com/embed.m3u8", format: "HLS" },
      ],
    },
    { tab: { id: 55, url: "https://stream.example.com/watch/1" }, frameId: 2 },
  );

  const merged = await h.onMessage({ action: "wblock:sniffer:getVideos", tabId: 55 }, { tab: { id: 55 } });
  check(
    `[${label}] merges detected videos across frames and strips invalid schemes`,
    merged?.ok === true
      && merged.videos.length === 2
      && merged.videos.some((v) => v.downloadUrl === "https://cdn.example.com/main.mp4")
      && merged.videos.some((v) => v.downloadUrl === "https://cdn.example.com/embed.m3u8"),
    `merged: ${JSON.stringify(merged)}`,
  );

  // Download handoff from page sends enqueueVideoDownload native message with sanitized cookie/UA
  nativeCalls.length = 0;
  const dlResp = await h.onMessage(
    {
      action: "wblock:sniffer:downloadFromPage",
      video: {
        title: "Embedded HLS",
        downloadUrl: "https://cdn.example.com/embed.m3u8",
        referer: "https://stream.example.com/watch/1",
        cookie: "session=tok123\r\nEvil: 1",
        userAgent: "SafariTest/17.0",
      },
    },
    { tab: { id: 55, url: "https://stream.example.com/watch/1" }, frameId: 0 },
  );
  const enqueueCall = nativeCalls.find((c) => c.action === "enqueueVideoDownload");
  check(
    `[${label}] forwards downloadFromPage to native enqueueVideoDownload with sanitized cookie and UA`,
    dlResp?.ok === true
      && enqueueCall?.downloadUrl === "https://cdn.example.com/embed.m3u8"
      && enqueueCall?.cookie === "session=tok123 Evil: 1"
      && enqueueCall?.userAgent === "SafariTest/17.0",
    `dlResp=${JSON.stringify(dlResp)} calls=${JSON.stringify(nativeCalls)}`,
  );

  // Tab navigation & removal clear cached sniffed videos
  h.events.onTabUpdated.emit(55, { url: "https://stream.example.com/watch/2" }, { id: 55, url: "https://stream.example.com/watch/2" });
  const afterNav = await h.onMessage({ action: "wblock:sniffer:getVideos", tabId: 55 }, { tab: { id: 55 } });
  await h.onMessage(
    {
      action: "wblock:sniffer:reportVideos",
      pageUrl: "https://stream.example.com/watch/2",
      videos: [{ title: "Second", downloadUrl: "https://cdn.example.com/2.mp4", format: "MP4" }],
    },
    { tab: { id: 55, url: "https://stream.example.com/watch/2" }, frameId: 0 },
  );
  h.events.onTabRemoved.emit(55);
  const afterClose = await h.onMessage({ action: "wblock:sniffer:getVideos", tabId: 55 }, { tab: { id: 55 } });
  check(
    `[${label}] clears sniffed video cache on tab URL navigation and tab close`,
    afterNav.videos.length === 0 && afterClose.videos.length === 0,
    `afterNav=${afterNav.videos.length} afterClose=${afterClose.videos.length}`,
  );

  // Optional read-only webRequest.onHeadersReceived detects Worker/subresource DASH & HLS while ignoring Cloudflare & .m4s
  h.events.onWebRequestHeaders.emit({
    tabId: 88,
    url: "https://cdn.example.com/worker/manifest.mpd",
    documentUrl: "https://stream.example.com/watch/88",
    responseHeaders: [{ name: "Content-Type", value: "application/dash+xml" }],
  });
  h.events.onWebRequestHeaders.emit({
    tabId: 88,
    url: "https://cdn.example.com/worker/seg-001.m4s",
    documentUrl: "https://stream.example.com/watch/88",
    responseHeaders: [{ name: "Content-Type", value: "video/mp4" }],
  });
  h.events.onWebRequestHeaders.emit({
    tabId: 88,
    url: "https://challenges.cloudflare.com/cdn-cgi/challenge-platform/stream.m3u8",
    documentUrl: "https://challenges.cloudflare.com/",
    responseHeaders: [{ name: "Content-Type", value: "application/vnd.apple.mpegurl" }],
  });
  const wrResp = await h.onMessage({ action: "wblock:sniffer:getVideos", tabId: 88 }, { tab: { id: 88 } });
  check(
    `[${label}] read-only webRequest detects DASH/HLS headers while skipping .m4s noise and Cloudflare challenges`,
    wrResp?.videos?.length === 1
      && wrResp.videos[0].downloadUrl === "https://cdn.example.com/worker/manifest.mpd"
      && wrResp.videos[0].format === "DASH",
    `wrResp=${JSON.stringify(wrResp)}`,
  );
}

// 4. popup.js: Video Downloader section rendering, sniffer toggle, quality/folder select, download & open Downloads
{
  const rawPopup = readRepo("wBlock Scripts (iOS)", "Resources", "pages", "popup", "popup.js");
  const instrumentedPopup = rawPopup.replace(
    "const load = refreshUi();",
    "const load = globalThis.__popupLoadPromise = refreshUi();",
  );

  const POPUP_IDS = [
    "blocking-status", "enable-toggle", "site-enabled-toggle", "userscripts-site-toggle", "error",
    "filter-update-status", "no-autoplay-enabled-toggle", "no-autoplay-site-row", "no-autoplay-site-toggle",
    "autoplay-override-meta", "autoplay-override-text", "autoplay-override-reset", "filter-lists-section",
    "filter-lists-toggle", "filter-lists-panel", "filter-lists-count", "filter-lists-mode-label",
    "filter-lists-mode", "filter-lists-list", "filter-lists-empty", "cosmetic-site-row", "cosmetic-site-toggle",
    "cosmetic-override-meta", "cosmetic-override-text", "cosmetic-override-reset", "site-overrides-footer",
    "site-overrides-summary", "open-site-overrides", "paused-prompt", "paused-prompt-message",
    "paused-prompt-title", "resume-blocking", "site-host", "update-filters", "userscript-commands",
    "userscripts-count", "userscripts-empty", "userscripts-list", "userscripts-panel", "userscripts-section",
    "userscripts-toggle", "popup-body", "zapper-activate", "zapper-clear", "zapper-count",
    "zapper-enabled-toggle", "zapper-rules", "zapper-rules-panel", "zapper-rules-toggle",
    "videos-section", "videos-toggle", "videos-count", "video-sniffer-toggle", "videos-panel",
    "videos-list", "videos-empty", "video-longpress-row", "video-longpress-toggle", "videos-rescan",
    "open-video-downloads",
  ];
  const INPUT_IDS = new Set([
    "enable-toggle", "no-autoplay-enabled-toggle", "no-autoplay-site-toggle", "cosmetic-site-toggle",
    "userscripts-toggle", "zapper-enabled-toggle", "video-sniffer-toggle", "video-longpress-toggle",
  ]);
  const BUTTON_IDS = new Set([
    "resume-blocking", "update-filters", "zapper-activate", "zapper-clear", "zapper-rules-toggle",
    "filter-lists-toggle", "filter-lists-mode", "cosmetic-override-reset", "autoplay-override-reset",
    "open-site-overrides", "videos-toggle", "videos-rescan", "open-video-downloads",
  ]);
  const HIDDEN_IDS = new Set([
    "userscripts-panel", "zapper-rules-panel", "filter-lists-panel", "cosmetic-override-meta",
    "cosmetic-override-reset", "autoplay-override-meta", "autoplay-override-reset",
    "site-overrides-footer", "videos-panel", "videos-list", "video-longpress-row",
  ]);

  const timers = createFakeTimers();
  const elements = new Map();
  const getEl = (id) => {
    if (!elements.has(id)) elements.set(id, makeFakeElement("div", id));
    return elements.get(id);
  };
  for (const id of POPUP_IDS) {
    const tag = INPUT_IDS.has(id) ? "input" : BUTTON_IDS.has(id) ? "button" : "div";
    const el = makeFakeElement(tag, id);
    if (HIDDEN_IDS.has(id)) el.hidden = true;
    elements.set(id, el);
  }

  const nativeRelayed = [];
  const docListeners = new Map();
  const folderDefaultId = "00000000-0000-4000-8000-000000000001";
  const folderSavedId = "11111111-1111-4111-8111-111111111111";

  const sandbox = {
    console, URL, URLSearchParams, Promise, Array, Boolean, Error, Map, Number, Object, RegExp, Set, String,
    Date: timers.Date,
    setTimeout: timers.setTimeout,
    clearTimeout: timers.clearTimeout,
    requestAnimationFrame: (fn) => fn(),
    CSS: { supports: () => false },
    matchMedia: () => ({ matches: true, addEventListener() {}, removeEventListener() {} }),
    close() {},
    navigator: { userAgent: "Mac", platform: "MacIntel", maxTouchPoints: 0, clipboard: { writeText: async () => {} } },
    innerWidth: 400,
    innerHeight: 640,
    location: { search: "", href: "safari-web-extension://test/pages/popup/popup.html" },
    getComputedStyle: () => ({ transitionDuration: "0s" }),
    addEventListener() {},
    document: {
      hidden: false,
      activeElement: null,
      body: makeFakeElement("body"),
      documentElement: makeFakeElement("html"),
      scrollingElement: makeFakeElement("html"),
      getElementById: getEl,
      createElement: (tag) => makeFakeElement(tag),
      querySelector: (sel) => (sel === ".popup-body" ? elements.get("popup-body") : null),
      querySelectorAll: () => [],
      addEventListener(type, fn) {
        if (!docListeners.has(type)) docListeners.set(type, []);
        docListeners.get(type).push(fn);
      },
    },
    browser: {
      i18n: { getMessage: () => "" },
      runtime: {
        getPlatformInfo: async () => ({ os: "mac" }),
        sendMessage: async (msg) => {
          if (msg.action === "wblock:popup:nativeMessage") {
            const inner = msg.message || {};
            nativeRelayed.push(inner);
            if (inner.action === "getPopupState") {
              return {
                ok: true,
                response: {
                  ok: true,
                  pauseState: { paused: false, filtersPaused: false, userScriptsPaused: false, elementZapperPaused: false, resumeAvailable: false },
                  siteState: { disabled: false, whitelisted: false, allDisabled: false },
                  siteFilterLists: { ok: true, categories: [], lists: [] },
                  zapperState: { ok: true, rules: [], disabled: false },
                  noAutoplayState: { enabled: false, siteAllowed: false, globalEnabled: false, overrideState: "none" },
                  cosmeticState: { ok: true, enabled: true, globalEnabled: true, overrideState: "none" },
                  pageUserScripts: { siteDisabled: false, userScripts: [] },
                  videoSnifferState: {
                    enabled: true,
                    longPressEnabled: false,
                    defaultFolderId: folderSavedId,
                    folders: [
                      { id: folderDefaultId, name: "Downloads", isDefault: true, selected: false },
                      { id: folderSavedId, name: "Tutorials", isDefault: false, selected: true },
                    ],
                  },
                },
              };
            }
            if (inner.action === "enqueueVideoDownload") {
              return { ok: true, response: { ok: true, opened: true, appUrl: "wblockapp://download-video?payload=xyz" } };
            }
            return { ok: true, response: { ok: true } };
          }
          if (msg.action === "wblock:sniffer:getVideos") {
            return {
              ok: true,
              videos: [
                {
                  id: "yt-1",
                  title: "Swift Concurrency Deep Dive",
                  poster: "https://cdn.example.com/poster.jpg",
                  downloadUrl: "https://cdn.example.com/1080p.mp4",
                  audioUrl: "https://cdn.example.com/audio.m4a",
                  format: "MP4",
                  host: "video.example.com",
                  pageUrl: "https://video.example.com/watch/1",
                  referer: "https://video.example.com/watch/1",
                  qualityList: [
                    { label: "1080p", downloadUrl: "https://cdn.example.com/1080p.mp4", audioUrl: "https://cdn.example.com/audio.m4a", format: "MP4" },
                    { label: "720p", downloadUrl: "https://cdn.example.com/720p.m3u8", audioUrl: "", format: "HLS" },
                  ],
                },
              ],
            };
          }
          if (msg.action === "wblock:userscript:getCommands") {
            return { ok: true, commands: [] };
          }
          return { ok: true };
        },
      },
      tabs: {
        query: async () => [{ id: 10, active: true, url: "https://video.example.com/watch/1" }],
        get: async () => ({ id: 10, active: true, url: "https://video.example.com/watch/1" }),
        sendMessage: async (tabId, msg) => {
          if (msg?.type === "wblock:pageSupportProbe") {
            return { ok: true, host: "video.example.com", protocol: "https:", visible: true, hasFocus: true };
          }
          if (msg?.type === "wblock:sniffer:getPageAuth") {
            return { ok: true, cookie: "sid=popup-cookie", userAgent: "PopupUA/1.0" };
          }
          return { ok: true };
        },
        reload: async () => {},
        update: async () => {},
        onActivated: { addListener() {} },
        onUpdated: { addListener() {} },
      },
      storage: {
        local: {
          get: async () => ({}),
          set: async () => {},
          remove: async () => {},
        },
      },
    },
  };
  sandbox.window = sandbox;
  sandbox.globalThis = sandbox;

  const ctx = vm.createContext(sandbox);
  vm.runInContext(instrumentedPopup, ctx);
  for (const fn of docListeners.get("DOMContentLoaded") || []) fn();
  let popupDone = false;
  sandbox.__popupLoadPromise.finally(() => { popupDone = true; });
  await settle(25);
  for (let i = 0; i < 20 && !popupDone; i += 1) {
    await timers.advance(100);
    await settle(10);
  }
  await sandbox.__popupLoadPromise;
  await settle(25);

  const countText = elements.get("videos-count").textContent;
  const listEl = elements.get("videos-list");
  const findButtons = (node, out = []) => {
    if (!node) return out;
    if (node.tagName === "BUTTON") out.push(node);
    for (const c of node.children || []) findButtons(c, out);
    return out;
  };
  const findSelects = (node, out = []) => {
    if (!node) return out;
    if (node.tagName === "SELECT") out.push(node);
    for (const c of node.children || []) findSelects(c, out);
    return out;
  };
  const cardButtons = findButtons(listEl);
  const cardSelects = findSelects(listEl);
  const downloadBtn = cardButtons.find((b) => String(b.className || "").includes("video-download-btn"));
  const pipBtn = cardButtons.find((b) => String(b.className || "").includes("video-pip-btn"));

  check(
    "[popup.js] renders detected video count, quality selector, folder selector, PiP button, and Download button",
    countText === "1" && listEl.hidden === false && cardSelects.length === 2 && !!downloadBtn && !!pipBtn,
    `count=${countText} hidden=${listEl.hidden} selects=${cardSelects.length} buttons=${cardButtons.length}`,
  );

  // Switch quality to 720p (index 1) and click Download
  if (cardSelects[0] && downloadBtn) {
    cardSelects[0].value = "1";
    cardSelects[0].dispatchEvent({ type: "change" });
    downloadBtn.dispatchEvent({ type: "click" });
    await settle(20);
  }
  const enqueuePopupCall = nativeRelayed.find((m) => m.action === "enqueueVideoDownload");
  check(
    "[popup.js] Download button sends selected quality URL, clears stale audioUrl, passes folder ID, and forwards page cookie/UA",
    enqueuePopupCall?.downloadUrl === "https://cdn.example.com/720p.m3u8"
      && enqueuePopupCall?.qualityLabel === "720p"
      && !enqueuePopupCall?.audioUrl
      && enqueuePopupCall?.folderId === folderSavedId
      && enqueuePopupCall?.cookie === "sid=popup-cookie"
      && enqueuePopupCall?.userAgent === "PopupUA/1.0",
    `enqueuePopupCall=${JSON.stringify(enqueuePopupCall)}`,
  );

  // Toggle video sniffer off
  const snifferToggle = elements.get("video-sniffer-toggle");
  snifferToggle.checked = false;
  snifferToggle.dispatchEvent({ type: "change" });
  await settle(20);
  const toggleCall = nativeRelayed.find((m) => m.action === "setVideoSnifferEnabled");
  check(
    "[popup.js] toggling Video Downloader switch sends setVideoSnifferEnabled",
    toggleCall?.enabled === false,
    `toggleCall=${JSON.stringify(toggleCall)}`,
  );

  // Click Open Downloads
  elements.get("open-video-downloads").dispatchEvent({ type: "click" });
  await settle(20);
  const openDownloadsCall = nativeRelayed.find((m) => m.action === "openApp" && m.destination === "downloads");
  check(
    "[popup.js] Open Downloads link sends openApp with destination=downloads",
    !!openDownloadsCall,
    `openDownloadsCall=${JSON.stringify(openDownloadsCall)}`,
  );
}

suite.finish();
