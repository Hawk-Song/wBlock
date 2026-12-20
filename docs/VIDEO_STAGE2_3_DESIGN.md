# wBlock 视频子系统 阶段 2–4 完整收官设计方案

> **日期**：2026-12-14  
> **前置完成**：阶段 0（[VIDEO_STAGE0_DESIGN.md](./VIDEO_STAGE0_DESIGN.md)）与阶段 1（[VIDEO_STAGE1_DESIGN.md](./VIDEO_STAGE1_DESIGN.md)）已通过五维严格门禁（32 个文件 0 违规 0 债务 0 静态高危，JS 18/18，Native E2E 6/6，1,158 组压测 0 Crash）。  
> **收官目标**：将演进路线中所有剩余视频核心、扩展嗅探、后台/高阶引擎、播放器字幕与 UI 设置体验一次性完整交付，全程维持严格五维门禁（核心 ≤ 550L、UI ≤ 550L、JS ≤ 500L、所有函数 ≤ 100L、0 强制解包、0 静态风险、0 无视频页 JS 开销回退、macOS 仅 `arm64` 且兼容 macOS 12.3 / iOS 15.4 零警告）。

---

## 1. 架构总览与分步交付内容

### 阶段 2：传输韧性、可插拔提取器、MSE 零拷贝识别与后台下载策略

1. **按主机自适应并发与 429/503 退避（`VideoHostConcurrencyGovernor`）**：
   - 在 `wBlockCoreService/VideoDownloadResilience.swift` 实现基于 `actor` 的 per-host 并发限流器；
   - 遇到 HTTP `429 Too Many Requests` / `503 Service Unavailable` 时，解析 `Retry-After`（或指数退避 + 随机抖动）并将该主机有效并发槽位减半（下限 `1`）；连续成功则平滑恢复至用户设定并发上限；
   - `VideoHTTPTransport.fetchDataWithRetry` 在重试循环中接入主机并发槽与限流反馈，降低 YouTube/B站/Vimeo 等 CDN 触发限流与封禁概率。
2. **403/410 过期签名链接自动刷新后续传（`VideoURLExpirationRefresher`）**：
   - 长任务中途（如 googlevideo / B站 / 签名 CDN 链接过期）若收到 HTTP `403` 或 `410` 且任务具备 `sourcePageURL` 与用户开启自动刷新（默认开启）：
   - 通过可插拔 `VideoURLRefreshing` 协议（默认复用 `VideoExtractorRegistry` → `WebPageVideoParser` 回源页重新提取并按清晰度/主域名匹配最新 `downloadURL` / `audioURL` / `cookieHeader`），原地更新任务凭证并保留 `tempDir` 断点续传（最多自动刷新 1 次防死循环），显著减少长视频中途失败。
3. **可插拔提取器注册表（`VideoExtractorRegistry.swift`）**：
   - 定义统一 `VideoStreamExtracting` 协议（`id`, `priority`, `canHandle(url:)`, `extract(url:) async throws -> [SniffedWebVideo]`）与内置 TTL 缓存（默认 5 分钟过期，按规范化页面 URL 缓存）；
   - 按序降级链：`WebPageVideoParser`（页面原生播放器已解签名/PO Token，最高优先级）→ 可选 macOS 外部引擎 `yt-dlp`（默认关闭）→ 可选自定义 Cobalt 端点（默认关闭）。
4. **MSE（MediaSource / ManagedMediaSource）零拷贝识别模式（`extension-src/video-sniffer-mse.js`）**：
   - 严禁拷贝 `appendBuffer` 字节（避免 WebContent OOM）；
   - Hook `MediaSource.prototype.addSourceBuffer(mimeType)` 与 Safari 17+ `ManagedMediaSource.prototype.addSourceBuffer`，仅记录活跃编解码与时间戳；
   - 结合有界网络请求环形缓冲（上限 48 条），当页面存在 `blob:` `<video>` 且近期发生 MSE 媒体分段/初始化段请求时，反推关联的上游清单 URL 或可下载初始化/媒体基址并上报（标注 `MSE` 来源），无 MSE 页面零开销。
5. **跨平台后台下载策略（`VideoBackgroundDownloadCoordinator.swift`）**：
   - 将后台下载策略抽离为独立引擎模块（保持 `macOS 12.3` / `iOS 15.4` 零可用性警告）：
   - 直链渐进式大文件支持通过 `URLSessionConfiguration.background(withIdentifier:)` 托管后台 `downloadTask`（默认关闭/按需开启，支持崩溃重启事件重连）；
   - `#if os(iOS)` 提供 `AVAssetDownloadURLSession` HLS 后台封装桥接（通过 `AVURLAssetHTTPCookiesKey` 注入同源 Cookie，下载完毕后经 `AVAssetExportPresetPassthrough` 无损导出 `.mp4`）；前台/macOS 默认继续使用高并发流式自研引擎。

### 阶段 3：高阶上限能力（全部可选、默认关闭、零额外包体）

1. **macOS 可选外部引擎桥接（`ExternalVideoEngineBridge.swift`）**：
   - `#if os(macOS)` 探测用户自行安装的 `yt-dlp`、`ffmpeg`、`N_m3u8DL-RE`（支持自定义路径与 Homebrew/系统常见路径）；
   - 仅当用户在设置中显式启用时生效（默认关闭）；
   - Cookie 严格通过权限 `0600` 的临时 Netscape cookie 文件传递并在 `defer` 立即删除（严禁经命令行参数暴露）；支持解析实时下载进度、取消时 `process.terminate()` 清理子进程；
   - 同步作为 `VideoStreamExtracting` 提取器（`yt-dlp --dump-single-json`）与 `VideoEnginePlanner` 的 `.external` 兜底路径（覆盖 VP9 / AV1 / >1080p 与长尾站点）。
2. **可选自定义 Cobalt 端点提取器（`CobaltVideoProvider.swift`）**：
   - 默认关闭且默认端点为空（未配置时零外部网络请求）；
   - 仅接受用户显式填写的 `https://` 端点 URL（本地调试允许 `http://127.0.0.1` / `localhost`），校验响应体积与超时，解析 `tunnel` / `redirect` / `picker` 响应并转为标准 `SniffedWebVideo`。
3. **Safari 扩展只读 `webRequest` 补充嗅探（`extension-src/background.js`）**：
   - 能力探测 `browser.webRequest && browser.webRequest.onHeadersReceived`，仅在视频嗅探启用时注册只读响应头监听器；
   - 严格跳过 Cloudflare Turnstile / Challenge 域名；
   - 捕获响应头为 `application/vnd.apple.mpegurl` / `application/dash+xml` / `video/mp4` 等媒体子资源（补齐 Web Worker 或原生 `<video src>` 发起的请求），合并进 `tabSniffedVideos` 有界缓存。

### 阶段 4：UI、原生播放器 WebVTT 字幕与 Safari Popup 完整打通

1. **纯 Swift WebVTT 字幕解析器与原生播放器叠层**：
   - 新增 `wBlockCoreService/WebVTTSubtitleParser.swift`（纯 `Foundation`，解析 `HH:MM:SS.mmm --> HH:MM:SS.mmm` 与 `MM:SS.mmm` 时间轴、剔除 HTML/样式标签、抗畸形输入 Fuzz）；
   - 升级 `wBlock/VideoPlayerSheet.swift`：严格维持原生 `AVPlayerView`（macOS）/ `AVPlayerViewController`（iOS），绝不使用 SwiftUI `VideoPlayer`；当存在旁挂 `.vtt` 文件时，工具栏提供 `CC` 字幕开关，并通过 `AVPlayer.addPeriodicTimeObserver`（`0.2s` 周期，退出时移除）渲染轻量字幕叠层。
2. **下载卡片与设置/新增下载面板补齐**：
   - `VideoDownloadRowViews.swift`：准确显示 `HLS` / `DASH` / `MP4` 徽标与 `CC` 字幕标识；
   - `VideoDownloadPreferences.swift` & `VideoDownloadsSheets.swift`（如接近 550L 则拆出 `VideoAdvancedSettingsSection.swift`）：新增首选音轨/字幕语言选择器、自动刷新过期链接开关、后台下载策略开关、macOS 外部引擎状态检测与开关、以及自定义 Cobalt 端点设置；
   - `AddVideoDownloadSheet.swift`：文案更新支持 `.mpd`（DASH），接入 `VideoExtractorRegistry`（自动串接页面嗅探 + 可选 Cobalt / yt-dlp 兜底），支持下载前指定首选语言；
   - `VideoDownloadsExportActions.swift`：macOS `Reveal in Finder` 在存在旁挂 `.vtt` 时同时选中视频与字幕文件；
   - `WebExtensionRequestHandler.swift` & `popup.js`：透传 `preferredAudioLanguage`（读取用户偏好）、`streamKind`（`HLS`/`DASH`/`MP4`）与 `subtitleUrl`。

---

## 2. 模块拆分与体量控制（零债务硬约束）

- **新增核心文件（`wBlockCoreService/`，每个 ≤ 550L，函数 ≤ 100L）**：
  - `VideoDownloadResilience.swift`：主机自适应并发治理 + 403/410 过期链接刷新协议与实现
  - `VideoExtractorRegistry.swift`：可插拔提取器协议、TTL 缓存、有序降级链
  - `VideoBackgroundDownloadCoordinator.swift`：后台 `URLSession` / iOS `AVAssetDownloadURLSession` 策略桥接
  - `ExternalVideoEngineBridge.swift`：macOS 可选 `yt-dlp` / `ffmpeg` / `N_m3u8DL-RE` 探测与安全执行桥接
  - `CobaltVideoProvider.swift`：可选自定义 Cobalt 端点解析器
  - `WebVTTSubtitleParser.swift`：纯 Swift WebVTT 时间轴与 Cue 解析器
- **新增扩展模块（`extension-src/`，每个 ≤ 500L）**：
  - `extension-src/video-sniffer-mse.js`：MSE / ManagedMediaSource 零拷贝识别与有界网络缓冲关联（由 `esbuild --bundle --format=iife` 打入 `Resources/video-sniffer-page.js`）
- **UI 拆分（`wBlock/`，每个 ≤ 550L）**：
  - `VideoAdvancedSettingsSection.swift`（拆出高级设置段，确保 `VideoDownloadsSheets.swift` 远低于 550L 预算）

---

## 3. 最终验收标准与实测结果（全部通过 ✅）

数据来源：`./scripts/verify-video-quality.sh --mode strict --compare docs/video-quality-baseline.json --save-baseline docs/video-quality-final.json`（退出码 `0`，完整快照见 [video-quality-final.json](./video-quality-final.json)）。

1. ✅ **严格五维门禁全绿、零回退**：`verify-video-quality.sh --mode strict` 退出码 `0`，追踪全部 **40 个视频文件**（`27` 核心 / `8` UI / `5` 扩展），`HardViolations = 0`、`CohesionDebts = 0`（基线 `15 → 0`）、`maxFileLines = 540L`（基线 `1653L`，`-67.3%`）、`maxFuncLoc = 96L`（基线 `296L`，`-67.6%`）、`oversizedFns = 0`、`StaticRisks = 0`（P0 `2 → 0`、强制解包 `4 → 0`）；
2. ✅ **真实回环 HTTP E2E 升至 7/7 PASS + CR-02 `FIXED`**：直链流式、206 断点续传、并发分片 Range、AES-128 HLS 流式合流、音视频独立轨合流、DASH 双轨无损合流 + `ja` 音轨优选 + WebVTT 旁挂字幕及删除清理、以及 **HTTP 403 过期链接自动刷新后续传** 全部通过；
3. ✅ **JS 扩展契约升至 20/20 PASS，无视频页开销零回退**：新增 **MSE / ManagedMediaSource 零拷贝关联识别** 与 **background `webRequest.onHeadersReceived` 只读嗅探 & Cloudflare 豁免**；无视频 3,000 节点 SPA 页实测 `idleScanMs = 0.002 ms`（`-99.7%`）、`starQueries = 0`、`perfScanned = 0`、`xhrListeners = 0`、`hookIPC = 0`、`mutationObserver = false`；
4. ✅ **原生单测 14 模块全绿 + 1,358 组动态 Fuzz/压测 0 Crash**：覆盖 `VideoHostConcurrencyGovernor`、`VideoExtractorRegistry`、`DefaultVideoURLRefresher`、`CobaltVideoProvider`、`ExternalVideoEngineBridge`、`VideoBackgroundStrategy`、`WebVTTSubtitleParser` 等；Fuzz/压测包含 TS `500` + M3U8/AES `200` + DASH `200` + WebVTT/Provider `200` + URL/Parser `200` + 并发取消 `50` + JS 恶意宿主 `8` = **1,358 组 0 Crash**；内存峰值（24.42 MB Remux）`+13.03 MB (0.53×)`（较基线 `+39.19 MB (1.60×)` 降 **66.8%**），`soak30Net = 0.00 MB`，`fdLeak = 0 (15 → 15)`；
5. ✅ **全仓库 JS CI 套件全部通过**：`./scripts/run-ci-tests.sh --javascript` 退出码 `0`；
6. ✅ **macOS `arm64` 完整 App 构建零错误、零警告**：`xcodebuild -project wBlock.xcodeproj -scheme wBlock -configuration Debug -destination 'platform=macOS,arch=arm64' ARCHS=arm64 CODE_SIGNING_ALLOWED=NO build` **`BUILD SUCCEEDED`**，全部 40 个视频相关文件 **0 编译器警告**（严格兼容 `macOS 12.3` / `iOS 15.4`，未使用 SwiftUI `VideoPlayer`）。
