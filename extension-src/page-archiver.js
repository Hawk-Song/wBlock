/**
 * wBlock SingleFile Page Archiver
 *
 * Full-featured webpage archiver powered by single-file-core (Hawk-Song/SingleFile),
 * with cross-origin iframe capture (single-file-frames), document_start MAIN-world
 * hooks (single-file-hooks-frames), SingleFileZ self-extracting ZIP compression,
 * Mozilla Readability article mode, and a 3-tier Safari resource fetch pipeline
 * (page fetch -> background fetch -> native Swift URLSession anti-hotlink fallback).
 *
 * Injected on-demand into all frames when the user invokes Save Page, Selection,
 * Reader Article, PDF, or Image capture.
 */
(() => {
  "use strict";

  const isCloudflareChallengeURL = rawUrl => {
    if (typeof rawUrl !== "string" || !rawUrl) return false;
    try {
      const parsed = new URL(rawUrl);
      const host = parsed.hostname.toLowerCase();
      if (host === "challenges.cloudflare.com" || host.endsWith(".challenges.cloudflare.com")) {
        return true;
      }
      return parsed.pathname.toLowerCase().startsWith("/cdn-cgi/challenge");
    } catch {
      return false;
    }
  };

  if (typeof location !== "undefined" && isCloudflareChallengeURL(location.href)) {
    return;
  }

  const OVERLAY_ROOT_ID = "wblock-singlefile-root";
  const SINGLE_FILE_UI_CLASS = "single-file-ui-element";
  const CONTENT_IPC_CHUNK_BYTES = 2 * 1024 * 1024;
  const DEFAULT_MAX_RESOURCE_MB = 10;

  const isTopFrame = (() => {
    try {
      return typeof window === "undefined" || window.top === undefined || window === window.top;
    } catch {
      return false;
    }
  })();

  const bytesToBase64 = bytes => {
    if (!bytes || bytes.length === 0) return "";
    const chunkSize = 0x8000;
    const parts = [];
    for (let i = 0; i < bytes.length; i += chunkSize) {
      const sub = bytes.subarray(i, i + chunkSize);
      parts.push(String.fromCharCode.apply(null, sub));
    }
    return btoa(parts.join(""));
  };

  const base64ToBytes = b64 => {
    if (typeof b64 !== "string" || !b64) return new Uint8Array(0);
    const bin = atob(b64);
    const out = new Uint8Array(bin.length);
    for (let i = 0; i < bin.length; i += 1) {
      out[i] = bin.charCodeAt(i);
    }
    return out;
  };

  // Sub-frames only install the lightweight frameFetch responder so single-file-core
  // in the top frame can fetch same-origin/credentialed resources inside cross-origin iframes.
  if (!isTopFrame) {
    if (globalThis.__wblockSingleFileSubframeInstalled) {
      return;
    }
    globalThis.__wblockSingleFileSubframeInstalled = true;

    if (typeof browser !== "undefined" && browser.runtime && browser.runtime.onMessage) {
      browser.runtime.onMessage.addListener((message, _sender, sendResponse) => {
        if (!message || message.method !== "singlefile.fetchFrame") return undefined;
        if (!globalThis.frameId || globalThis.frameId !== message.frameId) return undefined;
        const maxBytes = Math.min(20 * 1024 * 1024, Math.max(1024, Number(message.maxBytes) || 10 * 1024 * 1024));
        (async () => {
          try {
            const resp = await fetch(message.url, {
              credentials: "include",
              cache: message.cache || "force-cache",
              headers: message.headers || undefined,
              referrerPolicy: "strict-origin-when-cross-origin"
            });
            const buf = await resp.arrayBuffer();
            if (buf.byteLength > maxBytes) {
              return { error: "Resource exceeds size limit" };
            }
            const headers = [];
            if (resp.headers && typeof resp.headers.forEach === "function") {
              resp.headers.forEach((value, name) => headers.push([name, value]));
            }
            return {
              status: resp.status,
              url: resp.url || message.url,
              headers,
              base64: bytesToBase64(new Uint8Array(buf)),
              byteLength: buf.byteLength
            };
          } catch (error) {
            return { error: String(error && error.message ? error.message : error) };
          }
        })().then(sendResponse, err => sendResponse({ error: String(err && err.message ? err.message : err) }));
        return true;
      });
    }
    return;
  }

  if (globalThis.__wblockPageArchiverInstalled) {
    return;
  }
  globalThis.__wblockPageArchiverInstalled = true;

  const DEFAULT_OPTIONS = Object.freeze({
    mode: "page",
    exportFormat: "html",
    removeScripts: true,
    removeHiddenElements: true,
    removeUnusedStyles: true,
    removeAlternativeFonts: true,
    removeAlternativeImages: true,
    removeFrames: false,
    loadDeferredImages: true,
    compressHTML: true,
    compressContent: false,
    captureHooksEnabled: true,
    blockExternalRequests: true,
    insertInfobar: true,
    saveToApp: true,
    downloadInBrowser: true,
    maxResourceSizeMB: DEFAULT_MAX_RESOURCE_MB
  });

  const LAZY_SRC_ATTRS = [
    "data-src",
    "data-original",
    "data-lazy-src",
    "data-actualsrc",
    "data-lazyload",
    "data-img-src",
    "data-url"
  ];

  const LAZY_SRCSET_ATTRS = [
    "data-srcset",
    "data-lazy-srcset",
    "data-original-srcset"
  ];

  const HTTP_PROTOCOLS = ["http:", "https:"];
  const REFERRER_POLICIES = [
    "no-referrer",
    "no-referrer-when-downgrade",
    "origin",
    "origin-when-cross-origin",
    "same-origin",
    "strict-origin",
    "strict-origin-when-cross-origin",
    "unsafe-url"
  ];
  const DOWNGRADE_EMPTY_POLICIES = [
    "no-referrer-when-downgrade",
    "strict-origin",
    "strict-origin-when-cross-origin"
  ];

  let activeCapture = null;
  let activeOverlay = null;
  let activeFetchOverride = null;
  let activeMaxResourceBytes = DEFAULT_MAX_RESOURCE_MB * 1024 * 1024;
  let activePageUrl = "";
  let singleFileInitialized = false;

  const normalizeOptions = raw => {
    const src = raw && typeof raw === "object" ? raw : {};
    const maxMB = Number(src.maxResourceSizeMB);
    const rawExport = typeof src.exportFormat === "string" ? src.exportFormat.toLowerCase() : "html";
    const exportFormat = rawExport === "pdf" || rawExport === "image" ? rawExport : "html";
    const isNativeExport = exportFormat === "pdf" || exportFormat === "image";
    const rawMode = typeof src.mode === "string" ? src.mode.toLowerCase() : "page";
    const mode = rawMode === "selection" ? "selection" : rawMode === "reader" ? "reader" : "page";
    return {
      mode,
      exportFormat,
      removeScripts: src.removeScripts !== false,
      removeHiddenElements: src.removeHiddenElements !== false,
      removeUnusedStyles: src.removeUnusedStyles !== false,
      removeAlternativeFonts: src.removeAlternativeFonts !== false,
      removeAlternativeImages: src.removeAlternativeImages !== false,
      removeFrames: src.removeFrames === true,
      loadDeferredImages: src.loadDeferredImages !== false,
      compressHTML: src.compressHTML !== false,
      // SingleFileZ self-extracting ZIP is for HTML archival; direct PDF/Image handoffs keep raw HTML for speed.
      compressContent: isNativeExport ? false : src.compressContent === true,
      captureHooksEnabled: src.captureHooksEnabled !== false,
      blockExternalRequests: src.blockExternalRequests !== false,
      insertInfobar: src.insertInfobar !== false,
      saveToApp: isNativeExport ? true : src.saveToApp !== false,
      downloadInBrowser: isNativeExport ? false : src.downloadInBrowser === true,
      autoOpenInApp: src.autoOpenInApp,
      maxResourceSizeMB: Number.isFinite(maxMB) && maxMB >= 1 && maxMB <= 20 ? maxMB : DEFAULT_MAX_RESOURCE_MB,
      zipScript: typeof src.zipScript === "string" ? src.zipScript : "",
      zipWorkerScript: typeof src.zipWorkerScript === "string" ? src.zipWorkerScript : ""
    };
  };

  const sanitizeFilename = (rawTitle, pageUrl, now = new Date()) => {
    let base = typeof rawTitle === "string" ? rawTitle : "";
    base = base
      .replace(/[\r\n\t]+/g, " ")
      .replace(/[<>:"/\\|?*\u0000-\u001f]+/g, " ")
      .replace(/\s+/g, " ")
      .trim();
    if (!base) {
      try {
        base = new URL(pageUrl).hostname || "Saved Page";
      } catch {
        base = "Saved Page";
      }
    }
    if (base.length > 100) {
      base = base.slice(0, 100).trim();
    }
    const pad = n => String(n).padStart(2, "0");
    const stamp = `${now.getFullYear()}-${pad(now.getMonth() + 1)}-${pad(now.getDate())} ${pad(now.getHours())}-${pad(now.getMinutes())}-${pad(now.getSeconds())}`;
    return `${base} (${stamp}).html`;
  };

  const formatByteSize = bytes => {
    if (!Number.isFinite(bytes) || bytes <= 0) return "0 B";
    if (bytes < 1024) return `${bytes} B`;
    if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)} KB`;
    return `${(bytes / (1024 * 1024)).toFixed(2)} MB`;
  };

  const escapeHtmlText = text => String(text || "")
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;");

  const escapeHtmlComment = text => String(text || "").replace(/--!?>/g, "-- >").replace(/--/g, "- -");

  const resolveHttpUrl = (raw, baseUrl) => {
    if (typeof raw !== "string") return null;
    const trimmed = raw.trim();
    if (!trimmed || trimmed.startsWith("#")) return null;
    if (/^(?:data:|javascript:|mailto:|tel:|about:|blob:|cid:|chrome:|safari-web-extension:)/i.test(trimmed)) {
      return null;
    }
    try {
      const resolved = new URL(trimmed, baseUrl);
      if (resolved.protocol !== "http:" && resolved.protocol !== "https:") return null;
      return resolved.href;
    } catch {
      return null;
    }
  };

  const parseSrcset = raw => {
    if (typeof raw !== "string" || !raw.trim()) return [];
    const entries = [];
    const input = raw.trim();
    let index = 0;
    const len = input.length;

    while (index < len) {
      while (index < len && /[\s,]/.test(input[index])) index += 1;
      if (index >= len) break;

      const urlStart = index;
      let url = "";
      let descriptor = "";

      if (input.slice(index, index + 5).toLowerCase() === "data:") {
        while (index < len && !/\s/.test(input[index])) index += 1;
        url = input.slice(urlStart, index);
        if (url.endsWith(",")) {
          url = url.slice(0, -1);
          entries.push({ url, descriptor: "" });
          continue;
        }
      } else {
        while (index < len && !/\s/.test(input[index])) {
          if (input[index] === "," && (index + 1 >= len || /\s/.test(input[index + 1]))) {
            break;
          }
          index += 1;
        }
        url = input.slice(urlStart, index);
        if (input[index] === ",") {
          index += 1;
          if (url) entries.push({ url, descriptor: "" });
          continue;
        }
      }

      while (index < len && /\s/.test(input[index])) index += 1;
      const descStart = index;
      while (index < len && input[index] !== ",") index += 1;
      descriptor = input.slice(descStart, index).trim();
      if (index < len && input[index] === ",") index += 1;

      if (url) entries.push({ url, descriptor });
    }
    return entries;
  };

  const pickBestSrcsetCandidate = (entries, targetDpr = 2) => {
    if (!entries || entries.length === 0) return null;
    if (entries.length === 1) return entries[0];
    let best = entries[0];
    let bestScore = -1;
    for (const entry of entries) {
      const desc = entry.descriptor || "";
      const densityMatch = /^([\d.]+)x$/i.exec(desc);
      const widthMatch = /^(\d+)w$/i.exec(desc);
      let score = 1;
      if (densityMatch) {
        const d = parseFloat(densityMatch[1]);
        score = d <= targetDpr ? 1000 + d * 100 : 1000 - (d - targetDpr) * 50;
      } else if (widthMatch) {
        const w = parseInt(widthMatch[1], 10);
        score = w <= 1920 ? 10000 + w : Math.max(1, 10000 - (w - 1920));
      }
      if (score > bestScore) {
        bestScore = score;
        best = entry;
      }
    }
    return best;
  };

  // ---------------------------------------------------------------------------
  // 3-Tier Fetch Adapter for single-file-core (Page/Blob -> Background -> Native)
  // ---------------------------------------------------------------------------

  const makeHeaders = rawHeaders => {
    const map = new Map();
    if (rawHeaders) {
      if (Array.isArray(rawHeaders)) {
        for (const pair of rawHeaders) {
          if (Array.isArray(pair) && pair.length >= 2) {
            map.set(String(pair[0]).toLowerCase(), String(pair[1]));
          }
        }
      } else if (typeof rawHeaders.forEach === "function") {
        rawHeaders.forEach((value, name) => map.set(String(name).toLowerCase(), String(value)));
      } else if (typeof rawHeaders === "object") {
        for (const [k, v] of Object.entries(rawHeaders)) {
          if (v !== undefined && v !== null) map.set(String(k).toLowerCase(), String(v));
        }
      }
    }
    if (typeof Headers === "function") {
      try {
        const h = new Headers();
        for (const [k, v] of map.entries()) h.set(k, v);
        return h;
      } catch {
        // Fall back to lightweight Headers-compatible object
      }
    }
    return {
      get: name => {
        const val = map.get(String(name || "").toLowerCase());
        return val === undefined ? null : val;
      },
      has: name => map.has(String(name || "").toLowerCase()),
      forEach: cb => map.forEach((v, k) => cb(v, k))
    };
  };

  const isStylesheetReferrerEmpty = (url, { stylesheetURL, stylesheetReferrerPolicy } = {}) => {
    if (!stylesheetURL) return false;
    let sheetLoc;
    let targetLoc;
    try {
      sheetLoc = new URL(stylesheetURL);
      targetLoc = new URL(url, stylesheetURL);
    } catch {
      return false;
    }
    if (!HTTP_PROTOCOLS.includes(sheetLoc.protocol) || !HTTP_PROTOCOLS.includes(targetLoc.protocol)) {
      return true;
    }
    let policy = "strict-origin-when-cross-origin";
    String(stylesheetReferrerPolicy || "").split(",").forEach(part => {
      const cleaned = part.trim().toLowerCase();
      if (REFERRER_POLICIES.includes(cleaned)) policy = cleaned;
    });
    const downgrade = sheetLoc.protocol === "https:" && targetLoc.protocol !== "https:";
    return policy === "no-referrer"
      || (policy === "same-origin" && targetLoc.origin !== sheetLoc.origin)
      || (downgrade && DOWNGRADE_EMPTY_POLICIES.includes(policy));
  };

  const makeMockResponseFromOverride = (url, res) => {
    if (!res || res.ok === false) {
      return {
        status: Number(res && res.status) || 404,
        url,
        headers: makeHeaders(res && res.headers),
        arrayBuffer: async () => new ArrayBuffer(0)
      };
    }
    let bytes;
    if (res.bytes instanceof Uint8Array) {
      bytes = res.bytes;
    } else if (typeof res.base64 === "string") {
      bytes = base64ToBytes(res.base64);
    } else if (typeof res.text === "string") {
      bytes = typeof TextEncoder === "function"
        ? new TextEncoder().encode(res.text)
        : Uint8Array.from(Array.from(res.text, ch => ch.charCodeAt(0) & 0xff));
    } else {
      bytes = new Uint8Array(0);
    }
    const headersObj = Array.isArray(res.headers) ? res.headers : [];
    const hasContentType = headersObj.some(p => Array.isArray(p) && String(p[0]).toLowerCase() === "content-type");
    if (!hasContentType && res.mimeType) {
      headersObj.push(["content-type", res.mimeType]);
    }
    return {
      status: Number(res.status) || 200,
      url: res.url || url,
      headers: makeHeaders(headersObj),
      arrayBuffer: async () => bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength)
    };
  };

  const backgroundFetchResource = async (url, options = {}) => {
    if (typeof browser === "undefined" || !browser.runtime || typeof browser.runtime.sendMessage !== "function") {
      throw new Error("Background fetch unavailable");
    }
    const referer = options.referrer || activePageUrl || (typeof location !== "undefined" ? location.href : "");
    const accept = options.headers && (options.headers.accept || options.headers.Accept);
    const res = await browser.runtime.sendMessage({
      action: "wblock:singlefile:fetchResource",
      url,
      referer,
      accept: typeof accept === "string" ? accept : undefined,
      maxBytes: activeMaxResourceBytes
    });
    if (!res || res.ok !== true || typeof res.base64 !== "string") {
      throw new Error((res && res.error) || "Background resource fetch failed");
    }
    const bytes = base64ToBytes(res.base64);
    const rawHeaders = Array.isArray(res.headers) ? res.headers.slice() : [];
    if (res.mimeType && !rawHeaders.some(p => Array.isArray(p) && String(p[0]).toLowerCase() === "content-type")) {
      rawHeaders.push(["content-type", res.mimeType]);
    }
    return {
      status: Number(res.status) || 200,
      url: res.url || url,
      headers: makeHeaders(rawHeaders),
      arrayBuffer: async () => bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength)
    };
  };

  const coreFetch = async (url, options = {}) => {
    if (typeof activeFetchOverride === "function") {
      const res = await activeFetchOverride(url, options);
      return makeMockResponseFromOverride(url, res);
    }

    const isBlobOrData = typeof url === "string" && /^(?:blob:|data:)/i.test(url);
    const referrerPolicy = isStylesheetReferrerEmpty(url, options)
      ? "no-referrer"
      : (options.referrerPolicy || "strict-origin-when-cross-origin");

    // Tier 1: Direct page fetch (handles blob: URLs, data: URLs, same-origin authenticated assets, and CORS-enabled CDNs).
    if (typeof fetch === "function") {
      try {
        const fetchOpts = {
          credentials: isBlobOrData ? "same-origin" : "include",
          cache: options.cache || "force-cache",
          referrerPolicy
        };
        if (options.headers && !isBlobOrData) {
          fetchOpts.headers = options.headers;
        }
        const resp = await fetch(url, fetchOpts);
        if (resp && resp.ok) {
          return resp;
        }
        if (isBlobOrData) {
          return resp;
        }
        // Retry once with no-referrer for strict anti-hotlink endpoints before background/native escalation.
        if (resp && (resp.status === 401 || resp.status === 403 || resp.status === 404) && referrerPolicy !== "no-referrer") {
          try {
            const retryResp = await fetch(url, { ...fetchOpts, referrerPolicy: "no-referrer" });
            if (retryResp && retryResp.ok) return retryResp;
          } catch {
            // Fall through to background fetch
          }
        }
      } catch {
        if (isBlobOrData) {
          throw new Error("Unable to read blob/data resource");
        }
      }
    }

    // Tier 2 & 3: Privileged background fetch -> automatic Native Swift URLSession Referer fallback on 401/403/404.
    return backgroundFetchResource(url, options);
  };

  const coreFrameFetch = async (url, options = {}) => {
    if (typeof activeFetchOverride === "function") {
      const res = await activeFetchOverride(url, options);
      return makeMockResponseFromOverride(url, res);
    }
    if (typeof browser !== "undefined" && browser.runtime && typeof browser.runtime.sendMessage === "function" && options.frameId) {
      try {
        const resp = await browser.runtime.sendMessage({
          method: "singlefile.fetchFrame",
          url,
          frameId: options.frameId,
          referrer: options.referrer,
          headers: options.headers,
          cache: options.cache,
          maxBytes: activeMaxResourceBytes
        });
        if (resp && !resp.error && (typeof resp.base64 === "string" || Array.isArray(resp.array))) {
          const bytes = typeof resp.base64 === "string"
            ? base64ToBytes(resp.base64)
            : new Uint8Array(resp.array);
          return {
            status: Number(resp.status) || 200,
            url: resp.url || url,
            headers: makeHeaders(resp.headers),
            arrayBuffer: async () => bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength)
          };
        }
      } catch {
        // Fall through to coreFetch
      }
    }
    return coreFetch(url, options);
  };

  const ensureSingleFileInitialized = sf => {
    if (!sf || typeof sf.init !== "function") return;
    if (!singleFileInitialized || typeof sf.SingleFile !== "function") {
      sf.init({ fetch: coreFetch, frameFetch: coreFrameFetch });
      singleFileInitialized = true;
    }
  };

  // ---------------------------------------------------------------------------
  // Selection Marking (compatible with single-file-core's `selected: true`)
  // ---------------------------------------------------------------------------

  const markSelectionForSingleFile = (doc, sfHelper) => {
    const view = doc.defaultView || (typeof window !== "undefined" ? window : null);
    const selection = view && typeof view.getSelection === "function" ? view.getSelection() : null;
    if (!selection || selection.rangeCount === 0 || selection.isCollapsed) {
      return null;
    }

    const contentAttr = (sfHelper && sfHelper.SELECTED_CONTENT_ATTRIBUTE_NAME) || "data-single-file-selected-content";
    const textAttr = (sfHelper && sfHelper.SELECTED_TEXT_ATTRIBUTE_NAME) || "data-single-file-selected-text";
    const markedElements = new Set();
    const selectedTextNodes = new Set();

    const markNode = node => {
      if (!node) return;
      if (node.nodeType === 1) {
        node.setAttribute(contentAttr, "");
        markedElements.add(node);
      } else if (node.nodeType === 3) {
        selectedTextNodes.add(node);
        if (node.parentElement) {
          node.parentElement.setAttribute(contentAttr, "");
          markedElements.add(node.parentElement);
        }
      }
    };

    const markParents = node => {
      let cur = node && node.parentElement;
      while (cur) {
        cur.setAttribute(contentAttr, "");
        markedElements.add(cur);
        if (cur === doc.body || cur === doc.documentElement) break;
        cur = cur.parentElement;
      }
    };

    let selectionFound = false;
    for (let r = 0; r < selection.rangeCount; r += 1) {
      const range = selection.getRangeAt(r);
      if (!range || range.collapsed || !range.commonAncestorContainer) continue;

      if (typeof doc.createTreeWalker === "function") {
        const walker = doc.createTreeWalker(range.commonAncestorContainer);
        let inRange = false;
        let finished = false;
        while (!finished && walker.currentNode) {
          const cur = walker.currentNode;
          if (inRange || cur === range.startContainer || cur === range.endContainer) {
            inRange = true;
            if (range.startContainer !== range.endContainer || range.startOffset !== range.endOffset) {
              selectionFound = true;
              markNode(cur);
            }
          }
          if (selectionFound && cur === range.startContainer) {
            markParents(cur);
          }
          if (cur === range.endContainer) {
            finished = true;
          } else if (!walker.nextNode()) {
            finished = true;
          }
        }
        if (selectionFound && range.endContainer && range.endContainer.nodeType === 1 && range.endContainer.childNodes) {
          const startOff = range.startContainer === range.endContainer ? range.startOffset : 0;
          for (let off = startOff; off < range.endOffset; off += 1) {
            const child = range.endContainer.childNodes[off];
            if (!child) continue;
            markNode(child);
            if (child.querySelectorAll) {
              child.querySelectorAll("*").forEach(markNode);
            }
          }
        }
      } else {
        selectionFound = true;
        markNode(range.commonAncestorContainer);
        markParents(range.commonAncestorContainer);
      }
    }

    if (!selectionFound) return null;

    // Mark exact text node indices on elements containing partial unselected sibling text nodes.
    markedElements.forEach(el => {
      if (!el.childNodes) return;
      const selectedIndexes = [];
      let textIndex = 0;
      let textFound = false;
      let textSelected = false;
      let unselectedTextFound = false;
      const nodes = Array.from(el.childNodes).concat([null]);
      for (const node of nodes) {
        if (node && node.nodeType === 3) {
          textFound = textFound || /\S/.test(node.data || node.nodeValue || "");
          textSelected = textSelected || selectedTextNodes.has(node);
        } else {
          if (textFound) {
            if (textSelected) selectedIndexes.push(textIndex);
            else unselectedTextFound = true;
            textIndex += 1;
          }
          textFound = false;
          textSelected = false;
        }
      }
      if (unselectedTextFound) {
        el.setAttribute(textAttr, selectedIndexes.join(" "));
      } else {
        el.removeAttribute(textAttr);
      }
    });

    return () => {
      markedElements.forEach(el => {
        try {
          el.removeAttribute(contentAttr);
          el.removeAttribute(textAttr);
        } catch {
          // Ignore detached elements
        }
      });
    };
  };

  // ---------------------------------------------------------------------------
  // Mozilla Readability Article Extraction (Reader Mode)
  // ---------------------------------------------------------------------------

  const READER_STYLESHEET = `
    :root {
      color-scheme: light dark;
      --bg: #ffffff;
      --fg: #1d1d1f;
      --muted: #6e6e73;
      --border: rgba(0, 0, 0, 0.12);
      --code-bg: #f5f5f7;
      --link: #0066cc;
    }
    @media (prefers-color-scheme: dark) {
      :root {
        --bg: #161618;
        --fg: #f2f2f7;
        --muted: #98989d;
        --border: rgba(255, 255, 255, 0.16);
        --code-bg: #242426;
        --link: #4da3ff;
      }
    }
    html, body {
      margin: 0;
      padding: 0;
      background: var(--bg);
      color: var(--fg);
      font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "PingFang SC", "Helvetica Neue", system-ui, sans-serif;
      font-size: 18px;
      line-height: 1.75;
      -webkit-font-smoothing: antialiased;
    }
    main.wblock-reader-shell {
      max-width: 740px;
      margin: 0 auto;
      padding: 36px 22px 64px;
    }
    header.wblock-reader-header {
      margin-bottom: 28px;
      padding-bottom: 18px;
      border-bottom: 1px solid var(--border);
    }
    header.wblock-reader-header h1 {
      margin: 0 0 12px;
      font-size: 1.85em;
      line-height: 1.25;
      letter-spacing: -0.02em;
    }
    .wblock-reader-meta {
      font-size: 0.84em;
      color: var(--muted);
      display: flex;
      flex-wrap: wrap;
      gap: 6px 12px;
    }
    .wblock-reader-meta a {
      color: var(--link);
      text-decoration: none;
      word-break: break-all;
    }
    article.wblock-reader-body img,
    article.wblock-reader-body svg,
    article.wblock-reader-body video,
    article.wblock-reader-body figure {
      max-width: 100%;
      height: auto;
    }
    article.wblock-reader-body figure {
      margin: 22px 0;
    }
    article.wblock-reader-body figcaption {
      font-size: 0.84em;
      color: var(--muted);
      margin-top: 6px;
    }
    article.wblock-reader-body a {
      color: var(--link);
    }
    article.wblock-reader-body blockquote {
      margin: 20px 0;
      padding: 4px 16px;
      border-left: 3px solid var(--border);
      color: var(--muted);
    }
    article.wblock-reader-body pre {
      background: var(--code-bg);
      padding: 14px 16px;
      border-radius: 10px;
      overflow-x: auto;
      font-size: 0.85em;
      line-height: 1.5;
    }
    article.wblock-reader-body code {
      font-family: ui-monospace, "SF Mono", Menlo, Monaco, Consolas, monospace;
      background: var(--code-bg);
      padding: 0.12em 0.32em;
      border-radius: 4px;
      font-size: 0.88em;
    }
    article.wblock-reader-body pre code {
      background: transparent;
      padding: 0;
    }
    article.wblock-reader-body table {
      width: 100%;
      border-collapse: collapse;
      margin: 20px 0;
      font-size: 0.9em;
    }
    article.wblock-reader-body th,
    article.wblock-reader-body td {
      border: 1px solid var(--border);
      padding: 8px 10px;
      text-align: left;
    }
    article.wblock-reader-body hr {
      border: 0;
      border-top: 1px solid var(--border);
      margin: 28px 0;
    }
  `;

  const promoteLazyImagesInClone = (clonedDoc, baseUrl) => {
    if (!clonedDoc || typeof clonedDoc.querySelectorAll !== "function") return;
    const isPlaceholder = val => {
      if (!val) return true;
      const t = String(val).trim();
      return !t || /^data:image\/(?:gif|svg\+xml|png);base64,/i.test(t) || /^about:blank$/i.test(t);
    };
    clonedDoc.querySelectorAll("img").forEach(img => {
      img.removeAttribute("loading");
      const rawSrc = img.getAttribute("src") || "";
      if (isPlaceholder(rawSrc)) {
        for (const attr of LAZY_SRC_ATTRS) {
          const candidate = img.getAttribute(attr);
          const resolved = resolveHttpUrl(candidate, baseUrl);
          if (resolved) {
            img.setAttribute("src", resolved);
            break;
          }
        }
      }
      if (!img.getAttribute("srcset")) {
        for (const attr of LAZY_SRCSET_ATTRS) {
          const candidate = img.getAttribute(attr);
          if (candidate) {
            img.setAttribute("srcset", candidate);
            break;
          }
        }
      }
    });
  };

  const extractReadableArticle = (doc, pageUrl) => {
    const ReadabilityCtor = globalThis.Readability;
    if (typeof ReadabilityCtor !== "function") {
      const err = new Error("Readability module is unavailable.");
      err.code = "READABILITY_UNAVAILABLE";
      throw err;
    }

    const baseUrl = (doc && doc.baseURI) || pageUrl;
    const clonedDoc = doc.cloneNode(true);
    const toast = clonedDoc.getElementById && clonedDoc.getElementById(OVERLAY_ROOT_ID);
    if (toast && toast.parentNode) toast.parentNode.removeChild(toast);
    promoteLazyImagesInClone(clonedDoc, baseUrl);

    const reader = new ReadabilityCtor(clonedDoc, { keepClasses: false });
    const article = reader.parse();
    if (!article || !article.content || !String(article.textContent || "").trim()) {
      const err = new Error("No readable article content could be extracted from this page.");
      err.code = "NOT_READABLE";
      throw err;
    }

    const title = (article.title && article.title.trim()) || (doc.title && String(doc.title).trim()) || "Saved Article";
    const metaParts = [];
    if (article.siteName) metaParts.push(`<span>${escapeHtmlText(article.siteName)}</span>`);
    if (article.byline) metaParts.push(`<span>${escapeHtmlText(article.byline)}</span>`);
    if (article.publishedTime) {
      const cleanDate = String(article.publishedTime).slice(0, 32);
      metaParts.push(`<time>${escapeHtmlText(cleanDate)}</time>`);
    }
    if (pageUrl) {
      let host = pageUrl;
      try { host = new URL(pageUrl).hostname || pageUrl; } catch {}
      metaParts.push(`<a href="${escapeHtmlText(pageUrl)}">${escapeHtmlText(host)}</a>`);
    }

    const langAttr = article.lang || (doc.documentElement && doc.documentElement.getAttribute && doc.documentElement.getAttribute("lang")) || "";
    const dirAttr = article.dir || (doc.documentElement && doc.documentElement.getAttribute && doc.documentElement.getAttribute("dir")) || "";
    const htmlLang = langAttr ? ` lang="${escapeHtmlText(langAttr)}"` : "";
    const htmlDir = dirAttr ? ` dir="${escapeHtmlText(dirAttr)}"` : "";

    const standaloneHtml = `<!DOCTYPE html>
<html${htmlLang}${htmlDir}>
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>${escapeHtmlText(title)}</title>
  <base href="${escapeHtmlText(baseUrl)}">
  <style>${READER_STYLESHEET}</style>
</head>
<body>
  <main class="wblock-reader-shell">
    <header class="wblock-reader-header">
      <h1>${escapeHtmlText(title)}</h1>
      <div class="wblock-reader-meta">${metaParts.join("")}</div>
    </header>
    <article class="wblock-reader-body">${article.content}</article>
  </main>
</body>
</html>`;

    let readerDoc = null;
    if (typeof DOMParser === "function") {
      readerDoc = new DOMParser().parseFromString(standaloneHtml, "text/html");
    }
    return { article, title, standaloneHtml, readerDoc };
  };

  // ---------------------------------------------------------------------------
  // Overlay Toast (Shadow DOM, tagged with `single-file-ui-element` so core ignores it)
  // ---------------------------------------------------------------------------

  const createOverlay = onCancel => {
    if (typeof document === "undefined" || !document.documentElement) {
      return {
        update() {},
        showDone() {},
        showError() {},
        destroy() {}
      };
    }
    if (activeOverlay) {
      activeOverlay.destroy();
    }
    const host = document.createElement("div");
    host.id = OVERLAY_ROOT_ID;
    host.className = SINGLE_FILE_UI_CLASS;
    host.setAttribute("data-wblock-internal", "1");
    host.style.cssText = "all:initial;position:fixed;right:16px;bottom:16px;z-index:2147483647;pointer-events:auto;";
    const shadow = host.attachShadow ? host.attachShadow({ mode: "closed" }) : host;

    const style = document.createElement("style");
    style.textContent = `
      :host { all: initial; }
      .pill {
        font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", system-ui, sans-serif;
        font-size: 13px;
        line-height: 18px;
        color: #1c1c1e;
        background: rgba(255, 255, 255, 0.94);
        -webkit-backdrop-filter: blur(18px);
        backdrop-filter: blur(18px);
        border: 0.5px solid rgba(0, 0, 0, 0.12);
        border-radius: 14px;
        box-shadow: 0 8px 28px rgba(0, 0, 0, 0.16);
        padding: 10px 12px;
        min-width: 220px;
        max-width: min(340px, calc(100vw - 32px));
        display: flex;
        flex-direction: column;
        gap: 8px;
        box-sizing: border-box;
      }
      @media (prefers-color-scheme: dark) {
        .pill {
          color: #f2f2f7;
          background: rgba(28, 28, 30, 0.94);
          border-color: rgba(255, 255, 255, 0.14);
          box-shadow: 0 10px 30px rgba(0, 0, 0, 0.45);
        }
      }
      .top {
        display: flex;
        align-items: center;
        justify-content: space-between;
        gap: 10px;
      }
      .status {
        font-weight: 600;
        overflow: hidden;
        text-overflow: ellipsis;
        white-space: nowrap;
      }
      .sub {
        font-size: 12px;
        opacity: 0.72;
      }
      .bar-track {
        height: 4px;
        border-radius: 999px;
        background: rgba(120, 120, 128, 0.22);
        overflow: hidden;
      }
      .bar-fill {
        height: 100%;
        width: 8%;
        border-radius: 999px;
        background: #007aff;
        transition: width 160ms ease-out;
      }
      @media (prefers-reduced-motion: reduce) {
        .bar-fill { transition: none; }
      }
      .actions {
        display: flex;
        align-items: center;
        gap: 6px;
        flex-wrap: wrap;
      }
      button {
        font-family: inherit;
        font-size: 12px;
        font-weight: 600;
        border: 0;
        border-radius: 8px;
        padding: 5px 10px;
        cursor: pointer;
        background: rgba(120, 120, 128, 0.16);
        color: inherit;
      }
      button.primary {
        background: #007aff;
        color: #ffffff;
      }
      button.close {
        padding: 2px 7px;
        font-size: 14px;
        line-height: 16px;
        background: transparent;
        opacity: 0.7;
      }
      button:active { opacity: 0.75; }
    `;
    shadow.appendChild(style);

    const pill = document.createElement("div");
    pill.className = "pill";
    pill.setAttribute("role", "status");

    const top = document.createElement("div");
    top.className = "top";
    const textWrap = document.createElement("div");
    textWrap.style.cssText = "min-width:0;flex:1;";
    const statusEl = document.createElement("div");
    statusEl.className = "status";
    statusEl.textContent = "Saving page…";
    const subEl = document.createElement("div");
    subEl.className = "sub";
    textWrap.appendChild(statusEl);
    textWrap.appendChild(subEl);

    const closeBtn = document.createElement("button");
    closeBtn.type = "button";
    closeBtn.className = "close";
    closeBtn.textContent = "×";
    closeBtn.setAttribute("aria-label", "Close");
    top.appendChild(textWrap);
    top.appendChild(closeBtn);

    const track = document.createElement("div");
    track.className = "bar-track";
    const fill = document.createElement("div");
    fill.className = "bar-fill";
    track.appendChild(fill);

    const actions = document.createElement("div");
    actions.className = "actions";
    const cancelBtn = document.createElement("button");
    cancelBtn.type = "button";
    cancelBtn.textContent = "Cancel";
    cancelBtn.addEventListener("click", () => {
      if (typeof onCancel === "function") onCancel();
    });
    actions.appendChild(cancelBtn);

    pill.appendChild(top);
    pill.appendChild(track);
    pill.appendChild(actions);
    shadow.appendChild(pill);

    let autoDismissTimer = null;
    const destroy = () => {
      clearTimeout(autoDismissTimer);
      autoDismissTimer = null;
      if (host.parentNode) host.parentNode.removeChild(host);
      if (activeOverlay === api) activeOverlay = null;
    };

    closeBtn.addEventListener("click", () => {
      if (typeof onCancel === "function" && activeCapture) onCancel();
      destroy();
    });

    document.documentElement.appendChild(host);

    const api = {
      update(label, detail, fraction) {
        statusEl.textContent = label || "Saving page…";
        subEl.textContent = detail || "";
        subEl.hidden = !detail;
        if (Number.isFinite(fraction)) {
          const pct = Math.max(5, Math.min(100, Math.round(fraction * 100)));
          fill.style.width = `${pct}%`;
        }
      },
      showDone({ title, detail, buttons = [], autoDismissMs = 12000 }) {
        statusEl.textContent = title || "Page saved";
        subEl.textContent = detail || "";
        subEl.hidden = !detail;
        fill.style.width = "100%";
        fill.style.background = "#34c759";
        actions.textContent = "";
        for (const btnSpec of buttons) {
          const btn = document.createElement("button");
          btn.type = "button";
          if (btnSpec.primary) btn.className = "primary";
          btn.textContent = btnSpec.label;
          btn.addEventListener("click", () => {
            clearTimeout(autoDismissTimer);
            btnSpec.onClick();
          });
          actions.appendChild(btn);
        }
        clearTimeout(autoDismissTimer);
        if (autoDismissMs > 0) {
          autoDismissTimer = setTimeout(destroy, autoDismissMs);
        }
      },
      showError(message) {
        statusEl.textContent = "Save failed";
        subEl.textContent = message || "";
        subEl.hidden = !message;
        fill.style.width = "100%";
        fill.style.background = "#ff3b30";
        actions.textContent = "";
        clearTimeout(autoDismissTimer);
        autoDismissTimer = setTimeout(destroy, 5000);
      },
      destroy
    };
    activeOverlay = api;
    return api;
  };

  // ---------------------------------------------------------------------------
  // Foreground Download & Web Share (supports both UTF-8 HTML and binary SingleFileZ)
  // ---------------------------------------------------------------------------

  const makeArchiveBlob = payload => {
    if (payload instanceof Uint8Array) {
      return new Blob([payload], { type: "text/html" });
    }
    return new Blob([String(payload || "")], { type: "text/html;charset=utf-8" });
  };

  const triggerBrowserDownload = (payload, filename) => {
    const blob = makeArchiveBlob(payload);
    const blobUrl = URL.createObjectURL(blob);
    const link = document.createElement("a");
    link.href = blobUrl;
    link.download = filename;
    link.style.display = "none";
    const mount = document.body || document.documentElement;
    if (mount) mount.appendChild(link);
    link.click();
    if (link.parentNode) link.parentNode.removeChild(link);
    setTimeout(() => URL.revokeObjectURL(blobUrl), 5000);
    return blob;
  };

  const canWebShareHtml = () => {
    try {
      if (typeof navigator === "undefined" || typeof navigator.share !== "function" || typeof File !== "function") {
        return false;
      }
      if (typeof navigator.canShare === "function") {
        const probe = new File(["<!DOCTYPE html>"], "page.html", { type: "text/html" });
        return navigator.canShare({ files: [probe] });
      }
      return true;
    } catch {
      return false;
    }
  };

  const triggerWebShare = async (payload, filename, title) => {
    const type = payload instanceof Uint8Array ? "text/html" : "text/html;charset=utf-8";
    const file = new File([payload], filename, { type });
    await navigator.share({ title: title || filename, files: [file] });
  };

  // ---------------------------------------------------------------------------
  // Core Capture Routine (powered by single-file-core)
  // ---------------------------------------------------------------------------

  const captureDocument = async ({
    doc = document,
    pageUrl = location.href,
    options: rawOptions = {},
    fetchResourceOverride = null,
    onProgress = null,
    isCancelled = null,
    onRegisterCancel = null
  } = {}) => {
    const options = normalizeOptions(rawOptions);
    const view = doc.defaultView || (typeof window !== "undefined" ? window : null);
    const sf = globalThis.singlefile;
    if (!sf || typeof sf.init !== "function") {
      throw new Error("SingleFile core engine failed to load.");
    }

    ensureSingleFileInitialized(sf);

    const prevFetchOverride = activeFetchOverride;
    const prevMaxBytes = activeMaxResourceBytes;
    const prevPageUrl = activePageUrl;
    activeFetchOverride = fetchResourceOverride;
    activeMaxResourceBytes = options.maxResourceSizeMB * 1024 * 1024;
    activePageUrl = pageUrl;

    let unmarkSelection = null;
    let framesSessionId = null;
    let processor = null;
    let zipWorkerBlobUrl = null;
    let resourceDone = 0;
    let resourceTotal = 0;

    const checkCancelled = () => {
      if (typeof isCancelled === "function" && isCancelled()) {
        const err = new Error("Capture cancelled.");
        err.code = "CANCELLED";
        throw err;
      }
    };

    try {
      let targetDoc = doc;
      let readerTitle = null;

      if (options.mode === "reader") {
        const extracted = extractReadableArticle(doc, pageUrl);
        readerTitle = extracted.title;
        if (extracted.readerDoc) {
          targetDoc = extracted.readerDoc;
        }
      } else if (options.mode === "selection") {
        unmarkSelection = markSelectionForSingleFile(doc, sf.helper);
        if (!unmarkSelection) {
          const err = new Error("No text or content is currently selected on this page.");
          err.code = "NO_SELECTION";
          throw err;
        }
      }

      const isReaderMode = options.mode === "reader";
      const useSingleFileZ = Boolean(options.compressContent && options.zipScript);
      if (useSingleFileZ && options.zipWorkerScript && typeof Blob === "function" && typeof URL !== "undefined" && typeof URL.createObjectURL === "function") {
        try {
          zipWorkerBlobUrl = URL.createObjectURL(new Blob([options.zipWorkerScript], { type: "application/javascript" }));
        } catch {
          zipWorkerBlobUrl = null;
        }
      }

      if (sf.helper && typeof sf.helper.initDoc === "function") {
        sf.helper.initDoc(targetDoc);
      }

      const sfOptions = {
        url: pageUrl,
        doc: targetDoc,
        win: view || globalThis,
        applicationName: "wBlock SingleFile",
        applicationVersion: "2.1.1",
        removeHiddenElements: isReaderMode ? false : options.removeHiddenElements,
        removeUnusedStyles: isReaderMode ? false : options.removeUnusedStyles,
        removeUnusedFonts: isReaderMode ? false : options.removeAlternativeFonts,
        removeAlternativeFonts: options.removeAlternativeFonts,
        removeAlternativeImages: options.removeAlternativeImages,
        removeAlternativeMedias: true,
        groupDuplicateImages: true,
        removeFrames: isReaderMode ? true : options.removeFrames,
        blockScripts: options.removeScripts,
        blockAudios: true,
        blockVideos: true,
        loadDeferredContent: isReaderMode ? false : options.loadDeferredImages,
        loadDeferredContentMaxIdleTime: 1500,
        loadDeferredContentDispatchScrollEvent: true,
        loadDeferredContentKeepZoomLevel: false,
        compressHTML: options.compressHTML,
        compressCSS: options.compressHTML,
        insertCanonicalLink: true,
        insertMetaCSP: options.blockExternalRequests,
        insertMetaNoIndex: false,
        resolveLinks: true,
        resolveFragmentIdentifierURLs: false,
        removeImports: true,
        removeSavedDate: false,
        includeInfobar: false,
        maxResourceSizeEnabled: true,
        maxResourceSize: options.maxResourceSizeMB,
        networkTimeout: 15000,
        selected: options.mode === "selection",
        compressContent: useSingleFileZ,
        selfExtractingArchive: useSingleFileZ,
        zipScript: useSingleFileZ ? options.zipScript : undefined,
        zipWorkerURI: zipWorkerBlobUrl || undefined,
        onprogress: async event => {
          if (!event || (processor && processor.cancelled)) return;
          if (event.type === event.RESOURCES_INITIALIZED) {
            resourceTotal = Number(event.detail && event.detail.max) || 0;
            if (!isReaderMode && options.loadDeferredImages && sf.processors && sf.processors.lazy && typeof sf.processors.lazy.resetZoomLevel === "function") {
              try { sf.processors.lazy.resetZoomLevel(sfOptions); } catch {}
            }
          }
          if (event.type === event.RESOURCE_LOADED) {
            resourceDone += 1;
          }
          if (typeof onProgress === "function" && (event.type === event.RESOURCES_INITIALIZED || event.type === event.RESOURCE_LOADED)) {
            const fraction = resourceTotal > 0
              ? Math.min(0.92, 0.12 + 0.80 * (resourceDone / resourceTotal))
              : 0.25;
            onProgress({
              phase: "resources",
              done: resourceDone,
              total: resourceTotal,
              fraction
            });
          }
        }
      };

      processor = new sf.SingleFile(sfOptions);
      if (typeof onRegisterCancel === "function") {
        onRegisterCancel(() => {
          try { processor.cancel(); } catch {}
          if (sf.processors && sf.processors.lazy && typeof sf.processors.lazy.resetZoomLevel === "function") {
            try { sf.processors.lazy.resetZoomLevel(sfOptions); } catch {}
          }
        });
      }

      checkCancelled();

      // Wake lazy-loaded content and collect cross-origin iframes (when not in Reader Mode).
      if (!isReaderMode) {
        const preTasks = [];
        if (options.loadDeferredImages && sf.processors && sf.processors.lazy && typeof sf.processors.lazy.process === "function") {
          preTasks.push(Promise.resolve(sf.processors.lazy.process(sfOptions)).catch(() => {}));
        }
        const frameTree = sf.processors && sf.processors.frameTree;
        const hasChildFrames = view && view.frames && view.frames.length > 0;
        if (!options.removeFrames && frameTree && typeof frameTree.getAsync === "function" && hasChildFrames) {
          const framePromise = options.loadDeferredImages
            ? new Promise(resolve => setTimeout(() => resolve(frameTree.getAsync(sfOptions).catch(() => [])), 350))
            : frameTree.getAsync(sfOptions).catch(() => []);
          preTasks.push(framePromise.then(frames => {
            sfOptions.frames = frames;
            framesSessionId = frames && frames.sessionId;
          }));
        }
        if (preTasks.length > 0) {
          await Promise.all(preTasks);
        }
      }

      checkCancelled();
      await processor.run();
      checkCancelled();

      const pageData = await processor.getPageData();
      checkCancelled();

      const savedDate = new Date();
      const title = readerTitle
        || (pageData && pageData.title && String(pageData.title).trim())
        || (doc.title && String(doc.title).trim())
        || (() => { try { return new URL(pageUrl).hostname || "Saved Page"; } catch { return "Saved Page"; } })();
      const filename = sanitizeFilename(title, pageUrl, savedDate);

      let htmlString = null;
      let binaryBytes = null;
      let isSingleFileZ = false;

      if (useSingleFileZ && sf.processors && sf.processors.compression && typeof sf.processors.compression.process === "function") {
        if (typeof onProgress === "function") {
          onProgress({ phase: "compressing", done: resourceDone, total: resourceTotal, fraction: 0.94 });
        }
        const zipBlob = await sf.processors.compression.process(pageData, {
          url: pageData.url || pageUrl,
          selfExtractingArchive: true,
          insertMetaCSP: options.blockExternalRequests,
          insertCanonicalLink: true,
          insertMetaNoIndex: false,
          removeSavedDate: false,
          zipScript: options.zipScript,
          zipWorkerURI: zipWorkerBlobUrl || undefined
        });
        const buf = await zipBlob.arrayBuffer();
        binaryBytes = new Uint8Array(buf);
        isSingleFileZ = true;
      } else {
        htmlString = typeof pageData.content === "string" ? pageData.content : "";
        if (!htmlString) {
          throw new Error("SingleFile produced an empty document.");
        }
      }

      const byteLength = isSingleFileZ
        ? binaryBytes.byteLength
        : (typeof TextEncoder === "function" ? new TextEncoder().encode(htmlString).byteLength : htmlString.length);

      const rawViewportWidth = Number(
        (view && view.innerWidth)
        || (doc.documentElement && doc.documentElement.clientWidth)
        || 0
      );
      const viewportWidth = Number.isFinite(rawViewportWidth) && rawViewportWidth >= 240 && rawViewportWidth <= 4096
        ? Math.round(rawViewportWidth)
        : null;

      return {
        ok: true,
        html: htmlString,
        binaryBytes,
        isSingleFileZ,
        title,
        url: pageUrl,
        host: (() => { try { return new URL(pageUrl).hostname; } catch { return ""; } })(),
        filename,
        byteLength,
        resourceCount: resourceDone,
        selectionOnly: options.mode === "selection",
        readerMode: isReaderMode,
        viewportWidth,
        savedAt: savedDate.toISOString()
      };
    } finally {
      if (typeof unmarkSelection === "function") {
        try { unmarkSelection(); } catch {}
      }
      if (framesSessionId && sf.processors && sf.processors.frameTree && typeof sf.processors.frameTree.cleanup === "function") {
        try { sf.processors.frameTree.cleanup(framesSessionId); } catch {}
      }
      if (zipWorkerBlobUrl && typeof URL !== "undefined" && typeof URL.revokeObjectURL === "function") {
        try { URL.revokeObjectURL(zipWorkerBlobUrl); } catch {}
      }
      activeFetchOverride = prevFetchOverride;
      activeMaxResourceBytes = prevMaxBytes;
      activePageUrl = prevPageUrl;
    }
  };

  // ---------------------------------------------------------------------------
  // Native Upload Helper (chunked IPC to background so iOS Safari stays memory-safe)
  // ---------------------------------------------------------------------------

  const uploadArchiveToBackground = async (result, exportFormat) => {
    if (typeof browser === "undefined" || !browser.runtime || typeof browser.runtime.sendMessage !== "function") {
      return null;
    }
    const rawBytes = result.isSingleFileZ
      ? result.binaryBytes
      : (typeof TextEncoder === "function"
        ? new TextEncoder().encode(result.html || "")
        : Uint8Array.from(Array.from(result.html || "", c => c.charCodeAt(0) & 0xff)));

    // Small UTF-8 HTML payloads use the direct single-message path (fast & test-compatible).
    if (!result.isSingleFileZ && rawBytes.byteLength <= CONTENT_IPC_CHUNK_BYTES) {
      return browser.runtime.sendMessage({
        action: "wblock:singlefile:storeNativeArchive",
        title: result.title,
        url: result.url,
        host: result.host,
        filename: result.filename,
        html: result.html,
        byteLength: rawBytes.byteLength,
        resourceCount: result.resourceCount,
        selectionOnly: result.selectionOnly,
        viewportWidth: result.viewportWidth,
        exportFormat,
        savedAt: result.savedAt
      }).catch(() => null);
    }

    // Large or binary SingleFileZ payloads stream directly in 2 MB base64 chunks to avoid iOS Jetsam spikes.
    const totalChunks = Math.max(1, Math.ceil(rawBytes.byteLength / CONTENT_IPC_CHUNK_BYTES));
    const begin = await browser.runtime.sendMessage({
      action: "wblock:singlefile:beginArchiveStream",
      title: result.title,
      url: result.url,
      host: result.host,
      filename: result.filename,
      totalBytes: rawBytes.byteLength,
      resourceCount: result.resourceCount,
      selectionOnly: result.selectionOnly,
      viewportWidth: result.viewportWidth,
      isSingleFileZ: result.isSingleFileZ === true,
      savedAt: result.savedAt
    }).catch(() => null);

    if (!begin || begin.ok !== true || !begin.uploadId) {
      // Fall back to direct base64 upload if streaming endpoint isn't available.
      return browser.runtime.sendMessage({
        action: "wblock:singlefile:storeNativeArchive",
        title: result.title,
        url: result.url,
        host: result.host,
        filename: result.filename,
        binaryBase64: bytesToBase64(rawBytes),
        isSingleFileZ: result.isSingleFileZ === true,
        byteLength: rawBytes.byteLength,
        resourceCount: result.resourceCount,
        selectionOnly: result.selectionOnly,
        viewportWidth: result.viewportWidth,
        exportFormat,
        savedAt: result.savedAt
      }).catch(() => null);
    }

    const uploadId = begin.uploadId;
    for (let idx = 0; idx < totalChunks; idx += 1) {
      const start = idx * CONTENT_IPC_CHUNK_BYTES;
      const end = Math.min(rawBytes.byteLength, start + CONTENT_IPC_CHUNK_BYTES);
      const chunkResp = await browser.runtime.sendMessage({
        action: "wblock:singlefile:appendArchiveStream",
        uploadId,
        dataBase64: bytesToBase64(rawBytes.subarray(start, end))
      }).catch(() => null);
      if (!chunkResp || chunkResp.ok !== true) {
        await browser.runtime.sendMessage({ action: "wblock:singlefile:cancelArchiveStream", uploadId }).catch(() => {});
        return chunkResp || { ok: false, fallbackToBrowserDownload: true, error: "Archive upload failed" };
      }
    }

    return browser.runtime.sendMessage({
      action: "wblock:singlefile:finishArchiveStream",
      uploadId,
      exportFormat
    }).catch(() => null);
  };

  // ---------------------------------------------------------------------------
  // Interactive Save Flow (Popup / Context Menu)
  // ---------------------------------------------------------------------------

  const runInteractiveSave = async rawOptions => {
    if (activeCapture) {
      return { ok: false, error: "A page save is already in progress." };
    }
    const options = normalizeOptions(rawOptions);
    const isPdfExport = options.exportFormat === "pdf";
    const isImageExport = options.exportFormat === "image";
    const isNativeDocExport = isPdfExport || isImageExport;
    const state = { cancelled: false, cancelProcessor: null };
    activeCapture = state;

    const overlay = createOverlay(() => {
      state.cancelled = true;
      if (typeof state.cancelProcessor === "function") {
        state.cancelProcessor();
      }
    });

    const t = (key, fallback) => {
      try {
        return (typeof browser !== "undefined" && browser.i18n && browser.i18n.getMessage(key)) || fallback;
      } catch {
        return fallback;
      }
    };

    const progressTitle = isPdfExport
      ? t("singlefile_status_preparing_pdf", "Preparing PDF…")
      : isImageExport
        ? t("singlefile_status_preparing_image", "Preparing image…")
        : options.mode === "reader"
          ? t("singlefile_status_capturing_reader", "Extracting article…")
          : options.mode === "selection"
            ? t("singlefile_status_capturing_selection", "Saving selection…")
            : t("singlefile_status_capturing", "Saving page…");

    try {
      overlay.update(progressTitle, "", 0.08);

      const result = await captureDocument({
        doc: document,
        pageUrl: location.href,
        options,
        isCancelled: () => state.cancelled,
        onRegisterCancel: fn => {
          state.cancelProcessor = fn;
        },
        onProgress: p => {
          if (state.cancelled) return;
          const detail = p.phase === "compressing"
            ? t("singlefile_status_compressing", "Compressing SingleFileZ…")
            : (p.total > 0 ? `${p.done} / ${p.total}` : "");
          overlay.update(progressTitle, detail, p.fraction);
          if (typeof browser !== "undefined" && browser.runtime && typeof browser.runtime.sendMessage === "function") {
            browser.runtime.sendMessage({
              action: "wblock:singlefile:progress",
              done: p.done,
              total: p.total,
              fraction: p.fraction
            }).catch(() => {});
          }
        }
      });

      const downloadPayload = result.isSingleFileZ ? result.binaryBytes : result.html;

      let nativeResult = null;
      if (options.saveToApp) {
        overlay.update(t("singlefile_status_archiving", "Saving to wBlock…"), formatByteSize(result.byteLength), 0.96);
        nativeResult = await uploadArchiveToBackground(
          result,
          isNativeDocExport ? options.exportFormat : undefined
        );
      }

      const savedToApp = Boolean(nativeResult && nativeResult.ok);
      const shouldAutoDownload = !isNativeDocExport && (options.downloadInBrowser || !savedToApp);
      if (shouldAutoDownload) {
        try {
          triggerBrowserDownload(downloadPayload, result.filename);
        } catch {
          // On iOS Safari if gesture expired, user can still tap Download button on the toast.
        }
      }

      const openInWBlock = () => {
        if (!nativeResult || !nativeResult.appUrl) return;
        browser.runtime.sendMessage({
          action: "wblock:singlefile:openSavedPages",
          pageId: nativeResult.pageId || "",
          exportFormat: isNativeDocExport ? options.exportFormat : undefined,
          appUrl: nativeResult.appUrl
        }).then(resp => {
          if (!resp || resp.opened !== true) {
            window.location.href = nativeResult.appUrl;
          }
        }).catch(() => {
          window.location.href = nativeResult.appUrl;
        });
      };

      const isPasteboardHandoff = Boolean(nativeResult && nativeResult.handoff === "pasteboard");
      if (savedToApp && (isNativeDocExport || isPasteboardHandoff) && options.autoOpenInApp !== false) {
        openInWBlock();
      }

      const buttons = [];
      if (savedToApp) {
        const openLabel = isPdfExport
          ? t("singlefile_action_export_pdf", "Export PDF in wBlock")
          : isImageExport
            ? t("singlefile_action_export_image", "Export Image in wBlock")
            : t("singlefile_action_open_app", "Open in wBlock");
        buttons.push({
          label: openLabel,
          primary: true,
          onClick: openInWBlock
        });
      }
      buttons.push({
        label: t("singlefile_action_download_html", "Download .html"),
        primary: !savedToApp,
        onClick: () => {
          triggerBrowserDownload(downloadPayload, result.filename);
        }
      });
      if (canWebShareHtml()) {
        buttons.push({
          label: t("singlefile_action_share", "Share"),
          primary: false,
          onClick: () => {
            triggerWebShare(downloadPayload, result.filename, result.title).catch(() => {});
          }
        });
      }

      const doneTitle = savedToApp
        ? (isPdfExport
          ? t("singlefile_status_ready_pdf", "Ready to export PDF")
          : isImageExport
            ? t("singlefile_status_ready_image", "Ready to export image")
            : t("singlefile_status_saved_to_app", "Saved to wBlock"))
        : t("singlefile_status_saved", "Page saved");

      const badges = [formatByteSize(result.byteLength)];
      if (result.resourceCount > 0) {
        badges.push(`${result.resourceCount} ${t("singlefile_resources_unit", "resources")}`);
      }
      if (result.isSingleFileZ) badges.push("ZIP");
      if (result.readerMode) badges.push(t("singlefile_badge_reader", "Reader"));

      overlay.showDone({
        title: doneTitle,
        detail: badges.join(" · "),
        buttons,
        autoDismissMs: 12000
      });

      return {
        ok: true,
        title: result.title,
        filename: result.filename,
        byteLength: result.byteLength,
        resourceCount: result.resourceCount,
        selectionOnly: result.selectionOnly,
        readerMode: result.readerMode,
        isSingleFileZ: result.isSingleFileZ,
        viewportWidth: result.viewportWidth,
        exportFormat: options.exportFormat,
        savedToApp,
        handoff: isPasteboardHandoff ? "pasteboard" : null,
        pageId: nativeResult && nativeResult.pageId ? nativeResult.pageId : null,
        appUrl: nativeResult && nativeResult.appUrl ? nativeResult.appUrl : null
      };
    } catch (error) {
      const msg = error && error.message ? error.message : String(error);
      if (error && error.code === "CANCELLED") {
        overlay.destroy();
        return { ok: false, cancelled: true, error: msg };
      }
      overlay.showError(msg);
      return { ok: false, code: error && error.code ? error.code : undefined, error: msg };
    } finally {
      activeCapture = null;
    }
  };

  if (typeof browser !== "undefined" && browser.runtime && browser.runtime.onMessage) {
    browser.runtime.onMessage.addListener((message, _sender, sendResponse) => {
      if (!message || typeof message !== "object") return undefined;
      if (message.action === "wblock:singlefile:capture") {
        runInteractiveSave(message.options).then(sendResponse, error => {
          sendResponse({ ok: false, error: String(error && error.message ? error.message : error) });
        });
        return true;
      }
      if (message.action === "wblock:singlefile:cancel") {
        if (activeCapture) {
          activeCapture.cancelled = true;
          if (typeof activeCapture.cancelProcessor === "function") {
            activeCapture.cancelProcessor();
          }
        }
        sendResponse({ ok: true });
        return false;
      }
      return undefined;
    });
  }

  globalThis.__wblockPageArchiver = {
    DEFAULT_OPTIONS,
    normalizeOptions,
    parseSrcset,
    pickBestSrcsetCandidate,
    sanitizeFilename,
    escapeHtmlComment,
    markSelectionForSingleFile,
    extractReadableArticle,
    captureDocument,
    runInteractiveSave
  };
})();
