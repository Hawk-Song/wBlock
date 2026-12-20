/*! Generated artifact — do not edit. Edit extension-src/page-archiver.js and run scripts/minify-extension-js.sh */
(()=>{"use strict";if(typeof location<"u"&&(e=>{if(typeof e!="string"||!e)return!1;try{const t=new URL(e),n=t.hostname.toLowerCase();return n==="challenges.cloudflare.com"||n.endsWith(".challenges.cloudflare.com")?!0:t.pathname.toLowerCase().startsWith("/cdn-cgi/challenge")}catch{return!1}})(location.href))return;const j="wblock-singlefile-root",ie="single-file-ui-element",O=2*1024*1024,U=10,ae=(()=>{try{return typeof window>"u"||window.top===void 0||window===window.top}catch{return!1}})(),P=e=>{
if(!e||e.length===0)return"";const t=32768,n=[];for(let r=0;r<e.length;r+=t){const o=e.subarray(r,r+t);n.push(String.fromCharCode.apply(null,o))}return btoa(n.join(""))},$=e=>{if(typeof e!="string"||!e)return new Uint8Array(0);const t=atob(e),n=new Uint8Array(t.length);for(let r=0;r<t.length;r+=1)n[r]=t.charCodeAt(r);return n};if(!ae){if(globalThis.__wblockSingleFileSubframeInstalled)return;globalThis.__wblockSingleFileSubframeInstalled=!0,typeof browser<"u"&&browser.runtime&&browser.runtime.onMessage&&
browser.runtime.onMessage.addListener((e,t,n)=>{if(!e||e.method!=="singlefile.fetchFrame"||!globalThis.frameId||globalThis.frameId!==e.frameId)return;const r=Math.min(20*1024*1024,Math.max(1024,Number(e.maxBytes)||10*1024*1024));return(async()=>{try{const o=await fetch(e.url,{credentials:"include",cache:e.cache||"force-cache",headers:e.headers||void 0,referrerPolicy:"strict-origin-when-cross-origin"}),s=await o.arrayBuffer();if(s.byteLength>r)return{error:"Resource exceeds size limit"};const c=[];
return o.headers&&typeof o.headers.forEach=="function"&&o.headers.forEach((i,f)=>c.push([f,i])),{status:o.status,url:o.url||e.url,headers:c,base64:P(new Uint8Array(s)),byteLength:s.byteLength}}catch(o){return{error:String(o&&o.message?o.message:o)}}})().then(n,o=>n({error:String(o&&o.message?o.message:o)})),!0});return}if(globalThis.__wblockPageArchiverInstalled)return;globalThis.__wblockPageArchiverInstalled=!0;const se=Object.freeze({mode:"page",exportFormat:"html",removeScripts:!0,removeHiddenElements:!0,
removeUnusedStyles:!0,removeAlternativeFonts:!0,removeAlternativeImages:!0,removeFrames:!1,loadDeferredImages:!0,compressHTML:!0,compressContent:!1,captureHooksEnabled:!0,blockExternalRequests:!0,insertInfobar:!0,saveToApp:!0,downloadInBrowser:!0,maxResourceSizeMB:U}),ce=["data-src","data-original","data-lazy-src","data-actualsrc","data-lazyload","data-img-src","data-url"],le=["data-srcset","data-lazy-srcset","data-original-srcset"],q=["http:","https:"],de=["no-referrer","no-referrer-when-downgr\
ade","origin","origin-when-cross-origin","same-origin","strict-origin","strict-origin-when-cross-origin","unsafe-url"],fe=["no-referrer-when-downgrade","strict-origin","strict-origin-when-cross-origin"];let E=null,I=null,C=null,F=U*1024*1024,N="",Y=!1;const W=e=>{const t=e&&typeof e=="object"?e:{},n=Number(t.maxResourceSizeMB),r=typeof t.exportFormat=="string"?t.exportFormat.toLowerCase():"html",o=r==="pdf"||r==="image"?r:"html",s=o==="pdf"||o==="image",c=typeof t.mode=="string"?t.mode.toLowerCase():
"page";return{mode:c==="selection"?"selection":c==="reader"?"reader":"page",exportFormat:o,removeScripts:t.removeScripts!==!1,removeHiddenElements:t.removeHiddenElements!==!1,removeUnusedStyles:t.removeUnusedStyles!==!1,removeAlternativeFonts:t.removeAlternativeFonts!==!1,removeAlternativeImages:t.removeAlternativeImages!==!1,removeFrames:t.removeFrames===!0,loadDeferredImages:t.loadDeferredImages!==!1,compressHTML:t.compressHTML!==!1,compressContent:s?!1:t.compressContent===!0,captureHooksEnabled:t.
captureHooksEnabled!==!1,blockExternalRequests:t.blockExternalRequests!==!1,insertInfobar:t.insertInfobar!==!1,saveToApp:s?!0:t.saveToApp!==!1,downloadInBrowser:s?!1:t.downloadInBrowser===!0,autoOpenInApp:t.autoOpenInApp,maxResourceSizeMB:Number.isFinite(n)&&n>=1&&n<=20?n:U,zipScript:typeof t.zipScript=="string"?t.zipScript:"",zipWorkerScript:typeof t.zipWorkerScript=="string"?t.zipWorkerScript:""}},V=(e,t,n=new Date)=>{let r=typeof e=="string"?e:"";if(r=r.replace(/[\r\n\t]+/g," ").replace(/[<>:"/\\|?*\u0000-\u001f]+/g,
" ").replace(/\s+/g," ").trim(),!r)try{r=new URL(t).hostname||"Saved Page"}catch{r="Saved Page"}r.length>100&&(r=r.slice(0,100).trim());const o=c=>String(c).padStart(2,"0"),s=`${n.getFullYear()}-${o(n.getMonth()+1)}-${o(n.getDate())} ${o(n.getHours())}-${o(n.getMinutes())}-${o(n.getSeconds())}`;return`${r} (${s}).html`},K=e=>!Number.isFinite(e)||e<=0?"0 B":e<1024?`${e} B`:e<1024*1024?`${(e/1024).toFixed(1)} KB`:`${(e/(1024*1024)).toFixed(2)} MB`,k=e=>String(e||"").replace(/&/g,"&amp;").replace(/</g,
"&lt;").replace(/>/g,"&gt;").replace(/"/g,"&quot;"),ue=e=>String(e||"").replace(/--!?>/g,"-- >").replace(/--/g,"- -"),pe=(e,t)=>{if(typeof e!="string")return null;const n=e.trim();if(!n||n.startsWith("#")||/^(?:data:|javascript:|mailto:|tel:|about:|blob:|cid:|chrome:|safari-web-extension:)/i.test(n))return null;try{const r=new URL(n,t);return r.protocol!=="http:"&&r.protocol!=="https:"?null:r.href}catch{return null}},me=e=>{if(typeof e!="string"||!e.trim())return[];const t=[],n=e.trim();let r=0;
const o=n.length;for(;r<o;){for(;r<o&&/[\s,]/.test(n[r]);)r+=1;if(r>=o)break;const s=r;let c="",i="";if(n.slice(r,r+5).toLowerCase()==="data:"){for(;r<o&&!/\s/.test(n[r]);)r+=1;if(c=n.slice(s,r),c.endsWith(",")){c=c.slice(0,-1),t.push({url:c,descriptor:""});continue}}else{for(;r<o&&!/\s/.test(n[r])&&!(n[r]===","&&(r+1>=o||/\s/.test(n[r+1])));)r+=1;if(c=n.slice(s,r),n[r]===","){r+=1,c&&t.push({url:c,descriptor:""});continue}}for(;r<o&&/\s/.test(n[r]);)r+=1;const f=r;for(;r<o&&n[r]!==",";)r+=1;i=n.
slice(f,r).trim(),r<o&&n[r]===","&&(r+=1),c&&t.push({url:c,descriptor:i})}return t},he=(e,t=2)=>{if(!e||e.length===0)return null;if(e.length===1)return e[0];let n=e[0],r=-1;for(const o of e){const s=o.descriptor||"",c=/^([\d.]+)x$/i.exec(s),i=/^(\d+)w$/i.exec(s);let f=1;if(c){const a=parseFloat(c[1]);f=a<=t?1e3+a*100:1e3-(a-t)*50}else if(i){const a=parseInt(i[1],10);f=a<=1920?1e4+a:Math.max(1,1e4-(a-1920))}f>r&&(r=f,n=o)}return n},D=e=>{const t=new Map;if(e){if(Array.isArray(e))for(const n of e)
Array.isArray(n)&&n.length>=2&&t.set(String(n[0]).toLowerCase(),String(n[1]));else if(typeof e.forEach=="function")e.forEach((n,r)=>t.set(String(r).toLowerCase(),String(n)));else if(typeof e=="object")for(const[n,r]of Object.entries(e))r!=null&&t.set(String(n).toLowerCase(),String(r))}if(typeof Headers=="function")try{const n=new Headers;for(const[r,o]of t.entries())n.set(r,o);return n}catch{}return{get:n=>{const r=t.get(String(n||"").toLowerCase());return r===void 0?null:r},has:n=>t.has(String(
n||"").toLowerCase()),forEach:n=>t.forEach((r,o)=>n(r,o))}},ge=(e,{stylesheetURL:t,stylesheetReferrerPolicy:n}={})=>{if(!t)return!1;let r,o;try{r=new URL(t),o=new URL(e,t)}catch{return!1}if(!q.includes(r.protocol)||!q.includes(o.protocol))return!0;let s="strict-origin-when-cross-origin";String(n||"").split(",").forEach(i=>{const f=i.trim().toLowerCase();de.includes(f)&&(s=f)});const c=r.protocol==="https:"&&o.protocol!=="https:";return s==="no-referrer"||s==="same-origin"&&o.origin!==r.origin||c&&
fe.includes(s)},G=(e,t)=>{if(!t||t.ok===!1)return{status:Number(t&&t.status)||404,url:e,headers:D(t&&t.headers),arrayBuffer:async()=>new ArrayBuffer(0)};let n;t.bytes instanceof Uint8Array?n=t.bytes:typeof t.base64=="string"?n=$(t.base64):typeof t.text=="string"?n=typeof TextEncoder=="function"?new TextEncoder().encode(t.text):Uint8Array.from(Array.from(t.text,s=>s.charCodeAt(0)&255)):n=new Uint8Array(0);const r=Array.isArray(t.headers)?t.headers:[];return!r.some(s=>Array.isArray(s)&&String(s[0]).
toLowerCase()==="content-type")&&t.mimeType&&r.push(["content-type",t.mimeType]),{status:Number(t.status)||200,url:t.url||e,headers:D(r),arrayBuffer:async()=>n.buffer.slice(n.byteOffset,n.byteOffset+n.byteLength)}},be=async(e,t={})=>{if(typeof browser>"u"||!browser.runtime||typeof browser.runtime.sendMessage!="function")throw new Error("Background fetch unavailable");const n=t.referrer||N||(typeof location<"u"?location.href:""),r=t.headers&&(t.headers.accept||t.headers.Accept),o=await browser.runtime.
sendMessage({action:"wblock:singlefile:fetchResource",url:e,referer:n,accept:typeof r=="string"?r:void 0,maxBytes:F});if(!o||o.ok!==!0||typeof o.base64!="string")throw new Error(o&&o.error||"Background resource fetch failed");const s=$(o.base64),c=Array.isArray(o.headers)?o.headers.slice():[];return o.mimeType&&!c.some(i=>Array.isArray(i)&&String(i[0]).toLowerCase()==="content-type")&&c.push(["content-type",o.mimeType]),{status:Number(o.status)||200,url:o.url||e,headers:D(c),arrayBuffer:async()=>s.
buffer.slice(s.byteOffset,s.byteOffset+s.byteLength)}},X=async(e,t={})=>{if(typeof C=="function"){const o=await C(e,t);return G(e,o)}const n=typeof e=="string"&&/^(?:blob:|data:)/i.test(e),r=ge(e,t)?"no-referrer":t.referrerPolicy||"strict-origin-when-cross-origin";if(typeof fetch=="function")try{const o={credentials:n?"same-origin":"include",cache:t.cache||"force-cache",referrerPolicy:r};t.headers&&!n&&(o.headers=t.headers);const s=await fetch(e,o);if(s&&s.ok||n)return s;if(s&&(s.status===401||s.
status===403||s.status===404)&&r!=="no-referrer")try{const c=await fetch(e,{...o,referrerPolicy:"no-referrer"});if(c&&c.ok)return c}catch{}}catch{if(n)throw new Error("Unable to read blob/data resource")}return be(e,t)},ye=async(e,t={})=>{if(typeof C=="function"){const n=await C(e,t);return G(e,n)}if(typeof browser<"u"&&browser.runtime&&typeof browser.runtime.sendMessage=="function"&&t.frameId)try{const n=await browser.runtime.sendMessage({method:"singlefile.fetchFrame",url:e,frameId:t.frameId,referrer:t.
referrer,headers:t.headers,cache:t.cache,maxBytes:F});if(n&&!n.error&&(typeof n.base64=="string"||Array.isArray(n.array))){const r=typeof n.base64=="string"?$(n.base64):new Uint8Array(n.array);return{status:Number(n.status)||200,url:n.url||e,headers:D(n.headers),arrayBuffer:async()=>r.buffer.slice(r.byteOffset,r.byteOffset+r.byteLength)}}}catch{}return X(e,t)},we=e=>{!e||typeof e.init!="function"||(!Y||typeof e.SingleFile!="function")&&(e.init({fetch:X,frameFetch:ye}),Y=!0)},J=(e,t)=>{const n=e.
defaultView||(typeof window<"u"?window:null),r=n&&typeof n.getSelection=="function"?n.getSelection():null;if(!r||r.rangeCount===0||r.isCollapsed)return null;const o=t&&t.SELECTED_CONTENT_ATTRIBUTE_NAME||"data-single-file-selected-content",s=t&&t.SELECTED_TEXT_ATTRIBUTE_NAME||"data-single-file-selected-text",c=new Set,i=new Set,f=l=>{l&&(l.nodeType===1?(l.setAttribute(o,""),c.add(l)):l.nodeType===3&&(i.add(l),l.parentElement&&(l.parentElement.setAttribute(o,""),c.add(l.parentElement))))},a=l=>{let d=l&&
l.parentElement;for(;d&&(d.setAttribute(o,""),c.add(d),!(d===e.body||d===e.documentElement));)d=d.parentElement};let h=!1;for(let l=0;l<r.rangeCount;l+=1){const d=r.getRangeAt(l);if(!(!d||d.collapsed||!d.commonAncestorContainer))if(typeof e.createTreeWalker=="function"){const x=e.createTreeWalker(d.commonAncestorContainer);let g=!1,m=!1;for(;!m&&x.currentNode;){const u=x.currentNode;(g||u===d.startContainer||u===d.endContainer)&&(g=!0,(d.startContainer!==d.endContainer||d.startOffset!==d.endOffset)&&
(h=!0,f(u))),h&&u===d.startContainer&&a(u),u===d.endContainer?m=!0:x.nextNode()||(m=!0)}if(h&&d.endContainer&&d.endContainer.nodeType===1&&d.endContainer.childNodes){const u=d.startContainer===d.endContainer?d.startOffset:0;for(let w=u;w<d.endOffset;w+=1){const p=d.endContainer.childNodes[w];p&&(f(p),p.querySelectorAll&&p.querySelectorAll("*").forEach(f))}}}else h=!0,f(d.commonAncestorContainer),a(d.commonAncestorContainer)}return h?(c.forEach(l=>{if(!l.childNodes)return;const d=[];let x=0,g=!1,
m=!1,u=!1;const w=Array.from(l.childNodes).concat([null]);for(const p of w)p&&p.nodeType===3?(g=g||/\S/.test(p.data||p.nodeValue||""),m=m||i.has(p)):(g&&(m?d.push(x):u=!0,x+=1),g=!1,m=!1);u?l.setAttribute(s,d.join(" ")):l.removeAttribute(s)}),()=>{c.forEach(l=>{try{l.removeAttribute(o),l.removeAttribute(s)}catch{}})}):null},xe=`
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
  `,ve=(e,t)=>{if(!e||typeof e.querySelectorAll!="function")return;const n=r=>{if(!r)return!0;const o=String(r).trim();return!o||/^data:image\/(?:gif|svg\+xml|png);base64,/i.test(o)||/^about:blank$/i.test(o)};e.querySelectorAll("img").forEach(r=>{r.removeAttribute("loading");const o=r.getAttribute("src")||"";if(n(o))for(const s of ce){const c=r.getAttribute(s),i=pe(c,t);if(i){r.setAttribute("src",i);break}}if(!r.getAttribute("srcset"))for(const s of le){const c=r.getAttribute(s);if(c){r.setAttribute(
"srcset",c);break}}})},Q=(e,t)=>{const n=globalThis.Readability;if(typeof n!="function"){const u=new Error("Readability module is unavailable.");throw u.code="READABILITY_UNAVAILABLE",u}const r=e&&e.baseURI||t,o=e.cloneNode(!0),s=o.getElementById&&o.getElementById(j);s&&s.parentNode&&s.parentNode.removeChild(s),ve(o,r);const i=new n(o,{keepClasses:!1}).parse();if(!i||!i.content||!String(i.textContent||"").trim()){const u=new Error("No readable article content could be extracted from this page.");
throw u.code="NOT_READABLE",u}const f=i.title&&i.title.trim()||e.title&&String(e.title).trim()||"Saved Article",a=[];if(i.siteName&&a.push(`<span>${k(i.siteName)}</span>`),i.byline&&a.push(`<span>${k(i.byline)}</span>`),i.publishedTime){const u=String(i.publishedTime).slice(0,32);a.push(`<time>${k(u)}</time>`)}if(t){let u=t;try{u=new URL(t).hostname||t}catch{}a.push(`<a href="${k(t)}">${k(u)}</a>`)}const h=i.lang||e.documentElement&&e.documentElement.getAttribute&&e.documentElement.getAttribute(
"lang")||"",l=i.dir||e.documentElement&&e.documentElement.getAttribute&&e.documentElement.getAttribute("dir")||"",d=h?` lang="${k(h)}"`:"",x=l?` dir="${k(l)}"`:"",g=`<!DOCTYPE html>
<html${d}${x}>
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>${k(f)}</title>
  <base href="${k(r)}">
  <style>${xe}</style>
</head>
<body>
  <main class="wblock-reader-shell">
    <header class="wblock-reader-header">
      <h1>${k(f)}</h1>
      <div class="wblock-reader-meta">${a.join("")}</div>
    </header>
    <article class="wblock-reader-body">${i.content}</article>
  </main>
</body>
</html>`;let m=null;return typeof DOMParser=="function"&&(m=new DOMParser().parseFromString(g,"text/html")),{article:i,title:f,standaloneHtml:g,readerDoc:m}},Se=e=>{if(typeof document>"u"||!document.documentElement)return{update(){},showDone(){},showError(){},destroy(){}};I&&I.destroy();const t=document.createElement("div");t.id=j,t.className=ie,t.setAttribute("data-wblock-internal","1"),t.style.cssText="all:initial;position:fixed;right:16px;bottom:16px;z-index:2147483647;pointer-events:auto;";const n=t.
attachShadow?t.attachShadow({mode:"closed"}):t,r=document.createElement("style");r.textContent=`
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
    `,n.appendChild(r);const o=document.createElement("div");o.className="pill",o.setAttribute("role","status");const s=document.createElement("div");s.className="top";const c=document.createElement("div");c.style.cssText="min-width:0;flex:1;";const i=document.createElement("div");i.className="status",i.textContent="Saving page\u2026";const f=document.createElement("div");f.className="sub",c.appendChild(i),c.appendChild(f);const a=document.createElement("button");a.type="button",a.className="clo\
se",a.textContent="\xD7",a.setAttribute("aria-label","Close"),s.appendChild(c),s.appendChild(a);const h=document.createElement("div");h.className="bar-track";const l=document.createElement("div");l.className="bar-fill",h.appendChild(l);const d=document.createElement("div");d.className="actions";const x=document.createElement("button");x.type="button",x.textContent="Cancel",x.addEventListener("click",()=>{typeof e=="function"&&e()}),d.appendChild(x),o.appendChild(s),o.appendChild(h),o.appendChild(
d),n.appendChild(o);let g=null;const m=()=>{clearTimeout(g),g=null,t.parentNode&&t.parentNode.removeChild(t),I===u&&(I=null)};a.addEventListener("click",()=>{typeof e=="function"&&E&&e(),m()}),document.documentElement.appendChild(t);const u={update(w,p,b){if(i.textContent=w||"Saving page\u2026",f.textContent=p||"",f.hidden=!p,Number.isFinite(b)){const S=Math.max(5,Math.min(100,Math.round(b*100)));l.style.width=`${S}%`}},showDone({title:w,detail:p,buttons:b=[],autoDismissMs:S=12e3}){i.textContent=
w||"Page saved",f.textContent=p||"",f.hidden=!p,l.style.width="100%",l.style.background="#34c759",d.textContent="";for(const _ of b){const v=document.createElement("button");v.type="button",_.primary&&(v.className="primary"),v.textContent=_.label,v.addEventListener("click",()=>{clearTimeout(g),_.onClick()}),d.appendChild(v)}clearTimeout(g),S>0&&(g=setTimeout(m,S))},showError(w){i.textContent="Save failed",f.textContent=w||"",f.hidden=!w,l.style.width="100%",l.style.background="#ff3b30",d.textContent=
"",clearTimeout(g),g=setTimeout(m,5e3)},destroy:m};return I=u,u},ke=e=>e instanceof Uint8Array?new Blob([e],{type:"text/html"}):new Blob([String(e||"")],{type:"text/html;charset=utf-8"}),ee=(e,t)=>{const n=ke(e),r=URL.createObjectURL(n),o=document.createElement("a");o.href=r,o.download=t,o.style.display="none";const s=document.body||document.documentElement;return s&&s.appendChild(o),o.click(),o.parentNode&&o.parentNode.removeChild(o),setTimeout(()=>URL.revokeObjectURL(r),5e3),n},Ee=()=>{try{if(typeof navigator>
"u"||typeof navigator.share!="function"||typeof File!="function")return!1;if(typeof navigator.canShare=="function"){const e=new File(["<!DOCTYPE html>"],"page.html",{type:"text/html"});return navigator.canShare({files:[e]})}return!0}catch{return!1}},Ae=async(e,t,n)=>{const r=e instanceof Uint8Array?"text/html":"text/html;charset=utf-8",o=new File([e],t,{type:r});await navigator.share({title:n||t,files:[o]})},te=async({doc:e=document,pageUrl:t=location.href,options:n={},fetchResourceOverride:r=null,
onProgress:o=null,isCancelled:s=null,onRegisterCancel:c=null}={})=>{const i=W(n),f=e.defaultView||(typeof window<"u"?window:null),a=globalThis.singlefile;if(!a||typeof a.init!="function")throw new Error("SingleFile core engine failed to load.");we(a);const h=C,l=F,d=N;C=r,F=i.maxResourceSizeMB*1024*1024,N=t;let x=null,g=null,m=null,u=null,w=0,p=0;const b=()=>{if(typeof s=="function"&&s()){const S=new Error("Capture cancelled.");throw S.code="CANCELLED",S}};try{let S=e,_=null;if(i.mode==="reader"){
const y=Q(e,t);_=y.title,y.readerDoc&&(S=y.readerDoc)}else if(i.mode==="selection"&&(x=J(e,a.helper),!x)){const y=new Error("No text or content is currently selected on this page.");throw y.code="NO_SELECTION",y}const v=i.mode==="reader",R=!!(i.compressContent&&i.zipScript);if(R&&i.zipWorkerScript&&typeof Blob=="function"&&typeof URL<"u"&&typeof URL.createObjectURL=="function")try{u=URL.createObjectURL(new Blob([i.zipWorkerScript],{type:"application/javascript"}))}catch{u=null}a.helper&&typeof a.
helper.initDoc=="function"&&a.helper.initDoc(S);const T={url:t,doc:S,win:f||globalThis,applicationName:"wBlock SingleFile",applicationVersion:"2.1.1",removeHiddenElements:v?!1:i.removeHiddenElements,removeUnusedStyles:v?!1:i.removeUnusedStyles,removeUnusedFonts:v?!1:i.removeAlternativeFonts,removeAlternativeFonts:i.removeAlternativeFonts,removeAlternativeImages:i.removeAlternativeImages,removeAlternativeMedias:!0,groupDuplicateImages:!0,removeFrames:v?!0:i.removeFrames,blockScripts:i.removeScripts,
blockAudios:!0,blockVideos:!0,loadDeferredContent:v?!1:i.loadDeferredImages,loadDeferredContentMaxIdleTime:1500,loadDeferredContentDispatchScrollEvent:!0,loadDeferredContentKeepZoomLevel:!1,compressHTML:i.compressHTML,compressCSS:i.compressHTML,insertCanonicalLink:!0,insertMetaCSP:i.blockExternalRequests,insertMetaNoIndex:!1,resolveLinks:!0,resolveFragmentIdentifierURLs:!1,removeImports:!0,removeSavedDate:!1,includeInfobar:!1,maxResourceSizeEnabled:!0,maxResourceSize:i.maxResourceSizeMB,networkTimeout:15e3,
selected:i.mode==="selection",compressContent:R,selfExtractingArchive:R,zipScript:R?i.zipScript:void 0,zipWorkerURI:u||void 0,onprogress:async y=>{if(!(!y||m&&m.cancelled)){if(y.type===y.RESOURCES_INITIALIZED&&(p=Number(y.detail&&y.detail.max)||0,!v&&i.loadDeferredImages&&a.processors&&a.processors.lazy&&typeof a.processors.lazy.resetZoomLevel=="function"))try{a.processors.lazy.resetZoomLevel(T)}catch{}if(y.type===y.RESOURCE_LOADED&&(w+=1),typeof o=="function"&&(y.type===y.RESOURCES_INITIALIZED||
y.type===y.RESOURCE_LOADED)){const A=p>0?Math.min(.92,.12+.8*(w/p)):.25;o({phase:"resources",done:w,total:p,fraction:A})}}}};if(m=new a.SingleFile(T),typeof c=="function"&&c(()=>{try{m.cancel()}catch{}if(a.processors&&a.processors.lazy&&typeof a.processors.lazy.resetZoomLevel=="function")try{a.processors.lazy.resetZoomLevel(T)}catch{}}),b(),!v){const y=[];i.loadDeferredImages&&a.processors&&a.processors.lazy&&typeof a.processors.lazy.process=="function"&&y.push(Promise.resolve(a.processors.lazy.
process(T)).catch(()=>{}));const A=a.processors&&a.processors.frameTree,Ie=f&&f.frames&&f.frames.length>0;if(!i.removeFrames&&A&&typeof A.getAsync=="function"&&Ie){const Fe=i.loadDeferredImages?new Promise(M=>setTimeout(()=>M(A.getAsync(T).catch(()=>[])),350)):A.getAsync(T).catch(()=>[]);y.push(Fe.then(M=>{T.frames=M,g=M&&M.sessionId}))}y.length>0&&await Promise.all(y)}b(),await m.run(),b();const L=await m.getPageData();b();const ne=new Date,oe=_||L&&L.title&&String(L.title).trim()||e.title&&String(
e.title).trim()||(()=>{try{return new URL(t).hostname||"Saved Page"}catch{return"Saved Page"}})(),Te=V(oe,t,ne);let B=null,Z=null,H=!1;if(R&&a.processors&&a.processors.compression&&typeof a.processors.compression.process=="function"){typeof o=="function"&&o({phase:"compressing",done:w,total:p,fraction:.94});const A=await(await a.processors.compression.process(L,{url:L.url||t,selfExtractingArchive:!0,insertMetaCSP:i.blockExternalRequests,insertCanonicalLink:!0,insertMetaNoIndex:!1,removeSavedDate:!1,
zipScript:i.zipScript,zipWorkerURI:u||void 0})).arrayBuffer();Z=new Uint8Array(A),H=!0}else if(B=typeof L.content=="string"?L.content:"",!B)throw new Error("SingleFile produced an empty document.");const Le=H?Z.byteLength:typeof TextEncoder=="function"?new TextEncoder().encode(B).byteLength:B.length,z=Number(f&&f.innerWidth||e.documentElement&&e.documentElement.clientWidth||0),_e=Number.isFinite(z)&&z>=240&&z<=4096?Math.round(z):null;return{ok:!0,html:B,binaryBytes:Z,isSingleFileZ:H,title:oe,url:t,
host:(()=>{try{return new URL(t).hostname}catch{return""}})(),filename:Te,byteLength:Le,resourceCount:w,selectionOnly:i.mode==="selection",readerMode:v,viewportWidth:_e,savedAt:ne.toISOString()}}finally{if(typeof x=="function")try{x()}catch{}if(g&&a.processors&&a.processors.frameTree&&typeof a.processors.frameTree.cleanup=="function")try{a.processors.frameTree.cleanup(g)}catch{}if(u&&typeof URL<"u"&&typeof URL.revokeObjectURL=="function")try{URL.revokeObjectURL(u)}catch{}C=h,F=l,N=d}},Ce=async(e,t)=>{
if(typeof browser>"u"||!browser.runtime||typeof browser.runtime.sendMessage!="function")return null;const n=e.isSingleFileZ?e.binaryBytes:typeof TextEncoder=="function"?new TextEncoder().encode(e.html||""):Uint8Array.from(Array.from(e.html||"",c=>c.charCodeAt(0)&255));if(!e.isSingleFileZ&&n.byteLength<=O)return browser.runtime.sendMessage({action:"wblock:singlefile:storeNativeArchive",title:e.title,url:e.url,host:e.host,filename:e.filename,html:e.html,byteLength:n.byteLength,resourceCount:e.resourceCount,
selectionOnly:e.selectionOnly,viewportWidth:e.viewportWidth,exportFormat:t,savedAt:e.savedAt}).catch(()=>null);const r=Math.max(1,Math.ceil(n.byteLength/O)),o=await browser.runtime.sendMessage({action:"wblock:singlefile:beginArchiveStream",title:e.title,url:e.url,host:e.host,filename:e.filename,totalBytes:n.byteLength,resourceCount:e.resourceCount,selectionOnly:e.selectionOnly,viewportWidth:e.viewportWidth,isSingleFileZ:e.isSingleFileZ===!0,savedAt:e.savedAt}).catch(()=>null);if(!o||o.ok!==!0||!o.
uploadId)return browser.runtime.sendMessage({action:"wblock:singlefile:storeNativeArchive",title:e.title,url:e.url,host:e.host,filename:e.filename,binaryBase64:P(n),isSingleFileZ:e.isSingleFileZ===!0,byteLength:n.byteLength,resourceCount:e.resourceCount,selectionOnly:e.selectionOnly,viewportWidth:e.viewportWidth,exportFormat:t,savedAt:e.savedAt}).catch(()=>null);const s=o.uploadId;for(let c=0;c<r;c+=1){const i=c*O,f=Math.min(n.byteLength,i+O),a=await browser.runtime.sendMessage({action:"wblock:s\
inglefile:appendArchiveStream",uploadId:s,dataBase64:P(n.subarray(i,f))}).catch(()=>null);if(!a||a.ok!==!0)return await browser.runtime.sendMessage({action:"wblock:singlefile:cancelArchiveStream",uploadId:s}).catch(()=>{}),a||{ok:!1,fallbackToBrowserDownload:!0,error:"Archive upload failed"}}return browser.runtime.sendMessage({action:"wblock:singlefile:finishArchiveStream",uploadId:s,exportFormat:t}).catch(()=>null)},re=async e=>{if(E)return{ok:!1,error:"A page save is already in progress."};const t=W(
e),n=t.exportFormat==="pdf",r=t.exportFormat==="image",o=n||r,s={cancelled:!1,cancelProcessor:null};E=s;const c=Se(()=>{s.cancelled=!0,typeof s.cancelProcessor=="function"&&s.cancelProcessor()}),i=(a,h)=>{try{return typeof browser<"u"&&browser.i18n&&browser.i18n.getMessage(a)||h}catch{return h}},f=n?i("singlefile_status_preparing_pdf","Preparing PDF\u2026"):r?i("singlefile_status_preparing_image","Preparing image\u2026"):t.mode==="reader"?i("singlefile_status_capturing_reader","Extracting articl\
e\u2026"):t.mode==="selection"?i("singlefile_status_capturing_selection","Saving selection\u2026"):i("singlefile_status_capturing","Saving page\u2026");try{c.update(f,"",.08);const a=await te({doc:document,pageUrl:location.href,options:t,isCancelled:()=>s.cancelled,onRegisterCancel:b=>{s.cancelProcessor=b},onProgress:b=>{if(s.cancelled)return;const S=b.phase==="compressing"?i("singlefile_status_compressing","Compressing SingleFileZ\u2026"):b.total>0?`${b.done} / ${b.total}`:"";c.update(f,S,b.fraction),
typeof browser<"u"&&browser.runtime&&typeof browser.runtime.sendMessage=="function"&&browser.runtime.sendMessage({action:"wblock:singlefile:progress",done:b.done,total:b.total,fraction:b.fraction}).catch(()=>{})}}),h=a.isSingleFileZ?a.binaryBytes:a.html;let l=null;t.saveToApp&&(c.update(i("singlefile_status_archiving","Saving to wBlock\u2026"),K(a.byteLength),.96),l=await Ce(a,o?t.exportFormat:void 0));const d=!!(l&&l.ok);if(!o&&(t.downloadInBrowser||!d))try{ee(h,a.filename)}catch{}const g=()=>{
!l||!l.appUrl||browser.runtime.sendMessage({action:"wblock:singlefile:openSavedPages",pageId:l.pageId||"",exportFormat:o?t.exportFormat:void 0,appUrl:l.appUrl}).then(b=>{(!b||b.opened!==!0)&&(window.location.href=l.appUrl)}).catch(()=>{window.location.href=l.appUrl})},m=!!(l&&l.handoff==="pasteboard");d&&(o||m)&&t.autoOpenInApp!==!1&&g();const u=[];if(d){const b=n?i("singlefile_action_export_pdf","Export PDF in wBlock"):r?i("singlefile_action_export_image","Export Image in wBlock"):i("singlefile\
_action_open_app","Open in wBlock");u.push({label:b,primary:!0,onClick:g})}u.push({label:i("singlefile_action_download_html","Download .html"),primary:!d,onClick:()=>{ee(h,a.filename)}}),Ee()&&u.push({label:i("singlefile_action_share","Share"),primary:!1,onClick:()=>{Ae(h,a.filename,a.title).catch(()=>{})}});const w=d?n?i("singlefile_status_ready_pdf","Ready to export PDF"):r?i("singlefile_status_ready_image","Ready to export image"):i("singlefile_status_saved_to_app","Saved to wBlock"):i("singl\
efile_status_saved","Page saved"),p=[K(a.byteLength)];return a.resourceCount>0&&p.push(`${a.resourceCount} ${i("singlefile_resources_unit","resources")}`),a.isSingleFileZ&&p.push("ZIP"),a.readerMode&&p.push(i("singlefile_badge_reader","Reader")),c.showDone({title:w,detail:p.join(" \xB7 "),buttons:u,autoDismissMs:12e3}),{ok:!0,title:a.title,filename:a.filename,byteLength:a.byteLength,resourceCount:a.resourceCount,selectionOnly:a.selectionOnly,readerMode:a.readerMode,isSingleFileZ:a.isSingleFileZ,
viewportWidth:a.viewportWidth,exportFormat:t.exportFormat,savedToApp:d,handoff:m?"pasteboard":null,pageId:l&&l.pageId?l.pageId:null,appUrl:l&&l.appUrl?l.appUrl:null}}catch(a){const h=a&&a.message?a.message:String(a);return a&&a.code==="CANCELLED"?(c.destroy(),{ok:!1,cancelled:!0,error:h}):(c.showError(h),{ok:!1,code:a&&a.code?a.code:void 0,error:h})}finally{E=null}};typeof browser<"u"&&browser.runtime&&browser.runtime.onMessage&&browser.runtime.onMessage.addListener((e,t,n)=>{if(!(!e||typeof e!=
"object")){if(e.action==="wblock:singlefile:capture")return re(e.options).then(n,r=>{n({ok:!1,error:String(r&&r.message?r.message:r)})}),!0;if(e.action==="wblock:singlefile:cancel")return E&&(E.cancelled=!0,typeof E.cancelProcessor=="function"&&E.cancelProcessor()),n({ok:!0}),!1}}),globalThis.__wblockPageArchiver={DEFAULT_OPTIONS:se,normalizeOptions:W,parseSrcset:me,pickBestSrcsetCandidate:he,sanitizeFilename:V,escapeHtmlComment:ue,markSelectionForSingleFile:J,extractReadableArticle:Q,captureDocument:te,
runInteractiveSave:re}})();
