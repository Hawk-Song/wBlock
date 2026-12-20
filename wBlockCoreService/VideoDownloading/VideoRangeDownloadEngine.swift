//
//  VideoRangeDownloadEngine.swift
//  wBlockCoreService
//
//  Concurrent HTTP Range file downloader using a single preallocated output file
//  and lock-free POSIX `pwrite` at exact byte offsets (1.0x disk write amplification,
//  zero temp chunk concatenation) with JSON bitmap checkpoint resume and automatic
//  fallback to streaming download when a server ignores HTTP Range (CR-02).
//

import Darwin
import Foundation

internal struct VideoRangeDownloadEngine {
    private struct RangeCheckpoint: Codable {
        let totalBytes: Int64
        let chunkSize: Int64
        var completedIndices: Set<Int>
    }

    private struct ChunkSpec: Sendable {
        let index: Int
        let start: Int64
        let end: Int64
        var length: Int64 { end - start + 1 }
    }

    static func adaptiveChunkSize(for totalBytes: Int64) -> Int64 {
        if totalBytes >= 128 * 1024 * 1024 { return 4 * 1024 * 1024 }
        if totalBytes >= 32 * 1024 * 1024 { return 2 * 1024 * 1024 }
        return 1024 * 1024
    }

    static func downloadDirect(
        session: URLSession,
        url: URL,
        item: VideoDownloadItem,
        headers: DownloadRequestHeaders,
        headInfo: (contentLength: Int64?, acceptsRanges: Bool, contentType: String?),
        tempDir: URL,
        videosDir: URL,
        concurrency: Int,
        onStatus: @escaping @Sendable (VideoDownloadStatus) async -> Void,
        onProgress: @escaping @Sendable (Double, Int64, Int64?, String) async -> Void
    ) async throws -> CompletedVideoDownloadResult {
        let fm = FileManager.default
        let hasAudio = (item.audioURL.flatMap(URL.init(string:)) != nil)
        let videoScale = hasAudio ? 0.85 : 1.0
        let videoExt = inferredExtension(from: item.downloadURL, isHLS: false)
        let videoTempFile = tempDir.appendingPathComponent("video.\(videoExt)")

        let detectedManifest = try await downloadVideoTrack(
            session: session, url: url, outputURL: videoTempFile, tempDir: tempDir,
            headers: headers, headInfo: headInfo, concurrency: concurrency,
            progressScale: videoScale, onProgress: onProgress
        )
        switch detectedManifest {
        case .hls:
            try? fm.removeItem(at: videoTempFile)
            return try await VideoHLSDownloadEngine.executeHLSDownload(
                session: session, url: url, item: item, headers: headers,
                tempDir: tempDir, videosDir: videosDir, concurrency: concurrency,
                onStatus: onStatus, onProgress: onProgress
            )
        case .dash:
            try? fm.removeItem(at: videoTempFile)
            return try await VideoDASHDownloadEngine.executeDASHDownload(
                session: session, url: url, item: item, headers: headers,
                tempDir: tempDir, videosDir: videosDir, concurrency: concurrency,
                onStatus: onStatus, onProgress: onProgress
            )
        case .none:
            break
        }

        let (finalSourceURL, finalExt) = try await muxOptionalAudio(
            session: session, item: item, videoTempFile: videoTempFile, videoExt: videoExt,
            tempDir: tempDir, headers: headers, onStatus: onStatus, onProgress: onProgress
        )

        let baseName = (item.fileName as NSString).deletingPathExtension
        let finalFileName = "\(baseName).\(finalExt)"
        let destinationURL = videosDir.appendingPathComponent(finalFileName)
        try? fm.removeItem(at: destinationURL)
        try fm.moveItem(at: finalSourceURL, to: destinationURL)

        var subtitleFileName: String?
        if let rawSub = item.subtitleURL, let subURL = URL(string: rawSub) {
            subtitleFileName = await VideoSubtitleHelper.saveSidecarSubtitle(
                session: session, urls: [(subURL, nil)], headers: headers, videosDir: videosDir, baseName: baseName
            )
        }

        let fileSize = (try? fm.attributesOfItem(atPath: destinationURL.path)[.size] as? Int64) ?? 0
        guard fileSize > 0 else { throw VideoDownloadEngineError.emptyResponse }
        let duration = await VideoRemuxer.extractDuration(from: destinationURL)
        return CompletedVideoDownloadResult(
            fileName: finalFileName, fileExtension: finalExt,
            fileSizeBytes: fileSize, durationSeconds: duration, isHLS: false,
            streamKind: .progressive, subtitleFileName: subtitleFileName
        )
    }

    private static func downloadVideoTrack(
        session: URLSession,
        url: URL,
        outputURL: URL,
        tempDir: URL,
        headers: DownloadRequestHeaders,
        headInfo: (contentLength: Int64?, acceptsRanges: Bool, contentType: String?),
        concurrency: Int,
        progressScale: Double,
        onProgress: @escaping @Sendable (Double, Int64, Int64?, String) async -> Void
    ) async throws -> StreamingDetectedManifest {
        if headInfo.acceptsRanges, let totalBytes = headInfo.contentLength, totalBytes >= 4 * 1024 * 1024 {
            do {
                try await downloadRangedPreallocated(
                    session: session, url: url, totalBytes: totalBytes,
                    outputURL: outputURL, checkpointURL: tempDir.appendingPathComponent("range_state.json"),
                    headers: headers, concurrency: min(concurrency, 6),
                    progressScale: progressScale, progressOffset: 0.0, onProgress: onProgress
                )
                return .none
            } catch VideoDownloadEngineError.rangeNotHonored {
                // Server ignored Range (returned 200 OK): clean preallocated file and fall back safely to streaming.
                try? FileManager.default.removeItem(at: outputURL)
                try? FileManager.default.removeItem(at: tempDir.appendingPathComponent("range_state.json"))
            }
        }
        return try await downloadStreamingFile(
            url: url, outputURL: outputURL, headers: headers,
            expectedBytes: headInfo.contentLength,
            progressScale: progressScale, progressOffset: 0.0, onProgress: onProgress
        )
    }

    private static func muxOptionalAudio(
        session: URLSession,
        item: VideoDownloadItem,
        videoTempFile: URL,
        videoExt: String,
        tempDir: URL,
        headers: DownloadRequestHeaders,
        onStatus: @escaping @Sendable (VideoDownloadStatus) async -> Void,
        onProgress: @escaping @Sendable (Double, Int64, Int64?, String) async -> Void
    ) async throws -> (URL, String) {
        guard let rawAudio = item.audioURL, let audioURL = URL(string: rawAudio) else {
            return (videoTempFile, videoExt)
        }
        let audioExt = inferredExtension(from: rawAudio, isHLS: false)
        let audioTempFile = tempDir.appendingPathComponent("audio.\(audioExt)")
        let audioHead = await VideoHTTPTransport.probeHead(session: session, url: audioURL, headers: headers)
        _ = try await downloadStreamingFile(
            url: audioURL, outputURL: audioTempFile, headers: headers,
            expectedBytes: audioHead.contentLength,
            progressScale: 0.15, progressOffset: 0.85, onProgress: onProgress
        )
        await onStatus(.processing)
        let muxedURL = tempDir.appendingPathComponent("muxed.mp4")
        try await VideoRemuxer.muxVideoAndAudio(videoURL: videoTempFile, audioURL: audioTempFile, outputURL: muxedURL)
        return (muxedURL, "mp4")
    }

    /// Writes concurrent HTTP 206 chunks directly to their final offsets via POSIX `pwrite`
    /// inside a single preallocated file (1.0x disk write amplification).
    private static func downloadRangedPreallocated(
        session: URLSession,
        url: URL,
        totalBytes: Int64,
        outputURL: URL,
        checkpointURL: URL,
        headers: DownloadRequestHeaders,
        concurrency: Int,
        progressScale: Double,
        progressOffset: Double,
        onProgress: @escaping @Sendable (Double, Int64, Int64?, String) async -> Void
    ) async throws {
        let chunkSize = adaptiveChunkSize(for: totalBytes)
        let specs = buildChunks(totalBytes: totalBytes, chunkSize: chunkSize)
        var checkpoint = loadOrCreateCheckpoint(
            checkpointURL: checkpointURL, outputURL: outputURL,
            totalBytes: totalBytes, chunkSize: chunkSize
        )

        let fd = try openAndPreallocate(outputURL: outputURL, totalBytes: totalBytes)
        defer { Darwin.close(fd) }

        var downloadedBytes: Int64 = 0
        var pending: [ChunkSpec] = []
        for s in specs {
            if checkpoint.completedIndices.contains(s.index) {
                downloadedBytes += s.length
            } else {
                pending.append(s)
            }
        }
        if downloadedBytes > 0 {
            await onProgress(progressOffset + progressScale * (Double(downloadedBytes) / Double(totalBytes)), downloadedBytes, totalBytes, "")
        }

        let meter = DownloadProgressMeter()
        let maxParallel = max(1, concurrency)

        try await withThrowingTaskGroup(of: (Int, Int64).self) { group in
            var cursor = 0
            func scheduleNext() {
                guard cursor < pending.count else { return }
                let chunk = pending[cursor]
                cursor += 1
                group.addTask {
                    let data = try await VideoHTTPTransport.fetchDataWithRetry(
                        session: session, url: url, headers: headers,
                        byteRange: "bytes=\(chunk.start)-\(chunk.end)",
                        maxExpectedBytes: chunk.length
                    )
                    guard Int64(data.count) == chunk.length else {
                        throw VideoDownloadEngineError.rangeNotHonored(206)
                    }
                    try Self.pwriteAll(fd: fd, data: data, offset: off_t(chunk.start))
                    return (chunk.index, Int64(data.count))
                }
            }

            for _ in 0..<min(maxParallel, pending.count) { scheduleNext() }

            var unsavedCount = 0
            while let (idx, bytes) = try await group.next() {
                try Task.checkCancellation()
                checkpoint.completedIndices.insert(idx)
                unsavedCount += 1
                if unsavedCount >= 4 {
                    saveCheckpoint(checkpoint, to: checkpointURL)
                    unsavedCount = 0
                }
                downloadedBytes += bytes
                let tick = await meter.record(bytes: bytes)
                if tick.shouldEmit || downloadedBytes >= totalBytes {
                    let frac = progressOffset + progressScale * min(1.0, Double(downloadedBytes) / Double(totalBytes))
                    await onProgress(frac, downloadedBytes, totalBytes, tick.speedText)
                }
                scheduleNext()
            }
        }

        try? FileManager.default.removeItem(at: checkpointURL)
    }

    private static func buildChunks(totalBytes: Int64, chunkSize: Int64) -> [ChunkSpec] {
        var specs: [ChunkSpec] = []
        var offset: Int64 = 0
        var index = 0
        while offset < totalBytes {
            let end = min(offset + chunkSize - 1, totalBytes - 1)
            specs.append(ChunkSpec(index: index, start: offset, end: end))
            offset = end + 1
            index += 1
        }
        return specs
    }

    private static func loadOrCreateCheckpoint(
        checkpointURL: URL,
        outputURL: URL,
        totalBytes: Int64,
        chunkSize: Int64
    ) -> RangeCheckpoint {
        let fm = FileManager.default
        if fm.fileExists(atPath: outputURL.path),
           let attrs = try? fm.attributesOfItem(atPath: outputURL.path),
           let size = attrs[.size] as? Int64, size == totalBytes,
           let data = try? Data(contentsOf: checkpointURL),
           let loaded = try? JSONDecoder().decode(RangeCheckpoint.self, from: data),
           loaded.totalBytes == totalBytes, loaded.chunkSize == chunkSize {
            return loaded
        }
        return RangeCheckpoint(totalBytes: totalBytes, chunkSize: chunkSize, completedIndices: [])
    }

    private static func saveCheckpoint(_ cp: RangeCheckpoint, to url: URL) {
        if let data = try? JSONEncoder().encode(cp) {
            try? data.write(to: url, options: .atomic)
        }
    }

    private static func openAndPreallocate(outputURL: URL, totalBytes: Int64) throws -> Int32 {
        let fd = Darwin.open(outputURL.path, O_RDWR | O_CREAT, S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH)
        guard fd >= 0 else {
            throw VideoRemuxError.fileIOFailed("open failed (errno \(errno))")
        }
        if Darwin.ftruncate(fd, off_t(totalBytes)) != 0 {
            let err = errno
            Darwin.close(fd)
            throw VideoRemuxError.fileIOFailed("ftruncate failed (errno \(err))")
        }
        return fd
    }

    private static func pwriteAll(fd: Int32, data: Data, offset: off_t) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            var written = 0
            while written < data.count {
                let n = Darwin.pwrite(fd, base + written, data.count - written, offset + off_t(written))
                if n < 0 {
                    if errno == EINTR { continue }
                    throw VideoRemuxError.fileIOFailed("pwrite failed (errno \(errno))")
                }
                written += n
            }
        }
    }

    static func downloadStreamingFile(
        url: URL,
        outputURL: URL,
        headers: DownloadRequestHeaders,
        expectedBytes: Int64?,
        progressScale: Double,
        progressOffset: Double,
        onProgress: @escaping @Sendable (Double, Int64, Int64?, String) async -> Void
    ) async throws -> StreamingDetectedManifest {
        let existingSize: Int64 = (try? FileManager.default.attributesOfItem(atPath: outputURL.path)[.size] as? Int64) ?? 0
        let rangeHeader = existingSize > 0 ? "bytes=\(existingSize)-" : nil
        let req = VideoHTTPTransport.makeURLRequest(url: url, headers: headers, byteRange: rangeHeader)
        return try await ChunkedStreamingDownloader.download(
            request: req, outputURL: outputURL, existingSize: existingSize,
            expectedBytes: expectedBytes, progressScale: progressScale,
            progressOffset: progressOffset, onProgress: onProgress
        )
    }

    static func inferredExtension(from rawURL: String, isHLS: Bool) -> String {
        if isHLS { return "mp4" }
        if let ext = URL(string: rawURL)?.pathExtension.lowercased(),
           ["mp4", "m4v", "mov", "webm", "ts", "mkv"].contains(ext) {
            return ext
        }
        return "mp4"
    }
}
