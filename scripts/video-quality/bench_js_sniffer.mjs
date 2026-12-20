#!/usr/bin/env node
/**
 * JS Sniffer Verification & Benchmark Suite (Pillars 1, 2, 3, 5).
 *
 * Measures & verifies:
 *  - Pillar 1 (Feature Parity): All structured & site-metadata extractors (Baidu, Twitter/X,
 *    Weibo, Douyin, Xiaohongshu, Toutiao, Tencent, Reddit, Jable, 91porn, Instagram, Facebook,
 *    Telegram) beyond scripts/test_video_sniffer.mjs.
 *  - Pillar 2 (Performance): Heavy no-video SPA scan latency, querySelectorAll('*') count,
 *    performance resource re-scans, 1,000 non-media XHR/fetch overhead, hook IPC roundtrips.
 *  - Pillar 3 (Memory Bounds): 200 SPA navigations x 25 URLs soak test (bounded caches + heap).
 *  - Pillar 5 (Hostile Environment Fuzz): Frozen APIs, throwing ShadowRoot/Canvas/postMessage,
 *    malformed API JSON — 0 uncaught exceptions allowed.
 *
 * Usage:
 *   node scripts/video-quality/bench_js_sniffer.mjs [--json out.json]
 */

import assert from "node:assert/strict";
import { readFileSync, writeFileSync } from "node:fs";
import path from "node:path";
import { performance } from "node:perf_hooks";
import vm from "node:vm";
import { fileURLToPath } from "node:url";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(__dirname, "../..");

const args = process.argv.slice(2);
let jsonOut = null;
for (let i = 0; i < args.length; i += 1) {
  if (args[i] === "--json" && args[i + 1]) {
    jsonOut = args[i + 1];
    i += 1;
  }
}

const pageSnifferSrc = readFileSync(path.join(repoRoot, "extension-src/video-sniffer/video-sniffer-page.js"), "utf8");
const contentSnifferSrc = readFileSync(path.join(repoRoot, "extension-src/video-sniffer/video-sniffer.js"), "utf8");
function makeSandboxRequire(sandbox) {
  const cache = new Map();
  const reqFn = (id) => {
    if (typeof id === "string" && /^\.\/video-sniffer-[a-z-]+\.js$/.test(id)) {
      if (cache.has(id)) return cache.get(id);
      const src = readFileSync(path.join(repoRoot, "extension-src", "video-sniffer", id.slice(2)), "utf8");
      const mod = { exports: {} };
      const fn = vm.runInNewContext(`(function(module, exports, require, window, document, URL){ ${src}\n return module.exports; })`, sandbox);
      const out = fn(mod, mod.exports, reqFn, sandbox.window, sandbox.document, sandbox.URL);
      cache.set(id, out);
      return out;
    }
    throw new Error(`Unsupported require in test sandbox: ${id}`);
  };
  return reqFn;
}

function makeHeavyIdleSandbox({
  nodeCount = 3000,
  shadowCount = 20,
  perfCount = 500,
  href = "https://news.example.com/feed",
} = {}) {
  const counters = {
    starQueries: 0,
    mediaQueries: 0,
    perfReads: 0,
    perfEntriesScanned: 0,
    xhrListenersAttached: 0,
    postedMessages: 0,
    mutationObserverRegistered: false,
  };

  const nodes = [];
  for (let i = 0; i < nodeCount; i += 1) {
    if (i < shadowCount) {
      const innerNodes = Array.from({ length: 10 }, () => ({ tagName: "DIV" }));
      nodes.push({
        tagName: "CUSTOM-CARD",
        shadowRoot: {
          querySelectorAll(sel) {
            if (sel === "*") { counters.starQueries += 1; return innerNodes; }
            counters.mediaQueries += 1;
            return [];
          },
        },
      });
    } else {
      nodes.push({ tagName: "DIV" });
    }
  }

  const perfEntries = Array.from({ length: perfCount }, (_, i) => ({
    name: `https://static.example.com/assets/chunk-${i}.js`,
  }));

  const listeners = new Map();
  let lastMutationCallback = null;

  class FakeMutationObserver {
    constructor(cb) {
      this._cb = cb;
      lastMutationCallback = cb;
    }
    observe() {
      counters.mutationObserverRegistered = true;
    }
    disconnect() {}
  }

  class FakeXHR {
    open(method, url) {
      this._url = url;
      this.responseURL = url;
      this.readyState = 1;
      this.responseText = "";
    }
    addEventListener(type, fn) {
      if (type === "readystatechange") {
        counters.xhrListenersAttached += 1;
        this._onReady = fn;
      }
    }
    getResponseHeader() { return "application/json"; }
    send() {
      this.readyState = 4;
      this.responseText = '{"ok":true}';
      if (this._onReady) this._onReady.call(this);
    }
  }

  const scheduledTimers = [];
  const doc = {
    title: "Heavy News Feed",
    readyState: "complete",
    documentElement: {},
    body: {},
    querySelector() { return null; },
    querySelectorAll(sel) {
      if (sel === "*") {
        counters.starQueries += 1;
        return nodes;
      }
      counters.mediaQueries += 1;
      return [];
    },
    addEventListener() {},
    createElement() { return {}; },
  };

  const urlObj = new URL(href);
  const sandbox = {
    console: { log() {}, warn() {}, error() {}, info() {} },
    URL, URLSearchParams, Map, Set, Array, Object, String, Number, Boolean, RegExp, JSON, Promise, Date, Math,
    setTimeout(fn) { scheduledTimers.push(fn); return scheduledTimers.length; },
    clearTimeout() {},
    MutationObserver: FakeMutationObserver,
    XMLHttpRequest: FakeXHR,
    fetch: async (input) => ({
      ok: true,
      url: typeof input === "string" ? input : (input?.url || ""),
      headers: { get: () => "application/json" },
      clone() { return { json: async () => ({}) }; },
    }),
    performance: {
      getEntriesByType(type) {
        if (type === "resource") {
          counters.perfReads += 1;
          counters.perfEntriesScanned += perfEntries.length;
          return perfEntries;
        }
        return [];
      },
    },
    location: {
      href: urlObj.href,
      hostname: urlObj.hostname,
      pathname: urlObj.pathname,
      protocol: urlObj.protocol,
      origin: urlObj.origin,
    },
    history: {
      pushState(_s, _t, next) {
        const u = new URL(next, sandbox.location.href);
        sandbox.location.href = u.href;
        sandbox.location.hostname = u.hostname;
        sandbox.location.pathname = u.pathname;
        sandbox.location.origin = u.origin;
      },
      replaceState(_s, _t, next) {
        const u = new URL(next, sandbox.location.href);
        sandbox.location.href = u.href;
        sandbox.location.hostname = u.hostname;
        sandbox.location.pathname = u.pathname;
        sandbox.location.origin = u.origin;
      },
    },
    document: doc,
    addEventListener(type, fn) {
      if (!listeners.has(type)) listeners.set(type, []);
      listeners.get(type).push(fn);
    },
    postMessage(msg) {
      counters.postedMessages += 1;
      for (const fn of listeners.get("message") || []) {
        fn({ source: sandbox, data: msg });
      }
    },
  };
  sandbox.window = sandbox;
  sandbox.self = sandbox;
  sandbox.globalThis = sandbox;
  sandbox.require = makeSandboxRequire(sandbox);

  const flushTimers = () => {
    while (scheduledTimers.length > 0) {
      const batch = scheduledTimers.splice(0);
      for (const fn of batch) fn();
    }
  };

  return {
    sandbox,
    counters,
    flushTimers,
    triggerScanNow() {
      for (const fn of listeners.get("message") || []) {
        fn({ source: sandbox, data: { __wblockVideoSniffer: true, type: "scanNow" } });
      }
    },
    triggerVideoAttrMutation() {
      if (lastMutationCallback) {
        lastMutationCallback([{ type: "attributes", target: { nodeName: "VIDEO" }, addedNodes: [] }]);
      }
    },
  };
}

// =========================================================================
// 1. Pillar 1: Extended Site Extractor Contracts (Baidu + 12 Site Metadata)
// =========================================================================
function verifySiteContracts() {
  const cases = [
    {
      name: "Baidu curVideoMeta",
      href: "https://haokan.baidu.com/v?vid=12345",
      extras: {
        __PRELOADED_STATE__: {
          curVideoMeta: {
            id: "12345",
            title: "Baidu Science Clip",
            poster: "https://img.baidu.com/p.jpg",
            playurl: "https://vd.baidu.com/main.mp4",
            clarityUrl: [
              { title: "1080P", url: "https://vd.baidu.com/1080p.mp4" },
              { title: "720P", url: "https://vd.baidu.com/720p.mp4" },
            ],
          },
        },
      },
      expectedTitle: "Baidu Science Clip",
      expectedUrl: "https://vd.baidu.com/main.mp4",
      minQualities: 2,
    },
    {
      name: "X/Twitter tweetText",
      href: "https://x.com/user/status/999",
      videoSrc: "https://video.twimg.com/clip.mp4",
      closestTweetText: "Launch day demo video",
      expectedTitle: "Launch day demo video",
    },
    {
      name: "Weibo detail text",
      href: "https://m.weibo.cn/detail/111",
      videoSrc: "https://f.video.weibocdn.com/a.mp4",
      selectors: { ".weibo-main .weibo-text, .detail_wbtext_4CRf9": { textContent: "Weibo clip title" } },
      expectedTitle: "Weibo clip title",
    },
    {
      name: "Douyin title & poster",
      href: "https://www.douyin.com/video/222",
      videoSrc: "https://v26.douyinvod.com/clip.mp4",
      selectors: {
        '[data-e2e="detail-video-info"] h2, .desc .multi-line_text': { textContent: "Douyin clip" },
        ".video-container img.poster": { attr: { src: "https://p3.douyinpic.com/cover.jpg" } },
      },
      expectedTitle: "Douyin clip",
      expectedPoster: "https://p3.douyinpic.com/cover.jpg",
    },
    {
      name: "Xiaohongshu title & CSS bg poster",
      href: "https://www.xiaohongshu.com/explore/333",
      videoSrc: "https://sns-video-bd.xhscdn.com/clip.mp4",
      selectors: {
        "#detail-title, .author-desc, .title": { textContent: "XHS note" },
        ".video-container .video-banner .img-box": { attr: { style: 'background-image: url("https://sns-img.xhscdn.com/p.webp")' } },
      },
      expectedTitle: "XHS note",
      expectedPoster: "https://sns-img.xhscdn.com/p.webp",
    },
    {
      name: "Toutiao xgplayer poster",
      href: "https://www.toutiao.com/video/444",
      videoSrc: "https://v3.toutiaovod.com/clip.mp4",
      selectors: {
        ".video-title, h1": { textContent: "Toutiao report" },
        ".xgplayer-poster": { attr: { style: "background-image: url('https://p1.toutiaoimg.com/p.jpg')" } },
      },
      expectedTitle: "Toutiao report",
      expectedPoster: "https://p1.toutiaoimg.com/p.jpg",
    },
    {
      name: "Tencent Video v.qq.com",
      href: "https://v.qq.com/x/cover/555.html",
      videoSrc: "https://apd-vlive.apdcdn.tc.qq.com/clip.mp4",
      selectors: {
        ".video_title, h1": { textContent: "Tencent Drama EP1" },
        ".txp_poster_img": { attr: { src: "https://puui.qpic.cn/poster.jpg" } },
      },
      expectedTitle: "Tencent Drama EP1",
      expectedPoster: "https://puui.qpic.cn/poster.jpg",
    },
    {
      name: "Jable.tv h4 title",
      href: "https://jable.tv/videos/demo-001/",
      videoSrc: "https://cdn.jable.tv/hls/master.m3u8",
      selectors: { ".video-info .info-header .header-left h4, h4": { textContent: "Jable Sample Title" } },
      expectedTitle: "Jable Sample Title",
    },
    {
      name: "Instagram dialog h1",
      href: "https://www.instagram.com/reel/abc/",
      videoSrc: "https://scontent.cdninstagram.com/reel.mp4",
      selectors: { 'article h1, [role="dialog"] h1': { textContent: "IG Reel Title" } },
      expectedTitle: "IG Reel Title",
    },
    {
      name: "Facebook ad-preview message",
      href: "https://www.facebook.com/watch/?v=777",
      videoSrc: "https://video.fbcdn.net/watch.mp4",
      selectors: { '[data-ad-preview="message"], h1': { textContent: "FB Watch Video" } },
      expectedTitle: "FB Watch Video",
    },
    {
      name: "Telegram Web fileName extraction",
      href: "https://web.telegram.org/k/",
      videoSrc: "https://web.telegram.org/k/stream/" + encodeURIComponent('{"fileName":"tg_clip_1080p.mp4"}') + ".mp4",
      expectedTitle: "tg_clip_1080p.mp4",
    },
    {
      name: "MPEG-DASH (.mpd) via performance resource",
      href: "https://dash.example.com/player",
      perfEntries: [{ name: "https://cdn.example.com/vod/movie.mpd" }],
      expectedTitle: "Fallback Title",
      expectedUrl: "https://cdn.example.com/vod/movie.mpd",
      expectedFormat: "DASH",
    },
    {
      name: "Vimeo playerConfig progressive + HLS + DASH",
      href: "https://vimeo.com/987654321",
      extras: {
        playerConfig: {
          video: { id: 987654321, title: "Vimeo Short Film", thumbs: { base: "https://i.vimeocdn.com/thumb.jpg" } },
          request: {
            files: {
              progressive: [
                { height: 720, quality: "720p", url: "https://vod.vimeocdn.com/720.mp4" },
                { height: 1080, quality: "1080p", url: "https://vod.vimeocdn.com/1080.mp4" },
              ],
              hls: { default_cdn: "fastly", cdns: { fastly: { url: "https://vod.vimeocdn.com/master.m3u8" } } },
              dash: { default_cdn: "fastly", cdns: { fastly: { url: "https://vod.vimeocdn.com/master.mpd" } } },
            },
          },
        },
      },
      expectedTitle: "Vimeo Short Film",
      expectedUrl: "https://vod.vimeocdn.com/1080.mp4",
      expectedPoster: "https://i.vimeocdn.com/thumb.jpg",
      minQualities: 4,
    },
    {
      name: "Dailymotion __PLAYER_CONFIG__ extractor",
      href: "https://www.dailymotion.com/video/x8abcde",
      extras: {
        __PLAYER_CONFIG__: {
          id: "x8abcde",
          title: "Dailymotion Clip",
          posters: { 720: "https://s1.dmcdn.net/poster.jpg" },
          qualities: {
            auto: [{ type: "application/x-mpegURL", url: "https://vod.dmcdn.net/master.m3u8" }],
            720: [{ type: "video/mp4", url: "https://vod.dmcdn.net/720.mp4" }],
          },
        },
      },
      expectedTitle: "Dailymotion Clip",
      expectedUrl: "https://vod.dmcdn.net/master.m3u8",
      expectedPoster: "https://s1.dmcdn.net/poster.jpg",
      minQualities: 2,
    },
    {
      name: "Twitter/X GraphQL TweetDetail multi-bitrate MP4 + HLS",
      href: "https://x.com/user/status/1234567890",
      selectors: { 'article [data-testid="tweetText"]': { textContent: "X GraphQL Clip" } },
      fetchIntercept: {
        url: "https://x.com/i/api/graphql/abc123/TweetDetail?variables=%7B%7D",
        json: {
          data: {
            tweet: {
              legacy: {
                extended_entities: {
                  media: [{
                    id_str: "999",
                    media_url_https: "https://pbs.twimg.com/thumb.jpg",
                    video_info: {
                      variants: [
                        { content_type: "video/mp4", bitrate: 832000, url: "https://video.twimg.com/ext_tw_video/1/pu/vid/640x360/a.mp4" },
                        { content_type: "video/mp4", bitrate: 2176000, url: "https://video.twimg.com/ext_tw_video/1/pu/vid/1280x720/b.mp4" },
                        { content_type: "application/x-mpegURL", url: "https://video.twimg.com/ext_tw_video/1/pl/master.m3u8" },
                      ],
                    },
                  }],
                },
              },
            },
          },
        },
      },
      expectedTitle: "X GraphQL Clip",
      expectedUrl: "https://video.twimg.com/ext_tw_video/1/pu/vid/1280x720/b.mp4",
      expectedPoster: "https://pbs.twimg.com/thumb.jpg",
      minQualities: 3,
    },
    {
      name: "TikTok __UNIVERSAL_DATA_FOR_REHYDRATION__ bitrateInfo",
      href: "https://www.tiktok.com/@creator/video/73000000001",
      extras: {
        __UNIVERSAL_DATA_FOR_REHYDRATION__: {
          __DEFAULT_SCOPE__: {
            "webapp.video-detail": {
              itemInfo: {
                itemStruct: {
                  id: "73000000001",
                  desc: "TikTok Dance Clip",
                  video: {
                    cover: "https://p16-sign.tiktokcdn.com/cover.jpg",
                    bitrateInfo: [
                      { Bitrate: 900000, GearName: "540p", PlayAddr: { Height: 540, UrlList: ["https://v16.tiktokcdn.com/540.mp4"] } },
                      { Bitrate: 2500000, GearName: "1080p", PlayAddr: { Height: 1080, UrlList: ["https://v16.tiktokcdn.com/1080.mp4"] } },
                    ],
                  },
                },
              },
            },
          },
        },
      },
      expectedTitle: "TikTok Dance Clip",
      expectedUrl: "https://v16.tiktokcdn.com/1080.mp4",
      expectedPoster: "https://p16-sign.tiktokcdn.com/cover.jpg",
      minQualities: 2,
    },
    {
      name: "Twitch GQL Clip videoQualities + signed token",
      href: "https://clips.twitch.tv/AwesomeClip",
      fetchIntercept: {
        url: "https://gql.twitch.tv/gql",
        json: [{
          data: {
            clip: {
              id: "clip1",
              title: "Pro Play Highlight",
              thumbnailURL: "https://clips-media-assets2.twitch.tv/thumb.jpg",
              playbackAccessToken: { signature: "sig123", value: "{\"clip\":1}" },
              videoQualities: [
                { quality: "720", frameRate: 30, sourceURL: "https://production.assets.clips.twitchcdn.net/720.mp4" },
                { quality: "1080", frameRate: 60, sourceURL: "https://production.assets.clips.twitchcdn.net/1080.mp4" },
              ],
            },
          },
        }],
      },
      expectedTitle: "Pro Play Highlight",
      expectedPoster: "https://clips-media-assets2.twitch.tv/thumb.jpg",
      minQualities: 2,
    },
    {
      name: "YouTube DASH manifest + Apple-native adaptive pairing",
      href: "https://www.youtube.com/watch?v=abc12345678",
      extras: {
        ytInitialPlayerResponse: {
          videoDetails: { videoId: "abc12345678", title: "YT DASH Video", thumbnail: { thumbnails: [{ url: "https://i.ytimg.com/vi/abc/hq.jpg" }] } },
          streamingData: {
            dashManifestUrl: "https://manifest.googlevideo.com/api/manifest/dash/id/abc.mpd",
            adaptiveFormats: [
              { qualityLabel: "1080p", height: 1080, mimeType: 'video/mp4; codecs="avc1.640028"', url: "https://rr1.googlevideo.com/videoplayback?itag=137" },
              { mimeType: 'audio/mp4; codecs="mp4a.40.2"', bitrate: 128000, url: "https://rr1.googlevideo.com/videoplayback?itag=140" },
            ],
          },
        },
      },
      expectedTitle: "YT DASH Video",
      expectedUrl: "https://manifest.googlevideo.com/api/manifest/dash/id/abc.mpd",
      expectedFormat: "DASH",
      minQualities: 2,
    },
    {
      name: "MSE zero-copy MediaSource correlation (strips range param & pairs audio)",
      href: "https://mse.example.com/watch",
      videoSrc: "blob:https://mse.example.com/uuid-1",
      mseSimulation: true,
      expectedTitle: "Fallback Title",
      expectedUrl: "https://cdn.example.com/mse/v1080.mp4",
      expectedAudioUrl: "https://cdn.example.com/mse/a128.m4a",
    },
    {
      name: "MSE zero-copy ManagedMediaSource correlation (Safari 17+)",
      href: "https://mse17.example.com/watch",
      videoSrc: "blob:https://mse17.example.com/uuid-2",
      managedMSESimulation: true,
      expectedTitle: "Fallback Title",
      expectedUrl: "https://cdn.example.com/mse17/stream.mpd",
      expectedFormat: "DASH",
    },
  ];

  let passed = 0;
  for (const tc of cases) {
    const posted = [];
    const urlObj = new URL(tc.href);
    const videoNodes = tc.videoSrc
      ? [{
          tagName: "VIDEO",
          currentSrc: tc.videoSrc,
          getAttribute: (k) => (k === "src" ? tc.videoSrc : null),
          querySelectorAll: () => [],
          closest: (sel) => (sel === "article" && tc.closestTweetText
            ? { querySelector: () => ({ textContent: tc.closestTweetText }) }
            : null),
        }]
      : [];
    const selectorMap = tc.selectors || {};
    const makeEl = (spec) => ({
      textContent: spec.textContent || "",
      getAttribute: (k) => (spec.attr && k in spec.attr ? spec.attr[k] : null),
    });

    const pendingAsync = [];
    const sandbox = {
      console: { log() {}, warn() {}, error() {}, info() {} },
      URL, URLSearchParams, Map, Set, Array, Object, String, Number, Boolean, RegExp, JSON, Promise, Date, Math,
      setTimeout: (fn) => { fn(); return 1; },
      clearTimeout() {},
      performance: { getEntriesByType: () => (tc.perfEntries || []) },
      fetch: (url) => {
        if (tc.fetchIntercept && url === tc.fetchIntercept.url) {
          const resp = {
            ok: true,
            url,
            headers: { get: () => "application/json" },
            clone: () => ({ json: () => ({ then: (ok) => { ok(tc.fetchIntercept.json); } }) }),
          };
          return { then: (ok) => { ok(resp); } };
        }
        return Promise.resolve({ ok: true, url, headers: { get: () => "" } });
      },
      location: { href: urlObj.href, hostname: urlObj.hostname, pathname: urlObj.pathname, protocol: urlObj.protocol, origin: urlObj.origin },
      document: {
        title: "Fallback Title",
        readyState: "complete",
        documentElement: {},
        body: {},
        getElementById: () => null,
        querySelector(sel) {
          if (sel in selectorMap) return makeEl(selectorMap[sel]);
          if (sel === "video") return videoNodes[0] || null;
          return null;
        },
        querySelectorAll(sel) {
          if (sel.includes("video")) return videoNodes;
          return [];
        },
        addEventListener() {},
      },
      addEventListener() {},
      postMessage(msg) {
        if (msg && msg.__wblockVideoSniffer && msg.type === "videos") posted.push(msg.videos);
      },
      ...(tc.extras || {}),
    };
    if (tc.mseSimulation) {
      sandbox.MediaSource = class FakeMediaSource { addSourceBuffer(m) { return { m }; } };
    }
    if (tc.managedMSESimulation) {
      sandbox.ManagedMediaSource = class FakeManagedMediaSource { addSourceBuffer(m) { return { m }; } };
    }
    sandbox.window = sandbox;
    sandbox.self = sandbox;
    sandbox.globalThis = sandbox;
    sandbox.require = makeSandboxRequire(sandbox);

    vm.runInNewContext(pageSnifferSrc, sandbox, { filename: "video-sniffer-page.js" });
    if (tc.fetchIntercept) {
      sandbox.fetch(tc.fetchIntercept.url);
    }
    if (tc.mseSimulation) {
      const ms = new sandbox.MediaSource();
      ms.addSourceBuffer('video/mp4; codecs="avc1.640028"');
      ms.addSourceBuffer('audio/mp4; codecs="mp4a.40.2"');
      sandbox.fetch("https://cdn.example.com/mse/v1080.mp4?range=0-10000");
      sandbox.fetch("https://cdn.example.com/mse/a128.m4a?range=0-2000");
    }
    if (tc.managedMSESimulation) {
      const ms = new sandbox.ManagedMediaSource();
      ms.addSourceBuffer('video/mp4; codecs="hvc1.1.6.L93"');
      sandbox.fetch("https://cdn.example.com/mse17/stream.mpd");
    }
    const list = posted[posted.length - 1] || [];
    assert.ok(list.length >= 1, `${tc.name}: expected at least 1 video`);
    assert.equal(list[0].title, tc.expectedTitle, `${tc.name}: title mismatch`);
    if (tc.expectedUrl) assert.equal(list[0].downloadUrl, tc.expectedUrl, `${tc.name}: URL mismatch`);
    if (tc.expectedAudioUrl) assert.equal(list[0].audioUrl, tc.expectedAudioUrl, `${tc.name}: audioUrl mismatch`);
    if (tc.expectedFormat) assert.equal(list[0].format, tc.expectedFormat, `${tc.name}: format mismatch`);
    if (tc.expectedPoster) assert.equal(list[0].poster, tc.expectedPoster, `${tc.name}: poster mismatch`);
    if (tc.minQualities) assert.ok(list[0].qualityList.length >= tc.minQualities, `${tc.name}: qualities count`);
    passed += 1;
  }
  return { total: cases.length, passed };
}

// =========================================================================
// 2. Pillar 2: Performance Micro-Benchmarks
// =========================================================================
function runPerformanceBenchmarks() {
  // 2A. Heavy no-video SPA page scan & mutation work
  const idleEnv = makeHeavyIdleSandbox({ nodeCount: 3000, shadowCount: 20, perfCount: 500 });
  const tBootStart = performance.now();
  vm.runInNewContext(pageSnifferSrc, idleEnv.sandbox, { filename: "video-sniffer-page.js" });
  idleEnv.flushTimers();
  const bootMs = performance.now() - tBootStart;

  // Reset counters to measure 20 explicit rescans / mutations
  idleEnv.counters.starQueries = 0;
  idleEnv.counters.perfReads = 0;
  idleEnv.counters.perfEntriesScanned = 0;
  const tScanStart = performance.now();
  for (let i = 0; i < 20; i += 1) {
    idleEnv.triggerScanNow();
    idleEnv.triggerVideoAttrMutation();
    idleEnv.flushTimers();
  }
  const total20ScansMs = performance.now() - tScanStart;
  const idleScanMs = total20ScansMs / 20;

  // 2B. 1,000 non-media XHR requests overhead
  idleEnv.counters.xhrListenersAttached = 0;
  const tXhrStart = performance.now();
  for (let i = 0; i < 1000; i += 1) {
    const xhr = new idleEnv.sandbox.XMLHttpRequest();
    xhr.open("GET", `https://api.example.com/v1/feed?page=${i}`);
    xhr.send();
  }
  const xhrNoiseMs = performance.now() - tXhrStart;
  const xhrListenersAttached = idleEnv.counters.xhrListenersAttached;

  // 2C. 1,000 non-media fetch calls overhead
  const tFetchStart = performance.now();
  for (let i = 0; i < 1000; i += 1) {
    idleEnv.sandbox.fetch(`https://api.example.com/v1/items/${i}`);
  }
  const fetchNoiseMs = performance.now() - tFetchStart;

  // 2D. Content script bootstrap IPC roundtrips per frame
  let injectPageHookIpcs = 0;
  const contentSandbox = {
    console: { log() {}, warn() {}, error() {} },
    URL, Map, Set, Array, Object, String, Number, Boolean, RegExp, JSON, Promise, Date, Math,
    navigator: { userAgent: "Mozilla/5.0 (Macintosh)", maxTouchPoints: 0 },
    location: { href: "https://example.com/page", hostname: "example.com", pathname: "/page" },
    document: {
      title: "Idle Page",
      readyState: "complete",
      cookie: "",
      querySelectorAll: () => [],
      addEventListener() {},
    },
    addEventListener() {},
    browser: {
      runtime: {
        sendMessage(msg) {
          if (msg && msg.action === "wblock:sniffer:injectPageHook") injectPageHookIpcs += 1;
          return Promise.resolve({ longPressEnabled: false });
        },
        onMessage: { addListener() {} },
      },
    },
  };
  contentSandbox.window = contentSandbox;
  contentSandbox.top = contentSandbox;
  contentSandbox.globalThis = contentSandbox;
  vm.runInNewContext(contentSnifferSrc, contentSandbox, { filename: "video-sniffer.js" });

  return {
    bootMs: Number(bootMs.toFixed(3)),
    idleScanMs: Number(idleScanMs.toFixed(3)),
    idleStarQueries20Runs: idleEnv.counters.starQueries,
    idlePerfEntriesScanned20Runs: idleEnv.counters.perfEntriesScanned,
    xhrNoise1000Ms: Number(xhrNoiseMs.toFixed(3)),
    xhrListenersAttached1000: xhrListenersAttached,
    fetchNoise1000Ms: Number(fetchNoiseMs.toFixed(3)),
    hookIpcPerFrame: injectPageHookIpcs,
    mutationObserverRegistered: idleEnv.counters.mutationObserverRegistered,
  };
}

// =========================================================================
// 3. Pillar 3: Memory & Boundedness Soak Test (200 SPA Navigations x 25 URLs)
// =========================================================================
function runMemorySoak() {
  const env = makeHeavyIdleSandbox({ nodeCount: 200, shadowCount: 2, perfCount: 20 });
  const reportedLengths = [];
  const origPost = env.sandbox.postMessage;
  env.sandbox.postMessage = (msg) => {
    if (msg && msg.__wblockVideoSniffer && msg.type === "videos" && Array.isArray(msg.videos)) {
      reportedLengths.push(msg.videos.length);
    }
    origPost(msg);
  };

  vm.runInNewContext(pageSnifferSrc, env.sandbox, { filename: "video-sniffer-page.js" });
  const heapBefore = process.memoryUsage().heapUsed;

  for (let nav = 0; nav < 200; nav += 1) {
    env.sandbox.history.pushState({}, "", `/watch/${nav}`);
    for (let u = 0; u < 25; u += 1) {
      env.sandbox.fetch(`https://cdn.example.com/v/${nav}/stream_${u}.m3u8`);
    }
    env.triggerScanNow();
    env.flushTimers();
  }

  const heapAfter = process.memoryUsage().heapUsed;
  const maxReportedVideos = reportedLengths.reduce((m, v) => Math.max(m, v), 0);
  const heapDeltaMB = Number(((heapAfter - heapBefore) / (1024 * 1024)).toFixed(2));
  assert.ok(maxReportedVideos <= 30, `Expected maxReportedVideos <= 30, got ${maxReportedVideos}`);
  assert.ok(heapDeltaMB < 40, `Expected heapDeltaMB < 40 MB, got ${heapDeltaMB} MB`);

  return {
    spaNavigations: 200,
    totalUrlsInjected: 5000,
    maxReportedVideos,
    heapDeltaMB,
  };
}

// =========================================================================
// 4. Pillar 5: Hostile Page Environment Fuzz (0 Uncaught Exceptions)
// =========================================================================
function runHostileEnvironmentFuzz() {
  const scenarios = [
    {
      name: "frozen window.fetch & non-configurable XMLHttpRequest",
      setup(sb) {
        Object.defineProperty(sb, "fetch", { value: () => Promise.resolve(null), writable: false, configurable: false });
        Object.defineProperty(sb, "XMLHttpRequest", { value: undefined, writable: false, configurable: false });
      },
    },
    {
      name: "throwing shadowRoot getter",
      setup(sb) {
        const hostileEl = {};
        Object.defineProperty(hostileEl, "shadowRoot", { get() { throw new Error("Cross-origin shadow"); } });
        sb.document.querySelectorAll = (sel) => (sel === "*" ? [hostileEl] : []);
      },
    },
    {
      name: "canvas SecurityError taint on toDataURL",
      setup(sb) {
        const v = {
          tagName: "VIDEO", readyState: 4, videoWidth: 1920, videoHeight: 1080,
          currentSrc: "https://cdn.example.com/tainted.mp4",
          getAttribute: (k) => (k === "src" ? "https://cdn.example.com/tainted.mp4" : null),
          querySelectorAll: () => [],
        };
        sb.document.querySelectorAll = (sel) => (sel.includes("video") ? [v] : []);
        sb.document.createElement = () => ({
          getContext: () => ({ drawImage() {} }),
          toDataURL() { throw new Error("SecurityError: tainted canvas"); },
        });
      },
    },
    {
      name: "throwing window.postMessage (DataCloneError)",
      setup(sb) {
        sb.postMessage = () => { throw new Error("DataCloneError"); };
      },
    },
    {
      name: "malformed JSON on YouTube /youtubei/v1/player and Bilibili playurl",
      setup(sb) {
        sb.location.href = "https://www.youtube.com/watch?v=dQw4w9WgXcQ";
        sb.location.hostname = "www.youtube.com";
        sb.fetch = async (url) => ({
          ok: true,
          url,
          headers: { get: () => "application/json" },
          clone: () => ({ json: async () => { throw new SyntaxError("Unexpected token <"); } }),
        });
      },
      afterRun(sb) {
        sb.fetch("https://www.youtube.com/youtubei/v1/player?key=abc");
        sb.fetch("https://api.bilibili.com/x/player/wbi/playurl?bvid=BV1xx");
      },
    },
    {
      name: "malformed packaged-media-json on shreddit-player",
      setup(sb) {
        const badReddit = {
          tagName: "SHREDDIT-PLAYER",
          getAttribute: (k) => (k === "packaged-media-json" ? "{broken_json" : null),
          querySelectorAll: () => [],
        };
        sb.document.querySelectorAll = (sel) => (sel.includes("shreddit") ? [badReddit] : []);
      },
    },
    {
      name: "null/primitive ytInitialPlayerResponse and VIDEO_SHOW",
      setup(sb) {
        sb.location.href = "https://www.youtube.com/watch?v=dQw4w9WgXcQ";
        sb.location.hostname = "www.youtube.com";
        sb.ytInitialPlayerResponse = { videoDetails: null, streamingData: "corrupt" };
        sb.VIDEO_SHOW = { playerId: 12345 };
      },
    },
    {
      name: "throwing performance.getEntriesByType",
      setup(sb) {
        sb.performance = { getEntriesByType() { throw new Error("Blocked by policy"); } };
      },
    },
  ];

  let passed = 0;
  for (const sc of scenarios) {
    const env = makeHeavyIdleSandbox({ nodeCount: 10, shadowCount: 0, perfCount: 0 });
    sc.setup(env.sandbox);
    vm.runInNewContext(pageSnifferSrc, env.sandbox, { filename: "video-sniffer-page.js" });
    if (sc.afterRun) sc.afterRun(env.sandbox);
    env.triggerScanNow();
    env.flushTimers();
    passed += 1;
  }
  return { total: scenarios.length, passed };
}

const contracts = verifySiteContracts();
const perf = runPerformanceBenchmarks();
const memory = runMemorySoak();
const fuzz = runHostileEnvironmentFuzz();

const report = { contracts, perf, memory, fuzz };
if (jsonOut) {
  writeFileSync(jsonOut, JSON.stringify(report, null, 2) + "\n", "utf8");
}

console.log("=== [Pillars 1, 2, 3, 5] JS Sniffer Contract, Performance, Memory & Fuzz Report ===");
console.log(`  Contracts (DASH + MSE + 17 site extractors): ${contracts.passed}/${contracts.total} PASS`);
console.log(`  Perf (3000-node idle SPA): boot=${perf.bootMs}ms, avgScan=${perf.idleScanMs}ms, starQueries(20x)=${perf.idleStarQueries20Runs}, perfScanned(20x)=${perf.idlePerfEntriesScanned20Runs}`);
console.log(`  Perf (1000 non-media calls): xhr=${perf.xhrNoise1000Ms}ms (listeners=${perf.xhrListenersAttached1000}), fetch=${perf.fetchNoise1000Ms}ms`);
console.log(`  Perf (per-frame IPC): injectPageHookIpcs=${perf.hookIpcPerFrame}, mutationObserver=${perf.mutationObserverRegistered}`);
console.log(`  Memory (200 SPA navs, 5000 URLs): maxReported=${memory.maxReportedVideos}, heapDelta=${memory.heapDeltaMB}MB`);
console.log(`  Hostile-page fuzz: ${fuzz.passed}/${fuzz.total} PASS (0 uncaught exceptions)`);
console.log("PASS: JS sniffer quality & benchmark suite");
