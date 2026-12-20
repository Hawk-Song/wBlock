// Automated tests for SingleFile page archiver (powered by single-file-core,
// SingleFileZ, Readability, document_start hooks), background fetch/frame-tree/native
// anti-hotlink bridge, and popup UI.
// Run: node scripts/test_page_archiver.mjs

import { readFileSync } from "node:fs";
import { createRequire } from "node:module";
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
  sleep,
} from "./helpers/extension-harness.mjs";

const require = createRequire(import.meta.url);
const suite = createSuite("SingleFile Page Archiver checks");
const { check } = suite;

const ARCHIVER_FILES = [
  ["extension-src/page-archiver.js", readRepo("extension-src", "page-archiver.js")],
  ["Resources/page-archiver.js", readFileSync(path.join(resDir, "page-archiver.js"), "utf8")],
];

const SINGLEFILE_DIR = path.join(resDir, "singlefile");
const ZIP_MIN_SCRIPT = readFileSync(path.join(SINGLEFILE_DIR, "single-file-zip.min.js"), "utf8");
const READABILITY_SOURCE = readFileSync(path.join(SINGLEFILE_DIR, "Readability.js"), "utf8");

// Load real single-file-core once for genuine SingleFileZ compression & helper verification.
function loadRealSingleFileCore() {
  globalThis.Document = globalThis.Document || class {};
  globalThis.document = globalThis.document || Object.assign(new globalThis.Document(), {
    documentElement: {},
    createElement: () => ({}),
    addEventListener() {},
    removeEventListener() {},
  });
  globalThis.MutationObserver = globalThis.MutationObserver || class { observe() {} disconnect() {} };
  globalThis.addEventListener = globalThis.addEventListener || (() => {});
  globalThis.removeEventListener = globalThis.removeEventListener || (() => {});
  globalThis.window = globalThis.window || globalThis;
  globalThis.self = globalThis.self || globalThis;
  globalThis.location = globalThis.location || { href: "https://example.com/" };
  globalThis.Node = globalThis.Node || { ELEMENT_NODE: 1, TEXT_NODE: 3, COMMENT_NODE: 8 };
  return require(path.join(SINGLEFILE_DIR, "single-file.js"));
}

function makeFakeSingleFileCore(realSF, { onOptions = null, htmlOutput = null } = {}) {
  let initializedFetch = null;
  let initializedFrameFetch = null;
  class FakeSingleFile {
    constructor(options) {
      this.options = options;
      this.cancelled = false;
      if (typeof onOptions === "function") onOptions(options);
    }
    cancel() { this.cancelled = true; }
    async run() {
      if (this.options.onprogress) {
        await this.options.onprogress({ type: "resources-initialized", RESOURCES_INITIALIZED: "resources-initialized", detail: { max: 2 } });
        if (initializedFetch) {
          await initializedFetch("https://cdn.example.com/photo.png", { referrer: this.options.url, headers: { accept: "image/*" } });
        }
        await this.options.onprogress({ type: "resource-loaded", RESOURCE_LOADED: "resource-loaded", detail: {} });
        await this.options.onprogress({ type: "resource-loaded", RESOURCE_LOADED: "resource-loaded", detail: {} });
      }
    }
    async getPageData() {
      const title = (this.options.doc && this.options.doc.title) || "Captured Page";
      const content = htmlOutput || `<!DOCTYPE html><!--\n Page saved with SingleFile\n url: ${this.options.url}\n--><html><head><title>${title}</title></head><body><main>Captured OK (${this.options.selected ? "selection" : "full"})</main></body></html>`;
      return {
        doctype: "<!DOCTYPE html>",
        content,
        mimeType: "text/html",
        url: this.options.url,
        title,
        filename: `${title}.html`,
        resources: {},
      };
    }
  }
  return {
    SingleFile: undefined,
    init({ fetch, frameFetch }) {
      initializedFetch = fetch;
      initializedFrameFetch = frameFetch;
      this.SingleFile = FakeSingleFile;
    },
    helper: {
      SELECTED_CONTENT_ATTRIBUTE_NAME: "data-single-file-selected-content",
      SELECTED_TEXT_ATTRIBUTE_NAME: "data-single-file-selected-text",
      SINGLE_FILE_UI_ELEMENT_CLASS: "single-file-ui-element",
      initDoc() {},
    },
    processors: {
      lazy: { process: async () => {}, resetZoomLevel() {} },
      frameTree: { getAsync: async () => { const f = []; f.sessionId = "sess-1"; return f; }, cleanup() {} },
      compression: realSF.processors.compression,
    },
    getFetch: () => initializedFetch,
    getFrameFetch: () => initializedFrameFetch,
  };
}

function loadArchiver(source, { href = "https://example.com/blog/post", topWindow = null, singlefile = null, readability = null, fetchFn = null } = {}) {
  const messages = [];
  const runtimeListeners = [];
  const doc = {
    title: "Test Article",
    baseURI: href,
    documentElement: makeFakeElement("html"),
    body: makeFakeElement("body"),
    defaultView: {
      innerWidth: 390,
      frames: { length: 0 },
      getSelection: () => null,
    },
    createElement: (t) => makeFakeElement(t),
    getElementById: () => null,
    querySelectorAll: () => [],
    cloneNode() { return this; },
  };
  const sandbox = {
    console: { log() {}, warn() {}, error() {}, info() {} },
    URL,
    URLSearchParams,
    TextEncoder,
    TextDecoder,
    Blob,
    Headers,
    Uint8Array,
    ArrayBuffer,
    Map,
    Set,
    Promise,
    Date,
    Math,
    btoa: (str) => Buffer.from(str, "binary").toString("base64"),
    atob: (b64) => Buffer.from(b64, "base64").toString("binary"),
    setTimeout,
    clearTimeout,
    location: { href },
    document: doc,
    fetch: fetchFn || (async () => ({ ok: false, status: 404, headers: new Headers(), arrayBuffer: async () => new ArrayBuffer(0) })),
    singlefile: singlefile || undefined,
    Readability: readability || undefined,
    DOMParser: class {
      parseFromString(html) {
        const m = /<title>([^<]*)<\/title>/i.exec(html);
        return {
          title: m ? m[1] : "",
          baseURI: href,
          rawHtml: html,
          defaultView: doc.defaultView,
          documentElement: makeFakeElement("html"),
          querySelectorAll: () => [],
        };
      }
    },
    browser: {
      i18n: { getMessage: () => "" },
      runtime: {
        sendMessage: (m) => { messages.push(m); return Promise.resolve({ ok: true }); },
        onMessage: { addListener: (fn) => runtimeListeners.push(fn), removeListener() {} },
      },
    },
  };
  sandbox.window = sandbox;
  sandbox.top = topWindow || sandbox;
  sandbox.globalThis = sandbox;
  vm.runInContext(source, vm.createContext(sandbox));
  return { api: sandbox.__wblockPageArchiver, messages, runtimeListeners, sandbox, doc };
}

// ---------------------------------------------------------------------------
// 0. Vendored single-file-core & Readability integrity + SingleFileZ real ZIP output
// ---------------------------------------------------------------------------
const realSF = loadRealSingleFileCore();
{
  const zipBlob = await realSF.processors.compression.process({
    doctype: "<!DOCTYPE html>",
    content: "<!DOCTYPE html><html><head><title>Real SFZ</title></head><body><p>Hello ZIP!</p></body></html>",
    mimeType: "text/html",
    url: "https://example.com/sfz",
    title: "Real SFZ",
    filename: "Real SFZ.html",
    resources: {},
  }, {
    url: "https://example.com/sfz",
    selfExtractingArchive: true,
    insertMetaCSP: true,
    zipScript: ZIP_MIN_SCRIPT,
  });
  const bytes = Buffer.from(await zipBlob.arrayBuffer());
  const head = bytes.subarray(0, 512).toString("latin1");
  check("[single-file-core] produces genuine SingleFileZ self-extracting HTML+ZIP with PK headers & index.html",
    head.includes("<html data-sfz>")
      && head.includes("content-security-policy")
      && bytes.includes(Buffer.from([0x50, 0x4b, 0x03, 0x04]))
      && bytes.includes(Buffer.from([0x50, 0x4b, 0x05, 0x06]))
      && bytes.includes("index.html")
      && bytes.includes("manifest.json"));

  const readabilitySandbox = { console, RegExp, Math, Array, Object, String, Number, Boolean, Date };
  vm.runInContext(READABILITY_SOURCE, vm.createContext(readabilitySandbox));
  check("[Readability] vendored Mozilla Readability.js loads cleanly as global constructor",
    typeof readabilitySandbox.Readability === "function");
}

// ---------------------------------------------------------------------------
// 1. page-archiver.js (canonical & minified): core wiring, SingleFileZ, Readability, Selection, Subframe
// ---------------------------------------------------------------------------
for (const [label, source] of ARCHIVER_FILES) {
  let capturedSfOpts = null;
  const fakeSF = makeFakeSingleFileCore(realSF, { onOptions: (o) => { capturedSfOpts = o; } });
  const fakeReadability = class {
    constructor(d) { this._doc = d; }
    parse() {
      if (this._doc && this._doc._unreadable) return null;
      return {
        title: "Clean Reader Article",
        byline: "Jane Doe",
        siteName: "Tech Journal",
        publishedTime: "2026-12-13",
        content: "<p>Readable body with <img src=\"/hero.png\"></p>",
        textContent: "Readable body",
        lang: "en",
        dir: "ltr",
      };
    }
  };
  const { api, doc } = loadArchiver(source, { singlefile: fakeSF, readability: fakeReadability });

  // 1a. srcset parser handles commas inside CDN URLs
  const parsed = api.parseSrcset(
    "https://cdn.example/w_400,q_auto/a.jpg 400w, https://cdn.example/w_1200,q_auto/a.jpg 1200w, https://cdn.example/w_4000,q_auto/a.jpg 4000w",
  );
  const best = api.pickBestSrcsetCandidate(parsed, 2);
  check(`[${label}] parseSrcset preserves CDN URLs with commas and picks crisp 1200w candidate`,
    parsed.length === 3
      && parsed[1].url === "https://cdn.example/w_1200,q_auto/a.jpg"
      && best?.url === "https://cdn.example/w_1200,q_auto/a.jpg");

  // 1b. Full page capture wires single-file-core options (deduplication, unused CSS/fonts, CSP, viewportWidth)
  const fetched = [];
  const fullRes = await api.captureDocument({
    doc,
    pageUrl: "https://example.com/docs/audit",
    options: { mode: "page", removeUnusedStyles: true, loadDeferredImages: true, removeScripts: true },
    fetchResourceOverride: async (u) => {
      fetched.push(u);
      return { ok: true, mimeType: "image/png", base64: "iVBORw==" };
    },
  });
  check(`[${label}] captureDocument delegates to single-file-core with groupDuplicateImages, unused CSS/font pruning & viewportWidth`,
    fullRes.ok === true
      && fullRes.isSingleFileZ === false
      && fullRes.html.includes("Page saved with SingleFile")
      && fullRes.viewportWidth === 390
      && fullRes.resourceCount === 2
      && capturedSfOpts?.groupDuplicateImages === true
      && capturedSfOpts?.removeUnusedStyles === true
      && capturedSfOpts?.removeUnusedFonts === true
      && capturedSfOpts?.insertMetaCSP === true
      && fetched.includes("https://cdn.example.com/photo.png"));

  // 1c. SingleFileZ mode produces binary self-extracting ZIP HTML Uint8Array
  const sfzRes = await api.captureDocument({
    doc,
    pageUrl: "https://example.com/docs/sfz",
    options: { mode: "page", compressContent: true, zipScript: ZIP_MIN_SCRIPT },
    fetchResourceOverride: async () => ({ ok: true, mimeType: "image/png", base64: "iVBORw==" }),
  });
  const sfzBuf = sfzRes.binaryBytes ? Buffer.from(sfzRes.binaryBytes) : Buffer.alloc(0);
  check(`[${label}] SingleFileZ mode outputs binary self-extracting HTML+ZIP Uint8Array`,
    sfzRes.ok === true
      && sfzRes.isSingleFileZ === true
      && sfzRes.binaryBytes instanceof Uint8Array
      && sfzRes.byteLength === sfzBuf.length
      && sfzBuf.subarray(0, 256).toString("latin1").includes("<html data-sfz>")
      && sfzBuf.includes(Buffer.from([0x50, 0x4b, 0x05, 0x06])));

  // 1d. Readability Reader Mode extracts article HTML and passes it to single-file-core
  const readerRes = await api.captureDocument({
    doc,
    pageUrl: "https://example.com/blog/post",
    options: { mode: "reader" },
    fetchResourceOverride: async () => ({ ok: true, mimeType: "image/png", base64: "iVBORw==" }),
  });
  let notReadableErr = null;
  try {
    await api.captureDocument({ doc: { ...doc, _unreadable: true }, pageUrl: "https://example.com/", options: { mode: "reader" } });
  } catch (err) {
    notReadableErr = err;
  }
  check(`[${label}] Reader Mode extracts clean Readability article and errors cleanly with NOT_READABLE when empty`,
    readerRes.ok === true
      && readerRes.readerMode === true
      && readerRes.title === "Clean Reader Article"
      && capturedSfOpts?.doc?.rawHtml?.includes("wblock-reader-shell")
      && capturedSfOpts?.doc?.rawHtml?.includes("Tech Journal")
      && notReadableErr?.code === "NOT_READABLE");

  // 1e. Selection mode marks & cleans up attributes and rejects empty selection with NO_SELECTION
  let noSelError = null;
  try {
    await api.captureDocument({ doc, pageUrl: "https://example.com/", options: { mode: "selection" } });
  } catch (err) {
    noSelError = err;
  }
  const selEl = makeFakeElement("p");
  const selText = { nodeType: 3, data: "Selected text", parentElement: selEl };
  selEl.childNodes = [selText];
  const selDoc = {
    ...doc,
    createTreeWalker: () => {
      const nodes = [selEl, selText];
      let idx = 0;
      return {
        get currentNode() { return nodes[idx] || null; },
        nextNode() { idx += 1; return nodes[idx] || null; },
      };
    },
    defaultView: {
      ...doc.defaultView,
      getSelection: () => ({
        rangeCount: 1,
        isCollapsed: false,
        getRangeAt: () => ({
          collapsed: false,
          commonAncestorContainer: selEl,
          startContainer: selText,
          endContainer: selText,
          startOffset: 0,
          endOffset: 8,
        }),
      }),
    },
  };
  const selRes = await api.captureDocument({
    doc: selDoc,
    pageUrl: "https://example.com/",
    options: { mode: "selection" },
    fetchResourceOverride: async () => ({ ok: true, mimeType: "image/png", base64: "iVBORw==" }),
  });
  check(`[${label}] Selection mode throws NO_SELECTION when empty, passes selected=true, and cleans up markers`,
    noSelError?.code === "NO_SELECTION"
      && selRes.ok === true
      && selRes.selectionOnly === true
      && capturedSfOpts?.selected === true
      && selEl.getAttribute("data-single-file-selected-content") === null);

  // 1f. normalizeOptions enforces saveToApp=true, downloadInBrowser=false, compressContent=false for pdf/image exports
  const pdfOpts = api.normalizeOptions({ exportFormat: "pdf", compressContent: true, saveToApp: false, downloadInBrowser: true });
  const imgOpts = api.normalizeOptions({ exportFormat: "IMAGE", compressContent: true, saveToApp: false, downloadInBrowser: true });
  const readerOpts = api.normalizeOptions({ mode: "READER", compressContent: true });
  check(`[${label}] normalizeOptions enforces PDF/Image handoff flags and supports reader + SingleFileZ modes`,
    pdfOpts.exportFormat === "pdf" && pdfOpts.saveToApp === true && pdfOpts.downloadInBrowser === false && pdfOpts.compressContent === false
      && imgOpts.exportFormat === "image" && imgOpts.saveToApp === true && imgOpts.downloadInBrowser === false && imgOpts.compressContent === false
      && readerOpts.mode === "reader" && readerOpts.compressContent === true);

  // 1g. Subframe mode installs only singlefile.fetchFrame listener and returns base64
  const sub = loadArchiver(source, {
    href: "https://embed.example.org/frame",
    topWindow: { other: true },
    fetchFn: async (u) => ({
      status: 200,
      url: u,
      headers: new Headers([["content-type", "image/png"]]),
      arrayBuffer: async () => new Uint8Array([137, 80, 78, 71]).buffer,
    }),
  });
  sub.sandbox.frameId = "frame-42";
  const subResp = await new Promise((resolve) => {
    sub.runtimeListeners[0]({ method: "singlefile.fetchFrame", frameId: "frame-42", url: "https://embed.example.org/a.png" }, {}, resolve);
  });
  check(`[${label}] sub-frame mode installs lightweight singlefile.fetchFrame responder without top-frame API`,
    sub.api === undefined && subResp?.status === 200 && subResp?.base64 === "iVBORw==");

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
  const fetchCalls = [];

  const originalFetch = globalThis.fetch;
  globalThis.fetch = async (url, opts = {}) => {
    fetchCalls.push({ url, opts });
    if (String(url).endsWith("singlefile/single-file-zip.min.js")) {
      return { ok: true, status: 200, text: async () => ZIP_MIN_SCRIPT };
    }
    if (String(url).endsWith("singlefile/single-file-z-worker.js")) {
      return { ok: true, status: 200, text: async () => "/* worker */" };
    }
    if (url === "https://cdn.example.com/small.png") {
      const bytes = new Uint8Array([137, 80, 78, 71]);
      return {
        ok: true,
        status: 200,
        url,
        headers: {
          get: (k) => (k.toLowerCase() === "content-type" ? "image/png" : String(bytes.byteLength)),
          forEach: (cb) => cb("image/png", "content-type"),
        },
        arrayBuffer: async () => bytes.buffer,
      };
    }
    if (url === "https://mmbiz.qpic.cn/anti-hotlink.jpg") {
      return { ok: false, status: 403, url, headers: { get: () => "" } };
    }
    if (url === "https://cdn.example.com/huge.bin") {
      return {
        ok: true,
        status: 200,
        url,
        headers: { get: (k) => (k.toLowerCase() === "content-length" ? String(30 * 1024 * 1024) : "application/octet-stream") },
        arrayBuffer: async () => new ArrayBuffer(0),
      };
    }
    return { ok: false, status: 404, url, headers: { get: () => "" } };
  };

  try {
    const h = makeBackgroundHarness({
      source: readFileSync(filePath, "utf8"),
      tabsGet: (id) => ({
        id,
        url: id === 99 ? "https://challenges.cloudflare.com/turnstile" : "https://example.com/article",
      }),
      tabMessageHandler: async (tabId, msg, opts) => {
        tabMessages.push({ tabId, msg, opts });
        if (msg?.action === "wblock:singlefile:capture") {
          return { ok: true, byteLength: 2048, resourceCount: 3, savedToApp: true };
        }
        if (msg?.method === "singlefile.fetchFrame") {
          return { status: 200, url: msg.url, headers: [["content-type", "text/css"]], base64: "Ym9keXt9" };
        }
        return { ok: true };
      },
      nativeHandler: (m) => {
        nativeCalls.push(m);
        if (m.action === "fetchSingleFileResource" && m.url === "https://mmbiz.qpic.cn/anti-hotlink.jpg") {
          return { ok: true, status: 200, url: m.url, mimeType: "image/jpeg", base64: "/9j/4A==", byteLength: 4 };
        }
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

    // Dynamic document_start MAIN-world hooks registration with Cloudflare exclusions & toggle off
    const hooksReg = h.getRegistered().find((s) => s.id === "wblock-singlefile-hooks");
    h.storage["wblock.singlefile.options.v1"] = { captureHooksEnabled: false };
    await h.onMessage({ action: "wblock:singlefile:syncHooks" }, { origin: "null" });
    await settle(15);
    const hooksRemoved = !h.getRegistered().some((s) => s.id === "wblock-singlefile-hooks");
    h.storage["wblock.singlefile.options.v1"] = { captureHooksEnabled: true };
    await h.onMessage({ action: "wblock:singlefile:syncHooks" }, { origin: "null" });
    await settle(15);
    check(`[${label}] dynamically registers document_start MAIN-world SingleFile hooks (excluding Cloudflare) and honors toggle`,
      hooksReg?.world === "MAIN"
        && hooksReg?.runAt === "document_start"
        && hooksReg?.allFrames === true
        && hooksReg?.js?.includes("singlefile/single-file-hooks-frames.js")
        && hooksReg?.excludeMatches?.includes("*://challenges.cloudflare.com/*")
        && hooksRemoved === true
        && h.getRegistered().some((s) => s.id === "wblock-singlefile-hooks"));

    // Context menu clicks inject single-file-core (+ allFrames single-file-frames & Readability for Reader Mode)
    h.executed.length = 0;
    tabMessages.length = 0;
    h.events.onContextMenuClicked.emit({ menuItemId: "wblock-singlefile-save-page" }, { id: 1, url: "https://example.com/article" });
    await settle(20);
    h.events.onContextMenuClicked.emit({ menuItemId: "wblock-singlefile-save-selection" }, { id: 1, url: "https://example.com/article" });
    await settle(20);
    h.events.onContextMenuClicked.emit({ menuItemId: "wblock-singlefile-save-reader" }, { id: 1, url: "https://example.com/article" });
    await settle(20);
    h.events.onContextMenuClicked.emit({ menuItemId: "wblock-singlefile-save-pdf" }, { id: 1, url: "https://example.com/article" });
    await settle(20);
    h.events.onContextMenuClicked.emit({ menuItemId: "wblock-singlefile-save-image" }, { id: 1, url: "https://example.com/article" });
    await settle(20);
    check(`[${label}] context menu clicks inject single-file-core, allFrames frames bridge, and Readability for Reader Mode`,
      h.executed.some((e) => e.target?.allFrames === true && e.files?.includes("singlefile/single-file-frames.js"))
        && h.executed.some((e) => e.files?.includes("singlefile/single-file.js") && e.files?.includes("page-archiver.js"))
        && h.executed.some((e) => e.files?.includes("singlefile/Readability.js"))
        && tabMessages.some((m) => m.msg?.action === "wblock:singlefile:capture" && m.msg?.options?.mode === "page")
        && tabMessages.some((m) => m.msg?.action === "wblock:singlefile:capture" && m.msg?.options?.mode === "selection")
        && tabMessages.some((m) => m.msg?.action === "wblock:singlefile:capture" && m.msg?.options?.mode === "reader")
        && tabMessages.some((m) => m.msg?.action === "wblock:singlefile:capture" && m.msg?.options?.exportFormat === "pdf")
        && tabMessages.some((m) => m.msg?.action === "wblock:singlefile:capture" && m.msg?.options?.exportFormat === "image"));

    // single-file-core frameTree, lazyTimeout, and fetchFrame relays
    tabMessages.length = 0;
    await h.onMessage({ method: "singlefile.frameTree.initResponse", sessionId: "s1", frames: [] }, { tab: { id: 1 }, frameId: 2 });
    const ffResp = await h.onMessage({ method: "singlefile.fetchFrame", frameId: "f2", url: "https://sub.example/a.css" }, { tab: { id: 1 }, frameId: 0 });
    await h.onMessage({ method: "singlefile.lazyTimeout.setTimeout", type: "idle", id: 7, delay: 5 }, { tab: { id: 1 }, frameId: 0 });
    await sleep(25);
    await settle(10);
    check(`[${label}] relays singlefile.frameTree, singlefile.fetchFrame, and singlefile.lazyTimeout protocols`,
      tabMessages.some((m) => m.msg?.method === "singlefile.frameTree.initResponse" && m.opts?.frameId === 0)
        && ffResp?.status === 200 && ffResp?.base64 === "Ym9keXt9"
        && tabMessages.some((m) => m.msg?.method === "singlefile.lazyTimeout.onTimeout" && m.msg?.id === 7));

    // fetchResource NEVER sets illegal cross-origin RequestInit.referrer AND falls back to native Referer proxy on 403
    fetchCalls.length = 0;
    nativeCalls.length = 0;
    const badSender = await h.onMessage({ action: "wblock:singlefile:fetchResource", url: "https://cdn.example.com/small.png" }, {});
    const badScheme = await h.onMessage({ action: "wblock:singlefile:fetchResource", url: "file:///etc/passwd" }, { tab: { id: 1 }, url: "https://example.com/" });
    const tooLarge = await h.onMessage({ action: "wblock:singlefile:fetchResource", url: "https://cdn.example.com/huge.bin", maxBytes: 1024 * 1024 }, { tab: { id: 1 }, url: "https://example.com/" });
    const goodFetch = await h.onMessage({ action: "wblock:singlefile:fetchResource", url: "https://cdn.example.com/small.png", referer: "https://example.com/post" }, { tab: { id: 1 }, url: "https://example.com/" });
    const antiHotlink = await h.onMessage({ action: "wblock:singlefile:fetchResource", url: "https://mmbiz.qpic.cn/anti-hotlink.jpg", referer: "https://mp.weixin.qq.com/s/abc" }, { tab: { id: 1 }, url: "https://mp.weixin.qq.com/s/abc" });
    const nativeFetchCall = nativeCalls.find((c) => c.action === "fetchSingleFileResource");
    const noIllegalReferrer = fetchCalls.every((c) => c.opts?.referrer === undefined);
    check(`[${label}] wblock:singlefile:fetchResource avoids illegal Fetch referrer, enforces checks, and falls back to native Referer on 403`,
      badSender?.ok === false
        && badScheme?.ok === false
        && tooLarge?.ok === false
        && noIllegalReferrer === true
        && goodFetch?.ok === true && goodFetch.mimeType === "image/png" && goodFetch.base64 === "iVBORw=="
        && antiHotlink?.ok === true && antiHotlink.mimeType === "image/jpeg" && antiHotlink.base64 === "/9j/4A=="
        && nativeFetchCall?.referer === "https://mp.weixin.qq.com/s/abc");

    // storeNativeArchive multi-chunk upload + binary SingleFileZ streaming upload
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

    // Streaming binary SingleFileZ upload preserves exact raw bytes across chunk boundaries
    nativeCalls.length = 0;
    const rawZipSample = Buffer.concat([Buffer.from("<html data-sfz><!--"), Buffer.alloc(500_000, 0xAB), Buffer.from([0x50, 0x4b, 0x05, 0x06])]);
    const bStream = await h.onMessage({
      action: "wblock:singlefile:beginArchiveStream",
      title: "SFZ Stream",
      url: "https://example.com/sfz",
      host: "example.com",
      filename: "SFZ Stream.html",
      totalBytes: rawZipSample.length,
      isSingleFileZ: true,
    }, { tab: { id: 1 }, url: "https://example.com/sfz" });
    await h.onMessage({
      action: "wblock:singlefile:appendArchiveStream",
      uploadId: bStream.uploadId,
      dataBase64: rawZipSample.subarray(0, 250_000).toString("base64"),
    }, { tab: { id: 1 }, url: "https://example.com/sfz" });
    await h.onMessage({
      action: "wblock:singlefile:appendArchiveStream",
      uploadId: bStream.uploadId,
      dataBase64: rawZipSample.subarray(250_000).toString("base64"),
    }, { tab: { id: 1 }, url: "https://example.com/sfz" });
    const fStream = await h.onMessage({
      action: "wblock:singlefile:finishArchiveStream",
      uploadId: bStream.uploadId,
    }, { tab: { id: 1 }, url: "https://example.com/sfz" });
    const streamedChunks = nativeCalls.filter((c) => c.action === "appendSavedPageChunk");
    const reassembled = Buffer.concat(streamedChunks.map((c) => Buffer.from(c.data, "base64")));
    check(`[${label}] streaming archive upload preserves exact binary SingleFileZ bytes across native chunks`,
      bStream?.ok === true && fStream?.ok === true && streamedChunks.length === 2 && reassembled.equals(rawZipSample));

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
    check(`[${label}] wblock:singlefile:savePage rejects content scripts and Cloudflare tabs, injects single-file-core + page-archiver.js`,
      unauthSave?.ok === false
        && cfSave?.ok === false
        && okSave?.ok === true
        && h.executed.some((e) => Array.isArray(e.files) && e.files.includes("singlefile/single-file.js") && e.files.includes("page-archiver.js"))
        && tabMessages.some((m) => m.msg?.action === "wblock:singlefile:capture"));
  } finally {
    globalThis.fetch = originalFetch;
  }
}

// ---------------------------------------------------------------------------
// 3. popup.js SingleFile, Reader Mode, SingleFileZ, Hooks & PDF/Image UI integration
// ---------------------------------------------------------------------------
{
  const rawPopup = readRepo("wBlock Scripts (iOS)", "Resources", "pages", "popup", "popup.js");
  const instrumented = rawPopup.replace(
    "const load = refreshUi();",
    "const load = globalThis.__popupLoadPromise = refreshUi();",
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
    "singlefile-section", "singlefile-badge", "singlefile-save-page", "singlefile-save-reader", "singlefile-save-selection",
    "singlefile-save-pdf", "singlefile-save-image",
    "singlefile-status", "singlefile-options-toggle", "singlefile-options-panel",
    "sf-opt-save-app", "sf-opt-browser-dl", "sf-opt-remove-scripts", "sf-opt-remove-hidden",
    "sf-opt-remove-unused", "sf-opt-load-lazy", "sf-opt-compress", "sf-opt-singlefilez",
    "sf-opt-capture-hooks", "sf-opt-remove-frames", "open-saved-pages",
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

  // Click Save Reader (Readability) + NOT_READABLE error handling
  runtimeMessages.length = 0;
  nextSaveReply = { ok: true, byteLength: 245_760, resourceCount: 4, readerMode: true };
  elements.get("singlefile-save-reader").dispatchEvent({ type: "click" });
  await settle(15);
  const readerReq = runtimeMessages.find((m) => m.action === "wblock:singlefile:savePage");
  nextSaveReply = { ok: false, code: "NOT_READABLE", error: "Not readable" };
  elements.get("singlefile-save-reader").dispatchEvent({ type: "click" });
  await settle(15);
  check("[popup.js] Save Reader button invokes mode=reader and displays friendly error on NOT_READABLE",
    readerReq?.options?.mode === "reader"
      && elements.get("singlefile-status").textContent.includes("No readable article"));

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

  // Toggle SingleFileZ & Capture Hooks + preserve at least one destination
  runtimeMessages.length = 0;
  elements.get("sf-opt-singlefilez").checked = true;
  elements.get("sf-opt-singlefilez").dispatchEvent({ type: "change" });
  elements.get("sf-opt-capture-hooks").checked = false;
  elements.get("sf-opt-capture-hooks").dispatchEvent({ type: "change" });
  elements.get("sf-opt-save-app").checked = false;
  elements.get("sf-opt-save-app").dispatchEvent({ type: "change" });
  elements.get("sf-opt-browser-dl").checked = false;
  elements.get("sf-opt-browser-dl").dispatchEvent({ type: "change" });
  await settle(15);
  const savedOpts = storage.get("wblock.singlefile.options.v1");
  check("[popup.js] SingleFile options persist SingleFileZ & hooks, notify syncHooks, and preserve destination",
    savedOpts
      && savedOpts.compressContent === true
      && savedOpts.captureHooksEnabled === false
      && savedOpts.saveToApp === false
      && savedOpts.downloadInBrowser === true
      && runtimeMessages.some((m) => m.action === "wblock:singlefile:syncHooks"));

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
    "singlefile-section", "singlefile-badge", "singlefile-save-page", "singlefile-save-reader", "singlefile-save-selection",
    "singlefile-save-pdf", "singlefile-save-image",
    "singlefile-status", "singlefile-options-toggle", "singlefile-options-panel",
    "sf-opt-save-app", "sf-opt-browser-dl", "sf-opt-remove-scripts", "sf-opt-remove-hidden",
    "sf-opt-remove-unused", "sf-opt-load-lazy", "sf-opt-compress", "sf-opt-singlefilez",
    "sf-opt-capture-hooks", "sf-opt-remove-frames", "open-saved-pages",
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

  elements.get("singlefile-save-pdf").dispatchEvent({ type: "click" });
  await settle(15);
  check("[popup.js iOS free mode] Save PDF navigates tab to exact wblockfree:// pasteboard handoff URL",
    tabUpdates.some((u) => u.tabId === 22
      && u.props?.url === "wblockfree://saved-pages?id=44444444-4444-4444-8444-444444444444&handoff=pasteboard&token=abc123&export=pdf"));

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

  tabUpdates.length = 0;
  elements.get("open-saved-pages").dispatchEvent({ type: "click" });
  await settle(15);
  check("[popup.js iOS free mode] Open Saved Pages uses wblockfree:// scheme",
    tabUpdates.some((u) => u.tabId === 22 && u.props?.url === "wblockfree://saved-pages"));
}

suite.finish();
