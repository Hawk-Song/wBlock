# wBlock 视频嗅探与下载方案对比及开源演进调研

> **调研日期**：2026-12-13  
> **参考分支**：`wBlock`（`feat/video-downloader`）vs `shenruisi/Stay`（`turbe-engine` 分支，Stay 2.3.x）

---

## 1. 核心结论

wBlock 当前的视频嗅探与下载功能**并非完全照搬 `shenruisi/Stay`**，而是以 `shenruisi/Stay`（`turbe-engine` 分支）的产品交互与核心链路为原型，做了一次**去第三方依赖、去云端依赖的现代化重写**：

- **保留了 Stay 的核心工作流**：Safari 扩展页内嗅探 → 聚合至扩展后台 → Popup 弹窗选清晰度 → 唤起原生 App 队列下载；并移植了 App 内无头 `WKWebView` 网页解析与移动端长按浮层。
- **在现代 Web 嗅探与架构上优于 Stay 2023 原版**：补齐了 Stay 缺失的 `fetch`/`XHR`/Performance 网络层嗅探、Manifest V3 `MAIN` world 注入、Shadow DOM 与 SPA 导航监听、自动鉴权（同源 `Cookie`/`Referer`/`User-Agent`），并用纯 Swift 替代了已退役的 `ffmpeg-kit`。
- **相比 Stay 存在已知能力取舍**：未实现 YouTube `signatureCipher` / `n` 参数解密与 PO Token 处理、不支持 WebM（VP9/Opus）/ AV1 / MPEG-DASH（`.mpd`）、未做跨 iframe 长按坐标映射与系统托管后台断点续传。

---

## 2. 模块与源码映射（wBlock vs Stay）

| 能力模块 | `shenruisi/Stay` (`turbe-engine`) | `wBlock` 当前实现 |
|---|---|---|
| 页面嗅探脚本（MAIN 世界） | `src/sniffer/sniffer.user.js`（3,823 行，靠插 `<script>` 标签注入） | `extension-src/video-sniffer-page.js`（915 行，由 `scripting.executeScript({ world: "MAIN" })` 注入） |
| 扩展内容脚本桥接 / 长按浮层 | `src/sniffer/sniffer.user.js` + `src/sniffer/transfer.user.js` | `extension-src/video-sniffer.js`（Shadow DOM 浮层，默认关闭需手动开启） |
| 扩展后台多帧聚合与消息路由 | `Stay Extension/Resources/background.js`（MV2） | `extension-src/background.js`（MV3，含 Cloudflare Turnstile 帧排除） |
| App 内网页链接解析 | `Stay/Main/Common/VideoParser/VideoParser.m` + `sniffer.app.js` + `ua.user.js` | `wBlockCoreService/WebPageVideoParser.swift`（复用 `video-sniffer-page.js`） |
| HLS（M3U8）解析与解密 | `Stay/Download/M3U8/*` + `Stay/Download/AES/*`（ObjC） | `wBlockCoreService/M3U8PlaylistParser.swift`（纯 Swift + CommonCrypto） |
| 下载调度与分片引擎 | `Stay/Download/DownloadManager.m`（ObjC + `resumeData`） | `wBlockCoreService/VideoDownloadManager.swift`（Swift Concurrency + `URLSession`） |
| 音视频混流 / 封装转码 | `CocoaPods` 引入 `ffmpeg-kit-ios-full`（FFmpeg + FFprobe） | `wBlockCoreService/VideoRemuxer.swift`（纯 Swift MPEG-TS 解复用 + `AVAssetWriter` / `AVAssetExportSession`） |
| 原生下载界面与播放器 | `Stay/Main/SYFileManager/*` | `wBlock/VideoDownloadsView.swift`、`wBlock/AddVideoDownloadSheet.swift`、`wBlock/VideoPlayerSheet.swift` |

---

## 3. 详细技术对比

### 3.1 借鉴自 Stay 的部分
1. **端到端交互流**：Safari 扩展嗅探并汇总当前标签页视频 → Popup 列出清晰度 → Native Messaging / URL Scheme 交由原生 App 下载与归档管理。
2. **移动端长按视频菜单**：参考 Stay 的 `LongPress` 与 `addSinfferModal`（提供清晰度下载和画中画 PiP；wBlock 移除了 AirPlay 按钮并改为默认关闭的 opt-in 选项）。
3. **无头 `WKWebView` 粘贴网页链接解析**：`WebPageVideoParser.swift` 直接参考了 `VideoParser.m` 的思路，在非持久化 `WKWebView` 中加载网页并注入嗅探脚本，再从 `WKHTTPCookieStore` 提取匹配域名的 Cookie。
4. **站点元信息与全局变量目标**：覆盖 YouTube（`ytplayer` / `ytInitialPlayerResponse`）、Pornhub（`window.VIDEO_SHOW` + `flashvars_*`）、百度视频（`__PRELOADED_STATE__.curVideoMeta` / `jsonData.curVideoMeta`）、Bilibili、Reddit（`shreddit-player`）、Twitter/X、微博、抖音、小红书、今日头条、腾讯视频、Instagram、Facebook、Telegram、Jable、91porn 等常见站点。
5. **原生下载基础策略**：均具备直链 MP4 HTTP Range 多段并发下载、M3U8 并发拉取 + AES-128-CBC 解密、MP4+M4A 音视频分轨合并与文件夹队列管理。

### 3.2 wBlock 优于 Stay 原版的部分

| 对比项 | `shenruisi/Stay` (`turbe-engine`) | `wBlock` 当前实现 |
|---|---|---|
| **网络层主动嗅探** | 无 `fetch`/`XHR` 拦截（`VIDEO_LINK_CAPTURE` 已标记 `@discarded`），依赖 `<video>`/`<source>` DOM 与页面全局变量 | Hook `window.fetch`、`XMLHttpRequest` 及 `performance.getEntriesByType('resource')`，可捕获 HLS.js / Video.js 动态加载的 `.m3u8`/`.mp4` 及 YouTube `/youtubei/v1/player`、B站 `/x/player/(wbi/)playurl` 响应 |
| **扩展架构与 CSP 绕过** | Manifest V2；通过向 DOM 插入 `<script>` 注入，遇 CSP 失败时监听 `securitypolicyviolation` 回退 | Manifest V3；使用 `browser.scripting.executeScript({ world: "MAIN" })` 绕过严格 CSP，并显式排除 Cloudflare Turnstile / Challenge 帧 |
| **Shadow DOM 与 SPA 适配** | 仅浅层 `querySelectorAll('video')` 与特定 `.post-content shreddit-player` | 递归遍历 Shadow DOM（含 Reddit `shreddit-player` / `shreddit-player-2` 及 `packaged-media-json`）；监听 `pushState`/`replaceState`/`popstate`/`yt-navigate-finish` 清理过期流 |
| **鉴权头透传** | `DownloadManager.m` 基本仅传 URL，未提取对应域 Cookie | 扩展侧与 `WebPageVideoParser` 均会附带同源 `Cookie`、`Referer`、`Origin` 与 `User-Agent` |
| **依赖与隐私** | 依赖 `CocoaPods`、`ffmpeg-kit-ios-full`（官方已退役）及 Stay 服务端接口（`downloadYoutube`） | 100% 纯 Swift 原生构建，零第三方二进制依赖、体积小、纯本地无云端请求 |

### 3.3 Stay 具备但 wBlock 当前缺失 / 较弱的部分

1. **YouTube 签名解密与反限速处理**
   - Stay 在 `sniffer.user.js` 中实现了抓取 YouTube `base.js` 并正则抽取 `signatureCipher` 与 `n` 参数解密函数的逻辑（配合后端缓存下发，但 2023 年正则在 2025–2026 年已难以跟上 YouTube 混淆升级）。
   - wBlock 当前仅读取 `streamingData` 中包含明文 `url` 的流，未处理 `signatureCipher`、`n` 参数挑战、PO Token 或 SABR 协议，在桌面端或风控场景下容易抓不到高画质自适应流或遭遇 403/限速。
2. **非 Apple 原生编码与 DASH 支持**
   - Stay 借助 `FFmpegKit` 可处理 WebM（VP9/Opus）、AV1 编码并按需转码。
   - wBlock 的 `VideoRemuxer.swift` 仅面向 Apple 原生容器与编码（H.264/HEVC + AAC 的 MP4/M4A/TS/fMP4），主动跳过了 `av01` 与 WebM，且尚无 MPEG-DASH（`.mpd`）解析器。
3. **跨 iframe 长按定位**
   - Stay 实现了 iframe 长按向父窗口透传坐标（`PUSH_IFRAME_VIDEO_INFO_TO_PARENT`）；wBlock 目前在 Popup 中支持聚合所有 frame 的视频，但页面内长按浮层仅绑定顶层 frame。
4. **iOS 后台系统托管断点续传**
   - Stay 基于 `URLSession` `downloadTaskWithResumeData:` 落盘分片状态。
   - wBlock 当前使用 `URLSessionConfiguration.default` + Swift `Task`，App 重启后未完成任务转为 `.paused`（支持分片复用/续传），但 iOS 退后台较长时间后易被系统挂起。

---

## 4. 更优的开源方案调研（按技术分层）

目前开源社区没有单一工具能同时覆盖“Safari 扩展嗅探 + iOS 沙盒合规 + 抗大站反爬 + 全格式封装”，但按层选型有明显优于 Stay 2023 年架构的现代方案：

### 4.1 浏览器嗅探层（增强 Safari 扩展）

| 项目 / 技术 | 许可证 | 核心优势 | 适配 wBlock（Safari）说明 |
|---|---|---|---|
| **[xifangczy/cat-catch（猫抓）](https://github.com/xifangczy/cat-catch)** | GPL-3.0 | 1. **MSE 管道劫持**（`catch-script/catch.js`）：hook `MediaSource.prototype.addSourceBuffer` 与 `SourceBuffer.prototype.appendBuffer`，在播放器送入解码器前截取明文音视频 buffer，可兜底加密/混淆/Blob 流。<br>2. **DASH（`.mpd`）解析** + 增强型 M3U8 解析（切片筛选、自定义 Key/IV）。<br>3. 页面内存对象深度搜索（Deep Search）。 | 猫抓本体依赖 Chromium `webRequest` 无法直接运行于 Safari，但 **MAIN-world MSE Hook、`.mpd` 解析器与深度搜索逻辑**完全可参考并移植到 wBlock。*(注意 GPL-3.0 传染性，建议独立实现核心思路而非直接拷贝代码)* |
| **Safari 18.4+ / macOS 15.4+ 原生 `browser.webRequest`** | 平台原生 API | Apple 已在新版 `WKWebExtension` 逐步支持非阻塞 `webRequest`，可监听 `Content-Type` 响应头，捕获 `fetch`/`XHR` 漏掉的原生 `<video>` 与 Worker 请求。 | 需做运行时能力检测：新系统启用非阻塞监听作为补充，旧系统平滑降级到现有 `fetch`/`XHR` hook（Safari 仍不支持 `webRequestBlocking`）。 |

### 4.2 复杂站点提取层（YouTube / B站 / X / TikTok / Instagram 等）

| 项目 | 语言 / 许可证 | 适用平台 | 核心特点与现状 |
|---|---|---|---|
| **[yt-dlp/yt-dlp](https://github.com/yt-dlp/yt-dlp)** | Python / Unlicense | **macOS（非 App Store / 自签版极佳）**；iOS 不可直接运行 | 业界最强通用提取器（1000+ 站点）。2025–2026 年已升级为 **AST-based EJS + 外部 JS 运行时（默认 Deno）** 应对 YouTube 混淆与 `n` 参数挑战，并支持 PO Token 插件生态（如 `bgutil-ytdlp-pot-provider`）与 `--cookies-from-browser`。可参考开源 Safari/macOS 封装项目 **[Coprimal/SegDown](https://github.com/Coprimal/SegDown)**、**[pixel-point/media-downloader](https://github.com/pixel-point/media-downloader)**。 |
| **[alexeichhorn/YouTubeKit](https://github.com/alexeichhorn/YouTubeKit)** | Swift / MIT | **iOS + macOS（原生 SPM）** | 专为 Apple 平台打造的纯 Swift YouTube 提取库，原生支持 `async/await`、分离音视频筛选与兼容回退，可直接集成进 `wBlockCoreService` 显著提升 iOS 端 YouTube 成功率。 |
| **[LuanRT/YouTube.js](https://github.com/LuanRT/YouTube.js)** (`youtubei.js`) | TypeScript / MIT | **iOS + macOS（JS 运行时 / 扩展 / `WKWebView`）** | 完整封装 YouTube InnerTube 协议（模拟 Web/iOS/Android/TV 客户端），支持签名解密、n 参数与 PO Token，一套逻辑可同时服务双端。 |
| **[imputnet/cobalt](https://github.com/imputnet/cobalt)** | TypeScript / 自托管服务 | **iOS + macOS（HTTP API）** | 支持 YouTube、B站、TikTok、X/Twitter、Instagram、Reddit 等主流站点。App 可在设置中提供**可选的“自定义 Cobalt 实例地址”**，由用户自行部署对接，绕开 iOS 本地无法跑 `yt-dlp` 的沙盒限制。 |

### 4.3 流媒体下载与音视频封装层

| 项目 | 许可证 | 适用平台 | 说明 |
|---|---|---|---|
| **[nilaoda/N_m3u8DL-RE](https://github.com/nilaoda/N_m3u8DL-RE)** | MIT | **macOS（arm64 CLI）** | 当前开源界最强的 HLS（`.m3u8`）+ DASH（`.mpd`）+ MSS 流媒体下载器，支持高并发分片、直播录制、多音轨/字幕混流与广告切片过滤，适合作为 macOS 端可选高级后端。 |
| **`FFmpegKitNext` / `kewlbear/FFmpeg-iOS` / `sunlubo/SwiftFFmpeg`** | LGPL / GPL（视编译选项） | **iOS + macOS** | **不要再使用 Stay 的 `arthenica/ffmpeg-kit`**（官方仓库与二进制已归档退役）。若未来确实需要 WebM/VP9/AV1 混流或转码，再考虑上述维护中的 SPM / XCFramework 方案；否则继续保留当前纯 Swift `AVFoundation` 路线体积最轻、能耗最优。 |

---

## 5. 针对 wBlock 的推荐演进路线

> [!NOTE]
> 本节为初版路线。结合性能瓶颈复核后的修订方案（优先级调整、后台下载/MSE 方案修正、验收指标）见 [VIDEO_SNIFFER_EVOLUTION_PLAN.md](./VIDEO_SNIFFER_EVOLUTION_PLAN.md)。

结合 wBlock 当前同时覆盖 **iOS（含自签版）** 与 **macOS（Apple Silicon `arm64` Ad-Hoc / 自签版）** 的定位，推荐按投入产出比实施**分层混合架构**：

### 阶段一：全平台轻量增强（零重依赖，iOS + macOS 同步受益）
1. **新增 MPEG-DASH（`.mpd`）解析**：在 `video-sniffer-page.js` 捕获 `.mpd` 清单，在 `wBlockCoreService` 新增轻量纯 Swift `.mpd` 解析与 fMP4 音视频合并支持。
2. **借鉴猫抓新增“MSE 录制兜底模式”**：针对无法抓到直链的加密/Blob 播放器，提供用户手动触发的 `MediaSource` / `SourceBuffer.appendBuffer` 捕获模式。
3. **条件启用 Safari 18.4+ `webRequest`**：在支持版本上以只读监听方式补充响应头媒体识别。
4. **后台下载加固**：为 `VideoDownloadManager.swift` 引入 `URLSessionConfiguration.background` 会话托管，改善 iOS 切后台中断问题。

### 阶段二：复杂站点解析能力跃升
1. **iOS + macOS 通用 YouTube 升级**：评估引入 **`alexeichhorn/YouTubeKit`**（纯 Swift SPM）或打包 **`LuanRT/YouTube.js`**，替代当前仅读明文 `fmt.url` 的 YouTube 提取逻辑。
2. **自定义解析端点（可选）**：在设置页开放用户自填的 **Cobalt API Endpoint**（默认关闭、不硬编码第三方公共节点），为 iOS 提供覆盖多平台的免沙盒限制方案。

### 阶段三：macOS 桌面端可选外部引擎（释放 `arm64` 桌面端上限）
- 在 macOS 版中增加**本地引擎探测与桥接**（如检测 `/opt/homebrew/bin/yt-dlp`、`deno`、`ffmpeg`、`N_m3u8DL-RE` 或用户自定义路径）：
  - 检测到本机已安装时，对 YouTube / X / TikTok / DASH / WebM 等复杂站点自动优先走 `yt-dlp` / `N_m3u8DL-RE`（并透传 Safari Cookie）；
  - 未安装或用户关闭时，无缝回退至 wBlock 内置纯 Swift 引擎，保证开箱即用与包体轻量。
