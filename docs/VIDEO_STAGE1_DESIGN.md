# wBlock 视频子系统 阶段 1 设计方案（统一媒体模型、MPEG-DASH、多音轨/字幕与站点扩展）

> **日期**：2026-12-14  
> **前置完成**：阶段 0 纯 Swift + 轻量 JS 底座已通过五维严格门禁（[VIDEO_STAGE0_DESIGN.md](./VIDEO_STAGE0_DESIGN.md)、[video-quality-stage0.json](./video-quality-stage0.json)）  
> **设计原则**：纯 Swift + Apple 原生框架（`Foundation.XMLParser` + `AVMutableComposition` 无损 Passthrough，不引入 FFmpeg/Rust）；所有新增模块严格服从阶段 0 建立的五维门禁（核心 ≤ 550L、UI ≤ 550L、JS ≤ 500L、所有函数 ≤ 100L、0 强制解包、0 静态高危、0 无视频页 JS 开销回退、macOS 仅 `arm64` 且兼容 macOS 12.3 / iOS 15.4 零警告）。

---

## 1. 阶段 1 目标与功能增量

在保持阶段 0 全部性能、内存、架构与防 Crash 指标不回退的前提下，补齐视频子系统的核心格式与主流站点覆盖短板：

1. **统一媒体描述符与引擎规划器（`MediaDescriptor` + `VideoEnginePlanner`）**：
   - 将直链（Progressive）、HLS（`.m3u8`）、DASH（`.mpd`）统一纳入 `MediaStreamKind` / `MediaTrackDescriptor` / `MediaDescriptor` 模型，向下兼容现有 `VideoDownloadRequest` / `VideoDownloadItem` 及已持久化的 `downloads_index.json`。
   - 引入 **Apple 原生编解码优先评分策略**（优先选择 `avc1`/`hvc1`/`hev1` + `mp4a`，规避 `av01`/`vp09`/`opus`），确保端到端始终走 `AVAssetExportPresetPassthrough` 无损合流，保持 **0 静默重编码**。
2. **纯 Swift MPEG-DASH（`.mpd`）全管线**：
   - 解析 ISO/IEC 23009-1 VOD MPD：`SegmentTemplate`（`SegmentTimeline` + 固定 `duration`）、`SegmentList`、`SegmentBase`、多级 `<BaseURL>` 继承、`$Number$` / `$Time$` / `$RepresentationID$` / `$Bandwidth$`（含 `%0Nd` 格式化）、ISO-8601 时长、以及 `<ContentProtection>` DRM 检测与防炸弹（恶意巨大 `r` 重复次数上限保护、禁用外部实体防 XXE）。
   - 流式下载引擎 `VideoDASHDownloadEngine`：滑动窗口并发拉取视频/音频轨道（Initialization + 分片直接顺序写入单一 fMP4 文件，磁盘写放大 ≈ `1.05×`），再用现有 `VideoRemuxer.muxVideoAndAudio` 无损合流为 `.mp4`。
   - 魔数自动嗅探：若直链响应为 `application/dash+xml` 或内容以 `<MPD` 开头（无 `.mpd` 后缀），自动切换至 DASH 引擎。
3. **多音轨语言选择与字幕轨道支持（HLS + DASH）**：
   - 扩展 `M3U8PlaylistParser` 支持 `#EXT-X-MEDIA:TYPE=SUBTITLES`（`M3U8SubtitleRendition`）及 `#EXT-X-STREAM-INF` 的 `SUBTITLES` 组绑定；
   - HLS 与 DASH 均支持按 `preferredAudioLanguage`（回退 `DEFAULT` → `AUTOSELECT` → 最高码率 Apple 原生音轨）选轨；
   - 自动下载匹配的 WebVTT 字幕保存为同目录同名 `.vtt` 旁挂文件（记录于 `VideoDownloadItem.subtitleFileName`），既完整保留字幕又不破坏 `AVAssetExportPresetPassthrough` 无损封装。
4. **Safari 扩展嗅探全面升级（零无视频页开销）**：
   - 全链路识别 DASH（`.mpd` / `application/dash+xml`），继续过滤 `.m4s` 分片噪音；
   - 新增主流站点结构化提取器（按 hostname/URL 预筛按需触发，无视频页保持 `starQueries=0`、`perfScanned=0`、`xhrListeners=0`）：
     - **Vimeo**（`playerConfig` / `/config` 渐进式多画质 + HLS + DASH）
     - **Dailymotion**（`__PLAYER_CONFIG__` / `/player/metadata/video/`）
     - **Twitter / X**（拦截 GraphQL 视频响应提取全码率 MP4 变体 + HLS）
     - **TikTok / Douyin**（`__UNIVERSAL_DATA_FOR_REHYDRATION__` / `SIGI_STATE` / `RENDER_DATA`）
     - **Twitch**（`usher.ttvnw.net` 直播/回放 HLS + Clip 质量列表）
   - 升级 **YouTube**（补充 `dashManifestUrl` + 音频语言标签）与 **Bilibili**（同清晰度优先 `avc1`/`hev1` 而非 `av01`，提升无损合流成功率）。

---

## 2. 方案对比与关键设计决策

| 决策点 | 方案 A | 方案 B（采用） | 选择理由 |
|---|---|---|---|
| **MPD XML 解析** | 手写正则 / 第三方 XML 库 | 系统内置 `Foundation.XMLParser`（关闭外部实体 `shouldResolveExternalEntities = false`） | 零依赖、天然安全防 XXE、跨 macOS/iOS 完整支持、纯 Swift 无 FFI |
| **DASH 音视频合流** | 引入 FFmpeg / Rust MP4 muxer | 分轨顺序写入 fMP4（init + segments）→ 复用 `VideoRemuxer.muxVideoAndAudio`（`AVAssetExportPresetPassthrough`） | H.264/HEVC + AAC 100% 原生无损极速合流、磁盘写放大低、零额外二进制体积 |
| **字幕保留方式** | 转码 `tx3g` 强塞进 MP4 轨道 | 合并/下载规范化 WebVTT 保存为 `<basename>.vtt` 旁挂文件并记录于模型 | 不触发重编码、兼容所有主流播放器与分享导出、实现简洁且抗损坏 |
| **JS 站点提取器组织** | 全部塞进 `video-sniffer-extractors.js` | 拆分为 `video-sniffer-extractors.js`（核心站点 + Meta）与 `video-sniffer-social-extractors.js`（Vimeo/Dailymotion/X/TikTok/Twitch），`esbuild --bundle --format=iife` 打包为单一 `Resources/video-sniffer-page.js` | 源码单文件均 < 420 行、所有函数 < 80 行；浏览器端仍为单脚本 0 额外请求 |

---

## 3. 新增与修改模块清单（严格遵循内聚与耦合预算）

### 3.1 `wBlockCoreService/`（纯媒体层零 UI/WebKit 依赖）

```text
wBlockCoreService/
├── MediaDescriptor.swift            (275L) 统一 MediaStreamKind / MediaTrackDescriptor / MediaDescriptor + VideoEnginePlanner（Apple 原生编解码评分与路由规划）
├── DASHManifestModels.swift         (232L) DASHManifest / DASHRepresentation / DASHSegment / DASHParserError + ISO-8601 时长解析
├── DASHManifestParser.swift         (464L) 纯 Swift XMLParser MPD 解析器（BaseURL 继承、DRM 识别、XXE/DTD 拦截）
├── DASHSegmentMaterializer.swift    (211L) SegmentTemplate/Timeline/List/Base 展开与物化（含 $Number%0Nd$/$Time$ 与 DoS 重复上限保护）
├── VideoDASHDownloadEngine.swift    (330L) 流式 fMP4 分轨下载 + 无损 Passthrough 合流 + VideoSubtitleHelper WebVTT 字幕旁挂下载
├── M3U8PlaylistModels.swift         (301L) 从 M3U8PlaylistParser 拆出的数据模型 + M3U8SubtitleRendition + 编解码/语言感知选轨
├── M3U8PlaylistParser.swift         (295L) 支持 TYPE=SUBTITLES 与多音轨组绑定
├── VideoHLSDownloadEngine.swift     (447L) 支持 preferredAudioLanguage 与 HLS WebVTT 字幕旁挂下载
├── VideoStreamingDownloader.swift   (259L) 增加 application/dash+xml 与 <MPD 魔数自动切换 DASH
├── VideoRangeDownloadEngine.swift   (341L) 接入 StreamingDetectedManifest 自动分流 HLS/DASH + 可选显式字幕下载
├── VideoDownloadModels.swift        (485L) 新增 looksLikeDASHURL、可选 preferredAudioLanguage / subtitleURL / subtitleFileName / streamKind（完全向下兼容）
└── VideoDownloadManager.swift       (495L) 接入 VideoEnginePlanner 统一路由 Progressive / HLS / DASH 与删除同步清理 `.vtt`
```

### 3.2 Safari 扩展（`extension-src/` → `wBlock Scripts (iOS)/Resources/`）

```text
extension-src/
├── video-sniffer-extractors.js        (332L) 升级 YouTube (DASH)、Bilibili (Apple 原生 H.264/HEVC 优先于 AV1) 与站点 Meta 规则
├── video-sniffer-social-extractors.js (327L) Vimeo / Dailymotion / Twitter(X) / TikTok-Douyin / Twitch 纯提取器
├── video-sniffer-page.js              (473L) 支持 .mpd / application/dash+xml 探测 + 按 URL 预筛拦截 Vimeo/Dailymotion/X/Twitch JSON
└── video-sniffer.js                   (461L) 隔离世界 DOM 识别 .mpd 格式
```

### 3.3 五维质量验收体系同步扩展

- `scripts/video-quality/check_architecture.mjs`：纯媒体层规则涵盖 `DASH*` / `MediaDescriptor*` / `VideoEnginePlanner*` / `VideoDASH*`，继续严格校验 0 违规、0 债务、0 静态高危；
- `scripts/test_video_sniffer.mjs` & `scripts/video-quality/bench_js_sniffer.mjs`：新增 DASH `.mpd` 探测 + Vimeo/Dailymotion/X/TikTok/Twitch/Bilibili-codec/YouTube-DASH 契约（从 11 项扩展至 **17+ 项**）；
- `scripts/test_video_downloader.swift`：新增 DASH 解析、EnginePlanner 编解码路由、HLS 多音轨/字幕单测（7 模块扩展至 **10 模块**）；
- `scripts/video-quality/verify_native_video.swift`：新增 **本地回环 HTTP 真实 DASH E2E（含双轨无损合流 + `.vtt` 字幕校验）** 与 **200 组畸形 MPD XML Fuzz**（总 Fuzz + 压测用例升至 **1,150+ 组**）。

---

## 4. 验收标准（全部达成 ✅，2026-12-14）

1. ✅ `./scripts/verify-video-quality.sh --mode strict --compare docs/video-quality-stage0.json --save-baseline docs/video-quality-stage1.json` **退出码 0（全绿，零回退）**；
   - 架构门禁（32 个视频文件）：`0` 违规、`0` 内聚债务（最大文件 `540L`、最大函数 **`96L`**、超百行函数 `0`）、`0` 静态高危风险（P0=0、forceUnwraps=0）；
   - 内存：`24.42 MB` 封装 `phys_footprint` 峰值 **`+12.14 MB (0.50×)`**（较原始基线 `39.19 MB` 降低 **69.0%**），30 轮压测 `0.00 MB`，`0 FD` 泄漏；
   - 防 Crash：动态 Fuzz + 并发取消压测扩充至 **1,158 组**（含 200 组 DASH XXE/Billion-Laughs/重复炸弹/畸形 XML）→ **`0 Crash`**；
2. ✅ 真实回环 HTTP E2E **6/6 PASS**（Streaming / 206 Resume / Ranged / AES-128 HLS / AV Mux / **MPEG-DASH 双轨无损合流 + Apple 原生编码优选 + 多语言选轨 + WebVTT 旁挂与删除清理**）+ CR-02 `FIXED`；
3. ✅ JS 扩展契约 **18/18 PASS**（含 DASH 与 Vimeo/Dailymotion/X/TikTok-Douyin/Twitch/YouTube-DASH/Bilibili-H.264 优选），且无视频页保持 `avgScan=0.003ms`、`starQueries=0`、`perfScanned=0`、`xhrListeners=0`、`hookIPC=0`；
4. ✅ `./scripts/run-ci-tests.sh --javascript` 全部通过；
5. ✅ macOS `arm64` 完整 App 构建（`ARCHS=arm64`）**`BUILD SUCCEEDED`，0 错误、视频/DASH 文件 0 警告**；
6. ✅ 实测数据与快照已同步回填至 [VIDEO_QUALITY_SYSTEM.md](./VIDEO_QUALITY_SYSTEM.md) 与 [video-quality-stage1.json](./video-quality-stage1.json)。
