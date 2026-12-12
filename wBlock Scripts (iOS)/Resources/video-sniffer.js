/*! Generated artifact — do not edit. Edit extension-src/video-sniffer.js and run scripts/minify-extension-js.sh */
(function(d){"use strict";if(globalThis.__wblockVideoSnifferContentInstalled||(globalThis.__wblockVideoSnifferContentInstalled=!0,!d||!d.runtime||typeof d.runtime.sendMessage!="function")||(()=>{try{const t=window.location&&typeof window.location.hostname=="string"?window.location.hostname:"",n=window.location&&typeof window.location.pathname=="string"?window.location.pathname:"";if(t==="challenges.cloudflare.com"||t.endsWith(".challenges.cloudflare.com")||n.startsWith("/cdn-cgi/challenge"))return!0}catch{}
return!1})())return;const k="__wblockVideoSniffer",L=30;let f=[],C="",m=!1,v=!1;const u=t=>typeof t=="string"&&/^https?:\/\//i.test(t.trim())&&t.trim().length<=8192,_=t=>{if(!Array.isArray(t))return[];const n=new Set,o=[];for(const e of t){if(!e||typeof e!="object")continue;const r=typeof e.downloadUrl=="string"?e.downloadUrl.trim():"";if(!u(r)||n.has(r))continue;n.add(r);const i=typeof e.audioUrl=="string"&&u(e.audioUrl)?e.audioUrl.trim():"";if(o.push({label:typeof e.label=="string"&&e.label.trim()?
e.label.trim().slice(0,32):"MP4",downloadUrl:r,audioUrl:i,format:typeof e.format=="string"&&e.format.trim()?e.format.trim().slice(0,12):"MP4"}),o.length>=16)break}return o},E=t=>{if(!Array.isArray(t))return[];const n=new Set,o=[];for(const e of t){if(!e||typeof e!="object")continue;const r=typeof e.downloadUrl=="string"?e.downloadUrl.trim():"";if(!u(r)||n.has(r))continue;n.add(r);const i=typeof e.audioUrl=="string"&&u(e.audioUrl)?e.audioUrl.trim():"",a=typeof e.poster=="string"&&u(e.poster)?e.poster.
trim():"",l=typeof e.pageUrl=="string"&&u(e.pageUrl)?e.pageUrl.trim():window.location.href;let s=typeof e.host=="string"?e.host.trim():"";if(!s)try{s=new URL(l).hostname.toLowerCase()}catch{s=""}if(o.push({id:typeof e.id=="string"&&e.id?e.id.slice(0,120):r.slice(0,120),title:typeof e.title=="string"&&e.title.trim()?e.title.trim().slice(0,160):(document.title||"Video").slice(0,160),poster:a,downloadUrl:r,audioUrl:i,format:typeof e.format=="string"&&e.format.trim()?e.format.trim().slice(0,12):"MP4",
host:s,pageUrl:l,referer:window.location.href,qualityList:_(e.qualityList)}),o.length>=L)break}return o},w=()=>{const t=[];try{const n=document.querySelectorAll("video");for(let o=0;o<n.length;o+=1){const e=n[o],r=e.currentSrc||e.getAttribute("src")||e.querySelector("source")&&e.querySelector("source").getAttribute("src")||"";if(!r||/^(?:blob|data):/i.test(r))continue;let i="";try{i=new URL(r,window.location.href).href}catch{}if(!u(i))continue;const a=e.getAttribute("poster")||"";let l="";if(a)try{
l=new URL(a,window.location.href).href}catch{}const s=/\.m3u8(?:$|[?#])/i.test(i);t.push({id:`iso:${i}`,title:(e.getAttribute("title")||document.title||"Video").trim(),poster:u(l)?l:"",downloadUrl:i,audioUrl:"",format:s?"HLS":"MP4",host:(window.location.hostname||"").toLowerCase(),pageUrl:window.location.href,referer:window.location.href,qualityList:[]})}}catch{}return E(t)},b=(t,n)=>{const o=new Map;for(const e of[...t,...n]){const r=o.get(e.downloadUrl);(!r||e.qualityList.length>r.qualityList.
length)&&o.set(e.downloadUrl,e)}return Array.from(o.values()).slice(0,L)},y=(t,n=!1)=>{const o=b(t,w());f=o;const e=JSON.stringify(o);if(!(!n&&e===C)){C=e;try{d.runtime.sendMessage({action:"wblock:sniffer:reportVideos",pageUrl:window.location.href,pageTitle:(document.title||"").slice(0,160),isTopFrame:window===window.top,videos:o}).catch(()=>{})}catch{}}},A=()=>{try{d.runtime.sendMessage({action:"wblock:sniffer:injectPageHook"}).catch(()=>{})}catch{}};window.addEventListener("message",t=>{if(!(!t||
t.source!==window||!t.data||t.data[k]!==!0)&&t.data.type==="videos"){const n=E(t.data.videos);y(n,!1)}}),d.runtime.onMessage&&typeof d.runtime.onMessage.addListener=="function"&&d.runtime.onMessage.addListener((t,n,o)=>{if(!(!t||typeof t!="object")){if(t.type==="wblock:sniffer:scanNow"){try{window.postMessage({[k]:!0,type:"scanNow"},"*")}catch{}const e=b(f,w());return f=e,typeof o=="function"?(o({ok:!0,videos:e}),!0):Promise.resolve({ok:!0,videos:e})}if(t.type==="wblock:sniffer:setLongPress")return m=
t.enabled===!0,m&&M(),typeof o=="function"?(o({ok:!0}),!0):Promise.resolve({ok:!0})}});const S=()=>{try{const t=navigator.userAgent||"";if(/iPhone|iPad|iPod|Mobile/i.test(t)||/Macintosh/i.test(t)&&navigator.maxTouchPoints>1)return!0}catch{}return!1},N=(t,n)=>{const o={title:t.title,downloadUrl:n?n.downloadUrl:t.downloadUrl,audioUrl:n?n.audioUrl||"":t.audioUrl||"",poster:t.poster||"",host:t.host||window.location.hostname||"",pageUrl:t.pageUrl||window.location.href,referer:t.referer||window.location.
href,qualityLabel:n?n.label:t.format||""};d.runtime.sendMessage({action:"wblock:sniffer:downloadFromPage",video:o}).catch(()=>{})},V=t=>{if(!t||!document.body)return;const n=document.getElementById("__wblock-video-overlay-host");n&&n.remove();const o=document.createElement("div");o.id="__wblock-video-overlay-host",o.style.cssText="position:fixed;inset:0;z-index:2147483647;";const e=o.attachShadow({mode:"open"}),r=Array.isArray(t.qualityList)&&t.qualityList.length>0?t.qualityList:[{label:t.format||
"Download",downloadUrl:t.downloadUrl,audioUrl:t.audioUrl||"",format:t.format||"MP4"}],i=document.createElement("style");i.textContent=`
      :host { all: initial; font-family: -apple-system, system-ui, sans-serif; }
      .backdrop {
        position: fixed; inset: 0; background: rgba(0, 0, 0, 0.45);
        -webkit-backdrop-filter: blur(10px); backdrop-filter: blur(10px);
        display: flex; align-items: flex-end; justify-content: center; padding: 16px;
        box-sizing: border-box;
      }
      .sheet {
        width: 100%; max-width: 360px; border-radius: 18px; overflow: hidden;
        background: rgba(255, 255, 255, 0.96); color: #1c1c1e;
        box-shadow: 0 12px 36px rgba(0, 0, 0, 0.25);
      }
      @media (prefers-color-scheme: dark) {
        .sheet { background: rgba(44, 44, 46, 0.96); color: #f2f2f7; }
        .item { border-top-color: rgba(255, 255, 255, 0.12) !important; }
        .sub { color: #aeaeb2 !important; }
      }
      .head { padding: 14px 16px 10px; }
      .title { font-size: 15px; font-weight: 600; line-height: 1.3; display: -webkit-box; -webkit-line-clamp: 2; -webkit-box-orient: vertical; overflow: hidden; }
      .sub { font-size: 12px; color: #636366; margin-top: 3px; }
      .item {
        display: flex; align-items: center; justify-content: space-between;
        width: 100%; padding: 13px 16px; border: 0; border-top: 0.5px solid rgba(0, 0, 0, 0.12);
        background: transparent; color: inherit; font-size: 15px; font-weight: 500;
        cursor: pointer; text-align: left; box-sizing: border-box;
      }
      .item:active { opacity: 0.65; }
      .badge { font-size: 11px; font-weight: 600; color: #007aff; }
      .cancel {
        display: block; width: 100%; padding: 13px 16px; border: 0;
        border-top: 0.5px solid rgba(0, 0, 0, 0.12); background: transparent;
        color: #007aff; font-size: 15px; font-weight: 600; text-align: center; cursor: pointer;
      }
    `;const a=document.createElement("div");a.className="backdrop",a.addEventListener("click",g=>{g.target===a&&o.remove()});const l=document.createElement("div");l.className="sheet";const s=document.createElement("div");s.className="head";const c=document.createElement("div");c.className="title",c.textContent=t.title||"Video";const x=document.createElement("div");x.className="sub",x.textContent=t.host||window.location.hostname||"",s.appendChild(c),s.appendChild(x),l.appendChild(s);for(const g of r){
const p=document.createElement("button");p.type="button",p.className="item";const P=document.createElement("span");P.textContent=`Download ${g.label}`;const U=document.createElement("span");U.className="badge",U.textContent=g.format||"MP4",p.appendChild(P),p.appendChild(U),p.addEventListener("click",()=>{N(t,g),o.remove()}),l.appendChild(p)}const h=document.createElement("button");h.type="button",h.className="cancel",h.textContent="Cancel",h.addEventListener("click",()=>o.remove()),l.appendChild(
h),a.appendChild(l),e.appendChild(i),e.appendChild(a),document.body.appendChild(o)},M=()=>{if(v||!S()||window!==window.top)return;v=!0;let t=null,n=0,o=0;const e=()=>{t!==null&&(clearTimeout(t),t=null)},r=(i,a)=>{const l=document.querySelectorAll("video");for(let s=0;s<l.length;s+=1){const c=l[s].getBoundingClientRect();if(c.width>=80&&c.height>=60&&i>=c.left&&i<=c.right&&a>=c.top&&a<=c.bottom)return l[s]}return null};document.addEventListener("touchstart",i=>{if(!m||!i.touches||i.touches.length!==
1)return;const a=i.touches[0];r(a.clientX,a.clientY)&&(n=a.clientX,o=a.clientY,e(),t=setTimeout(()=>{if(t=null,!m)return;const s=b(f,w());s.length>0&&V(s[0])},650))},{passive:!0,capture:!0}),document.addEventListener("touchmove",i=>{if(t===null||!i.touches||i.touches.length===0)return;const a=i.touches[0];Math.hypot(a.clientX-n,a.clientY-o)>12&&e()},{passive:!0,capture:!0}),document.addEventListener("touchend",e,{passive:!0,capture:!0}),document.addEventListener("touchcancel",e,{passive:!0,capture:!0})};
A(),d.runtime.sendMessage({action:"wblock:sniffer:getPageConfig"}).then(t=>{t&&t.longPressEnabled===!0&&(m=!0,M())}).catch(()=>{}),document.readyState==="loading"?document.addEventListener("DOMContentLoaded",()=>y(f,!1),{once:!0}):y(f,!1)})(typeof browser<"u"?browser:typeof chrome<"u"?chrome:null);
