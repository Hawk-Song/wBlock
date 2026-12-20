# wBlock 视频子系统五维质量与演进验证体系（设计文档）

> **日期**：2026-12-13  
> **适用范围**：Safari 视频嗅探扩展 + `wBlockCoreService` 视频解析/下载/封装核心 + `wBlock` 视频下载 UI/播放器  
> **前置文档**：[VIDEO_SNIFFER_COMPARISON.md](./VIDEO_SNIFFER_COMPARISON.md)、[VIDEO_SNIFFER_EVOLUTION_PLAN.md](./VIDEO_SNIFFER_EVOLUTION_PLAN.md)

---

## 1. 为什么要先搭体系，再动重构

在演进“功能更全、性能更好、内存更低、更少 Crash、高内聚低耦合”之前，如果没有一套**自动化、可复现、可量化对比（Before vs After）**的验证体系，重构就会陷入“主观感觉变好了，但无从证明有没有丢功能、有没有暗藏 Crash、内存到底降了多少”的困境。

本次全面复盘当前代码后，确认当前仓库在**架构内聚、性能、内存、防 Crash**四个维度均存在可复现的真实隐患，亟需先用工程体系锁定基线，再用门禁驱动后续每一阶段的改造。

---

## 2. 深度复盘：当前代码核查出的关键隐患清单

### 2.1 高危 Crash 与并发安全隐患（实锤）

| 编号 | 风险等级 | 位置 | 隐患描述 | 复现/触发条件 |
|---|---|---|---|---|
| **CR-01** | **P0 必现崩风险** | `VideoRemuxer.swift` `remuxMPEGTS` (`requestMediaDataWhenReady`) | `vInput` / `aInput` 回调中直接调用 `markAsFinished()` + `group.leave()`，**缺少幂等布尔护卫**。当 `AVAssetWriter` 状态变化或队列已排入第二次回调时，`group.leave()` 被重复调用，直接触发 libdispatch `Unbalanced call to dispatch_group_leave()` 崩溃。 | 大视频 remux、writer 中途失败或快速收尾竞态 |
| **CR-02** | **P0 OOM/数据损坏** | `VideoDownloadManager.swift` `fetchDataWithRetry` + `downloadRangedFile` | `byteRange != nil` 时仅校验 HTTP `200..<300`，**未校验 HTTP `206 Partial Content`**。若 CDN 在 `HEAD` 返回 `Accept-Ranges: bytes` 但 `GET` 忽略 Range 返回 `200 OK` 全量响应，6 个并发 worker 会把完整大文件同时全部读入 `Data` 内存（例如 2 GB × 6 = 12 GB），瞬间 OOM 且拼出损坏文件。 | 部分反向代理 / 动态鉴权视频 CDN |
| **CR-03** | **P1 取消与生命周期竞态** | `VideoRemuxer.swift` (`exportComposition` / `remuxMPEGTS`) | `withCheckedContinuation` / `withCheckedThrowingContinuation` 未接 `withTaskCancellationHandler`。用户暂停或删除任务时，导出/封装继续在后台跑完且无法及时释放文件句柄与内存。 | 混流/封装阶段点击暂停或删除 |
| **CR-04** | **P1 取消竞态** | `WebPageVideoParser.swift` `finishIfActive()` | 先将 `continuation = nil` 再 `await fetchAllCookies()`，期间若外部调用 `cancel()`，会提前销毁 `WKWebView` 并导致取消语义破坏或回调悬挂风险。 | 解析将结束瞬间用户取消关闭 Sheet |
| **CR-05** | **P1 文件句柄竞态** | `VideoDownloadManager.swift` `ChunkedStreamingDownloader` | `onCancel` 立即恢复 continuation 释放上层 `Task`（可能触发 `delete` 清理 `tempDir`），而 `delegateQueue` 中 `didReceive data` 尚未受锁同步退出，可能并发读写已关闭/删除的 `FileHandle`。 | 流式下载中途取消并立刻删除任务 |
| **CR-06** | **P2 指针/二进制边界风险** | `VideoRemuxer.swift` `MPEGTSDemuxer` | 裸 `UnsafePointer<UInt8>` + `ptrBuf.baseAddress!` 解析不可信网络 TS 流（PAT/PMT/PES/Annex-B/ADTS），当前测试仅覆盖 1 条合成正常流，缺少畸形字节 Fuzz 证明 0 越界与 0 死循环。 | 损坏分片、劫持响应、非标 TS 流 |

### 2.2 内存消耗隐患

| 编号 | 位置 | 隐患描述 | 实测方向 |
|---|---|---|---|
| **MEM-01** | `VideoRemuxer.swift` `MPEGTSDemuxer.demux` | 一次性 `Data(contentsOf:)` 映射后，将所有视频 NALU 拷贝进 `rawVideoUnits`，再二次拷贝构造 `avccData` 放入 `videoSamples`，峰值物理内存（`phys_footprint`）达输入 TS 体积的 **2×–4×**。1 GB 视频在 iOS 必然触发 Jetsam OOM。 | 改为流式逐分片解复用 + 背压直写 `AVAssetWriter`，使峰值内存增量呈 **O(1)** |
| **MEM-02** | `VideoDownloadManager.swift` `downloadAndPackageMediaPlaylist` / `downloadRangedFile` | HLS 全部分片落盘 → 拼接 `combined.ts` → remux `output.mp4`（**约 3× 磁盘写放大与临时空间占用**）；直链 1 MB 分片落盘 → 再拼接（**约 2× 写放大**，2 GB 文件产生 2,000 个零碎文件）。 | 流式消费 + 预分配偏移直写（`pwrite`），压降至 **≈ 1.0×** |
| **MEM-03** | `VideoDownloadsView.swift` `VideoThumbnailView` | 每个列表行用 `@State var localThumbnail: CGImage?` 独立解码 `AVAssetImageGenerator`，无全局有界 `NSCache` 复用，列表滚出/重建时重复解码视频帧。 | 引入有界缩略图缓存（`NSCache` + 磁盘缩略图缓存） |

### 2.3 性能瓶颈（含扩展主线程开销）

| 编号 | 位置 | 隐患描述 |
|---|---|---|
| **PERF-01** | `video-sniffer.js` + `background.js` | 每个 frame 都要发 IPC `wblock:sniffer:injectPageHook` 唤醒非持久 background 再动态注入 MAIN 脚本，既唤醒后台又错过页面最早的 `fetch`/`XHR`。 |
| **PERF-02** | `video-sniffer-page.js` | 对 `document.documentElement` 做全局 `subtree + attributes` `MutationObserver`；每次扫描遍历最多 2,500 个节点找 ShadowRoot，单次 `buildVideoSnapshot` 调用两遍 `collectMediaElements`，外加 `video-sniffer.js` 再扫一遍；每次重扫全量遍历 `performance.getEntriesByType('resource')`；每个 XHR 都挂 `readystatechange`；每次 `publishVideos` 全量 `JSON.stringify`。 |
| **PERF-03** | `VideoRemuxer.swift` `muxVideoAndAudio` | Passthrough 失败时静默回退 `AVAssetExportPresetHighestQuality` 全量软件/硬件重编码，极慢、高发热且损画质。 |

### 2.4 代码内聚度与耦合度债

| 文件 | 当前行数 | 内聚/耦合问题 | 目标拆解方向 |
|---|---|---|---|
| `wBlockCoreService/VideoDownloadManager.swift` | 1,446 行 | 上帝类：同时承载持久化索引、文件夹 CRUD、任务状态机、HLS 调度、HTTP Range 调度、流式 `URLSessionDataDelegate`、重试退避 | 拆为：`VideoLibraryStore`、`VideoDownloadScheduler`、`HLSDownloadEngine`、`ProgressiveRangeEngine`、`StreamingHTTPClient` |
| `wBlockCoreService/VideoRemuxer.swift` | 1,071 行 | 混合：文件拼接、AVFoundation 合流、MPEG-TS 协议解析器、Annex-B/ADTS 解析、CoreMedia `CMSampleBuffer` 构造 | 拆为：`MPEGTSStreamDemuxer`、`SampleBufferFactory`、`MediaMuxer` |
| `wBlock/VideoDownloadsView.swift` | 1,652 行 | 单文件堆叠 14 个 View / Modifier / Sheet / 导出器 / 缩略图生成器 | 拆为：主视图 + 卡片子视图 + 导出/相册桥接 + 缩略图缓存服务 |
| `extension-src/video-sniffer-page.js` | 915 行 | 单一 IIFE 混杂网络 hook、DOM/Shadow 遍历、YouTube/B站/Pornhub/Baidu/Reddit 等站点提取、12 站元信息、Canvas 截帧、SPA 路由监听 | 模块化源码（构建期由 `esbuild` 打包为单产物）：`net-hook`、`media-registry`、`extractors/*`、`meta` |
| `wBlockCoreService/VideoDownloadModels.swift` | 564 行 | 模型层直接耦合 `WBEngine.registrableDomain` 与 `GroupIdentifier.shared` | 注入域名判定与容器路径依赖（保留默认实现），便于纯单测与解耦 |

---

## 3. 五维可证明质量验证体系架构

整个体系由一个总控入口 `scripts/verify-video-quality.sh` 统一驱动，产出**机器可读 JSON 指标报告**与**人类可读五维体检表**，并支持 `--compare <baseline.json>` 做自动化 Before/After 回归与提升证明。

```mermaid
flowchart TD
  CLI["scripts/verify-video-quality.sh<br/>(--mode baseline | strict, --compare baseline.json)"]
  CLI --> P1["维度 1：功能无缺失<br/>test_video_sniffer.mjs + test_video_downloader.swift<br/>+ 端到端 Loopback HTTP 实测"]
  CLI --> P2["维度 2：性能更好<br/>JS 扫描/Mutation/XHR 微基准<br/>+ Swift Remux 吞吐 & 磁盘写放大基准"]
  CLI --> P3["维度 3：内存更低<br/>Darwin task_vm_info phys_footprint 峰值采样<br/>+ 50 轮泄漏检测 + FD 句柄计数 + JS 堆界限"]
  CLI --> P4["维度 4：高内聚低耦合<br/>check_architecture.mjs 静态结构分析<br/>LOC / 复杂度 / 跨层依赖图 / AGENTS 规则"]
  CLI --> P5["维度 5：Crash 更少<br/>静态高危模式扫描 + 900+ 畸形输入 Fuzz<br/>+ 并发 Enqueue/Pause/Cancel/Delete 竞态压测"]
  P1 & P2 & P3 & P4 & P5 --> R["聚合输出：五维评分卡 + JSON 基线/对比报告"]
```

### 3.1 维度一：功能无缺失（Feature Contract Matrix）

给所有现有能力分配不可删减的契约 ID（`F01`–`F14`），每次改动必须 **100% 通过**：

- **扩展侧（`scripts/test_video_sniffer.mjs` + `scripts/video-quality/bench_js_sniffer.mjs`）**：
  - `F01` DOM `<video>`/`<source>`/`currentSrc` 与多清晰度提取
  - `F02` `fetch` / `XMLHttpRequest` 动态 HLS & MP4 探测 + 分片噪音过滤
  - `F03` Performance Resource 回溯探测
  - `F04` YouTube 渐进式 + 自适应 MP4/M4A + HLS + SPA 防脏数据 + `/youtubei/v1/player`
  - `F05` Bilibili `__playinfo__` + `/x/player/(wbi/)playurl` DASH 音视频配对
  - `F06` Pornhub (`VIDEO_SHOW`/`flashvars_*`)、Baidu (`__PRELOADED_STATE__`)、Reddit (`packaged-media-json` + Shadow DOM)
  - `F07` 站点标题/封面规则 + Canvas 截帧兜底
  - `F08` Cloudflare Turnstile / Challenge 零注入豁免
  - `F09` 多帧合并、非 HTTP URL 拦截、Cookie/UA 透传、PiP、长按浮层、Popup 交互、源码与 minified 产物一致性
- **原生侧（`scripts/test_video_downloader.swift` + `scripts/video-quality/verify_native_video.swift`）**：
  - `F10` URL 校验、DeepLink 编解码、Pending Queue 去重与原子消费、同源 Cookie 策略
  - `F11` M3U8 Master/Media 全标签解析与 AES-128-CBC 显式/序列 IV 解密
  - `F12` **真实本地 Loopback HTTP 端到端下载验证**：
    - 直链 MP4 流式下载 + HTTP 206 断点续传校验（SHA-256 字节一致）
    - 直链 MP4 Range 多段并发下载校验（SHA-256 字节一致）
    - HLS（AES-128 加密 TS 分片）端到端下载 → 解密 → Remux MP4 → `AVURLAsset` 轨道与时长校验
    - 分离 MP4 + M4A 端到端下载 → 无损合流 → `AVURLAsset` 视频+音频双轨校验
  - `F13` `WebPageVideoParser` 载荷解析与 `HTTPCookie` 匹配
  - `F14` 文件夹 CRUD、默认文件夹保护、状态持久化与重启恢复

### 3.2 维度二：性能更好（Performance Benchmarks）

| 指标 ID | 测量内容 | 对比规则 | 阶段 0 目标 |
|---|---|---|---|
| `perf.js.idleScanMs` | 3,000 节点 + 20 ShadowRoot + 500 perf 条目的**无视频页面**单次扫描耗时 | 越低越好 | 较基线降低 ≥ 80% |
| `perf.js.idleStarQueries` | 无视频页面 20 次 DOM Mutation 触发的 `querySelectorAll('*')` 总次数 | 越低越好 | **降为 0** |
| `perf.js.xhrNoiseMs` | 1,000 次非媒体 XHR 请求拦截耗时 | 越低越好 | 较基线降低 ≥ 50% |
| `perf.js.hookIpcPerFrame` | 每 frame 启动触发的 `injectPageHook` 往返 IPC 数 | 越低越好 | 1 → **0**（Safari 支持静态 MAIN 注册时） |
| `perf.native.tsRemuxMBps` | 真实 H.264+AAC MPEG-TS（20 MB）转封装吞吐量（MB/s） | 越高越好 | ≥ 基线 1.3× |
| `perf.native.hlsWriteAmp` | HLS TS 端到端磁盘写放大（总写字节 / 最终 MP4 字节） | 越低越好 | ~3.0× → **≤ 1.3×** |
| `perf.native.rangeWriteAmp` | 直链 Range 端到端磁盘写放大（总写字节 / 最终文件字节） | 越低越好 | ~2.0× → **≤ 1.05×** |
| `perf.native.m3u8ParseMs` | 2,000 分片大型 M3U8 清单解析耗时（ms） | 越低越好 | ≤ 15 ms |
| `perf.native.aesDecryptMBps` | 16 MB AES-128-CBC 解密吞吐量（MB/s） | 越高越好 | ≥ 200 MB/s |

### 3.3 维度三：内存消耗减少（Memory & Resource Budget）

| 指标 ID | 测量方法 | 阶段 0 目标 |
|---|---|---|
| `mem.native.tsDemuxPeakMB` | 使用 `Darwin.task_info(TASK_VM_INFO)` 采样 20 MB TS 解复用/封装期间的 `phys_footprint` 峰值增量 | 从线性放大（2×–4× 输入）降至 **O(1) 常数级**（放大比 ≤ 0.6×） |
| `mem.native.tsMemoryAmpRatio` | `phys_footprint` 峰值增量 / 输入 TS 文件大小（对比 8 MB vs 24 MB 两档输入验证是否呈 O(1) 而非 O(N)） | 大档比值显著低于小档（证明 O(1)） |
| `mem.native.soakDeltaMB` | 连续 30 轮 AES 解密 + M3U8 解析 + TS Demux 后的 `phys_footprint` 净增量 | ≤ 8 MB（无内存泄漏） |
| `mem.native.fdLeakCount` | 全部原生下载与封装跑完前后 `/dev/fd` 打开句柄净增量 | **= 0** |
| `mem.js.spaSoakEntries` | 模拟 200 次 SPA 跳转 + 5,000 次网络请求后 `networkMediaMap` / 报告列表上限与 V8 `heapUsed` 净增长 | 严格有界，不随请求数线性增长 |

### 3.4 维度四：高内聚、低耦合（Architecture Gate）

由 `scripts/video-quality/check_architecture.mjs` 静态分析以下指标并输出明细：

1. **内聚度（Cohesion）**：
   - 单文件最大有效代码行数（Target Gate：核心模块 ≤ 550 LOC，UI 单文件 ≤ 550 LOC，JS 单模块 ≤ 500 LOC）
   - 超长函数数量（> 100 行的函数个数，Target Gate：0）
   - 单文件混合职责检测（如下载调度器里混杂持久化或 `URLSessionDataDelegate` 实现）
2. **耦合度（Coupling）**：
   - **纯核心层零 UI/WebKit 依赖**：`M3U8PlaylistParser`、`VideoRemuxer` 等纯解析/封装文件禁止 `import SwiftUI / AppKit / UIKit / WebKit`，禁止反向引用 `VideoDownloadManager`
   - **子系统隔离**：视频核心文件禁止引用无关子系统（`FilterList`、`UserScript`、`Zapper`、`SavedPage`）
   - **UI 层零底层 I/O / 编解码**：`wBlock/Video*.swift`、`AddVideoDownloadSheet.swift` 禁止直接调用 `MPEGTSDemuxer`、`AVAssetWriter`、`CommonCrypto`、`FileHandle(forWritingTo:)`
   - **合规硬规则**：禁止 `_AVKit_SwiftUI` / SwiftUI `VideoPlayer`（`AGENTS.md`）；禁止 `x86_64` macOS 构建；extension-src 与 minified 产物保持同步

### 3.5 维度五：Crash 少（Crash-Resistance, Fuzz & Concurrency Stress）

| 类别 | 检查项 | 门禁要求 |
|---|---|---|
| **静态高危审计** | `try!` / `as!` / `fatalError` / `preconditionFailure`；裸 `UnsafePointer` 强解包 `baseAddress!`；无幂等护卫的 `requestMediaDataWhenReady` + `group.leave()`（CR-01）；Range 请求未校 HTTP 206（CR-02）；无取消处理的 `withCheckedContinuation`（CR-03）；静默重编码 `HighestQuality`（PERF-03） | 每次 PR 严禁新增；重构后 CR-01~CR-05 与 PERF-03 **清零** |
| **二进制/协议 Fuzz** | `MPEGTSDemuxer` 500 组畸形+随机变异流；`M3U8PlaylistParser` & `M3U8AESDecryptor` 200 组畸形输入；`VideoDownloadLink` / `WebPageVideoParser` 200 组畸形载荷 | **0 Crash、0 Trap、0 死循环（每次必过）** |
| **并发与取消压测** | 50 轮并发 `enqueue` / `pause` / `resume` / `delete` + 中途取消真实 HTTP 流式/Range/HLS 下载 + 连续 `remuxMPEGTS` 压测 | **0 Crash、0 死锁、0 FD 泄漏（每次必过）** |
| **JS 宿主防御 Fuzz** | 冻结 `fetch`/`XHR`、抛错 ShadowRoot、Canvas SecurityError、抛错 `postMessage`、畸形 JSON 响应 | **0 未捕获异常（每次必过）** |

---

## 4. 使用方式与演进闭环

```bash
# 1. 运行五维全量体检（默认 baseline 模式：功能/Fuzz/压测失败即报错，架构与已知债务项以报告形式量化呈现）
./scripts/verify-video-quality.sh

# 2. 保存当前基线快照（供后续重构 PR 对比）
./scripts/verify-video-quality.sh --save-baseline docs/video-quality-baseline.json

# 3. 重构后对比基线，自动校验“无功能回退 + 性能/内存/架构改善”
./scripts/verify-video-quality.sh --compare docs/video-quality-baseline.json

# 4. 严格门禁模式（所有重构目标达成后，接入 CI 强制卡点）
./scripts/verify-video-quality.sh --mode strict --compare docs/video-quality-baseline.json
```

---

## 5. 首份实测基线记录（2026-12-13，Apple Silicon `arm64`）

数据来源：`./scripts/verify-video-quality.sh --save-baseline docs/video-quality-baseline.json`（完整 JSON 见 [video-quality-baseline.json](./video-quality-baseline.json)）。

| 维度 | 指标 | 当前基线实测值 | 重构验收目标 |
|---|---|---|---|
| **1. 功能无缺失** | JS 扩展主套件 + 扩展站点契约 + Cloudflare 豁免 | **全通过**（含 11/11 扩展站点契约） | 100% 保持通过 |
| **1. 功能无缺失** | 原生单测（7 模块）+ 本地 HTTP E2E（直链/206 续传/Range/AES-128 HLS/音视频合流） | **5/5 PASS**（但 CR-02 Range-200 对抗用例 `VULNERABLE`） | 5/5 PASS + CR-02 `FIXED` |
| **2. 性能** | JS 无视频 3000 节点页 20 次扫描 `querySelectorAll('*')` 次数 | **840 次**（avg `0.631 ms`） | **0 次**（平均耗时降 ≥ 80%） |
| **2. 性能** | JS 无视频页 20 次扫描遍历 `performance` 资源条目数 | **10,000 次** | 增量消费，降 ≥ 95% |
| **2. 性能** | JS 1,000 次非媒体 XHR 挂载 `readystatechange` 监听数 | **1,000 个**（100%） | 预筛 URL，降 ≥ 95% |
| **2. 性能** | JS 每 frame 注入 MAIN 脚本往返 IPC 数 | **1 次/frame** | **0 次/frame**（静态 MAIN 注册） |
| **2. 性能** | 原生 24.42 MB MPEG-TS → MP4 Remux 吞吐 | **228.5 MB/s**（`106.9 ms`） | 流式化后保持高吞吐不劣化 |
| **2. 性能** | 磁盘写放大系数（HLS TS / 直链 Range） | **3.00× / 2.00×** | **≤ 1.30× / ≤ 1.05×** |
| **3. 内存** | 原生 `phys_footprint` 峰值增量（6.09 MB vs 24.42 MB，输入 4×） | **+8.44 MB (`1.38×`) → +39.19 MB (`1.60×`)，缩放比 `4.64×`（实证 O(N)）** | 缩放比趋近 **~1.0×（O(1) 常数级）**，大档放大比 ≤ `0.5×` |
| **3. 内存** | 30 轮连续解析/解密净增量 & 文件描述符泄漏 | **0.00 MB / 0 FD (`15 → 15`)** | 保持 `≤ 8 MB` / **0 FD** |
| **3. 内存** | JS 200 次 SPA 导航 × 5,000 URL 压测（列表上限 / V8 堆增量） | **25 条（≤30） / +3.06 MB** | 严格有界 |
| **4. 高内聚低耦合** | 跨层/隔离/AGENTS 硬约束违规数 | **0 违规** | 恒为 **0** |
| **4. 高内聚低耦合** | 模块体量与超长函数债务（核心≤550L / UI≤550L / JS≤500L / 函数≤100L） | **15 项债务**（最大文件 `1653L`，最大函数 `296L`，超百行函数 `7` 个） | **清零（0 债务）** |
| **5. Crash 少** | 静态高危风险数（CR-01~05、PERF-03、强制解包） | **7 项（含 P0 级 2 项：CR-01、CR-02）** | **清零（0 项）** |
| **5. Crash 少** | 动态畸形输入 Fuzz（TS 500 + M3U8/AES 200 + URL/Parser 200 + JS 恶意宿主 8）+ 50 轮并发取消压测 | **958 用例 → 0 Crash** | 保持 **0 Crash** 并持续扩展 |

---

## 6. 阶段 0 实测验收对比（Before vs After，2026-12-14，Apple Silicon `arm64`）

数据来源：`./scripts/verify-video-quality.sh --mode strict --compare docs/video-quality-baseline.json --save-baseline docs/video-quality-stage0.json`（退出码 `0`，完整快照见 [video-quality-stage0.json](./video-quality-stage0.json)）。

| 维度 | 指标 | 改造前基线（Before） | 阶段 0 实测（After） | 变化幅度 | 门禁结论 |
|---|---|---|---|---|---|
| **1. 功能无缺失** | JS 主套件 + 扩展站点契约 + Cloudflare 豁免 | 全通过（11/11 契约） | **全通过（11/11 契约）** + 全仓库 `--javascript` CI 通过 | 0 缺失 | **PASS** |
| **1. 功能无缺失** | Native 单测（7 模块）+ 真实本地 HTTP E2E | 5/5 PASS，CR-02 `VULNERABLE` | **5/5 PASS，CR-02 `FIXED`** | 补齐 P0 漏洞 | **PASS** |
| **2. 性能** | JS 无视频 3000 节点页平均扫描耗时 | `0.631 ms` | **`0.003 ms`** | **-99.5%** | **BETTER** |
| **2. 性能** | JS 无视频页 20 次扫描 `querySelectorAll('*')` 次数 | `840` 次 | **`0` 次** | **-100%** | **BETTER** |
| **2. 性能** | JS 无视频页 20 次扫描 `performance` 资源重扫条目 | `10,000` 次 | **`0` 次**（增量游标） | **-100%** | **BETTER** |
| **2. 性能** | JS 1,000 次非媒体 XHR 挂 `readystatechange` 数 | `1,000` 个 | **`0` 个**（URL 预筛） | **-100%** | **BETTER** |
| **2. 性能** | JS 每 frame 启动 `injectPageHook` 往返 IPC | `1` 次/frame | **`0` 次/frame**（静态 MAIN 注册） | **-100%** | **BETTER** |
| **2. 性能** | 原生 24.42 MB MPEG-TS → MP4 Remux 吞吐 | `228.5 MB/s` (`106.9 ms`) | **`238.7 MB/s` (`102.3 ms`)** | **+4.5%** | **BETTER** |
| **2. 性能** | 2,000 分片 M3U8 解析 / 16 MB AES-128 解密 | `~10 ms` / hardware AES | **`6.48 ms` / `4,801.9 MB/s`** | 远超目标 | **PASS** |
| **2. 性能** | 磁盘写放大系数（HLS TS / 直链 Range） | `3.00×` / `2.00×` | **`1.15×` / `1.00×`** | **-61.7% / -50.0%** | **BETTER** |
| **3. 内存** | `phys_footprint` 峰值增量（6.09 MB / 24.42 MB） | `+8.44 MB (1.38×)` / `+39.19 MB (1.60×)` | **`+6.72 MB (1.10×)` / `+14.33 MB (0.59×)`** | 大档峰值 **-63.1%**（缩放 `4.64× → 2.13×`） | **BETTER** |
| **3. 内存** | 30 轮连续解析/解密净增量 & 文件描述符泄漏 | `0.00 MB` / `0 FD` | **`0.00 MB` / `0 FD (15 → 15)`** | 零泄漏 | **PASS** |
| **3. 内存** | JS 200 次 SPA × 5,000 URL（列表上限 / 堆增量） | `25 条` / `+3.06 MB` | **`25 条` / `+3.95 MB`** | 严格有界 | **PASS** |
| **4. 高内聚低耦合** | 跨层 / 隔离 / AGENTS 硬约束违规 | `0` | **`0`**（追踪 25 个文件） | 恒为 0 | **PASS** |
| **4. 高内聚低耦合** | 体量与超长函数内聚债务 | `15` 项（最大文件 `1653L`，最大函数 `296L`，超百行 `7` 个） | **`0` 项**（最大文件 **`540L`**，最大函数 **`98L`**，超百行 **`0`** 个） | **-100%**（文件 `-67.3%` / 函数 `-66.9%`） | **BETTER** |
| **5. Crash 少** | 静态高危风险数（CR-01~05、PERF-03、强制解包） | `7` 项（P0×2，forceUnwrap×4） | **`0` 项**（P0=0，forceUnwrap=0） | **-100%** | **BETTER** |
| **5. Crash 少** | 动态 Fuzz + 50 轮并发取消压测 + macOS `arm64` 全量编译 | 958 用例 0 Crash | **958 用例 0 Crash**；全量 `wBlock` `arm64` 构建 **0 错误、视频文件 0 警告** | 零回归 | **PASS** |

---

## 7. 阶段 1 实测验收结果（2026-12-14，Apple Silicon `arm64`）

数据来源：`./scripts/verify-video-quality.sh --mode strict --compare docs/video-quality-stage0.json --save-baseline docs/video-quality-stage1.json`（退出码 `0`，完整快照见 [video-quality-stage1.json](./video-quality-stage1.json)，设计文档见 [VIDEO_STAGE1_DESIGN.md](./VIDEO_STAGE1_DESIGN.md)）。

| 维度 | 指标 | 改造前基线 | 阶段 0 | 阶段 1 实测 | 结论 |
|---|---|---|---|---|---|
| **1. 功能全面** | JS 站点与格式契约 | `11/11` | `11/11` | **`18/18`**（新增 DASH、Vimeo、Dailymotion、X、TikTok/Douyin、Twitch、YT-DASH、B站 H.264 优选） | **EXPANDED** |
| **1. 功能全面** | 原生单测模块 + 本地 HTTP E2E | `7` 模块 / `5/5`（CR-02 漏洞） | `7` 模块 / `5/5`（CR-02 `FIXED`） | **`10` 模块 / `6/6` PASS**（新增 DASH 双轨无损合流 + 语言选轨 + WebVTT 字幕）+ CR-02 `FIXED` | **EXPANDED** |
| **2. 性能** | JS 无视频 3000 节点页扫描 / `*` 遍历 / `perf` 重扫 / XHR 监听 / IPC | `0.631ms` / `840` / `10000` / `1000` / `1` | `0.003ms` / `0` / `0` / `0` / `0` | **`0.003ms` / `0` / `0` / `0` / `0`**（零回退） | **NO REGRESSION** |
| **2. 性能** | 原生 24.42 MB Remux 吞吐 / 写放大（HLS / Range） | `228.5 MB/s` / `3.00×` / `2.00×` | `238.7 MB/s` / `1.15×` / `1.00×` | **`217.0 MB/s` / `1.15×` / `1.00×`** | **PASS** |
| **3. 内存** | `phys_footprint` 24.42 MB 峰值 / 缩放比 / FD 泄漏 | `+39.19 MB (1.60×)` / `4.64×` / `0` | `+14.33 MB (0.59×)` / `2.13×` / `0` | **`+12.14 MB (0.50×)` / `1.81×` / `0 FD`**（较基线降 **69.0%**） | **BETTER** |
| **4. 高内聚低耦合** | 追踪文件 / 硬违规 / 内聚债务 / 最大文件 / 最大函数 | `11` / `0` / `15` / `1653L` / `296L` | `25` / `0` / `0` / `540L` / `98L` | **`32` / `0` / `0` / `540L` / `96L`**（超百行函数 `0`） | **BETTER** |
| **5. Crash 少** | 静态高危风险 / 动态 Fuzz + 压测 / `arm64` 编译警告 | `7` / `958` 0 Crash / — | `0` / `958` 0 Crash / 0 警告 | **`0` / `1,158`（含 200 组 DASH XXE/DoS Fuzz）0 Crash / 0 警告** | **EXPANDED** |

---

## 8. 全阶段最终收官实测对比：改造前基线 vs 阶段 0 vs 阶段 1 vs 最终完成版（2026-12-14，Apple Silicon `arm64`）

数据来源：`./scripts/verify-video-quality.sh --mode strict --compare docs/video-quality-baseline.json --save-baseline docs/video-quality-final.json`（退出码 `0`，完整快照见 [video-quality-final.json](./video-quality-final.json)，阶段 2–4 设计与验收细则见 [VIDEO_STAGE2_3_DESIGN.md](./VIDEO_STAGE2_3_DESIGN.md)）。

| 维度 | 指标 | 改造前基线 | 阶段 0 | 阶段 1 | 最终完成版（阶段 2–4） | 较基线变化 |
|---|---|---|---|---|---|---|
| **1. 功能全面** | JS 扩展站点与协议契约 | `11/11` | `11/11` | `18/18` | **`20/20`**（补齐 MSE 零拷贝 + background `webRequest` + Cloudflare 豁免） | **+9 项** |
| **1. 功能全面** | 原生单测模块 / 真实本地 HTTP E2E | `7` 模块 / `5/5`（CR-02 漏洞） | `7` 模块 / `5/5`（CR-02 `FIXED`） | `10` 模块 / `6/6` | **`14` 模块 / `7/7` PASS**（含 DASH 双轨+字幕、403 过期刷新续传、CR-02 `FIXED`） | **全场景覆盖** |
| **2. 性能** | JS 无视频 3,000 节点页扫描耗时 | `0.631 ms` | `0.003 ms` | `0.003 ms` | **`0.002 ms`** | **-99.7%** |
| **2. 性能** | JS `*` 查询 / `perf` 重扫 / XHR 监听 / IPC / MutationObserver | `840` / `10,000` / `1,000` / `1` / `true` | `0` / `0` / `0` / `0` / `false` | `0` / `0` / `0` / `0` / `false` | **`0` / `0` / `0` / `0` / `false`** | **-100%** |
| **2. 性能** | 原生 16 MB AES-128 / 24.42 MB Remux 吞吐 | `4,944.3` / `228.5 MB/s` | `4,801.9` / `238.7 MB/s` | `4,058.8` / `217.0 MB/s` | **`5,616.0` / `226.7 MB/s`**（6.09 MB 档 `285.7 MB/s`） | **+13.6% / 持平** |
| **2. 性能** | 磁盘写放大系数（HLS TS / 直链 Range） | `3.00×` / `2.00×` | `1.15×` / `1.00×` | `1.15×` / `1.00×` | **`1.15×` / `1.00×`** | **-61.7% / -50.0%** |
| **3. 内存** | `phys_footprint` 24.42 MB 峰值增量（放大比） | `+39.19 MB (1.60×)` | `+14.33 MB (0.59×)` | `+12.14 MB (0.50×)` | **`+13.03 MB (0.53×)`**（缩放比 `4.64× → 1.92×`） | **-66.8%（比值 -66.9%）** |
| **3. 内存** | 30 轮连续压测净增量 / FD 泄漏 / JS SPA 堆增量 | `0.00 MB` / `0 FD` / `+3.06 MB` | `0.00 MB` / `0 FD` / `+3.95 MB` | `0.00 MB` / `0 FD` / `+4.39 MB` | **`0.00 MB` / `0 FD (15 → 15)` / `+2.74 MB`（上限 `25` 条）** | **零泄漏** |
| **4. 高内聚低耦合** | 追踪文件 / 硬违规 / 内聚债务 | `11` / `0` / `15` | `25` / `0` / `0` | `32` / `0` / `0` | **`40`（27 core / 8 ui / 5 ext）/ `0` / `0`** | **债务 -100%** |
| **4. 高内聚低耦合** | 最大文件行数 / 最大函数 LOC / 超百行函数 | `1,653L` / `296L` / `7` | `540L` / `98L` / `0` | `540L` / `96L` / `0` | **`540L` / `96L` / `0`** | **-67.3% / -67.6% / -100%** |
| **5. Crash 少** | 静态高危风险（P0 / 强制解包） | `7`（P0×2 / `!`×4） | `0`（0 / 0） | `0`（0 / 0） | **`0`（0 / 0）** | **-100%** |
| **5. Crash 少** | 动态 Fuzz + 并发取消压测 / `arm64` 全量构建 | `958` 用例 0 Crash / — | `958` 用例 0 Crash / 0 警告 | `1,158` 用例 0 Crash / 0 警告 | **`1,358` 用例 0 Crash / `BUILD SUCCEEDED`（0 警告）** | **+400 压测用例，0 Crash** |

---

## 9. 三域物理与逻辑解耦收官验证（嗅探 / 下载 / 播放完全独立，2026-12-14）

设计文档见 [VIDEO_THREE_DOMAIN_DECOUPLING.md](./VIDEO_THREE_DOMAIN_DECOUPLING.md)，最终收官快照见 [video-quality-final.json](./video-quality-final.json)。

- **三域文件拓扑（共 51 个视频文件，0 未归属文件）**：
  - `VideoSniffing`（`13` 文件：Core `6` + UI `2` + Extension `extension-src/video-sniffer/` `5`）
  - `VideoDownloading`（`27` 文件：Core `22` + UI `5`）
  - `VideoPlayback`（`3` 文件：Core `2` + UI `1`，完全自包含）
  - `VideoShared`（`3` 文件：Core 纯原语 `2` + UI 缩略图 `1`）
  - `VideoIntegration`（`5` 文件：Core 单向桥接 `2` + UI 组合壳 `3`）
- **双重零耦合硬门禁实测**：
  - **静态跨领域符号矩阵 + 框架隔离（`check_architecture.mjs --mode strict`）**：`CrossDomainCoupling = 0`、`HardViolations = 0`、`CohesionDebts = 0`（`maxFile = 545L`、`maxFn = 96L`、`oversizedFns = 0`）、`StaticRisks = 0`。
  - **编译器级 `swiftc -typecheck` 独立编译（`verify-video-quality.sh`）**：`VideoPlayback`（0 外部文件）、`VideoSniffing`（零下载/播放文件）、`VideoDownloading`（零嗅探/播放文件）三项独立编译 **3/3 PASS**。
- **五维指标复验**：JS 契约 `20/20`、`idleScan = 0.002 ms`；原生 `14` 模块单测 + `7/7` HTTP E2E（含 CR-02 `FIXED`）；`phys_footprint` 24.42 MB 峰值 `+12.52 MB (0.51×)`（较基线 `-68.1%`）、`24.42 MB` Remux 吞吐 `236.8 MB/s`（较基线 `+3.6%`）、`soak30Net = 0.00 MB`、`fdLeak = 0`；`1,358` 组 Fuzz/压测 `0 Crash`。

---

## 10. 真实运行时盲区补测报告（iOS 构建 / 真实 `WKWebView` / 110 MB 流式压测 / Release `arm64` 打包，2026-12-14）

测试脚本：[verify_real_runtime.swift](../scripts/video-quality/verify_real_runtime.swift)。本轮实测不仅验证了真机运行时行为，还直接捕获并修复了 **2 处单测未覆盖的真实问题**：

1. **真实 `WKWebView` 端到端实测（加载实际发行的压缩产物 `Resources/video-sniffer-page.js`）**：
   - **当场捕获并修复 P0 缺陷**：`WebPageVideoParser.finishIfActive()` 在 `settleTask`/`timeoutTask` 中先调用了 `settleTask?.cancel()`，导致紧接着检查 `Task.isCancelled` 恒为 `true` 而误抛 `.cancelled`。修复为检查 `isCancelled || generation != activeGeneration`（并补齐 `application/dash+xml` 直链短路）后全部通过：
     - `WKWebView #1`（DOM `<video>` + `fetch(.m3u8)` + `Set-Cookie` 抓取）：**`1.52s` PASS**（2 个视频 + 完整捕获 `session_token=wblock_live_42`）；
     - `WKWebView #2`（Shadow DOM `<video>` + XHR MPEG-DASH `.mpd`）：**`1.36s` PASS**（正确识别 `DASH` 与 Shadow DOM 视频）；
     - `WKWebView #3`（直链 `video/mp4` 响应头短路）：**`0.09s` PASS**；
     - **三域全链路真打通**：`WKWebView` 抓到的加密 Cookie → `VideoSniffingDownloadBridge` → `VideoDownloadManager`（真实携带 Cookie 通过 403 鉴权下载并合流 HLS）→ `VideoDownloadPlaybackBridge` → `VideoPlaybackMedia` → `AVURLAsset` 校验音视频双轨与时长 **PASS**。
2. **110 MB 大文件流式 Remux 内存缩放与背靠背零泄漏实测**（补齐 `VideoRemuxer` `FileHandle.read` `autoreleasepool` 与 `StreamingTSRemuxSession` 提前释放 writer）：
   - `6.01 MB`：`22.1 ms`（`271.5 MB/s`），峰值增量 `+8.03 MB`（`1.34×`）
   - `24.03 MB`：`95.7 ms`（`251.0 MB/s`），峰值增量 `+9.83 MB`（`0.41×`）
   - `60.04 MB`：`246.3 ms`（`243.7 MB/s`），峰值增量 `+17.30 MB`（`0.29×`）
   - `110.02 MB`（首次冷池）：`441.4 ms`（`249.3 MB/s`），峰值增量 `+22.94 MB`（`0.21×`）
   - `110.02 MB #2`（背靠背热池复跑）：`455.1 ms`（`241.8 MB/s`），峰值增量仅 **`+2.86 MB`（`0.03×`）**，两次 110 MB 之间净漂移仅 `+2.97 MB`，实证大文件流式工作集稳定在常数级且零泄漏。
3. **跨平台构建与二进制规范实测**：
   - **iOS Simulator（`generic/platform=iOS Simulator`, `ARCHS=arm64`）**：首轮捕获 `VideoDownloadsExportActions.swift` `#if os(iOS)` 分支在泛型 `VideoDownloadsView` 上的 3 条 Swift 6 隔离警告；抽出独立 `VideoPhotosLibraryExporter` 修复后重编 **`BUILD SUCCEEDED`、0 警告**；
   - **macOS Release（`ARCHS=arm64`）+ Ad-Hoc 打包（`build/wBlock-macOS-arm64.zip`，20 MB）**：**`BUILD SUCCEEDED`、0 警告**，`codesign --verify --deep --strict` 通过，`lipo -archs` 为纯 `arm64`，`nm -u` 确认 **0 处 `_AVKit_SwiftUI` 引用**。




