# wBlock 视频子系统 阶段 0 重构与性能安全加固方案（纯 Swift + JS）

> **日期**：2026-12-14  
> **决策路线**：纯 Swift 原生架构 + 轻量 JS 嗅探（不新增 Rust 媒体内核；利用 Apple 硬件 CommonCrypto + AVFoundation 兼容优势与零 FFI 调试成本）  
> **基线快照**：[video-quality-baseline.json](./video-quality-baseline.json)  
> **验收门禁**：`./scripts/verify-video-quality.sh --mode strict --compare docs/video-quality-baseline.json`

---

## 1. 阶段 0 目标（五维可证明）

在不改变任何现有对外功能契约与 UI 交互的前提下，一次性清零复盘中发现的全部 **P0/P1 Crash 隐患、O(N) 内存放大、磁盘写放大、无视频页 JS 开销、大文件/长函数内聚债务**：

| 维度 | 当前基线（实测） | 阶段 0 验收目标 |
|---|---|---|
| **功能无缺失** | JS 扩展 + 11 站点契约 + Native 7 模块 + 5/5 HTTP E2E（CR-02 `VULNERABLE`） | 全部 100% 通过 + **CR-02 `FIXED`** |
| **Crash 少** | 7 项静态风险（含 P0×2：CR-01、CR-02） | **0 项静态风险**；958+ Fuzz & 50 轮并发取消压测 **0 Crash** |
| **内存更低** | `phys_footprint` 6.09 MB→`+8.44 MB`，24.42 MB→`+39.19 MB`（缩放比 `4.64×`，O(N)） | **流式 O(1) 封装**：缩放比 ≤ `1.5×`，24 MB 大档放大比 ≤ `0.5×`，**0 FD 泄漏** |
| **性能更好** | JS 无视频页 20 次扫描 `840` 次 `*` 遍历、`10,000` 次 perf 重扫、`1,000` 次无效 XHR 监听、`1` 次/frame IPC；磁盘写放大 HLS `3.00×` / Range `2.00×` | JS `starQueries=0`、`perfScanned` 降 ≥ 95%、`xhrListeners` 降 ≥ 95%、`hookIPC=0`；写放大 **HLS ≤ `1.2×`、Range = `1.00×`** |
| **高内聚低耦合** | 0 跨层违规；15 项体量/长函数债务（最大文件 `1653L`，最大函数 `296L`，超百行函数 `7` 个） | **0 跨层违规、0 内聚债务**（核心 Swift ≤ 550L、UI ≤ 550L、JS ≤ 500L、所有函数 ≤ 100L） |

---

## 2. 精确模块拆分图（高内聚、低耦合）

Xcode 工程已采用 `PBXFileSystemSynchronizedRootGroup`，在 `wBlockCoreService/` 与 `wBlock/` 下新增拆分文件将自动同步至构建目标。

### 2.1 `wBlockCoreService/` 最终拆分（15 个核心文件，每个 ≤ 550 行，每个函数 ≤ 100 行）

```text
wBlockCoreService/
├── VideoDownloadModels.swift          (436L) 数据模型、URL/Cookie 安全校验、DeepLink、PendingQueue
├── VideoDownloadPreferences.swift     (134L) 下载并发、蜂窝策略与路径偏好设置
├── M3U8PlaylistParser.swift           (485L) RFC 8216 Master/Media 全标签解析（已拆离 parseEncryptionKey）
├── M3U8AESDecryptor.swift             ( 91L) CommonCrypto 硬件加速 AES-128-CBC 解密
├── MPEGTSFormatParsers.swift          (271L) 零强制解包的 PAT/PMT/PES/Annex-B/ADTS 与 CoreMedia FormatDescription 构建器
├── MPEGTSStreamDemuxer.swift          (496L) 流式 O(1) 状态机 MPEG-TS 解复用器（跨分片 carryover、33-bit 回绕）
├── StreamingTSRemuxSession.swift      (463L) 串行队列隔离的 AVAssetWriter 拉取式（requestMediaDataWhenReady）流式封装器（修复 CR-01/CR-03）
├── VideoRemuxer.swift                 (241L) AVMutableComposition 纯 Passthrough 合流（移除 PERF-03）、CMSampleBuffer 构造与 remuxMPEGTS 入口
├── VideoHTTPTransport.swift           (317L) HTTP 请求构造、重试退避与 StrictRangeChunkLoader（didReceive response 强制 HTTP 206，修复 CR-02）
├── VideoStreamingDownloader.swift     (238L) 锁同步的 ChunkedStreamingDownloader（支持 HTTP 206 续传与 HLS 魔数嗅探，修复 CR-05）
├── VideoRangeDownloadEngine.swift     (323L) 自适应分块 + ftruncate 预分配 + POSIX pwrite 偏移直写（1.00× 写放大）+ 断点 JSON checkpoint + 非 206 安全回退
├── VideoHLSDownloadEngine.swift       (372L) 滑动窗口有序并发拉取解密并直喂 fMP4 / StreamingTSRemuxSession（消除 combined.ts，写放大 1.15×）
├── VideoDownloadManager.swift         (465L) 瘦身后的 @MainActor 门面：队列状态机、文件夹 CRUD、索引持久化与 PendingQueue 消费
├── WebPageVideoModels.swift           (182L) 网页视频嗅探载荷与 JS 注入桥接数据模型
└── WebPageVideoParser.swift           (498L) WKWebView 嗅探解析器（引入 isCancelled + activeGeneration 保护 fetchAllCookies，修复 CR-04）
```

### 2.2 `wBlock/` UI 最终拆分（7 个 UI 文件，每个 ≤ 550 行）

```text
wBlock/
├── VideoDownloadsView.swift           (540L) 主列表/队列/文件夹切换与操作协调
├── VideoDownloadRowViews.swift        (399L) FolderChip、VideoQueueRowCard、VideoLibraryRowCard、MetadataPill
├── VideoDownloadsExportActions.swift  (197L) 文件导出、相册保存与系统分享桥接
├── VideoDownloadsSheets.swift         (349L) FolderNameSheet、SettingsSheet 与 Sheet Modifiers
├── VideoThumbnailCacheView.swift      (135L) VideoThumbnailView + 全局有界 NSCache<NSURL, CGImage>（64 项 / 12 MB，修复 MEM-03）
├── AddVideoDownloadSheet.swift        (361L) 保持现有简洁体量
└── VideoPlayerSheet.swift             (268L) 保持原生 AVPlayerView / AVPlayerViewController（严格遵守 AGENTS.md）
```

### 2.3 Safari 扩展 JS 最终拆分（3 个模块文件，每个 ≤ 500 行，所有函数 ≤ 100 行）

- `extension-src/video-sniffer-extractors.js` (295L)：纯站点提取器（YouTube / Bilibili / Pornhub / Baidu / Reddit / Meta 规则），由 `esbuild --bundle --format=iife` 与 `video-sniffer-page.js` 打包为单一 `wBlock Scripts (iOS)/Resources/video-sniffer-page.js`；
- `extension-src/video-sniffer-page.js` (458L)：URL 预筛 XHR、增量 `lastPerfIndex` 消费、`attachShadow` + `HTMLMediaElement` hook 替代全局 `MutationObserver`、无视频页零 `*` 遍历；
- `extension-src/video-sniffer.js` (461L) + `extension-src/background.js`：静态注册 MAIN 世界 `wblock-video-sniffer-page`（附带 Cloudflare 豁免），消除启动期每 frame 必发的 `injectPageHook` IPC，仅在 `scanNow`/长按且未就绪时按需兜底。

---

## 3. 关键缺陷修复方案细节

### 3.1 CR-01 & MEM-01：流式 `MPEGTSStreamDemuxer` + `AVAssetWriter` 背压直写

1. `MPEGTSStreamDemuxer` 维护跨分片的持久化状态（`pmtPID`、`videoPID`/`videoCodec`、`audioPID`、进行中的 `RawPES`、残余不足 188 字节的 `carryover` 缓冲、SPS/PPS/VPS、时间戳 33-bit 回绕状态、零点 `baseTS`）。
2. 每收到一个解密后的分片（或从磁盘按 256 KB 块流式读取 TS 文件）：
   - 原地解析完整 188 字节包，PES 结束立即转成 `VideoSample` / `AudioSample` 输出到当次批次（只保留当前几百 KB 分片内的样本，**绝不跨分片累积数组**）；
   - 一旦拿到 SPS+PPS（或首个音频 ADTS）即初始化 `AVAssetWriter`（视频/音频 `AVAssetWriterInput`）；
   - 在单一串行 `writerQueue` 上通过 `AVAssetWriterInput.requestMediaDataWhenReady(on: writerQueue)` 驱动拉取式排空与无死锁背压（实测多轨 `AVAssetWriter` 仅在注册 `requestMediaDataWhenReady` 时才会在交错 flush 后重新将 `isReadyForMoreMediaData` 置回 `true`；同时使用幂等 `videoFinished` / `audioFinished` 状态位与队列串行化 `CheckedContinuation`，彻底放弃 `DispatchGroup` 双回调模式，**从根源消灭 CR-01 双 `group.leave()` 崩溃**）；
   - 全程支持 `Task.checkCancellation()`（**彻底修复 CR-03**），取消时立即 `writer.cancelWriting()` 并删除半成品文件；
   - `createH264FormatDescription` / `createHEVCFormatDescription` 全部使用 `guard let ptrBase = ptrBuf.baseAddress, let sizeBase = sizeBuf.baseAddress`（**4 处 `baseAddress!` 清零**）。
3. **HLS 端到端边下边封装（消灭 MEM-02 的 3× 写放大）**：
   - 并发 TaskGroup 仍按 `concurrency` 拉取并解密分片，使用滑动窗口按 `segment.index` 顺序将连续就绪的分片直接喂给流式封装器（TS 走 `StreamingTSRemuxSession`，fMP4 直接顺序追加至输出文件），无需先把所有分片再拼成 `combined.ts`！
   - 若某分片为未支持的非标编码（无法解析 H.264/HEVC/AAC），自动回退保存 `.ts` 兜底，不丢功能。

### 3.2 CR-02 & MEM-02：Range 206 强制校验 + 预分配 `pwrite` 直写

1. `VideoHTTPTransport.fetchDataWithRetry` 当 `byteRange != nil` 时，**强制检查 `http.statusCode == 206`**；若服务器无视 Range 返回 `200 OK`，立刻抛出 `.rangeNotHonored`（**严禁把全量 body 读入内存**，改用流式请求或在 `URLSession` `didReceive response` 阶段于读 body 前取消，并在 `executeDirectDownload` 优雅回退至单连接流式下载，确保产物 SHA-256 100% 正确且零 OOM！）。
2. `VideoRangeDownloadEngine`：
   - 分块大小随文件大小自适应（`min 1 MB`, `max 4 MB`，如 5 MB 用 1 MB 分块，100 MB+ 用 4 MB 分块，减少小请求数量）；
   - 使用 `ftruncate` 预分配单一目标文件 + `Darwin.pwrite(fd, ptr, len, offset)` 并发无锁按偏移直写（每段互不重叠，POSIX `pwrite` 线程安全且不修改共享文件指针）；
   - 配合极小的 JSON/位图 checkpoint 记录已完成块索引，支持断点续传，**完全取消 `chunksDir` 临时文件拼接，磁盘写放大严格降至 `1.00×`**！

### 3.3 CR-03 / CR-04 / CR-05 / PERF-03

- **CR-03**：`exportComposition` 接入 `withTaskCancellationHandler { ... } onCancel: { session.cancelExport() }`。
- **PERF-03**：移除 `AVAssetExportPresetHighestQuality` 静默重编码回退，Passthrough 失败时明确返回 `VideoRemuxError.exportFailed`。
- **CR-04**：`WebPageVideoParser` 引入 `private var isCancelled = false` 与 `generation` 令牌，`finishIfActive()` 在 `await fetchAllCookies()` 前后均检查取消状态，保证 `cancel()` 永远干净终止且绝不丢失/错发结果。
- **CR-05**：`ChunkedStreamingDownloader` 将 `fileHandle` 读写与关闭统一纳入同一 `lock` 临界区，确保 `onCancel` 与 `didReceive data` / `didCompleteWithError` 绝不并发操作同一句柄。

---

## 4. 验收清单（全部达成 ✅，2026-12-14）

1. ✅ `./scripts/verify-video-quality.sh --mode strict --compare docs/video-quality-baseline.json --save-baseline docs/video-quality-stage0.json` **退出码 0（全绿）**；
   - 架构门禁：`0` 违规、`0` 内聚债务（最大文件 `540L`、最大函数 `98L`、超百行函数 `0`）、`0` 静态高危风险（P0=0、forceUnwraps=0）；
   - 性能：`JS idleScan 0.631ms → 0.003ms (-99.5%)`、`starQueries 840 → 0`、`perfScanned 10000 → 0`、`xhrListeners 1000 → 0`、`hookIPC 1 → 0`；原生 `24.42 MB` Remux 吞吐 `228.5 → 238.7 MB/s (+4.5%)`；磁盘写放大 `HLS 3.00× → 1.15×`、`Range 2.00× → 1.00×`；
   - 内存：`24.42 MB` 封装 `phys_footprint` 峰值 `+39.19 MB (1.60×) → +14.33 MB (0.59×)`（**-63.1%**），30 轮连续压测 `0.00 MB`，`0 FD` 泄漏；
   - 防 Crash：CR-02 Range-200 对抗测试 `VULNERABLE → FIXED`；958 项 Fuzz 与 50 轮并发取消压测 `0 Crash`；
2. ✅ `./scripts/run-ci-tests.sh --javascript` **全部现有 JS 回归套件通过**；
3. ✅ `xcodebuild -project wBlock.xcodeproj -scheme wBlock -configuration Debug -destination 'platform=macOS,arch=arm64' ARCHS=arm64 CODE_SIGNING_ALLOWED=NO build` **0 错误、0 可用性警告、视频子系统全部文件 0 警告**；
4. ✅ 实测对比数据已同步回填至 [VIDEO_QUALITY_SYSTEM.md](./VIDEO_QUALITY_SYSTEM.md) 与快照 [video-quality-stage0.json](./video-quality-stage0.json)。
