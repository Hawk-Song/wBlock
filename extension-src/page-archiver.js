/**
 * wBlock SingleFile Page Archiver
 *
 * Self-contained, zero-dependency webpage archiver inspired by SingleFile.
 * Captures the live rendered DOM (including form state, canvas snapshots,
 * Shadow DOM, adopted stylesheets, CSSOM rules, same-origin iframes,
 * lazy-loaded images, fonts, icons, and inline/external CSS resources)
 * into a single self-contained offline HTML file.
 *
 * Injected on-demand only when the user invokes Save Page or Save Selection.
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

  if (globalThis.__wblockPageArchiverInstalled) {
    return;
  }
  globalThis.__wblockPageArchiverInstalled = true;

  const OVERLAY_ROOT_ID = "wblock-singlefile-root";
  const MAX_IMPORT_DEPTH = 8;
  const MAX_IFRAME_DEPTH = 4;
  const FETCH_CONCURRENCY = 6;
  const DEFAULT_MAX_RESOURCE_BYTES = 10 * 1024 * 1024;
  const DEFAULT_MAX_TOTAL_BYTES = 40 * 1024 * 1024;

  const DEFAULT_OPTIONS = Object.freeze({
    mode: "page",
    exportFormat: "html",
    removeScripts: true,
    removeHiddenElements: true,
    removeAlternativeFonts: true,
    removeAlternativeImages: true,
    removeFrames: false,
    loadDeferredImages: true,
    compressHTML: true,
    blockExternalRequests: true,
    insertInfobar: true,
    saveToApp: true,
    downloadInBrowser: true,
    maxResourceSizeMB: 10
  });

  const NON_RENDERED_TAGS = new Set([
    "HTML", "HEAD", "BODY", "TITLE", "BASE", "LINK", "META", "STYLE",
    "TEMPLATE", "SVG", "DEFS", "SYMBOL", "CLIPPATH", "MASK",
    "LINEARGRADIENT", "RADIALGRADIENT", "PATTERN", "FILTER", "MARKER",
    "STOP", "SOURCE", "TRACK", "OPTION", "OPTGROUP", "DATALIST",
    "COL", "COLGROUP", "MAP", "AREA"
  ]);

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

  const EXT_MIME_MAP = {
    png: "image/png",
    jpg: "image/jpeg",
    jpeg: "image/jpeg",
    gif: "image/gif",
    webp: "image/webp",
    avif: "image/avif",
    svg: "image/svg+xml",
    ico: "image/x-icon",
    bmp: "image/bmp",
    woff2: "font/woff2",
    woff: "font/woff",
    ttf: "font/ttf",
    otf: "font/otf",
    eot: "application/vnd.ms-fontobject",
    css: "text/css",
    mp4: "video/mp4",
    webm: "video/webm",
    mp3: "audio/mpeg"
  };

  let activeCapture = null;
  let activeOverlay = null;

  const normalizeOptions = raw => {
    const src = raw && typeof raw === "object" ? raw : {};
    const maxMB = Number(src.maxResourceSizeMB);
    const rawExport = typeof src.exportFormat === "string" ? src.exportFormat.toLowerCase() : "html";
    const exportFormat = rawExport === "pdf" || rawExport === "image" ? rawExport : "html";
    const isNativeExport = exportFormat === "pdf" || exportFormat === "image";
    return {
      mode: src.mode === "selection" ? "selection" : "page",
      exportFormat,
      removeScripts: src.removeScripts !== false,
      removeHiddenElements: src.removeHiddenElements !== false,
      removeAlternativeFonts: src.removeAlternativeFonts !== false,
      removeAlternativeImages: src.removeAlternativeImages !== false,
      removeFrames: src.removeFrames === true,
      loadDeferredImages: src.loadDeferredImages !== false,
      compressHTML: src.compressHTML !== false,
      blockExternalRequests: src.blockExternalRequests !== false,
      insertInfobar: src.insertInfobar !== false,
      saveToApp: isNativeExport ? true : src.saveToApp !== false,
      downloadInBrowser: isNativeExport ? false : src.downloadInBrowser === true,
      maxResourceSizeMB: Number.isFinite(maxMB) && maxMB >= 1 && maxMB <= 25 ? maxMB : DEFAULT_OPTIONS.maxResourceSizeMB
    };
  };

  const isHttpUrl = raw => {
    if (typeof raw !== "string") return false;
    const trimmed = raw.trim();
    if (!trimmed || trimmed.length > 8192) return false;
    try {
      const parsed = new URL(trimmed);
      return parsed.protocol === "http:" || parsed.protocol === "https:";
    } catch {
      return false;
    }
  };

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

  const guessMimeType = (url, headerMime) => {
    if (typeof headerMime === "string" && headerMime.trim()) {
      const clean = headerMime.split(";")[0].trim().toLowerCase();
      if (clean && clean !== "application/octet-stream" && clean !== "binary/octet-stream") {
        return clean;
      }
    }
    if (typeof url === "string") {
      try {
        const pathname = new URL(url).pathname;
        const match = /\.([a-z0-9]{2,5})$/i.exec(pathname);
        if (match) {
          const ext = match[1].toLowerCase();
          if (EXT_MIME_MAP[ext]) return EXT_MIME_MAP[ext];
        }
      } catch {
        // Ignore invalid URL
      }
    }
    return "application/octet-stream";
  };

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

  const escapeHtmlComment = text => String(text || "").replace(/--!?>/g, "-- >").replace(/--/g, "- -");

  const serializeDoctype = doctype => {
    if (!doctype) return "<!DOCTYPE html>";
    const name = doctype.name || "html";
    const pub = doctype.publicId ? ` PUBLIC "${doctype.publicId}"` : "";
    const sys = doctype.systemId
      ? (doctype.publicId ? ` "${doctype.systemId}"` : ` SYSTEM "${doctype.systemId}"`)
      : "";
    return `<!DOCTYPE ${name}${pub}${sys}>`;
  };

  /**
   * Parses an HTML srcset attribute safely even when image CDN URLs contain commas
   * (e.g. Cloudinary/Imgix transforms like `https://cdn/w_800,q_auto/a.jpg 2x, ...`).
   */
  const parseSrcset = raw => {
    if (typeof raw !== "string" || !raw.trim()) return [];
    const entries = [];
    const input = raw.trim();
    let index = 0;
    const len = input.length;

    while (index < len) {
      while (index < len && /[\s,]/.test(input[index])) index += 1;
      if (index >= len) break;

      let urlStart = index;
      let url = "";
      let descriptor = "";

      if (input.slice(index, index + 5).toLowerCase() === "data:") {
        // data: URI may contain one comma before the base64 payload, then whitespace before descriptor
        while (index < len && !/\s/.test(input[index])) index += 1;
        url = input.slice(urlStart, index);
        const commaEnd = url.endsWith(",");
        if (commaEnd) {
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

      if (url) {
        entries.push({ url, descriptor });
      }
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
        // Prefer sharp desktop/retina widths up to 1920px over oversized raw masters.
        score = w <= 1920 ? 10000 + w : Math.max(1, 10000 - (w - 1920));
      }
      if (score > bestScore) {
        bestScore = score;
        best = entry;
      }
    }
    return best;
  };

  const splitTopLevelCommaList = value => {
    const items = [];
    let current = "";
    let depth = 0;
    let quote = null;
    let escaped = false;
    for (let i = 0; i < value.length; i += 1) {
      const ch = value[i];
      if (escaped) {
        current += ch;
        escaped = false;
        continue;
      }
      if (ch === "\\") {
        current += ch;
        escaped = true;
        continue;
      }
      if (quote) {
        current += ch;
        if (ch === quote) quote = null;
        continue;
      }
      if (ch === '"' || ch === "'") {
        quote = ch;
        current += ch;
        continue;
      }
      if (ch === "(") {
        depth += 1;
        current += ch;
        continue;
      }
      if (ch === ")") {
        depth = Math.max(0, depth - 1);
        current += ch;
        continue;
      }
      if (ch === "," && depth === 0) {
        if (current.trim()) items.push(current.trim());
        current = "";
        continue;
      }
      current += ch;
    }
    if (current.trim()) items.push(current.trim());
    return items;
  };

  const fontCandidatePriority = item => {
    const lower = item.toLowerCase();
    if (/format\(\s*['"]?woff2['"]?\s*\)|\.woff2(?:[?#)'"\s]|$)/.test(lower)) return 100;
    if (/format\(\s*['"]?woff['"]?\s*\)|\.woff(?:[?#)'"\s]|$)/.test(lower)) return 80;
    if (/format\(\s*['"]?(?:truetype|opentype)['"]?\s*\)|\.(?:ttf|otf)(?:[?#)'"\s]|$)/.test(lower)) return 60;
    if (/format\(\s*['"]?svg['"]?\s*\)|\.svg(?:[?#)'"\s]|$)/.test(lower)) return 30;
    if (/format\(\s*['"]?embedded-opentype['"]?\s*\)|\.eot(?:[?#)'"\s]|$)/.test(lower)) return 10;
    return 40;
  };

  /**
   * Prunes redundant legacy font formats inside @font-face blocks when
   * `removeAlternativeFonts` is enabled, preferring woff2 > woff > ttf/otf.
   */
  const optimizeFontFaces = cssText => {
    if (typeof cssText !== "string" || !/@font-face\b/i.test(cssText)) return cssText;
    return cssText.replace(/@font-face\s*\{([^{}]*)\}/gi, (fullMatch, body) => {
      const optimizedBody = body.replace(/\bsrc\s*:\s*([^;]+)(;?)/gi, (declMatch, value, semi) => {
        const items = splitTopLevelCommaList(value);
        if (items.length <= 1) return declMatch;
        const locals = [];
        const remotes = [];
        for (const item of items) {
          if (/^local\s*\(/i.test(item)) {
            locals.push(item);
          } else if (/url\s*\(/i.test(item)) {
            remotes.push(item);
          }
        }
        if (remotes.length <= 1) return declMatch;
        remotes.sort((a, b) => fontCandidatePriority(b) - fontCandidatePriority(a));
        const kept = [...locals, remotes[0]];
        return `src:${kept.join(",")}${semi}`;
      });
      return `@font-face{${optimizedBody}}`;
    });
  };

  /**
   * Collapses safe inter-tag whitespace and strips non-header HTML comments
   * while strictly preserving <pre>, <code>, <textarea>, <style>, and <script>.
   */
  const compressHtml = html => {
    if (typeof html !== "string" || !html) return html;
    const rawBlocks = [];
    const placeholder = idx => `\u0000WBLOCK_RAW_${idx}\u0000`;

    // Protect the leading DOCTYPE + SingleFile metadata comment if present.
    let working = html.replace(/^(\s*(?:<!DOCTYPE[^>]*>\s*)?<!--[\s\S]*?-->)/i, m => {
      const idx = rawBlocks.length;
      rawBlocks.push(m);
      return placeholder(idx);
    });

    // Protect whitespace-sensitive elements.
    working = working.replace(/<(pre|code|textarea|style|script)\b[^>]*>[\s\S]*?<\/\1>/gi, m => {
      const idx = rawBlocks.length;
      rawBlocks.push(m);
      return placeholder(idx);
    });

    // Remove remaining HTML comments (excluding IE conditional comments just in case).
    working = working.replace(/<!--(?![\s\S]*?\[if\b)[\s\S]*?-->/g, "");
    // Collapse whitespace between tags when it contains a newline.
    working = working.replace(/>\s*\n\s*</g, "><");
    // Collapse runs of multiple spaces/newlines in text segments.
    working = working.replace(/[ \t]{2,}/g, " ");

    // Restore protected blocks.
    working = working.replace(/\u0000WBLOCK_RAW_(\d+)\u0000/g, (_, idx) => rawBlocks[Number(idx)] || "");
    return working.trim();
  };

  const runPool = async (items, concurrency, worker, isCancelled) => {
    let cursor = 0;
    const count = Math.max(1, Math.min(concurrency, items.length || 1));
    const runners = [];
    for (let i = 0; i < count; i += 1) {
      runners.push((async () => {
        while (cursor < items.length) {
          if (isCancelled && isCancelled()) return;
          const idx = cursor;
          cursor += 1;
          await worker(items[idx], idx);
        }
      })());
    }
    await Promise.all(runners);
  };

  /**
   * Creates an isolated Shadow DOM progress & completion toast on the page.
   * Because the host element carries `id="wblock-singlefile-root"`, the archiver
   * always excludes it from the captured HTML snapshot.
   */
  const createOverlay = (onCancel) => {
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
      showDone({ title, detail, buttons = [], autoDismissMs = 10000 }) {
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

  /**
   * Triggers a foreground browser download via an ephemeral Blob URL.
   */
  const triggerBrowserDownload = (htmlString, filename) => {
    const blob = new Blob([htmlString], { type: "text/html;charset=utf-8" });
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

  const triggerWebShare = async (htmlString, filename, title) => {
    const file = new File([htmlString], filename, { type: "text/html;charset=utf-8" });
    await navigator.share({ title: title || filename, files: [file] });
  };

  /**
   * Builds a WeakSet of nodes that must be retained when capturing the user's
   * current selection (selected nodes, all their descendants, and all ancestors
   * up to document.body so CSS rules and theme classes remain intact).
   */
  const collectSelectionKeepNodes = doc => {
    const view = doc.defaultView || (typeof window !== "undefined" ? window : null);
    const selection = view && typeof view.getSelection === "function" ? view.getSelection() : null;
    if (!selection || selection.rangeCount === 0 || selection.isCollapsed) {
      return null;
    }

    const keep = new WeakSet();
    const partialTextBounds = new WeakMap();
    const markAncestors = node => {
      let cur = node;
      while (cur) {
        keep.add(cur);
        if (cur === doc.body || cur === doc.documentElement) break;
        cur = cur.parentNode;
      }
    };
    const markSubtree = node => {
      if (!node) return;
      keep.add(node);
      const children = node.childNodes;
      if (!children) return;
      for (let i = 0; i < children.length; i += 1) {
        markSubtree(children[i]);
      }
    };

    let hasAnyTextOrElement = false;
    for (let r = 0; r < selection.rangeCount; r += 1) {
      const range = selection.getRangeAt(r);
      if (!range || range.collapsed) continue;
      hasAnyTextOrElement = true;

      const common = range.commonAncestorContainer;
      markAncestors(common);

      if (range.startContainer && range.startContainer.nodeType === 3) {
        const len = range.startContainer.nodeValue ? range.startContainer.nodeValue.length : 0;
        const start = range.startOffset;
        const end = range.startContainer === range.endContainer ? range.endOffset : len;
        partialTextBounds.set(range.startContainer, { start, end });
        markAncestors(range.startContainer);
      }
      if (range.endContainer && range.endContainer.nodeType === 3 && range.endContainer !== range.startContainer) {
        partialTextBounds.set(range.endContainer, { start: 0, end: range.endOffset });
        markAncestors(range.endContainer);
      }

      if (typeof doc.createTreeWalker === "function" && common) {
        const rootNode = common.nodeType === 1 ? common : (common.parentNode || doc.body);
        if (rootNode) {
          const walker = doc.createTreeWalker(rootNode, 0xFFFFFFFF);
          let current = walker.currentNode;
          while (current) {
            let intersects = false;
            try {
              intersects = typeof range.intersectsNode === "function"
                ? range.intersectsNode(current)
                : (current === range.startContainer || current === range.endContainer);
            } catch {
              intersects = false;
            }
            if (intersects) {
              keep.add(current);
              markAncestors(current);
            }
            current = walker.nextNode();
          }
        }
      } else if (common) {
        markSubtree(common);
      }
    }

    return hasAnyTextOrElement ? { keep, partialTextBounds } : null;
  };

  /**
   * Core SingleFile page capture routine.
   * Can be invoked both from the browser extension message handler and directly
   * in unit tests with custom `fetchResource` / `doc` / `options`.
   */
  const captureDocument = async ({
    doc = document,
    pageUrl = location.href,
    options: rawOptions = {},
    fetchResourceOverride = null,
    onProgress = null,
    isCancelled = null,
    depth = 0,
    externalFrames = null
  } = {}) => {
    const options = normalizeOptions(rawOptions);
    const maxResourceBytes = options.maxResourceSizeMB * 1024 * 1024;
    const maxTotalBytes = DEFAULT_MAX_TOTAL_BYTES;
    const view = doc.defaultView || (typeof window !== "undefined" ? window : null);

    let selectionScope = null;
    if (options.mode === "selection" && depth === 0) {
      selectionScope = collectSelectionKeepNodes(doc);
      if (!selectionScope) {
        const err = new Error("No text or content is currently selected on this page.");
        err.code = "NO_SELECTION";
        throw err;
      }
    }

    const resourceCache = new Map();
    let totalFetchedBytes = 0;
    let totalResourcesQueued = 0;
    let totalResourcesDone = 0;
    const reportProgress = phase => {
      if (typeof onProgress !== "function") return;
      const frac = totalResourcesQueued > 0
        ? Math.min(0.95, 0.1 + 0.85 * (totalResourcesDone / totalResourcesQueued))
        : 0.15;
      onProgress({
        phase,
        done: totalResourcesDone,
        total: totalResourcesQueued,
        fraction: frac
      });
    };

    const checkCancelled = () => {
      if (typeof isCancelled === "function" && isCancelled()) {
        const err = new Error("Capture cancelled.");
        err.code = "CANCELLED";
        throw err;
      }
    };

    const pageOrigin = (() => {
      try {
        return new URL(pageUrl).origin;
      } catch {
        return "";
      }
    })();

    const fetchBinary = async (url, referer) => {
      checkCancelled();
      const cacheKey = `bin:${url}`;
      if (resourceCache.has(cacheKey)) {
        return resourceCache.get(cacheKey);
      }
      const promise = (async () => {
        if (totalFetchedBytes >= maxTotalBytes) return null;

        if (typeof fetchResourceOverride === "function") {
          const res = await fetchResourceOverride(url, { referer, maxBytes: maxResourceBytes, asText: false });
          if (res && res.ok) {
            const byteLength = Number(res.byteLength) || (res.base64 ? Math.floor(res.base64.length * 0.75) : 0);
            if (byteLength <= maxResourceBytes && totalFetchedBytes + byteLength <= maxTotalBytes) {
              totalFetchedBytes += byteLength;
              const mime = guessMimeType(url, res.mimeType);
              return `data:${mime};base64,${res.base64}`;
            }
          }
          return null;
        }

        // Fast same-origin fetch first (keeps session cookies for authenticated pages).
        let targetOrigin = "";
        try { targetOrigin = new URL(url).origin; } catch {}
        if (targetOrigin && targetOrigin === pageOrigin && typeof fetch === "function") {
          try {
            const resp = await fetch(url, { credentials: "include", cache: "force-cache" });
            if (resp && resp.ok) {
              const contentLen = Number(resp.headers && resp.headers.get ? resp.headers.get("content-length") : 0);
              if (!contentLen || contentLen <= maxResourceBytes) {
                const buf = await resp.arrayBuffer();
                if (buf.byteLength <= maxResourceBytes && totalFetchedBytes + buf.byteLength <= maxTotalBytes) {
                  totalFetchedBytes += buf.byteLength;
                  const mime = guessMimeType(url, resp.headers && resp.headers.get ? resp.headers.get("content-type") : "");
                  return `data:${mime};base64,${bytesToBase64(new Uint8Array(buf))}`;
                }
              }
            }
          } catch {
            // Fall through to privileged background fetch.
          }
        }

        if (typeof browser !== "undefined" && browser.runtime && typeof browser.runtime.sendMessage === "function") {
          try {
            const res = await browser.runtime.sendMessage({
              action: "wblock:singlefile:fetchResource",
              url,
              referer: referer || pageUrl,
              maxBytes: maxResourceBytes
            });
            if (res && res.ok && typeof res.base64 === "string") {
              const byteLength = Number(res.byteLength) || Math.floor(res.base64.length * 0.75);
              if (byteLength <= maxResourceBytes && totalFetchedBytes + byteLength <= maxTotalBytes) {
                totalFetchedBytes += byteLength;
                const mime = guessMimeType(url, res.mimeType);
                return `data:${mime};base64,${res.base64}`;
              }
            }
          } catch {
            // Best-effort resource fetch
          }
        }
        return null;
      })();
      resourceCache.set(cacheKey, promise);
      return promise;
    };

    const fetchText = async (url, referer) => {
      checkCancelled();
      const cacheKey = `txt:${url}`;
      if (resourceCache.has(cacheKey)) {
        return resourceCache.get(cacheKey);
      }
      const promise = (async () => {
        if (typeof fetchResourceOverride === "function") {
          const res = await fetchResourceOverride(url, { referer, maxBytes: maxResourceBytes, asText: true });
          if (res && res.ok) {
            if (typeof res.text === "string") return res.text;
            if (typeof res.base64 === "string") {
              const bin = atob(res.base64);
              const bytes = new Uint8Array(bin.length);
              for (let i = 0; i < bin.length; i += 1) bytes[i] = bin.charCodeAt(i);
              return new TextDecoder("utf-8").decode(bytes);
            }
          }
          return null;
        }

        let targetOrigin = "";
        try { targetOrigin = new URL(url).origin; } catch {}
        if (targetOrigin && targetOrigin === pageOrigin && typeof fetch === "function") {
          try {
            const resp = await fetch(url, { credentials: "include", cache: "force-cache" });
            if (resp && resp.ok) {
              const text = await resp.text();
              if (text.length <= maxResourceBytes) return text;
            }
          } catch {
            // Fall through to background fetch
          }
        }

        if (typeof browser !== "undefined" && browser.runtime && typeof browser.runtime.sendMessage === "function") {
          try {
            const res = await browser.runtime.sendMessage({
              action: "wblock:singlefile:fetchResource",
              url,
              referer: referer || pageUrl,
              maxBytes: maxResourceBytes,
              asText: true
            });
            if (res && res.ok) {
              if (typeof res.text === "string") return res.text;
              if (typeof res.base64 === "string") {
                const bin = atob(res.base64);
                const bytes = new Uint8Array(bin.length);
                for (let i = 0; i < bin.length; i += 1) bytes[i] = bin.charCodeAt(i);
                return new TextDecoder("utf-8").decode(bytes);
              }
            }
          } catch {
            // Ignore
          }
        }
        return null;
      })();
      resourceCache.set(cacheKey, promise);
      return promise;
    };

    const inlineCss = async (rawCss, baseUrl, visitedImports = new Set(), importDepth = 0) => {
      checkCancelled();
      if (typeof rawCss !== "string" || !rawCss.trim()) return "";
      let css = rawCss;

      // 1. Recursively inline @import statements.
      if (importDepth < MAX_IMPORT_DEPTH && /@import\b/i.test(css)) {
        const importPattern = /@import\s+(?:url\(\s*(['"]?)([^'")]+)\1\s*\)|(['"])([^'"]+)\3)\s*([^;]*);/gi;
        const importMatches = [];
        let m;
        while ((m = importPattern.exec(css)) !== null) {
          const rawHref = (m[2] || m[4] || "").trim();
          const media = (m[5] || "").trim();
          importMatches.push({ full: m[0], rawHref, media });
        }
        for (const imp of importMatches) {
          const resolved = resolveHttpUrl(imp.rawHref, baseUrl);
          if (!resolved || visitedImports.has(resolved)) {
            css = css.replace(imp.full, "");
            continue;
          }
          const nextVisited = new Set(visitedImports);
          nextVisited.add(resolved);
          const importedText = await fetchText(resolved, baseUrl);
          if (typeof importedText === "string" && importedText.length > 0) {
            const processedImport = (await inlineCss(importedText, resolved, nextVisited, importDepth + 1)).trim();
            const wrapped = imp.media ? `@media ${imp.media}{${processedImport}}` : processedImport;
            css = css.replace(imp.full, wrapped);
          } else {
            css = css.replace(imp.full, "");
          }
        }
      }

      // 2. Prune redundant legacy font formats before fetching font files.
      if (options.removeAlternativeFonts) {
        css = optimizeFontFaces(css);
      }

      // 3. Collect and inline all url(...) references.
      const urlPattern = /url\(\s*(['"]?)([^'")]+)\1\s*\)/gi;
      const replacements = new Map();
      const urlsToFetch = [];
      let match;
      while ((match = urlPattern.exec(css)) !== null) {
        const rawRef = match[2].trim();
        const resolved = resolveHttpUrl(rawRef, baseUrl);
        if (!resolved || replacements.has(resolved)) continue;
        replacements.set(resolved, null);
        urlsToFetch.push(resolved);
      }

      if (urlsToFetch.length > 0) {
        totalResourcesQueued += urlsToFetch.length;
        reportProgress("resources");
        await runPool(urlsToFetch, FETCH_CONCURRENCY, async targetUrl => {
          const dataUri = await fetchBinary(targetUrl, baseUrl);
          replacements.set(targetUrl, dataUri);
          totalResourcesDone += 1;
          reportProgress("resources");
        }, isCancelled);

        css = css.replace(urlPattern, (full, quote, rawRef) => {
          const trimmed = rawRef.trim();
          if (/^data:/i.test(trimmed) || trimmed.startsWith("#")) return full;
          const resolved = resolveHttpUrl(trimmed, baseUrl);
          if (!resolved) return full;
          const dataUri = replacements.get(resolved);
          if (dataUri) return `url("${dataUri}")`;
          return options.blockExternalRequests ? 'url("data:,")' : `url("${resolved}")`;
        });
      }

      return css;
    };

    const readLiveStyleSheetCss = styleOrLinkEl => {
      try {
        const sheet = styleOrLinkEl && styleOrLinkEl.sheet;
        if (!sheet || !sheet.cssRules) return null;
        const rules = [];
        for (let i = 0; i < sheet.cssRules.length; i += 1) {
          rules.push(sheet.cssRules[i].cssText);
        }
        return rules.join("\n");
      } catch {
        return null;
      }
    };

    const isLiveElementHidden = liveEl => {
      if (!liveEl || liveEl.nodeType !== 1) return false;
      const tag = String(liveEl.tagName || "").toUpperCase();
      if (NON_RENDERED_TAGS.has(tag)) return false;
      if (liveEl.id === OVERLAY_ROOT_ID || (liveEl.getAttribute && liveEl.getAttribute("data-wblock-internal") === "1")) {
        return true;
      }
      if (liveEl.hidden === true) return true;
      if (view && typeof view.getComputedStyle === "function") {
        try {
          const cs = view.getComputedStyle(liveEl);
          if (cs && cs.display === "none") return true;
        } catch {
          // Ignore computed style errors
        }
      }
      return false;
    };

    const isSafeHrefOrAction = raw => {
      if (typeof raw !== "string") return true;
      return !/^\s*javascript:/i.test(raw);
    };

    const sanitizeAttributes = (cloneEl, tag) => {
      if (!cloneEl.attributes) return;
      const toRemove = [];
      for (let i = 0; i < cloneEl.attributes.length; i += 1) {
        const attr = cloneEl.attributes[i];
        const name = attr.name.toLowerCase();
        if (options.removeScripts && name.startsWith("on")) {
          toRemove.push(attr.name);
          continue;
        }
        if (options.removeScripts && (name === "href" || name === "src" || name === "action" || name === "formaction")) {
          if (!isSafeHrefOrAction(attr.value)) {
            toRemove.push(attr.name);
            continue;
          }
        }
        if (name === "integrity" || name === "nonce" || name === "crossorigin" || name === "ping") {
          toRemove.push(attr.name);
        }
      }
      for (const name of toRemove) {
        cloneEl.removeAttribute(name);
      }
      if (tag === "A" || tag === "AREA") {
        const href = cloneEl.getAttribute("href");
        if (href && !href.startsWith("#") && !/^(?:mailto:|tel:|data:)/i.test(href)) {
          const abs = resolveHttpUrl(href, pageUrl);
          if (abs) cloneEl.setAttribute("href", abs);
        }
      }
    };

    // Pending async transforms queued during the lockstep DOM clone walk.
    const asyncTasks = [];

    const cloneNodeSync = (liveNode, insideBody) => {
      if (!liveNode) return null;

      // Text node
      if (liveNode.nodeType === 3) {
        if (selectionScope && insideBody) {
          if (!selectionScope.keep.has(liveNode)) return null;
          const bounds = selectionScope.partialTextBounds.get(liveNode);
          if (bounds) {
            const sliced = String(liveNode.nodeValue || "").slice(bounds.start, bounds.end);
            return doc.createTextNode(sliced);
          }
        }
        return doc.createTextNode(liveNode.nodeValue || "");
      }

      // Comment node
      if (liveNode.nodeType === 8) {
        return options.compressHTML ? null : doc.createComment(liveNode.nodeValue || "");
      }

      if (liveNode.nodeType !== 1) return null;

      const tag = String(liveNode.tagName || "").toUpperCase();

      // Never capture our own progress toast overlay.
      if (liveNode.id === OVERLAY_ROOT_ID || (liveNode.getAttribute && liveNode.getAttribute("data-wblock-internal") === "1")) {
        return null;
      }

      // Selection pruning inside body (always keep body-scoped <style> / stylesheet <link> tags)
      const isBodyStylesheet = tag === "STYLE"
        || (tag === "LINK" && String(liveNode.getAttribute("rel") || "").toLowerCase().split(/\s+/).includes("stylesheet"));
      if (selectionScope && insideBody && !isBodyStylesheet && !selectionScope.keep.has(liveNode)) {
        return null;
      }

      // Remove scripts / noscript / script preloads when removeScripts is enabled
      if (options.removeScripts) {
        if (tag === "SCRIPT" || tag === "NOSCRIPT") return null;
        if (tag === "LINK") {
          const rel = String(liveNode.getAttribute("rel") || "").toLowerCase();
          const asAttr = String(liveNode.getAttribute("as") || "").toLowerCase();
          if (rel.includes("modulepreload") || (rel.includes("preload") && asAttr === "script")) {
            return null;
          }
        }
      }

      // Remove problematic meta tags (CSP & http-equiv refresh)
      if (tag === "META") {
        const equiv = String(liveNode.getAttribute("http-equiv") || "").toLowerCase().trim();
        if (equiv === "content-security-policy" || equiv === "refresh") {
          return null;
        }
      }

      // Remove hidden elements when enabled
      if (options.removeHiddenElements && isLiveElementHidden(liveNode)) {
        return null;
      }

      // Remove frames when requested
      if (options.removeFrames && (tag === "IFRAME" || tag === "FRAME")) {
        return null;
      }

      // Snapshot <canvas> into static <img>
      if (tag === "CANVAS") {
        let dataUrl = null;
        try {
          if (typeof liveNode.toDataURL === "function") {
            dataUrl = liveNode.toDataURL("image/png");
          }
        } catch {
          // Cross-origin tainted canvas — fall back to preserving empty element.
        }
        if (dataUrl && dataUrl.startsWith("data:image/")) {
          const img = doc.createElement("img");
          img.setAttribute("src", dataUrl);
          if (liveNode.className && typeof liveNode.className === "string") img.setAttribute("class", liveNode.className);
          if (liveNode.id) img.setAttribute("id", liveNode.id);
          const inlineStyle = liveNode.getAttribute("style");
          if (inlineStyle) img.setAttribute("style", inlineStyle);
          if (liveNode.width) img.setAttribute("width", String(liveNode.width));
          if (liveNode.height) img.setAttribute("height", String(liveNode.height));
          return img;
        }
      }

      // Replace <link rel="stylesheet"> with an inlined <style> element
      if (tag === "LINK") {
        const rel = String(liveNode.getAttribute("rel") || "").toLowerCase();
        const relTokens = rel.split(/\s+/);
        if (relTokens.includes("stylesheet")) {
          const href = liveNode.getAttribute("href") || "";
          const resolvedHref = resolveHttpUrl(href, pageUrl);
          if (!resolvedHref) return null;
          const styleEl = doc.createElement("style");
          const media = liveNode.getAttribute("media");
          if (media) styleEl.setAttribute("media", media);
          styleEl.setAttribute("data-wblock-href", resolvedHref);
          const cssomText = readLiveStyleSheetCss(liveNode);
          asyncTasks.push(async () => {
            const rawCss = cssomText !== null ? cssomText : await fetchText(resolvedHref, pageUrl);
            if (rawCss) {
              styleEl.textContent = await inlineCss(rawCss, resolvedHref, new Set([resolvedHref]), 0);
            }
          });
          return styleEl;
        }
        // Remove preload/prefetch/dns-prefetch/preconnect hints that are useless offline
        if (relTokens.some(r => r === "preload" || r === "prefetch" || r === "dns-prefetch" || r === "preconnect")) {
          return null;
        }
      }

      // Create shallow clone
      const cloneEl = liveNode.cloneNode(false);
      sanitizeAttributes(cloneEl, tag);

      // Sync live form control states (never leaking password values)
      if (tag === "INPUT") {
        const inputType = String(liveNode.type || liveNode.getAttribute("type") || "text").toLowerCase();
        if (inputType === "password") {
          cloneEl.removeAttribute("value");
        } else if (inputType === "checkbox" || inputType === "radio") {
          if (liveNode.checked) cloneEl.setAttribute("checked", "");
          else cloneEl.removeAttribute("checked");
        } else if (inputType !== "file" && typeof liveNode.value === "string") {
          cloneEl.setAttribute("value", liveNode.value);
        }
      } else if (tag === "OPTION") {
        if (liveNode.selected) cloneEl.setAttribute("selected", "");
        else cloneEl.removeAttribute("selected");
      } else if (tag === "TEXTAREA") {
        cloneEl.textContent = typeof liveNode.value === "string" ? liveNode.value : (liveNode.textContent || "");
      }

      // Inline <style> elements (preferring live CSSOM rules for CSS-in-JS!)
      if (tag === "STYLE") {
        const cssomText = readLiveStyleSheetCss(liveNode);
        const rawCss = cssomText && cssomText.trim().length > 0 ? cssomText : (liveNode.textContent || "");
        asyncTasks.push(async () => {
          cloneEl.textContent = await inlineCss(rawCss, pageUrl, new Set(), 0);
        });
        return cloneEl;
      }

      // Inline favicon links
      if (tag === "LINK") {
        const rel = String(liveNode.getAttribute("rel") || "").toLowerCase();
        if (rel.includes("icon")) {
          const resolved = resolveHttpUrl(liveNode.getAttribute("href") || "", pageUrl);
          if (resolved) {
            totalResourcesQueued += 1;
            asyncTasks.push(async () => {
              const dataUri = await fetchBinary(resolved, pageUrl);
              if (dataUri) cloneEl.setAttribute("href", dataUri);
              else if (options.blockExternalRequests) cloneEl.removeAttribute("href");
              totalResourcesDone += 1;
              reportProgress("resources");
            });
          }
        }
      }

      // Inline <img> sources & lazy-load resolution
      if (tag === "IMG") {
        const isPlaceholderSrc = val => {
          if (!val) return true;
          const trimmed = String(val).trim();
          return !trimmed || /^data:image\/(?:gif|svg\+xml);/i.test(trimmed) || /^about:blank$/i.test(trimmed);
        };
        if (options.loadDeferredImages) {
          cloneEl.removeAttribute("loading");
          const currentAttrSrc = cloneEl.getAttribute("src") || "";
          if (isPlaceholderSrc(currentAttrSrc)) {
            for (const attrName of LAZY_SRC_ATTRS) {
              const lazyVal = liveNode.getAttribute(attrName);
              if (lazyVal && resolveHttpUrl(lazyVal, pageUrl)) {
                cloneEl.setAttribute("src", lazyVal);
                break;
              }
            }
          }
          for (const attrName of LAZY_SRCSET_ATTRS) {
            const lazySet = liveNode.getAttribute(attrName);
            if (lazySet && !cloneEl.getAttribute("srcset")) {
              cloneEl.setAttribute("srcset", lazySet);
              break;
            }
          }
        }

        const currentSrc = typeof liveNode.currentSrc === "string" ? liveNode.currentSrc : "";
        const rawSrc = cloneEl.getAttribute("src") || "";
        const rawSrcset = cloneEl.getAttribute("srcset") || "";
        const parsedSet = parseSrcset(rawSrcset);

        let chosenUrl = null;
        if (options.removeAlternativeImages) {
          const candidates = [currentSrc, rawSrc];
          const bestFromSet = pickBestSrcsetCandidate(parsedSet, (view && view.devicePixelRatio) || 2);
          if (bestFromSet) candidates.unshift(bestFromSet.url);
          if (currentSrc && isHttpUrl(currentSrc)) {
            chosenUrl = currentSrc;
          } else {
            for (const c of candidates) {
              const r = resolveHttpUrl(c, pageUrl);
              if (r) { chosenUrl = r; break; }
            }
          }
          cloneEl.removeAttribute("srcset");
          cloneEl.removeAttribute("sizes");
          if (chosenUrl) {
            totalResourcesQueued += 1;
            asyncTasks.push(async () => {
              const dataUri = await fetchBinary(chosenUrl, pageUrl);
              if (dataUri) cloneEl.setAttribute("src", dataUri);
              else if (options.blockExternalRequests) cloneEl.setAttribute("src", "data:,");
              else cloneEl.setAttribute("src", chosenUrl);
              totalResourcesDone += 1;
              reportProgress("resources");
            });
          }
        } else {
          const resolvedSrc = resolveHttpUrl(rawSrc || currentSrc, pageUrl);
          if (resolvedSrc) {
            totalResourcesQueued += 1;
            asyncTasks.push(async () => {
              const dataUri = await fetchBinary(resolvedSrc, pageUrl);
              if (dataUri) cloneEl.setAttribute("src", dataUri);
              else if (options.blockExternalRequests) cloneEl.setAttribute("src", "data:,");
              else cloneEl.setAttribute("src", resolvedSrc);
              totalResourcesDone += 1;
              reportProgress("resources");
            });
          }
          if (parsedSet.length > 0) {
            totalResourcesQueued += parsedSet.length;
            asyncTasks.push(async () => {
              const rebuilt = [];
              for (const entry of parsedSet) {
                const r = resolveHttpUrl(entry.url, pageUrl);
                if (!r) {
                  rebuilt.push(entry.descriptor ? `${entry.url} ${entry.descriptor}` : entry.url);
                  totalResourcesDone += 1;
                  continue;
                }
                const dataUri = await fetchBinary(r, pageUrl);
                const finalUrl = dataUri || (options.blockExternalRequests ? "data:," : r);
                rebuilt.push(entry.descriptor ? `${finalUrl} ${entry.descriptor}` : finalUrl);
                totalResourcesDone += 1;
                reportProgress("resources");
              }
              cloneEl.setAttribute("srcset", rebuilt.join(", "));
            });
          }
        }
      }

      // Inline <source srcset> inside <picture> when removeAlternativeImages is false
      if (tag === "SOURCE") {
        const parentTag = liveNode.parentNode && liveNode.parentNode.tagName
          ? String(liveNode.parentNode.tagName).toUpperCase()
          : "";
        if (parentTag === "PICTURE") {
          if (options.removeAlternativeImages) {
            return null;
          }
          const parsedSet = parseSrcset(cloneEl.getAttribute("srcset") || "");
          if (parsedSet.length > 0) {
            totalResourcesQueued += parsedSet.length;
            asyncTasks.push(async () => {
              const rebuilt = [];
              for (const entry of parsedSet) {
                const r = resolveHttpUrl(entry.url, pageUrl);
                const dataUri = r ? await fetchBinary(r, pageUrl) : null;
                const finalUrl = dataUri || (r && !options.blockExternalRequests ? r : "data:,");
                rebuilt.push(entry.descriptor ? `${finalUrl} ${entry.descriptor}` : finalUrl);
                totalResourcesDone += 1;
                reportProgress("resources");
              }
              cloneEl.setAttribute("srcset", rebuilt.join(", "));
            });
          }
        } else if (options.blockExternalRequests) {
          cloneEl.removeAttribute("src");
        }
      }

      // Inline <video poster> and prevent offline video streaming requests
      if (tag === "VIDEO") {
        const resolvedPoster = resolveHttpUrl(liveNode.getAttribute("poster") || "", pageUrl);
        if (resolvedPoster) {
          totalResourcesQueued += 1;
          asyncTasks.push(async () => {
            const dataUri = await fetchBinary(resolvedPoster, pageUrl);
            if (dataUri) cloneEl.setAttribute("poster", dataUri);
            else if (options.blockExternalRequests) cloneEl.removeAttribute("poster");
            totalResourcesDone += 1;
            reportProgress("resources");
          });
        }
        if (options.blockExternalRequests && cloneEl.getAttribute("src")) {
          cloneEl.setAttribute("data-wblock-original-src", cloneEl.getAttribute("src"));
          cloneEl.removeAttribute("src");
        }
      }

      // Inline SVG <image href / xlink:href>
      if (tag === "IMAGE") {
        const rawHref = cloneEl.getAttribute("href") || cloneEl.getAttribute("xlink:href") || "";
        const resolved = resolveHttpUrl(rawHref, pageUrl);
        if (resolved) {
          totalResourcesQueued += 1;
          asyncTasks.push(async () => {
            const dataUri = await fetchBinary(resolved, pageUrl);
            if (dataUri) {
              cloneEl.setAttribute("href", dataUri);
              cloneEl.removeAttribute("xlink:href");
            } else if (options.blockExternalRequests) {
              cloneEl.removeAttribute("href");
              cloneEl.removeAttribute("xlink:href");
            }
            totalResourcesDone += 1;
            reportProgress("resources");
          });
        }
      }

      // Inline style="..." url(...) references
      const inlineStyle = cloneEl.getAttribute("style");
      if (inlineStyle && /url\s*\(/i.test(inlineStyle)) {
        asyncTasks.push(async () => {
          const processed = await inlineCss(inlineStyle, pageUrl, new Set(), 0);
          cloneEl.setAttribute("style", processed);
        });
      }

      // Capture <iframe> into srcdoc
      if (tag === "IFRAME") {
        const rawIframeSrc = liveNode.getAttribute("src") || "";
        const resolvedIframeUrl = resolveHttpUrl(rawIframeSrc, pageUrl);
        let childDoc = null;
        try {
          childDoc = liveNode.contentDocument || null;
        } catch {
          childDoc = null;
        }
        if (childDoc && childDoc.documentElement && depth < MAX_IFRAME_DEPTH) {
          const childUrl = (liveNode.contentWindow && liveNode.contentWindow.location && liveNode.contentWindow.location.href)
            || resolvedIframeUrl
            || pageUrl;
          asyncTasks.push(async () => {
            try {
              const sub = await captureDocument({
                doc: childDoc,
                pageUrl: childUrl,
                options: { ...options, mode: "page", insertInfobar: false },
                fetchResourceOverride,
                isCancelled,
                depth: depth + 1,
                externalFrames
              });
              cloneEl.setAttribute("srcdoc", sub.html);
              cloneEl.removeAttribute("src");
            } catch {
              if (options.blockExternalRequests) cloneEl.removeAttribute("src");
            }
          });
        } else if (externalFrames && resolvedIframeUrl && externalFrames.has(resolvedIframeUrl)) {
          cloneEl.setAttribute("srcdoc", externalFrames.get(resolvedIframeUrl));
          cloneEl.removeAttribute("src");
        } else if (options.blockExternalRequests) {
          if (resolvedIframeUrl) cloneEl.setAttribute("data-wblock-original-src", resolvedIframeUrl);
          cloneEl.removeAttribute("src");
        }
        return cloneEl;
      }

      // Serialize Open Shadow DOM into Declarative Shadow DOM (<template shadowrootmode="open">)
      if (liveNode.shadowRoot) {
        const tpl = doc.createElement("template");
        tpl.setAttribute("shadowrootmode", "open");
        if (Array.isArray(liveNode.shadowRoot.adoptedStyleSheets) || (liveNode.shadowRoot.adoptedStyleSheets && liveNode.shadowRoot.adoptedStyleSheets.length)) {
          for (const sheet of Array.from(liveNode.shadowRoot.adoptedStyleSheets)) {
            try {
              if (!sheet || !sheet.cssRules) continue;
              const rawCss = Array.from(sheet.cssRules).map(r => r.cssText).join("\n");
              if (!rawCss.trim()) continue;
              const st = doc.createElement("style");
              asyncTasks.push(async () => {
                st.textContent = await inlineCss(rawCss, pageUrl, new Set(), 0);
              });
              tpl.appendChild(st);
            } catch {
              // Ignore inaccessible adopted stylesheet
            }
          }
        }
        const shadowChildren = liveNode.shadowRoot.childNodes || [];
        for (let i = 0; i < shadowChildren.length; i += 1) {
          const clonedShadowChild = cloneNodeSync(shadowChildren[i], insideBody);
          if (clonedShadowChild) tpl.appendChild(clonedShadowChild);
        }
        cloneEl.appendChild(tpl);
      }

      // Recursively clone children (skipping <textarea> whose value we already serialized)
      if (tag !== "TEXTAREA") {
        const nextInsideBody = insideBody || tag === "BODY";
        const children = liveNode.childNodes || [];
        for (let i = 0; i < children.length; i += 1) {
          const clonedChild = cloneNodeSync(children[i], nextInsideBody);
          if (clonedChild) cloneEl.appendChild(clonedChild);
        }
      }

      return cloneEl;
    };

    reportProgress("cloning");
    const clonedRoot = cloneNodeSync(doc.documentElement, false);
    if (!clonedRoot) {
      throw new Error("Unable to clone page document.");
    }

    // Ensure <head> exists on clonedRoot
    let clonedHead = null;
    for (let i = 0; i < clonedRoot.childNodes.length; i += 1) {
      const child = clonedRoot.childNodes[i];
      if (child.nodeType === 1 && String(child.tagName || "").toUpperCase() === "HEAD") {
        clonedHead = child;
        break;
      }
    }
    if (!clonedHead) {
      clonedHead = doc.createElement("head");
      clonedRoot.insertBefore(clonedHead, clonedRoot.firstChild);
    }

    // Inline document.adoptedStyleSheets into <head>
    if (doc.adoptedStyleSheets && doc.adoptedStyleSheets.length > 0) {
      for (const sheet of Array.from(doc.adoptedStyleSheets)) {
        try {
          if (!sheet || !sheet.cssRules) continue;
          const rawCss = Array.from(sheet.cssRules).map(r => r.cssText).join("\n");
          if (!rawCss.trim()) continue;
          const st = doc.createElement("style");
          st.setAttribute("data-wblock-adopted-stylesheet", "1");
          asyncTasks.push(async () => {
            st.textContent = await inlineCss(rawCss, pageUrl, new Set(), 0);
          });
          clonedHead.appendChild(st);
        } catch {
          // Ignore inaccessible adopted stylesheet
        }
      }
    }

    // Run all async stylesheet & resource inlining tasks with bounded concurrency
    reportProgress("resources");
    await runPool(asyncTasks, FETCH_CONCURRENCY, async fn => {
      checkCancelled();
      await fn();
    }, isCancelled);

    checkCancelled();

    // Ensure UTF-8 charset, no-referrer, and strict offline CSP in <head>
    const metaCharset = doc.createElement("meta");
    metaCharset.setAttribute("charset", "utf-8");
    clonedHead.insertBefore(metaCharset, clonedHead.firstChild);

    const metaReferrer = doc.createElement("meta");
    metaReferrer.setAttribute("name", "referrer");
    metaReferrer.setAttribute("content", "no-referrer");
    clonedHead.insertBefore(metaReferrer, metaCharset.nextSibling);

    if (options.blockExternalRequests) {
      const metaCsp = doc.createElement("meta");
      metaCsp.setAttribute("http-equiv", "content-security-policy");
      metaCsp.setAttribute(
        "content",
        "default-src 'none'; font-src 'self' data:; img-src 'self' data:; style-src 'unsafe-inline'; media-src 'self' data:; frame-src 'self' data: blob:; object-src 'none';"
      );
      clonedHead.insertBefore(metaCsp, metaReferrer.nextSibling);
    }

    const savedDate = new Date();
    const headerComment = options.insertInfobar
      ? `<!--\n Page saved with wBlock SingleFile\n url: ${escapeHtmlComment(pageUrl)}\n saved date: ${savedDate.toISOString()}\n-->\n`
      : "";

    const doctypeStr = serializeDoctype(doc.doctype);
    let html = `${doctypeStr}\n${headerComment}${clonedRoot.outerHTML}`;
    if (options.compressHTML) {
      html = compressHtml(html);
    }

    const title = (doc.title && String(doc.title).trim()) || (() => {
      try { return new URL(pageUrl).hostname || "Saved Page"; } catch { return "Saved Page"; }
    })();
    const filename = sanitizeFilename(title, pageUrl, savedDate);
    const byteLength = typeof TextEncoder === "function"
      ? new TextEncoder().encode(html).byteLength
      : html.length;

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
      html,
      title,
      url: pageUrl,
      host: (() => { try { return new URL(pageUrl).hostname; } catch { return ""; } })(),
      filename,
      byteLength,
      resourceCount: totalResourcesDone,
      selectionOnly: options.mode === "selection",
      viewportWidth,
      savedAt: savedDate.toISOString()
    };
  };

  /**
   * Executes an end-to-end save triggered by popup or macOS context menu,
   * showing the subtle in-page progress pill and handling native archiving
   * and/or browser download (including PDF / Long Image handoff to wBlock).
   */
  const runInteractiveSave = async rawOptions => {
    if (activeCapture) {
      return { ok: false, error: "A page save is already in progress." };
    }
    const options = normalizeOptions(rawOptions);
    const isPdfExport = options.exportFormat === "pdf";
    const isImageExport = options.exportFormat === "image";
    const isNativeDocExport = isPdfExport || isImageExport;
    const state = { cancelled: false };
    activeCapture = state;

    const overlay = createOverlay(() => {
      state.cancelled = true;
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
        onProgress: p => {
          if (state.cancelled) return;
          const detail = p.total > 0 ? `${p.done} / ${p.total}` : "";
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

      let nativeResult = null;
      if (options.saveToApp && typeof browser !== "undefined" && browser.runtime && typeof browser.runtime.sendMessage === "function") {
        overlay.update(t("singlefile_status_archiving", "Saving to wBlock…"), formatByteSize(result.byteLength), 0.96);
        nativeResult = await browser.runtime.sendMessage({
          action: "wblock:singlefile:storeNativeArchive",
          title: result.title,
          url: result.url,
          host: result.host,
          filename: result.filename,
          html: result.html,
          byteLength: result.byteLength,
          resourceCount: result.resourceCount,
          selectionOnly: result.selectionOnly,
          viewportWidth: result.viewportWidth,
          exportFormat: isNativeDocExport ? options.exportFormat : undefined,
          savedAt: result.savedAt
        }).catch(() => null);
      }

      const savedToApp = Boolean(nativeResult && nativeResult.ok);
      const shouldAutoDownload = !isNativeDocExport && (options.downloadInBrowser || !savedToApp);
      if (shouldAutoDownload) {
        try {
          triggerBrowserDownload(result.html, result.filename);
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
          triggerBrowserDownload(result.html, result.filename);
        }
      });
      if (canWebShareHtml()) {
        buttons.push({
          label: t("singlefile_action_share", "Share"),
          primary: false,
          onClick: () => {
            triggerWebShare(result.html, result.filename, result.title).catch(() => {});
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

      overlay.showDone({
        title: doneTitle,
        detail: `${formatByteSize(result.byteLength)} · ${result.resourceCount} ${t("singlefile_resources_unit", "resources")}`,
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
        if (activeCapture) activeCapture.cancelled = true;
        sendResponse({ ok: true });
        return false;
      }
      return undefined;
    });
  }

  // Expose pure helpers for unit tests and diagnostics.
  globalThis.__wblockPageArchiver = {
    DEFAULT_OPTIONS,
    normalizeOptions,
    parseSrcset,
    pickBestSrcsetCandidate,
    optimizeFontFaces,
    compressHtml,
    sanitizeFilename,
    captureDocument,
    runInteractiveSave
  };
})();
