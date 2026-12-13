// Automated tests for SingleFile page archiver, background resource/archive bridge, and popup UI.
// Run: node scripts/test_page_archiver.mjs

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
  resDir,
  settle,
} from "./helpers/extension-harness.mjs";

const suite = createSuite("SingleFile Page Archiver checks");
const { check } = suite;

const ARCHIVER_FILES = [
  ["extension-src/page-archiver.js", readRepo("extension-src", "page-archiver.js")],
  ["Resources/page-archiver.js", readFileSync(path.join(resDir, "page-archiver.js"), "utf8")],
];

// Minimal DOM implementation capable of running captureDocument end-to-end in Node VM.
function createMiniDocument({ title = "Test Article", url = "https://example.com/blog/post", doctypeName = "html" } = {}) {
  const VOID_TAGS = new Set(["AREA", "BASE", "BR", "COL", "EMBED", "HR", "IMG", "INPUT", "LINK", "META", "PARAM", "SOURCE", "TRACK", "WBR"]);
  const escapeAttr = (v) => String(v).replace(/&/g, "&amp;").replace(/"/g, "&quot;");
  const escapeText = (v) => String(v).replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");

  class MiniNode {
    constructor(nodeType) {
      this.nodeType = nodeType;
      this.parentNode = null;
      this.childNodes = [];
    }
    get firstChild() { return this.childNodes[0] || null; }
    get nextSibling() {
      if (!this.parentNode) return null;
      const idx = this.parentNode.childNodes.indexOf(this);
      return idx >= 0 ? (this.parentNode.childNodes[idx + 1] || null) : null;
    }
    appendChild(child) {
      if (child.parentNode) child.parentNode.removeChild(child);
      child.parentNode = this;
      this.childNodes.push(child);
      return child;
    }
    insertBefore(child, ref) {
      if (!ref) return this.appendChild(child);
      if (child.parentNode) child.parentNode.removeChild(child);
      const idx = this.childNodes.indexOf(ref);
      child.parentNode = this;
      if (idx === -1) this.childNodes.push(child);
      else this.childNodes.splice(idx, 0, child);
      return child;
    }
    removeChild(child) {
      const idx = this.childNodes.indexOf(child);
      if (idx >= 0) {
        this.childNodes.splice(idx, 1);
        child.parentNode = null;
      }
      return child;
    }
  }

  class MiniText extends MiniNode {
    constructor(text) {
      super(3);
      this.nodeValue = String(text);
    }
    serialize(parentTag) {
      if (parentTag === "STYLE" || parentTag === "SCRIPT") return this.nodeValue;
      return escapeText(this.nodeValue);
    }
  }

  class MiniComment extends MiniNode {
    constructor(text) {
      super(8);
      this.nodeValue = String(text);
    }
    serialize() {
      return `<!--${this.nodeValue}-->`;
    }
  }

  class MiniElement extends MiniNode {
    constructor(tagName, ownerDocument) {
      super(1);
      this.tagName = String(tagName).toUpperCase();
      this.ownerDocument = ownerDocument;
      this._attrs = new Map();
      this.hidden = false;
      this.shadowRoot = null;
      this.sheet = null;
      this._computedDisplay = "block";
    }
    get id() { return this._attrs.get("id") || ""; }
    set id(v) { this.setAttribute("id", v); }
    get className() { return this._attrs.get("class") || ""; }
    set className(v) { this.setAttribute("class", v); }
    get attributes() {
      return Array.from(this._attrs.entries()).map(([name, value]) => ({ name, value }));
    }
    getAttribute(name) {
      const key = String(name).toLowerCase();
      return this._attrs.has(key) ? this._attrs.get(key) : null;
    }
    setAttribute(name, value) {
      this._attrs.set(String(name).toLowerCase(), String(value));
    }
    removeAttribute(name) {
      this._attrs.delete(String(name).toLowerCase());
    }
    get textContent() {
      return this.childNodes.map((c) => (c.nodeType === 3 ? c.nodeValue : c.textContent || "")).join("");
    }
    set textContent(v) {
      this.childNodes = [];
      if (v !== "" && v !== null && v !== undefined) {
        this.appendChild(new MiniText(String(v)));
      }
    }
    cloneNode(deep = false) {
      const copy = new MiniElement(this.tagName, this.ownerDocument);
      for (const [k, v] of this._attrs.entries()) copy._attrs.set(k, v);
      if (deep) {
        for (const c of this.childNodes) {
          copy.appendChild(c.nodeType === 1 ? c.cloneNode(true) : c.nodeType === 3 ? new MiniText(c.nodeValue) : new MiniComment(c.nodeValue));
        }
      }
      return copy;
    }
    get outerHTML() {
      const lower = this.tagName.toLowerCase();
      const attrStr = Array.from(this._attrs.entries())
        .map(([k, v]) => (v === "" ? ` ${k}` : ` ${k}="${escapeAttr(v)}"`))
        .join("");
      if (VOID_TAGS.has(this.tagName)) {
        return `<${lower}${attrStr}>`;
      }
      const inner = this.childNodes
        .map((c) => (c.nodeType === 1 ? c.outerHTML : c.serialize(this.tagName)))
        .join("");
      return `<${lower}${attrStr}>${inner}</${lower}>`;
    }
  }

  let currentSelection = null;
  const doc = {
    title,
    doctype: doctypeName ? { name: doctypeName, publicId: "", systemId: "" } : null,
    adoptedStyleSheets: [],
    createElement(tag) { return new MiniElement(tag, doc); },
    createTextNode(text) { return new MiniText(text); },
    createComment(text) { return new MiniComment(text); },
    createTreeWalker(root) {
      const all = [];
      const visit = (n) => {
        all.push(n);
        for (const c of n.childNodes || []) visit(c);
      };
      visit(root);
      let idx = 0;
      return {
        get currentNode() { return all[idx] || null; },
        nextNode() {
          idx += 1;
          return all[idx] || null;
        },
      };
    },
    defaultView: {
      devicePixelRatio: 2,
      getComputedStyle(el) { return { display: el._computedDisplay || "block" }; },
      getSelection() { return currentSelection; },
    },
    setSelection(sel) { currentSelection = sel; },
  };
  doc.documentElement = doc.createElement("html");
  doc.head = doc.createElement("head");
  doc.body = doc.createElement("body");
  doc.documentElement.appendChild(doc.head);
  doc.documentElement.appendChild(doc.body);
  return { doc, url };
}

function loadArchiver(source, { href = "https://example.com/blog/post" } = {}) {
  const messages = [];
  const sandbox = {
    console: { log() {}, warn() {}, error() {}, info() {} },
    URL,
    URLSearchParams,
    TextEncoder,
    TextDecoder,
    btoa: (str) => Buffer.from(str, "binary").toString("base64"),
    atob: (b64) => Buffer.from(b64, "base64").toString("binary"),
    setTimeout,
    clearTimeout,
    location: { href },
    document: createMiniDocument({ url: href }).doc,
    browser: {
      i18n: { getMessage: () => "" },
      runtime: {
        sendMessage: (m) => { messages.push(m); return Promise.resolve({ ok: true }); },
        onMessage: { addListener() {}, removeListener() {} },
      },
    },
  };
  sandbox.window = sandbox;
  sandbox.globalThis = sandbox;
  vm.runInContext(source, vm.createContext(sandbox));
  return { api: sandbox.__wblockPageArchiver, messages };
}

// ---------------------------------------------------------------------------
// 1. Pure SingleFile archiver helpers & DOM capture (canonical + minified)
// ---------------------------------------------------------------------------
for (const [label, source] of ARCHIVER_FILES) {
  const { api } = loadArchiver(source);

  // 1a. srcset parser handles commas inside CDN URLs
  const parsed = api.parseSrcset(
    "https://cdn.example/w_400,q_auto/a.jpg 400w, https://cdn.example/w_1200,q_auto/a.jpg 1200w, https://cdn.example/w_4000,q_auto/a.jpg 4000w",
  );
  const best = api.pickBestSrcsetCandidate(parsed, 2);
  check(`[${label}] parseSrcset preserves CDN URLs with commas and picks crisp 1200w candidate`,
    parsed.length === 3
      && parsed[1].url === "https://cdn.example/w_1200,q_auto/a.jpg"
      && best?.url === "https://cdn.example/w_1200,q_auto/a.jpg");

  // 1b. @font-face optimizer prefers woff2 over legacy eot/ttf/svg
  const rawFontCss = `@font-face { font-family: "Inter"; src: local("Inter"), url("inter.eot") format("embedded-opentype"), url("inter.woff2") format("woff2"), url("inter.ttf") format("truetype"); }`;
  const optCss = api.optimizeFontFaces(rawFontCss);
  check(`[${label}] optimizeFontFaces keeps local() + woff2 and strips redundant legacy formats`,
    optCss.includes('local("Inter")') && optCss.includes("inter.woff2") && !optCss.includes("inter.eot") && !optCss.includes("inter.ttf"));

  // 1c. HTML compressor keeps DOCTYPE + SingleFile header + <pre> whitespace, removes stray comments
  const rawHtml = `<!DOCTYPE html>\n<!--\n Page saved with wBlock SingleFile\n url: https://example.com\n-->\n<html><body><!-- stray comment --><pre>  keep   spaces\n  line 2</pre>\n  <div>  hello   world </div>\n</body></html>`;
  const compact = api.compressHtml(rawHtml);
  check(`[${label}] compressHtml keeps header comment & <pre> formatting while removing stray comments`,
    compact.includes("Page saved with wBlock SingleFile")
      && compact.includes("<pre>  keep   spaces\n  line 2</pre>")
      && !compact.includes("stray comment"));

  // 1d. Full captureDocument end-to-end (CSS @import, fonts, lazy placeholder img, canvas, form state, password scrubbing, shadow DOM, iframe srcdoc, scripts/hidden removal, offline CSP)
  const { doc, url } = createMiniDocument({ title: "Security Audit Guide", url: "https://example.com/docs/audit" });

  // Head: external stylesheet, favicon, script preload, CSP meta
  const linkCss = doc.createElement("link");
  linkCss.setAttribute("rel", "stylesheet");
  linkCss.setAttribute("href", "/styles/main.css");
  doc.head.appendChild(linkCss);

  const linkIcon = doc.createElement("link");
  linkIcon.setAttribute("rel", "icon");
  linkIcon.setAttribute("href", "/favicon.png");
  doc.head.appendChild(linkIcon);

  const oldCsp = doc.createElement("meta");
  oldCsp.setAttribute("http-equiv", "Content-Security-Policy");
  oldCsp.setAttribute("content", "default-src *");
  doc.head.appendChild(oldCsp);

  // CSS-in-JS <style> with CSSOM rules and empty textContent
  const cssInJs = doc.createElement("style");
  cssInJs.sheet = { cssRules: [{ cssText: ".hero { background-image: url('/img/bg.png'); }" }] };
  doc.head.appendChild(cssInJs);

  // document.adoptedStyleSheets
  doc.adoptedStyleSheets = [{ cssRules: [{ cssText: ".adopted { color: red; }" }] }];

  // Body content
  const scriptEl = doc.createElement("script");
  scriptEl.textContent = "alert('xss')";
  doc.body.appendChild(scriptEl);

  const hiddenAd = doc.createElement("div");
  hiddenAd.id = "ad-banner";
  hiddenAd._computedDisplay = "none";
  hiddenAd.textContent = "Hidden ad";
  doc.body.appendChild(hiddenAd);

  const overlay = doc.createElement("div");
  overlay.id = "wblock-singlefile-root";
  overlay.textContent = "Toast";
  doc.body.appendChild(overlay);

  const article = doc.createElement("article");
  article.setAttribute("onclick", "evil()");

  const link = doc.createElement("a");
  link.setAttribute("href", "/docs/next");
  link.textContent = "Next";
  article.appendChild(link);

  const jsLink = doc.createElement("a");
  jsLink.setAttribute("href", "javascript:alert(1)");
  jsLink.textContent = "Bad";
  article.appendChild(jsLink);

  // Lazy image with 1x1 GIF placeholder + data-src
  const lazyImg = doc.createElement("img");
  lazyImg.setAttribute("loading", "lazy");
  lazyImg.setAttribute("src", "data:image/gif;base64,R0lGODlhAQABAAAAACw=");
  lazyImg.setAttribute("data-src", "https://cdn.example.com/photo.png");
  lazyImg.setAttribute("srcset", "https://cdn.example.com/photo-1x.png 1x, https://cdn.example.com/photo-2x.png 2x");
  article.appendChild(lazyImg);

  // Canvas snapshot
  const canvas = doc.createElement("canvas");
  canvas.width = 200;
  canvas.height = 100;
  canvas.toDataURL = () => "data:image/png;base64,CANVASDATA";
  article.appendChild(canvas);

  // Form controls including password scrubbing
  const textInput = doc.createElement("input");
  textInput.type = "text";
  textInput.value = "Alice";
  article.appendChild(textInput);

  const passInput = doc.createElement("input");
  passInput.type = "password";
  passInput.setAttribute("value", "pre-filled-secret");
  passInput.value = "super-secret-password";
  article.appendChild(passInput);

  const checkInput = doc.createElement("input");
  checkInput.type = "checkbox";
  checkInput.checked = true;
  article.appendChild(checkInput);

  const textarea = doc.createElement("textarea");
  textarea.value = "Saved note";
  article.appendChild(textarea);

  // Open Shadow DOM with adopted stylesheet
  const shadowHost = doc.createElement("custom-card");
  const shadowChild = doc.createElement("span");
  shadowChild.textContent = "Inside Shadow";
  shadowHost.shadowRoot = {
    adoptedStyleSheets: [{ cssRules: [{ cssText: "span { font-weight: bold; }" }] }],
    childNodes: [shadowChild],
  };
  article.appendChild(shadowHost);

  // Same-origin iframe
  const child = createMiniDocument({ title: "Embedded", url: "https://example.com/embed" });
  const p = child.doc.createElement("p");
  p.textContent = "Embedded Frame Text";
  child.doc.body.appendChild(p);
  const iframe = doc.createElement("iframe");
  iframe.setAttribute("src", "https://example.com/embed");
  iframe.contentDocument = child.doc;
  iframe.contentWindow = { location: { href: "https://example.com/embed" } };
  article.appendChild(iframe);

  doc.body.appendChild(article);

  const fetchedUrls = [];
  const fakeAssets = {
    "https://example.com/styles/main.css": {
      ok: true,
      mimeType: "text/css",
      text: `@import url("./theme.css") screen; @font-face { font-family: "Test"; src: url("/fonts/a.eot") format("embedded-opentype"), url("/fonts/a.woff2") format("woff2"); }`,
    },
    "https://example.com/styles/theme.css": {
      ok: true,
      mimeType: "text/css",
      text: `@import url("./main.css"); body { color: #111; }`,
    },
    "https://example.com/fonts/a.woff2": { ok: true, mimeType: "font/woff2", base64: "V09GRjI=", byteLength: 5 },
    "https://example.com/favicon.png": { ok: true, mimeType: "image/png", base64: "SUNPTg==", byteLength: 4 },
    "https://example.com/img/bg.png": { ok: true, mimeType: "image/png", base64: "Qkc=", byteLength: 2 },
    "https://cdn.example.com/photo-2x.png": { ok: true, mimeType: "image/png", base64: "UEhPVE8=", byteLength: 5 },
  };

  const result = await api.captureDocument({
    doc,
    pageUrl: url,
    options: { mode: "page", removeScripts: true, removeHiddenElements: true, removeAlternativeFonts: true, removeAlternativeImages: true, loadDeferredImages: true, compressHTML: true, blockExternalRequests: true },
    fetchResourceOverride: async (targetUrl) => {
      fetchedUrls.push(targetUrl);
      return fakeAssets[targetUrl] || { ok: false };
    },
  });

  check(`[${label}] captureDocument produces complete static offline HTML with SingleFile metadata & CSP`,
    result.ok === true
      && result.html.startsWith("<!DOCTYPE html>")
      && result.html.includes("Page saved with wBlock SingleFile")
      && result.html.includes("url: https://example.com/docs/audit")
      && result.html.includes("default-src 'none'")
      && result.html.includes('name="referrer" content="no-referrer"'));

  check(`[${label}] inlines @import (cycle-safe), CSSOM, adoptedStyleSheets, woff2 font only, and lazy image`,
    result.html.includes("@media screen{body { color: #111; }}")
      && result.html.includes("data:font/woff2;base64,V09GRjI=")
      && !fetchedUrls.includes("https://example.com/fonts/a.eot")
      && result.html.includes("data:image/png;base64,Qkc=")
      && result.html.includes(".adopted { color: red; }")
      && result.html.includes("data:image/png;base64,UEhPVE8=")
      && !result.html.includes("srcset="));

  check(`[${label}] snapshots canvas, syncs form state, scrubs passwords, preserves Shadow DOM & iframe srcdoc`,
    result.html.includes('src="data:image/png;base64,CANVASDATA"')
      && result.html.includes('value="Alice"')
      && !result.html.includes("super-secret-password")
      && !result.html.includes("pre-filled-secret")
      && result.html.includes("checked")
      && result.html.includes("<textarea>Saved note</textarea>")
      && result.html.includes('<template shadowrootmode="open">')
      && result.html.includes("Inside Shadow")
      && result.html.includes("srcdoc=")
      && result.html.includes("Embedded Frame Text"));

  check(`[${label}] strips scripts, inline handlers, javascript: hrefs, hidden ads, and internal toast overlay`,
    !result.html.includes("<script")
      && !result.html.includes("onclick=")
      && !result.html.includes("javascript:alert")
      && !result.html.includes("ad-banner")
      && !result.html.includes("wblock-singlefile-root")
      && result.html.includes('href="https://example.com/docs/next"'));

  // 1e. removeFrames: true strips iframe
  const noFrames = await api.captureDocument({
    doc,
    pageUrl: url,
    options: { removeFrames: true },
    fetchResourceOverride: async (u) => fakeAssets[u] || { ok: false },
  });
  check(`[${label}] removeFrames option strips iframe elements`,
    !noFrames.html.includes("<iframe"));

  // 1f. Save Selection mode keeps only selected node + body styles, errors cleanly when no selection
  let noSelError = null;
  try {
    await api.captureDocument({ doc, pageUrl: url, options: { mode: "selection" } });
  } catch (err) {
    noSelError = err;
  }
  const selDocWrap = createMiniDocument({ title: "Selection Test", url });
  const bodyStyle = selDocWrap.doc.createElement("style");
  bodyStyle.textContent = ".kept { color: green; }";
  selDocWrap.doc.body.appendChild(bodyStyle);
  const keptP = selDocWrap.doc.createElement("p");
  keptP.className = "kept";
  const keptText = selDocWrap.doc.createTextNode("Hello Selected World");
  keptP.appendChild(keptText);
  const droppedP = selDocWrap.doc.createElement("p");
  droppedP.textContent = "Unselected Paragraph";
  selDocWrap.doc.body.appendChild(keptP);
  selDocWrap.doc.body.appendChild(droppedP);
  selDocWrap.doc.setSelection({
    rangeCount: 1,
    isCollapsed: false,
    getRangeAt: () => ({
      collapsed: false,
      commonAncestorContainer: keptP,
      startContainer: keptText,
      endContainer: keptText,
      startOffset: 6,
      endOffset: 14,
      intersectsNode: (n) => n === keptP || n === keptText,
    }),
  });
  const selResult = await api.captureDocument({ doc: selDocWrap.doc, pageUrl: url, options: { mode: "selection" } });
  check(`[${label}] selection mode errors cleanly with NO_SELECTION when empty and slices selected text + body styles`,
    noSelError?.code === "NO_SELECTION"
      && selResult.ok === true
      && selResult.selectionOnly === true
      && selResult.html.includes("Selected")
      && !selResult.html.includes("Unselected Paragraph")
      && selResult.html.includes(".kept { color: green; }"));

  // 1g. exportFormat normalization & viewportWidth metadata
  const pdfOpts = api.normalizeOptions({ exportFormat: "pdf", saveToApp: false, downloadInBrowser: true });
  const imgOpts = api.normalizeOptions({ exportFormat: "IMAGE", saveToApp: false, downloadInBrowser: true });
  check(`[${label}] normalizeOptions enforces saveToApp=true and downloadInBrowser=false for pdf/image exports`,
    pdfOpts.exportFormat === "pdf" && pdfOpts.saveToApp === true && pdfOpts.downloadInBrowser === false
      && imgOpts.exportFormat === "image" && imgOpts.saveToApp === true && imgOpts.downloadInBrowser === false);

  const vpWrap = createMiniDocument({ title: "Viewport Test", url });
  vpWrap.doc.defaultView.innerWidth = 390;
  const vpRes = await api.captureDocument({ doc: vpWrap.doc, pageUrl: url, options: { mode: "page" } });
  check(`[${label}] captureDocument records viewportWidth for native PDF/Image rendering`,
    vpRes.ok === true && vpRes.viewportWidth === 390);

  // 1h. Cloudflare challenge bailout
  const cfSandbox = loadArchiver(source, { href: "https://challenges.cloudflare.com/cdn-cgi/challenge-platform/h/b" });
  check(`[${label}] skips installation completely on Cloudflare challenge pages`,
    cfSandbox.api === undefined && cfSandbox.messages.length === 0);
}

// ---------------------------------------------------------------------------
// 2. background.js SingleFile handlers (canonical & minified)
// ---------------------------------------------------------------------------
for (const [label, filePath] of BACKGROUND_FILES) {
  const nativeCalls = [];
  const tabMessages = [];
  const createdMenus = [];

  const originalFetch = globalThis.fetch;
  globalThis.fetch = async (url) => {
    if (url === "https://cdn.example.com/small.png") {
      const bytes = new Uint8Array([137, 80, 78, 71]);
      return {
        ok: true,
        status: 200,
        headers: { get: (k) => (k.toLowerCase() === "content-type" ? "image/png" : String(bytes.byteLength)) },
        arrayBuffer: async () => bytes.buffer,
      };
    }
    if (url === "https://cdn.example.com/huge.bin") {
      return {
        ok: true,
        status: 200,
        headers: { get: (k) => (k.toLowerCase() === "content-length" ? String(30 * 1024 * 1024) : "application/octet-stream") },
        arrayBuffer: async () => new ArrayBuffer(0),
      };
    }
    return { ok: false, status: 404, headers: { get: () => "" } };
  };

  try {
    const h = makeBackgroundHarness({
      source: readFileSync(filePath, "utf8"),
      tabsGet: (id) => ({
        id,
        url: id === 99 ? "https://challenges.cloudflare.com/turnstile" : "https://example.com/article",
      }),
      tabMessageHandler: async (tabId, msg) => {
        tabMessages.push({ tabId, msg });
        if (msg?.action === "wblock:singlefile:capture") {
          return { ok: true, byteLength: 2048, resourceCount: 3, savedToApp: true };
        }
        return { ok: true };
      },
      nativeHandler: (m) => {
        nativeCalls.push(m);
        if (m.action === "beginSavedPageUpload") return { ok: true, uploadId: m.uploadId };
        if (m.action === "appendSavedPageChunk") return { ok: true, chunkIndex: m.chunkIndex };
        if (m.action === "finishSavedPageUpload") {
          return { ok: true, pageId: "11111111-1111-4111-8111-111111111111", fileSize: 800000, appUrl: "wblockapp://saved-pages?id=11111111-1111-4111-8111-111111111111" };
        }
        if (m.action === "cancelSavedPageUpload") return { ok: true };
        return undefined;
      },
    });
    await settle(25);

    // Context menu clicks trigger SingleFile page, selection, PDF, and Image captures
    h.executed.length = 0;
    tabMessages.length = 0;
    h.events.onContextMenuClicked.emit({ menuItemId: "wblock-singlefile-save-page" }, { id: 1, url: "https://example.com/article" });
    await settle(20);
    h.events.onContextMenuClicked.emit({ menuItemId: "wblock-singlefile-save-selection" }, { id: 1, url: "https://example.com/article" });
    await settle(20);
    h.events.onContextMenuClicked.emit({ menuItemId: "wblock-singlefile-save-pdf" }, { id: 1, url: "https://example.com/article" });
    await settle(20);
    h.events.onContextMenuClicked.emit({ menuItemId: "wblock-singlefile-save-image" }, { id: 1, url: "https://example.com/article" });
    await settle(20);
    check(`[${label}] context menu clicks trigger SingleFile Page, Selection, PDF, and Image captures`,
      h.executed.some((e) => Array.isArray(e.files) && e.files.includes("page-archiver.js"))
        && tabMessages.some((m) => m.msg?.action === "wblock:singlefile:capture" && m.msg?.options?.mode === "page")
        && tabMessages.some((m) => m.msg?.action === "wblock:singlefile:capture" && m.msg?.options?.mode === "selection")
        && tabMessages.some((m) => m.msg?.action === "wblock:singlefile:capture" && m.msg?.options?.exportFormat === "pdf")
        && tabMessages.some((m) => m.msg?.action === "wblock:singlefile:capture" && m.msg?.options?.exportFormat === "image"));

    // fetchResource validation & success
    const badSender = await h.onMessage({ action: "wblock:singlefile:fetchResource", url: "https://cdn.example.com/small.png" }, {});
    const badScheme = await h.onMessage({ action: "wblock:singlefile:fetchResource", url: "file:///etc/passwd" }, { tab: { id: 1 }, url: "https://example.com/" });
    const tooLarge = await h.onMessage({ action: "wblock:singlefile:fetchResource", url: "https://cdn.example.com/huge.bin", maxBytes: 1024 * 1024 }, { tab: { id: 1 }, url: "https://example.com/" });
    const goodFetch = await h.onMessage({ action: "wblock:singlefile:fetchResource", url: "https://cdn.example.com/small.png" }, { tab: { id: 1 }, url: "https://example.com/" });
    check(`[${label}] wblock:singlefile:fetchResource enforces sender/scheme/size checks and returns base64`,
      badSender?.ok === false
        && badScheme?.ok === false
        && tooLarge?.ok === false
        && goodFetch?.ok === true
        && goodFetch.mimeType === "image/png"
        && goodFetch.base64 === "iVBORw==");

    // storeNativeArchive multi-chunk upload (> 384 KB -> 3 chunks) with viewportWidth & exportFormat
    nativeCalls.length = 0;
    const bigHtml = "<!DOCTYPE html><html><body>" + "A".repeat(800_000) + "</body></html>";
    const storeResp = await h.onMessage({
      action: "wblock:singlefile:storeNativeArchive",
      title: "Big Page",
      url: "https://example.com/big",
      host: "example.com",
      filename: "Big Page.html",
      html: bigHtml,
      resourceCount: 5,
      selectionOnly: false,
      viewportWidth: 390,
      exportFormat: "pdf",
    }, { tab: { id: 1 }, url: "https://example.com/big" });
    const beginCall = nativeCalls.find((c) => c.action === "beginSavedPageUpload");
    const chunkCalls = nativeCalls.filter((c) => c.action === "appendSavedPageChunk");
    const finishCall = nativeCalls.find((c) => c.action === "finishSavedPageUpload");
    check(`[${label}] wblock:singlefile:storeNativeArchive splits >384KB HTML into sequential chunks and forwards viewportWidth & exportFormat`,
      storeResp?.ok === true
        && beginCall?.totalChunks === 3
        && beginCall?.viewportWidth === 390
        && chunkCalls.length === 3
        && chunkCalls.map((c) => c.chunkIndex).join(",") === "0,1,2"
        && finishCall?.uploadId === beginCall?.uploadId
        && finishCall?.exportFormat === "pdf");

    // openSavedPages forwards exportFormat and encodes export query param
    nativeCalls.length = 0;
    const openResp = await h.onMessage({
      action: "wblock:singlefile:openSavedPages",
      pageId: "11111111-1111-4111-8111-111111111111",
      exportFormat: "image",
    }, { tab: { id: 1 }, url: "https://example.com/big" });
    const openNative = nativeCalls.find((c) => c.action === "openApp" && c.destination === "saved-pages");
    check(`[${label}] wblock:singlefile:openSavedPages forwards exportFormat and builds deep-link URL`,
      openResp?.ok === true
        && openNative?.exportFormat === "image"
        && openResp?.appUrl === "wblockapp://saved-pages?id=11111111-1111-4111-8111-111111111111&export=image");

    // savePage authorization & Cloudflare guard
    const unauthSave = await h.onMessage({ action: "wblock:singlefile:savePage", tabId: 1 }, { tab: { id: 1 }, url: "https://evil.example/" });
    const cfSave = await h.onMessage({ action: "wblock:singlefile:savePage", tabId: 99 }, { origin: "null" });
    h.executed.length = 0;
    const okSave = await h.onMessage({ action: "wblock:singlefile:savePage", tabId: 1, options: { mode: "page" } }, { origin: "null" });
    check(`[${label}] wblock:singlefile:savePage rejects content scripts and Cloudflare tabs, injects page-archiver.js for popup`,
      unauthSave?.ok === false
        && cfSave?.ok === false
        && okSave?.ok === true
        && h.executed.some((e) => Array.isArray(e.files) && e.files.includes("page-archiver.js"))
        && tabMessages.some((m) => m.msg?.action === "wblock:singlefile:capture"));
  } finally {
    globalThis.fetch = originalFetch;
  }
}

// ---------------------------------------------------------------------------
// 3. popup.js SingleFile & PDF/Image UI integration
// ---------------------------------------------------------------------------
{
  const rawPopup = readRepo("wBlock Scripts (iOS)", "Resources", "pages", "popup", "popup.js");
  const instrumented = rawPopup.replace(
    "const load = refreshUi();",
    "const load = globalThis.__popupLoadPromise = refreshUi();",
  );
  const timers = createFakeTimers();
  const elements = new Map();
  const ids = [
    "blocking-status", "enable-toggle", "site-enabled-toggle", "userscripts-site-toggle", "error",
    "filter-update-status", "no-autoplay-site-row", "no-autoplay-site-toggle", "autoplay-override-meta",
    "autoplay-override-text", "autoplay-override-reset", "filter-lists-section", "filter-lists-toggle",
    "filter-lists-panel", "filter-lists-count", "filter-lists-list", "filter-lists-empty",
    "cosmetic-site-row", "cosmetic-site-toggle", "cosmetic-override-meta", "cosmetic-override-text",
    "cosmetic-override-reset", "site-overrides-footer", "site-overrides-summary", "open-site-overrides",
    "paused-prompt", "paused-prompt-message", "paused-prompt-title", "resume-blocking", "site-host",
    "update-filters", "userscript-commands", "userscripts-count", "userscripts-empty", "userscripts-list",
    "userscripts-panel", "userscripts-section", "userscripts-toggle", "popup-body", "zapper-activate",
    "zapper-clear", "zapper-count", "zapper-enabled-toggle", "zapper-rules", "zapper-rules-panel",
    "zapper-rules-toggle", "videos-section", "videos-toggle", "videos-count", "video-sniffer-toggle",
    "videos-panel", "videos-list", "videos-empty", "video-longpress-row", "video-longpress-toggle",
    "videos-rescan", "open-video-downloads",
    "singlefile-section", "singlefile-badge", "singlefile-save-page", "singlefile-save-selection",
    "singlefile-save-pdf", "singlefile-save-image",
    "singlefile-status", "singlefile-options-toggle", "singlefile-options-panel",
    "sf-opt-save-app", "sf-opt-browser-dl", "sf-opt-remove-scripts", "sf-opt-remove-hidden",
    "sf-opt-load-lazy", "sf-opt-compress", "sf-opt-remove-frames", "open-saved-pages",
  ];
  for (const id of ids) elements.set(id, makeFakeElement(id.startsWith("sf-opt-") ? "input" : "div", id));
  const storage = new Map();
  const runtimeMessages = [];
  const nativeMessages = [];
  const docListeners = new Map();
  let nextSaveReply = { ok: true, byteLength: 1_536_000, resourceCount: 12 };

  const browser = {
    i18n: { getMessage: () => "" },
    runtime: {
      getPlatformInfo: async () => ({ os: "mac" }),
      sendMessage: async (msg) => {
        runtimeMessages.push(msg);
        if (msg?.action === "wblock:popup:nativeMessage") {
          nativeMessages.push(msg.message);
          if (msg.message?.action === "getPopupState") {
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
                pageUserScripts: { userScripts: [], siteDisabled: false },
                videoSnifferState: { enabled: true, longPressEnabled: false, folders: [], defaultFolderId: "" },
              },
            };
          }
          if (msg.message?.action === "openApp") return { ok: true, response: { ok: true } };
          return { ok: true, response: { ok: true } };
        }
        if (msg?.action === "wblock:singlefile:savePage") {
          return nextSaveReply;
        }
        return { ok: true };
      },
    },
    tabs: {
      query: async () => [{ id: 11, active: true, windowId: 1, url: "https://example.com/docs" }],
      get: async () => ({ id: 11, active: true, windowId: 1, url: "https://example.com/docs" }),
      sendMessage: async () => ({ supported: true, ok: true, host: "example.com", visible: true }),
      update: async () => {},
      onActivated: { addListener() {} },
      onUpdated: { addListener() {} },
    },
    storage: {
      local: {
        get: async (k) => (typeof k === "string" && storage.has(k) ? { [k]: storage.get(k) } : {}),
        set: async (vals) => { for (const [k, v] of Object.entries(vals)) storage.set(k, v); },
        remove: async () => {},
      },
    },
  };

  const sandbox = {
    browser, console, URL, URLSearchParams, Promise, Array, Boolean, Error, Map, Number, Object, RegExp, Set, String,
    Date,
    setTimeout,
    clearTimeout,
    getComputedStyle: () => ({ transitionDuration: "0s" }),
    document: {
      hidden: false, activeElement: null,
      body: makeFakeElement("body"),
      documentElement: makeFakeElement("html"),
      scrollingElement: makeFakeElement("html"),
      getElementById: (id) => elements.get(id) || null,
      createElement: (tag) => makeFakeElement(tag),
      querySelector: () => null,
      querySelectorAll: () => [],
      addEventListener(type, fn) {
        if (!docListeners.has(type)) docListeners.set(type, []);
        docListeners.get(type).push(fn);
      },
    },
    CSS: { supports: () => false },
    navigator: { userAgent: "Mac", platform: "MacIntel", maxTouchPoints: 0 },
    innerWidth: 400, innerHeight: 640,
    matchMedia: () => ({ matches: true, addEventListener() {}, removeEventListener() {} }),
    requestAnimationFrame: (fn) => fn(),
    location: { search: "", href: "safari-web-extension://test/pages/popup/popup.html" },
    close() {},
    addEventListener() {},
  };
  sandbox.window = sandbox;
  sandbox.globalThis = sandbox;
  vm.runInContext(instrumented, vm.createContext(sandbox));
  for (const fn of docListeners.get("DOMContentLoaded") || []) fn();
  await sandbox.__popupLoadPromise;

  // Click Save Page
  elements.get("singlefile-save-page").dispatchEvent({ type: "click" });
  await settle(15);
  const saveReq = runtimeMessages.find((m) => m.action === "wblock:singlefile:savePage");
  check("[popup.js] Save Page button invokes wblock:singlefile:savePage and shows saved byte size",
    saveReq?.tabId === 11
      && saveReq?.options?.mode === "page"
      && elements.get("singlefile-status").textContent.includes("1.46 MB"));

  // Click Save PDF
  nativeMessages.length = 0;
  runtimeMessages.length = 0;
  nextSaveReply = {
    ok: true,
    byteLength: 512_000,
    resourceCount: 6,
    savedToApp: true,
    pageId: "22222222-2222-4222-8222-222222222222",
  };
  elements.get("singlefile-save-pdf").dispatchEvent({ type: "click" });
  await settle(15);
  const pdfSaveReq = runtimeMessages.find((m) => m.action === "wblock:singlefile:savePage");
  const pdfOpenReq = nativeMessages.find((m) => m.action === "openApp" && m.destination === "saved-pages");
  check("[popup.js] Save PDF button captures with exportFormat=pdf and opens wBlock PDF exporter",
    pdfSaveReq?.options?.exportFormat === "pdf"
      && pdfSaveReq?.options?.saveToApp === true
      && pdfSaveReq?.options?.downloadInBrowser === false
      && pdfOpenReq?.pageId === "22222222-2222-4222-8222-222222222222"
      && pdfOpenReq?.exportFormat === "pdf");

  // Click Save Image
  nativeMessages.length = 0;
  runtimeMessages.length = 0;
  nextSaveReply = {
    ok: true,
    byteLength: 600_000,
    resourceCount: 8,
    savedToApp: true,
    pageId: "33333333-3333-4333-8333-333333333333",
  };
  elements.get("singlefile-save-image").dispatchEvent({ type: "click" });
  await settle(15);
  const imgSaveReq = runtimeMessages.find((m) => m.action === "wblock:singlefile:savePage");
  const imgOpenReq = nativeMessages.find((m) => m.action === "openApp" && m.destination === "saved-pages");
  check("[popup.js] Save Image button captures with exportFormat=image and opens wBlock image exporter",
    imgSaveReq?.options?.exportFormat === "image"
      && imgSaveReq?.options?.saveToApp === true
      && imgOpenReq?.pageId === "33333333-3333-4333-8333-333333333333"
      && imgOpenReq?.exportFormat === "image");

  // Click Save Selection with NO_SELECTION error
  nextSaveReply = { ok: false, code: "NO_SELECTION", error: "No selection" };
  elements.get("singlefile-save-selection").dispatchEvent({ type: "click" });
  await settle(15);
  check("[popup.js] Save Selection displays friendly error when nothing is selected",
    elements.get("singlefile-status").textContent.includes("Select some content"));

  // Disabling both save destinations keeps downloadInBrowser on and persists to storage
  elements.get("sf-opt-save-app").checked = false;
  elements.get("sf-opt-save-app").dispatchEvent({ type: "change" });
  elements.get("sf-opt-browser-dl").checked = false;
  elements.get("sf-opt-browser-dl").dispatchEvent({ type: "change" });
  await settle(10);
  const savedOpts = storage.get("wblock.singlefile.options.v1");
  check("[popup.js] SingleFile options persist to storage and preserve at least one destination",
    savedOpts && savedOpts.saveToApp === false && savedOpts.downloadInBrowser === true);

  // Open Saved Pages link
  elements.get("open-saved-pages").dispatchEvent({ type: "click" });
  await settle(10);
  check("[popup.js] Saved Pages link opens native app with destination=saved-pages",
    nativeMessages.some((m) => m.action === "openApp" && m.destination === "saved-pages"));
}

// ---------------------------------------------------------------------------
// 4. Free Sideload Mode (iOS wblockfree:// scheme + pasteboard handoff URL)
// ---------------------------------------------------------------------------
{
  const rawPopup = readRepo("wBlock Scripts (iOS)", "Resources", "pages", "popup", "popup.js");
  const instrumented = rawPopup.replace(
    "const load = refreshUi();",
    "const load = globalThis.__popupLoadPromise = refreshUi();"
  );
  const elements = new Map();
  const ids = [
    "blocking-status", "enable-toggle", "site-enabled-toggle", "userscripts-site-toggle", "error",
    "filter-update-status", "no-autoplay-site-row", "no-autoplay-site-toggle", "autoplay-override-meta",
    "autoplay-override-text", "autoplay-override-reset", "filter-lists-section", "filter-lists-toggle",
    "filter-lists-panel", "filter-lists-count", "filter-lists-list", "filter-lists-empty",
    "cosmetic-site-row", "cosmetic-site-toggle", "cosmetic-override-meta", "cosmetic-override-text",
    "cosmetic-override-reset", "site-overrides-footer", "site-overrides-summary", "open-site-overrides",
    "paused-prompt", "paused-prompt-message", "paused-prompt-title", "resume-blocking", "site-host",
    "update-filters", "userscript-commands", "userscripts-count", "userscripts-empty", "userscripts-list",
    "userscripts-panel", "userscripts-section", "userscripts-toggle", "popup-body", "zapper-activate",
    "zapper-clear", "zapper-count", "zapper-enabled-toggle", "zapper-rules", "zapper-rules-panel",
    "zapper-rules-toggle", "videos-section", "videos-toggle", "videos-count", "video-sniffer-toggle",
    "videos-panel", "videos-list", "videos-empty", "video-longpress-row", "video-longpress-toggle",
    "videos-rescan", "open-video-downloads",
    "singlefile-section", "singlefile-badge", "singlefile-save-page", "singlefile-save-selection",
    "singlefile-save-pdf", "singlefile-save-image",
    "singlefile-status", "singlefile-options-toggle", "singlefile-options-panel",
    "sf-opt-save-app", "sf-opt-browser-dl", "sf-opt-remove-scripts", "sf-opt-remove-hidden",
    "sf-opt-load-lazy", "sf-opt-compress", "sf-opt-remove-frames", "open-saved-pages",
  ];
  for (const id of ids) elements.set(id, makeFakeElement(id.startsWith("sf-opt-") ? "input" : "div", id));
  const tabUpdates = [];
  const docListeners = new Map();
  let nextSaveReply = {
    ok: true,
    byteLength: 400_000,
    resourceCount: 5,
    savedToApp: true,
    handoff: "pasteboard",
    pageId: "44444444-4444-4444-8444-444444444444",
    appUrl: "wblockfree://saved-pages?id=44444444-4444-4444-8444-444444444444&handoff=pasteboard&token=abc123&export=pdf",
  };
  const browser = {
    i18n: { getMessage: () => "" },
    runtime: {
      getPlatformInfo: async () => ({ os: "ios" }),
      sendMessage: async (msg) => {
        if (msg?.action === "wblock:popup:nativeMessage" && msg.message?.action === "getPopupState") {
          return {
            ok: true,
            response: {
              ok: true,
              appScheme: "wblockfree",
              freeSideloadMode: true,
              pauseState: { paused: false, filtersPaused: false, userScriptsPaused: false, elementZapperPaused: false, resumeAvailable: false },
              siteState: { disabled: false, whitelisted: false, allDisabled: false },
              siteFilterLists: { ok: true, categories: [], lists: [] },
              zapperState: { ok: true, rules: [], disabled: false },
              noAutoplayState: { enabled: false, siteAllowed: false, globalEnabled: false, overrideState: "none" },
              cosmeticState: { ok: true, enabled: true, globalEnabled: true, overrideState: "none" },
              pageUserScripts: { userScripts: [], siteDisabled: false },
              videoSnifferState: { appScheme: "wblockfree", enabled: true, longPressEnabled: false, folders: [], defaultFolderId: "" },
            },
          };
        }
        if (msg?.action === "wblock:singlefile:savePage") return nextSaveReply;
        return { ok: true, response: { ok: false, appScheme: "wblockfree" } };
      },
    },
    tabs: {
      query: async () => [{ id: 22, active: true, windowId: 1, url: "https://example.com/mobile" }],
      get: async () => ({ id: 22, active: true, windowId: 1, url: "https://example.com/mobile" }),
      sendMessage: async () => ({ supported: true, ok: true, host: "example.com", visible: true }),
      update: async (tabId, props) => { tabUpdates.push({ tabId, props }); },
      onActivated: { addListener() {} },
      onUpdated: { addListener() {} },
    },
    storage: {
      local: { get: async () => ({}), set: async () => {}, remove: async () => {} },
    },
  };
  const sandbox = {
    browser, console, URL, URLSearchParams, Promise, Array, Boolean, Error, Map, Number, Object, RegExp, Set, String, Date,
    setTimeout, clearTimeout,
    getComputedStyle: () => ({ transitionDuration: "0s" }),
    document: {
      hidden: false, activeElement: null,
      body: makeFakeElement("body"),
      documentElement: makeFakeElement("html"),
      scrollingElement: makeFakeElement("html"),
      getElementById: (id) => elements.get(id) || null,
      createElement: (tag) => makeFakeElement(tag),
      querySelector: () => null,
      querySelectorAll: () => [],
      addEventListener(type, fn) {
        if (!docListeners.has(type)) docListeners.set(type, []);
        docListeners.get(type).push(fn);
      },
    },
    CSS: { supports: () => false },
    navigator: { userAgent: "iPhone", platform: "iPhone", maxTouchPoints: 5 },
    innerWidth: 390, innerHeight: 844,
    matchMedia: () => ({ matches: false, addEventListener() {}, removeEventListener() {} }),
    requestAnimationFrame: (fn) => fn(),
    location: { search: "", href: "safari-web-extension://test/pages/popup/popup.html" },
    close() {},
    addEventListener() {},
  };
  sandbox.window = sandbox;
  sandbox.globalThis = sandbox;
  vm.runInContext(instrumented, vm.createContext(sandbox));
  for (const fn of docListeners.get("DOMContentLoaded") || []) fn();
  await sandbox.__popupLoadPromise;

  // Save PDF in iOS Free Sideload Mode preserves wblockfree:// + handoff=pasteboard&token=abc123
  elements.get("singlefile-save-pdf").dispatchEvent({ type: "click" });
  await settle(15);
  check("[popup.js iOS free mode] Save PDF navigates tab to exact wblockfree:// pasteboard handoff URL",
    tabUpdates.some((u) => u.tabId === 22
      && u.props?.url === "wblockfree://saved-pages?id=44444444-4444-4444-8444-444444444444&handoff=pasteboard&token=abc123&export=pdf"));

  // Save Page (HTML) in iOS no-App-Group pasteboard handoff mode also opens wblockfree://
  tabUpdates.length = 0;
  nextSaveReply = {
    ok: true,
    byteLength: 300_000,
    resourceCount: 3,
    savedToApp: true,
    handoff: "pasteboard",
    pageId: "55555555-5555-4555-8555-555555555555",
    appUrl: "wblockfree://saved-pages?id=55555555-5555-4555-8555-555555555555&handoff=pasteboard&token=htmltok",
  };
  elements.get("singlefile-save-page").dispatchEvent({ type: "click" });
  await settle(15);
  check("[popup.js iOS free mode] Save Page hands off HTML via wblockfree:// pasteboard URL when App Group is absent",
    tabUpdates.some((u) => u.tabId === 22
      && u.props?.url === "wblockfree://saved-pages?id=55555555-5555-4555-8555-555555555555&handoff=pasteboard&token=htmltok"));

  // Open Saved Pages link uses wblockfree:// instead of wblockapp://
  tabUpdates.length = 0;
  elements.get("open-saved-pages").dispatchEvent({ type: "click" });
  await settle(15);
  check("[popup.js iOS free mode] Open Saved Pages uses wblockfree:// scheme",
    tabUpdates.some((u) => u.tabId === 22 && u.props?.url === "wblockfree://saved-pages"));
}

suite.finish();
