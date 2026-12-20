# wBlock 视频三域解耦重构方案（嗅探 / 下载 / 播放完全分离）

> **日期**：2026-12-14  
> **目标**：将视频子系统彻底拆分为 **视频嗅探（VideoSniffing）**、**视频下载（VideoDownloading）**、**视频播放（VideoPlayback）** 三个互不耦合、可独立演进与独立编译验证的领域模块，同时保持现有五维质量门禁（功能零缺失、性能不劣化、内存有界、高内聚低耦合、0 Crash、macOS `arm64` 零警告）全部通过。

---

## 1. 现状耦合审计（基于代码静态依赖图实测）

当前 40 个视频文件按「核心/UI/扩展」平铺在 `wBlockCoreService/`、`wBlock/`、`extension-src/` 根目录下，存在 **9 处真实跨领域耦合**：

| # | 耦合方向 | 当前位置 | 具体问题 |
|---|---|---|---|
| 1 | **嗅探 → 下载** | `WebPageVideoModels.swift` | `SniffedWebVideo.toDownloadRequest(...)` 直接返回 `VideoDownloadRequest` |
| 2 | **嗅探 → 下载** | `WebPageVideoParser.swift` | 直接调用 `VideoDownloadURLValidator` 与 `VideoDownloadRequest.sanitizeTitle` |
| 3 | **嗅探 → 下载** | `CobaltVideoProvider.swift` / `VideoExtractorRegistry.swift` | 直接依赖 `VideoDownloadURLValidator` 与 `VideoDownloadPreferences` |
| 4 | **嗅探 ↔ 下载混写** | `ExternalVideoEngineBridge.swift` | 同文件混写「`yt-dlp` 嗅探提取」与「外部下载进度/Netscape Cookie 辅助」 |
| 5 | **下载 → 嗅探（反向循环耦合）** | `VideoDownloadResilience.swift` & `VideoDownloadManager.swift` | `DefaultVideoURLRefresher` 直接调用 `VideoExtractorRegistry` 与 `SniffedWebVideo`，且 `VideoDownloadManager.init` 默认硬绑定 `DefaultVideoURLRefresher()` |
| 6 | **嗅探 ↔ 下载配置混杂** | `VideoDownloadPreferences.swift` & `VideoDownloadManager.swift` | `isSnifferEnabled`、`isMobileLongPressEnabled`、Cobalt/外部提取器偏好混在下载偏好和 `VideoDownloadManager` 状态中 |
| 7 | **播放 → 下载** | `VideoPlayerSheet.swift` | 播放器直接接收下载领域模型 `VideoDownloadItem`，而非纯播放模型 |
| 8 | **UI 三域交织** | `AddVideoDownloadSheet.swift` / `VideoDownloadsSheets.swift` / `VideoAdvancedSettingsSection.swift` | 下载 UI 直接实例化 `WebPageVideoParser`、`VideoExtractorRegistry`、`CobaltVideoProvider`、`VideoPlayerSheet` |
| 9 | **物理目录平铺** | `wBlockCoreService/`、`wBlock/`、`extension-src/` | 三域源码全部平铺混放，缺乏直观物理边界与自动化防回流门禁 |

---

## 2. 方案对比

| 维度 | 方案 A（推荐）：同仓三域物理分目录 + 依赖反转 + `swiftc` 独立编译门禁 | 方案 B：拆分为 4 个独立本地 SwiftPM Package Target（`Packages/wblock-video/`） |
|---|---|---|
| **物理目录隔离** | 三域在 Core / UI / Extension 各自独立目录（`VideoSniffing/`、`VideoDownloading/`、`VideoPlayback/`），一目了然 | 独立 Package 子目录（`Sources/VideoSniffing` 等） |
| **编译器级零耦合证明** | 在质量门禁中通过 **`swiftc` 独立编译验证**（分别不传入另外两域源码进行独立 `-typecheck` / 编译）+ 静态跨领域符号矩阵门禁 | Xcode 编译期强制模块边界（`import` 隔离） |
| **工程与 CI 风险** | **极低**：利用 Xcode 已有的 `PBXFileSystemSynchronizedRootGroup`，**零修改 `project.pbxproj`**，不破坏 `wBlockCoreService.framework` 对 12+ 个 App/Extension/XPC Target 的链接与现有 CI | **中高**：需改动 `project.pbxproj`、处理静态 SwiftPM 被动态库 `wBlockCoreService` 与 App 多处链接的重复符号风险、需同步改造 `run-ci-tests.sh` 及全部测试编译命令 |
| **向后兼容与迭代速度** | 保持 `wBlockCoreService` 统一对外导出，现有调用方与 App Group 用户偏好零破坏；未来若需要外发 SDK，可 1:1 无痛平移为 SwiftPM | 需调整所有调用方 `import` 语句或使用非官方 `@_exported import` |

**推荐结论：采用方案 A** —— 以零工程/打包风险实现与独立模块等价的 **物理分目录 + 逻辑零耦合 + 编译器级 `swiftc` 独立编译验证**。

---

## 3. 目标架构与依赖方向

```mermaid
flowchart TB
    subgraph Ext["Safari Extension (extension-src/video-sniffer/)"]
        JS["video-sniffer / page / extractors / social / mse"]
    end

    subgraph Shared["VideoShared (极薄纯原语，零业务状态)"]
        SC["VideoURLUtilities / MediaCodecPolicy"]
        SU["VideoThumbnailCacheView (UI)"]
    end

    subgraph Sniff["域 1：VideoSniffing (视频嗅探)"]
        S_Core["SniffedVideoModels / VideoSnifferPreferences\nWebPageVideoParser / VideoExtractorRegistry\nCobaltVideoProvider / ExternalVideoExtractor"]
        S_UI["WebPageVideoSnifferSection\nVideoSnifferSettingsSection"]
    end

    subgraph Down["域 2：VideoDownloading (视频下载)"]
        D_Core["VideoDownloadModels / VideoDownloadPreferences\nVideoDownloadManager / VideoDownloadResilience\nHTTP/Range/HLS/DASH/Remux/Background Engines"]
        D_UI["VideoDownloadsView / VideoDownloadRowViews\nVideoDownloadsExportActions / VideoDownloaderSettingsSection\nVideoDownloadsSheets"]
    end

    subgraph Play["域 3：VideoPlayback (视频播放)"]
        P_Core["VideoPlaybackMedia\nWebVTTSubtitleParser"]
        P_UI["VideoPlayerSheet (AVPlayerView / AVPlayerViewController)"]
    end

    subgraph Integ["VideoIntegration (极薄单向胶水层，仅 DTO 映射 & DI)"]
        I_Core["VideoSniffingDownloadBridge\nVideoDownloadPlaybackBridge"]
        I_UI["AddVideoDownloadSheet / VideoSettingsSheet\nVideoFeatureCoordinator"]
    end

    Sniff --> Shared
    Down --> Shared
    Integ --> Sniff
    Integ --> Down
    Integ --> Play
```

### 硬性依赖铁律（门禁强制）

1. **`VideoSniffing`** 只允许依赖 `VideoShared`；**严禁**引用 `VideoDownloading`、`VideoPlayback`、`VideoIntegration` 中任何符号。
2. **`VideoDownloading`** 只允许依赖 `VideoShared`；**严禁**引用 `VideoSniffing`、`VideoPlayback`、`VideoIntegration` 中任何符号。
3. **`VideoPlayback`** **完全自包含（连 `VideoShared` 也不依赖）**；**严禁**引用 `VideoSniffing`、`VideoDownloading`、`VideoIntegration` 中任何符号。
4. **`VideoShared`** 只包含无状态纯函数/纯值原语；**严禁**反向引用三域或 `VideoIntegration`。
5. **`VideoIntegration`** 是唯一允许连接三域的组合根（Composition Root），严格限制为薄胶水层（仅做 DTO 转换、协议注入、SwiftUI 视图拼装，严禁承载下载引擎、解析算法或播放控制逻辑）。

---

## 4. 目标目录结构与逐文件拆分方案

### 4.1 核心层（`wBlockCoreService/`）

- **`wBlockCoreService/VideoShared/`**（纯原语，无业务状态）
  - `VideoURLUtilities.swift`：`VideoURLValidator`（HTTP/HTTPS 校验、HLS/DASH/直链识别、标题清洗 `sanitizeTitle`、Cookie 净化与同源/可注册域名校验；提供 `VideoDownloadURLValidator` 类型别名保持平滑兼容）
  - `MediaCodecPolicy.swift`：`MediaStreamKind`、`MediaTrackRole`、`MediaCodecPolicy`（Apple 原生编解码评分 `avc1 > hvc1 > vp09/av01`、`mp4a > opus`、语言标签规范化与匹配评分、流类型判定）
- **`wBlockCoreService/VideoSniffing/`**（纯嗅探域）
  - `SniffedVideoModels.swift`（原 `WebPageVideoModels.swift`，移除 `toDownloadRequest`）
  - `VideoSnifferPreferences.swift`（从 `VideoDownloadPreferences` 拆出：`isSnifferEnabled`、`isMobileLongPressEnabled`、`isExternalExtractorEnabled`、`customExternalToolPath`、`isCobaltEnabled`、`cobaltEndpointURL`；**沿用原 App Group UserDefaults Key，零配置丢失**）
  - `WebPageVideoParser.swift`（改用 `VideoURLValidator`，移除 `VideoDownloadRequest` 依赖）
  - `VideoExtractorRegistry.swift`（改用 `VideoURLValidator`）
  - `CobaltVideoProvider.swift`（改用 `VideoURLValidator` 与 `VideoSnifferPreferences`）
  - `ExternalVideoExtractor.swift`（从 `ExternalVideoEngineBridge` 拆出工具探测、`yt-dlp --dump-single-json` 解析与 `ExternalToolVideoExtractorAdapter`）
- **`wBlockCoreService/VideoDownloading/`**（纯下载域）
  - `VideoDownloadModels.swift`（移除已迁入 `VideoShared` 的 `VideoDownloadURLValidator`）
  - `MediaDescriptor.swift`（复用 `VideoShared` 的 `MediaStreamKind` / `MediaCodecPolicy`，仅保留下载执行计划 `MediaDescriptor` / `VideoExecutionPlan` / `VideoEnginePlanner`）
  - `VideoDownloadPreferences.swift`（仅保留下载并发、目录、首选语言、403 自动刷新开关、后台下载开关及 `VideoDownloadPendingQueue`）
  - `VideoDownloadManager.swift`（移除 `isSnifferEnabled` / `isMobileLongPressEnabled`；`urlRefresher` 默认为 `nil` 并提供 `configureURLRefresher(_:)` 注入，零引用嗅探实现）
  - `VideoDownloadResilience.swift`（保留 `VideoHostConcurrencyGovernor`、`RefreshedVideoCredentials`、`VideoURLRefreshing` 协议、`VideoDownloadExecutionDispatcher`；移除具体嗅探刷新实现 `DefaultVideoURLRefresher`）
  - `ExternalDownloadProcessHelper.swift`（从原 `ExternalVideoEngineBridge` 拆出的下载进度解析与 `0600` 临时 Netscape Cookie 文件工具）
  - 其余纯下载引擎文件整体迁入：`VideoHTTPTransport.swift`、`VideoStreamingDownloader.swift`、`VideoRangeDownloadEngine.swift`、`VideoHLSDownloadEngine.swift`、`VideoDASHDownloadEngine.swift`、`VideoBackgroundDownloadCoordinator.swift`、`M3U8PlaylistModels.swift`、`M3U8PlaylistParser.swift`、`M3U8AESDecryptor.swift`、`DASHManifestModels.swift`、`DASHManifestParser.swift`、`DASHSegmentMaterializer.swift`、`MPEGTSFormatParsers.swift`、`MPEGTSStreamDemuxer.swift`、`StreamingTSRemuxSession.swift`、`VideoRemuxer.swift`
- **`wBlockCoreService/VideoPlayback/`**（纯播放域）
  - `VideoPlaybackMedia.swift`（新增纯播放模型：`id`、`title`、`subtitle`、`videoURL`、`subtitleURL`、`initialPlaybackRate`、`VideoPlaybackRatePolicy`）
  - `WebVTTSubtitleParser.swift`（纯 WebVTT/SRT 字幕解析与二分查找引擎）
- **`wBlockCoreService/VideoIntegration/`**（极薄单向胶水层）
  - `VideoSniffingDownloadBridge.swift`：`extension SniffedWebVideo { func toDownloadRequest(...) -> VideoDownloadRequest }`、`SniffingVideoURLRefresher: VideoURLRefreshing`（含 `DefaultVideoURLRefresher` 类型别名）、`VideoSubsystemIntegration.installDefaultBridges()`
  - `VideoDownloadPlaybackBridge.swift`：`extension VideoDownloadItem { func makePlaybackMedia(fileURL:subtitleURL:) -> VideoPlaybackMedia }`

### 4.2 UI 层（`wBlock/`）

- **`wBlock/VideoShared/`**
  - `VideoThumbnailCacheView.swift`（纯本地/远程缩略图组件，仅接收 URL，零三域业务耦合）
- **`wBlock/VideoSniffing/`**
  - `WebPageVideoSnifferSection.swift`（纯网页嗅探与画质选择 UI，仅通过回调输出 `(SniffedWebVideo, SniffedVideoQuality?)`）
  - `VideoSnifferSettingsSection.swift`（Safari 嗅探开关、移动端长按开关、可选外部 `yt-dlp` 检测、可选 Cobalt 端点设置；直接读写 `VideoSnifferPreferences`）
- **`wBlock/VideoDownloading/`**
  - `VideoDownloadsView.swift`（纯下载库与队列视图；通过回调/插槽向外部请求「打开播放器」「打开新建弹窗」「打开设置弹窗」，不直接引用 `VideoPlayerSheet`、`AddVideoDownloadSheet` 或嗅探设置）
  - `VideoDownloadRowViews.swift`
  - `VideoDownloadsExportActions.swift`
  - `VideoDownloaderSettingsSection.swift`（并发数、首选音轨/字幕语言、403 自动刷新、后台下载、存储统计）
  - `VideoDownloadsSheets.swift`（仅保留文件夹/重命名/删除弹窗、SavedPage 弹窗与通知桥接）
- **`wBlock/VideoPlayback/`**
  - `VideoPlayerSheet.swift`（仅接收 `media: VideoPlaybackMedia`，彻底移除 `VideoDownloadItem` 依赖，可独立播放任意本地或远程视频 + 旁挂 `.vtt` 字幕）
- **`wBlock/VideoIntegration/`**
  - `AddVideoDownloadSheet.swift`（组合 `WebPageVideoSnifferSection` + 下载表单/目录选择，通过 `VideoSniffingDownloadBridge` 入队）
  - `VideoSettingsSheet.swift`（组合 `VideoSnifferSettingsSection` + `VideoDownloaderSettingsSection` + 存储统计）
  - `VideoFeatureTabView.swift`（组合 `VideoDownloadsView` 与 `VideoPlayerSheet` / `AddVideoDownloadSheet` / `VideoSettingsSheet`，在 `wBlockApp` 启动时调用 `VideoSubsystemIntegration.installDefaultBridges()` 安装默认 403 刷新桥接）

### 4.3 Safari 扩展层（`extension-src/video-sniffer/`）

- 将 5 个嗅探源码文件集中迁入独立目录 `extension-src/video-sniffer/`：
  - `video-sniffer.js`、`video-sniffer-page.js`、`video-sniffer-extractors.js`、`video-sniffer-social-extractors.js`、`video-sniffer-mse.js`
- 同步更新 `scripts/minify-extension-js.sh`、`scripts/test_video_sniffer.mjs`、`scripts/video-quality/bench_js_sniffer.mjs` 路径引用；打包产物仍输出到 `wBlock Scripts (iOS)/Resources/video-sniffer*.js` 以匹配 Safari Manifest。

---

## 5. 双重解耦验收标准与实测结果（全部通过 ✅）

数据来源：`./scripts/verify-video-quality.sh --mode strict --compare docs/video-quality-baseline.json --save-baseline docs/video-quality-final.json`（退出码 `0`，完整快照见 [video-quality-final.json](./video-quality-final.json)）。

1. ✅ **静态跨领域依赖矩阵硬门禁（`check_architecture.mjs`）**：
   - 自动追踪全部 **51 个视频文件**（`downloading=27` / `sniffing=13` / `playback=3` / `shared=3` / `integration=5`）；
   - `CrossDomainCoupling = 0`（三域互零符号引用 + 框架导入隔离）、`HardViolations = 0`、`CohesionDebts = 0`（`maxFileLines = 545L`、`maxFuncLoc = 96L`、`oversizedFns = 0`）、`StaticRisks = 0`（P0 `0`、强制解包 `0`）。
2. ✅ **编译器级 `swiftc` 独立编译证明（集成进 `verify-video-quality.sh`）**：
   - **独立编译 1（纯播放域）**：仅传入 `wBlockCoreService/VideoPlayback/*.swift` → `swiftc -typecheck` 通过；
   - **独立编译 2（纯嗅探域）**：仅传入 `GroupIdentifier.swift` + `VideoShared` + `VideoSniffing`（零下载/播放/集成文件）→ `swiftc -typecheck` 通过；
   - **独立编译 3（纯下载域）**：仅传入 `GroupIdentifier.swift` + `VideoShared` + `VideoDownloading`（零嗅探/播放/集成文件）→ `swiftc -typecheck` 通过。
3. ✅ **五维质量体系全绿零回退**：
   - 功能：JS 契约 `20/20 PASS`、原生单测 `14` 模块全绿（含独立 `VideoPlaybackMedia` / `VideoSnifferPreferences` / 桥接单测）、真实 HTTP E2E `7/7 PASS` + CR-02 `FIXED`；
   - 性能与内存：JS 无视频页 `idleScan = 0.002 ms`（`-99.7%`）、`*` 遍历 / `perf` 重扫 / XHR 监听 / IPC 均为 `0`；原生 `aes16MB = 5,712.1 MB/s`、`24.42 MB Remux = 217.4 MB/s`、写放大 `1.15× / 1.00×`、`phys_footprint` 大档峰值 `+13.42 MB (0.55×)`（较基线 `-65.6%`）、`soak30Net = 0.00 MB`、`fdLeak = 0`；
   - Crash 安全：`1,358` 组动态 Fuzz/压测 `0 Crash`；
   - `./scripts/run-ci-tests.sh --javascript` 与 `test_ci_plan.py` 全通过；
   - macOS `arm64` 完整 App 构建（`ARCHS=arm64`）**`BUILD SUCCEEDED`**，全部 51 个视频文件与 `WebExtensionRequestHandler` **0 警告**。
