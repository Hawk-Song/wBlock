# wBlock 视频嗅探与下载：演进方案评估（功能全面 × 性能更优）

> **日期**：2026-12-13  
> **输入**：[VIDEO_SNIFFER_COMPARISON.md](./VIDEO_SNIFFER_COMPARISON.md)（第 5 节“推荐演进路线”）+ 当前 `feat/video-downloader` 源码复核  
> **结论先行**：对比文档的方向基本正确，但它**只回答了“补什么功能”，没有回答“性能瓶颈在哪”**，且有三处优先级/方案需要修正。建议按“先修性能地基 → 统一媒体模型 → 再扩功能”的顺序演进。

---

## 1. 对原路线的判断

| 原路线条目 | 判断 | 理由 |
|---|---|---|
| 阶段一·新增 DASH（`.mpd`） | ✅ 保留，但后移到“统一媒体模型”之后 | DASH 本质是“多轨 + 分段 fMP4”，若没有统一的轨道/分段模型，会再造一条平行于 HLS 的下载管线。 |
| 阶段一·MSE 录制兜底 | ⚠️ **降级并拆分** | 复制 `appendBuffer` 字节会让 WebContent 进程内存随视频时长线性增长，iOS 上极易被 jetsam 杀掉，且扩展消息有体积上限。应先做**“MSE 识别模式”**（只关联 SourceBuffer 与其前序网络请求，定位真实分段 URL，零字节拷贝），字节录制仅作为手动、限长、分块落盘的最后手段。 |
| 阶段一·Safari 18.4+ `webRequest` | ⚠️ **降为低优先级** | 现有 `fetch`/`XHR`/Performance 三路已覆盖大部分请求；`webRequest` 增量收益主要是原生 `<video src>` 与 Worker 请求，而它会额外唤醒非持久化 background（iOS 上有能耗代价）。 |
| 阶段一·`URLSessionConfiguration.background` | ❌ **方案需修正** | 后台会话只支持 download/upload task、由系统自主调度，**对 HLS 成百上千个小分片吞吐极差**并有重启限流。应分流：直链 MP4 走后台 `downloadTask`；iOS 上 HLS 改用 `AVAssetDownloadURLSession`（系统托管、可后台、原生处理 AES-128），完成后 passthrough 导出 MP4。 |
| 阶段二·YouTubeKit / YouTube.js | ✅ 保留，形式改为“可插拔提取器” | YouTube 是持续对抗，任何单一实现都会失效；需要多提取器按序降级。 |
| 阶段二·Cobalt 自定义端点 | ✅ 保留，放到最后 | 有隐私与可用性外部依赖，只做可选项、默认关闭。 |
| 阶段三·macOS 外部引擎（yt-dlp / N_m3u8DL-RE） | ✅ 保留 | 是 VP9/AV1/>1080p、复杂站点的唯一现实上限方案；作为可选 provider 接入统一模型即可。 |
| **缺失**：性能地基 | ❗ **新增为最高优先级** | 见第 2 节，当前实现存在可量化的 CPU、内存与 IO 浪费。 |

---

## 2. 当前实现的性能瓶颈（源码复核）

### 2.1 嗅探侧（每个页面、每个 frame 都在付费）

| # | 问题 | 位置 | 影响 |
|---|---|---|---|
| S1 | **页面 hook 靠“内容脚本 → background → `executeScript(MAIN)`”往返注入**，每个 frame 一次 IPC | `video-sniffer.js` `requestPageHookInjection`；`background.js` `wblock:sniffer:injectPageHook` | ① 唤醒非持久 background；② 注入晚于 `document_start`，页面早期 `fetch`/`XHR` 与对原生 `fetch` 的缓存引用会漏抓（存在竞态窗口）。 |
| S2 | 对 `document.documentElement` 做 `subtree + attributes` 的 `MutationObserver` | `video-sniffer-page.js` `startObserver` | 重 DOM 站点（信息流、SPA）持续触发回调。 |
| S3 | 每次扫描遍历最多 2500 节点找 Shadow Root，且**一次快照遍历两遍**（`scanDOMVideos` + 查找 `firstVideoEl`）；隔离世界 `scanIsolatedDOMVideos` 又遍历一遍 | `collectMediaElements` / `collectShadowVideos` | 无视频页面也在付出 O(N) 遍历。 |
| S4 | 每次扫描重新遍历全部 `performance.getEntriesByType('resource')` | `collectPerformanceResources` | 长会话页面条目数上千，重复 O(N)。 |
| S5 | 每个 `XMLHttpRequest` 都挂 `readystatechange` 监听；YouTube/B站 响应最多 4 MB `JSON.parse` | XHR hook | 全站点所有 XHR 都有额外开销。 |
| S6 | 每次发布用 `JSON.stringify(全量列表)` 做 digest；无封面时用 canvas 抓帧 `toDataURL` | `publishVideos` / `captureVideoFramePoster` | 主线程序列化与图像编码开销。 |

### 2.2 下载与封装侧

| # | 问题 | 位置 | 影响 |
|---|---|---|---|
| D1 | **MPEG-TS 解复用把整个文件的全部样本物化到内存**（`videoSamples`/`audioSamples` 数组 + 每个 NALU 拷贝成 `Data`） | `VideoRemuxer.swift` `MPEGTSDemuxer.demux` | 1–2 GB 视频峰值内存≈文件大小数倍，iOS 必然 OOM。 |
| D2 | HLS：分片落盘 → **整体拼接 `combined.ts`** → 再 remux 输出 | `downloadAndPackageMediaPlaylist` | 磁盘写入约 3× 文件大小、需要 3× 剩余空间、耗时翻倍。 |
| D3 | 直链 Range：1 MB 分块各自落盘 → 再拼接 | `downloadRangedFile` | 同样 2× 写入；且 1 MB 分块对大文件请求数过多。 |
| D4 | 音视频合流 passthrough 失败时回退 `AVAssetExportPresetHighestQuality` | `muxVideoAndAudio` | **静默全量重编码**：极慢、耗电、发热、画质损失。 |
| D5 | 固定并发、无按主机自适应、无 403/过期 URL 刷新 | `VideoDownloadManager` | googlevideo / B站 链接有时效与 Referer 校验，长任务中途 403 只能失败。 |

---

## 3. 目标架构：统一媒体模型 + 引擎规划器

“功能全面”的关键不是堆提取逻辑，而是让每个新能力都插进同一套模型，避免 HLS、DASH、YouTube、MSE、外部引擎各自一条管线。

```mermaid
flowchart LR
  subgraph Detect["探测层（扩展 / WKWebView）"]
    A1["网络 hook ring buffer"]
    A2["媒体元素注册"]
    A3["站点提取器"]
    A4["MSE 识别"]
  end
  subgraph Resolve["解析层（原生，可插拔 Provider）"]
    B1["页面原生结果"]
    B2["YouTubeKit"]
    B3["yt-dlp（macOS 可选）"]
    B4["Cobalt（可选）"]
  end
  M["MediaDescriptor<br/>轨道 / 编解码 / 分段 / 请求头 / 过期时间 / 来源页"]
  P["EnginePlanner<br/>按平台与编解码选择引擎"]
  subgraph Engines["执行层"]
    E1["Progressive 并发 Range"]
    E2["HLS 流式分片 + 增量封装"]
    E3["DASH 分段 fMP4"]
    E4["AVAssetDownloadURLSession（iOS 后台 HLS）"]
    E5["外部引擎（macOS）"]
  end
  Detect --> M
  Resolve --> M
  M --> P --> Engines
```

### 3.1 `MediaDescriptor`（替代当前扁平的 `downloadUrl/audioUrl/qualityList`）

- `kind`：`progressive | hls | dash | mseIdentified | external`
- `tracks[]`：`{ role: video|audio|subtitle, url/manifest, codec (avc1/hvc1/av01/vp09/mp4a/opus), width, height, bitrate, segments? }`
- `requestContext`：`referer / origin / userAgent / cookie / expiresAt`
- `sourcePageURL`：用于 **403/过期时自动重新解析刷新 URL**（复用 `WebPageVideoParser`）

### 3.2 `EnginePlanner` 规则（性能来自“选对路径”，而不是事后补救）

1. **编解码优先 Apple 原生**：同画质优先 `avc1/hvc1 + mp4a` → 永远 passthrough，**禁止静默重编码**（修复 D4）。
2. VP9/AV1/Opus 或 >1080p 仅有非原生编码时：macOS 有外部引擎 → 交给外部引擎；否则在 UI 标注“需外部引擎/最高可下载画质”，而不是转码。
3. iOS + HLS + 用户切后台 → `AVAssetDownloadURLSession`；前台 → 自研高并发引擎（更快）。
4. 直链大文件 → 预分配文件 + 按偏移写入的并发 Range；后台时转系统 `downloadTask`。

---

## 4. 修订后的演进路线

### 阶段 0：可度量 + 性能地基（低风险、全平台立即受益）

**先建度量，否则“性能更好”无法验收**：扩展 `scripts/test_video_sniffer.mjs` 与 `scripts/test_video_downloader.swift`，增加站点夹具回归集与基准（探测命中率、首次探测耗时、无视频页面的脚本 CPU 时间、remux 峰值内存、磁盘写放大倍数）。

嗅探侧：
- **S1**：能力探测后改为 `scripting.registerContentScripts({ world: "MAIN", runAt: "document_start" })` 静态注册页面 hook；不支持的 Safari 版本保留现有往返注入作为降级。消除每 frame 的 background 往返与早期请求漏抓。
- **“常驻轻量 + 按需重扫”**：常驻部分只做 URL 级别记录（`fetch`/`XHR` 先用廉价正则预筛 URL，命中才挂监听/克隆响应），写入定长 ring buffer；Shadow DOM 遍历、站点提取、抓帧封面**仅在 Popup 打开、长按、或媒体元素首次 `play/loadedmetadata` 时执行**（S3、S5、S6）。
- **S2**：用 hook `HTMLMediaElement.prototype` 的 `src` setter / `load` / `play` 注册媒体元素（天然覆盖 Shadow DOM）替代全文档 `subtree` 观察。
- **S4**：改用 `PerformanceObserver({ type: "resource", buffered: true })` 增量消费。
- digest 改为按条目 key 的增量集合比较。

下载侧：
- **D1 + D2**：TS 改为**逐分片流式解复用 → 直接 append 到 `AVAssetWriter`**，不再生成 `combined.ts`、不再全量物化样本；fMP4 分片直接顺序写入最终文件。目标：峰值内存与文件大小无关、磁盘写入≈1×。
- **D3**：预分配目标文件，分块用 `FileHandle` 定位写入（或 `pwrite`），分块大小随文件体积自适应（如 4–16 MB）；取消拼接步骤。
- **D4**：移除 `HighestQuality` 回退，失败时报明确错误并由规划器换路径。
- **D5**：按主机自适应并发（遇 429/403 降速、吞吐稳定时提速）+ 指数退避；403 时用 `sourcePageURL` 重新解析刷新链接后续传。

### 阶段 1：统一媒体模型 + 格式补全

- 落地 `MediaDescriptor` 与 `EnginePlanner`（扩展消息与 `VideoDownloadModels.swift` 同步升级，保留旧字段兼容解析）。
- **DASH**：纯 Swift `.mpd` 解析（`SegmentTemplate` / `SegmentList` / `SegmentBase+sidx`），视频/音频轨分别“init + 分段”顺序写成 fMP4，再用现有 `AVMutableComposition` passthrough 合流——**H.264/HEVC/AAC 的 DASH 无需 FFmpeg**。
- 嗅探侧补充 `.mpd` 识别与轨道列表上报。

### 阶段 2：复杂站点与后台能力

- **可插拔提取器**：`VideoExtractor` 协议，按序降级：页面原生结果（播放器已解决签名/PO Token，最可靠） → `alexeichhorn/YouTubeKit`（SPM、MIT） → macOS 外部引擎。提取结果带 `expiresAt` 缓存。
- **iOS 后台 HLS**：接入 `AVAssetDownloadURLSession`（通过 `AVURLAssetHTTPCookiesKey` 传 Cookie；自定义 Referer 头需验证可用性），完成后 passthrough 导出 MP4；直链走后台 `downloadTask`。
- **MSE 识别模式**：hook `addSourceBuffer` 记录 MIME/codec，关联其后紧邻的网络分段请求，反推真实分段 URL/清单，转为 `MediaDescriptor`。

### 阶段 3：上限扩展（全部可选、默认关闭）

- macOS 外部引擎桥接：探测 `yt-dlp`（+ `deno`）、`ffmpeg`、`N_m3u8DL-RE` 或用户自定义路径，透传 Safari Cookie；覆盖 VP9/AV1/>1080p 与长尾站点。
- MSE **字节录制**模式：手动触发、限时长/限体积、分块经 native messaging 落盘。
- 用户自填 Cobalt 端点。
- Safari 18.4+ 只读 `webRequest` 作为补充探测源（能力探测启用）。

---

## 5. 验收标准

| 维度 | 指标 | 目标 |
|---|---|---|
| 嗅探开销 | 无视频页面上嗅探脚本主线程耗时 | 相比当前下降 ≥ 80%；不再有每 frame 的 background 往返 |
| 探测覆盖 | 站点夹具回归集命中率 | 不低于当前；新增 DASH、MSE 识别用例全部通过 |
| 内存 | 2 GB TS-HLS 封装峰值内存 | 与文件大小无关（< 200 MB） |
| IO | 磁盘写放大 | HLS/直链均 ≈ 1×（当前 2–3×） |
| 画质/能耗 | 静默重编码次数 | 0 |
| 稳定性 | 长任务链接过期 | 自动刷新后续传，而非失败 |
| 合规 | macOS 构建 | 仍仅 `arm64`；部署目标 `macOS 12.3 / iOS 15.4` 零可用性警告（新 API 均做 `#available` 降级） |

---

## 6. 风险与约束

- **YouTube 持续对抗**：任何内置提取都会周期性失效；通过多提取器降级 + 页面原生结果优先来降低维护压力，不承诺 100%。
- **许可证**：`cat-catch` 为 GPL-3.0，只借鉴思路、独立实现；`YouTubeKit` / `N_m3u8DL-RE` 为 MIT；外部引擎不随包分发，由用户自行安装。
- **平台 API 可用性**：`registerContentScripts` 的 `world: "MAIN"`、`webRequest`、`AVAssetDownloadURLSession` 的请求头行为需在目标 Safari/iOS 版本实测，全部保留降级路径。
- **DRM**：FairPlay/Widevine 保护内容不在范围内。
