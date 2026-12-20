//
//  VideoDASHDownloadEngine.swift
//  wBlockCoreService
//
//  Pure-Swift MPEG-DASH (.mpd) streaming download engine:
//  - Resolves VOD MPD manifests and picks Apple-native clear tracks via VideoEnginePlanner
//  - Streams initialization + ordered media segments directly into fMP4 track files
//  - Losslessly muxes video + audio via AVAssetExportPresetPassthrough
//  - Optionally downloads matching WebVTT subtitle tracks as sidecar `.vtt` files
//

import Foundation

internal enum VideoSubtitleHelper {
    /// Downloads a single WebVTT/SRT subtitle URL or concatenates segmented WebVTT cues
    /// into a clean `<baseName>.vtt` sidecar file alongside the downloaded video.
    static func saveSidecarSubtitle(
        session: URLSession,
        urls: [(url: URL, byteRange: M3U8ByteRange?)],
        headers: DownloadRequestHeaders,
        videosDir: URL,
        baseName: String
    ) async -> String? {
        guard !urls.isEmpty else { return nil }
        var combined = ""
        var wroteHeader = false

        for entry in urls {
            guard !Task.isCancelled else { return nil }
            guard let data = try? await VideoHTTPTransport.fetchDataWithRetry(
                session: session,
                url: entry.url,
                headers: headers,
                byteRange: entry.byteRange?.httpRangeHeaderValue,
                maxExpectedBytes: entry.byteRange?.length
            ),
                  let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
                continue
            }
            let normalized = text
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !normalized.isEmpty else { continue }

            if !wroteHeader {
                combined = normalized
                wroteHeader = true
            } else {
                let stripped = stripWebVTTHeader(normalized)
                if !stripped.isEmpty {
                    combined += "\n\n" + stripped
                }
            }
        }

        guard !combined.isEmpty else { return nil }
        let subFileName = "\(baseName).vtt"
        let subURL = videosDir.appendingPathComponent(subFileName)
        do {
            try Data(combined.utf8).write(to: subURL, options: .atomic)
            return subFileName
        } catch {
            return nil
        }
    }

    private static func stripWebVTTHeader(_ text: String) -> String {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var startIdx = 0
        if let first = lines.first, first.trimmingCharacters(in: .whitespaces).uppercased().hasPrefix("WEBVTT") {
            startIdx = 1
            while startIdx < lines.count {
                let l = lines[startIdx].trimmingCharacters(in: .whitespaces)
                if l.isEmpty || l.hasPrefix("X-TIMESTAMP-MAP") || l.hasPrefix("NOTE") {
                    startIdx += 1
                } else {
                    break
                }
            }
        }
        return lines[startIdx...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

internal enum VideoDASHDownloadEngine {
    static func executeDASHDownload(
        session: URLSession,
        url: URL,
        item: VideoDownloadItem,
        headers: DownloadRequestHeaders,
        tempDir: URL,
        videosDir: URL,
        concurrency: Int,
        onStatus: @escaping @Sendable (VideoDownloadStatus) async -> Void,
        onProgress: @escaping @Sendable (Double, Int64, Int64?, String) async -> Void
    ) async throws -> CompletedVideoDownloadResult {
        let manifest = try await fetchAndParseManifest(session: session, url: url, headers: headers)
        let videoRep = manifest.preferredVideoRepresentation(preferAppleNative: true)
        let audioRep = manifest.preferredAudioRepresentation(preferredLanguage: item.preferredAudioLanguage)
        guard videoRep != nil || audioRep != nil else {
            throw DASHParserError.emptyManifest
        }

        let workDir = tempDir.appendingPathComponent("dash_work", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

        let hasBoth = (videoRep != nil && audioRep != nil)
        var videoFileURL: URL?
        var audioFileURL: URL?

        if let videoRep {
            let outURL = workDir.appendingPathComponent("video.mp4")
            try await downloadRepresentation(
                session: session,
                rep: videoRep,
                outputURL: outURL,
                headers: headers,
                concurrency: concurrency,
                progressScale: hasBoth ? 0.80 : 1.0,
                progressOffset: 0.0,
                onProgress: onProgress
            )
            videoFileURL = outURL
        }

        if let audioRep {
            let outURL = workDir.appendingPathComponent("audio.m4a")
            try await downloadRepresentation(
                session: session,
                rep: audioRep,
                outputURL: outURL,
                headers: headers,
                concurrency: concurrency,
                progressScale: hasBoth ? 0.20 : 1.0,
                progressOffset: hasBoth ? 0.80 : 0.0,
                onProgress: onProgress
            )
            audioFileURL = outURL
        }

        let (finalSourceURL, finalExt) = try await muxTracksIfNeeded(
            videoFileURL: videoFileURL,
            audioFileURL: audioFileURL,
            workDir: workDir,
            onStatus: onStatus
        )

        let baseName = (item.fileName as NSString).deletingPathExtension
        let finalFileName = "\(baseName).\(finalExt)"
        let destinationURL = videosDir.appendingPathComponent(finalFileName)
        try? FileManager.default.removeItem(at: destinationURL)
        try FileManager.default.moveItem(at: finalSourceURL, to: destinationURL)

        let subtitleFileName = await downloadOptionalSubtitle(
            session: session,
            explicitSubtitleURL: item.subtitleURL,
            manifest: manifest,
            preferredLanguage: item.preferredAudioLanguage,
            headers: headers,
            videosDir: videosDir,
            baseName: baseName
        )

        let fileSize = (try? FileManager.default.attributesOfItem(atPath: destinationURL.path)[.size] as? Int64) ?? 0
        guard fileSize > 0 else { throw VideoDownloadEngineError.emptyResponse }
        let duration = await VideoRemuxer.extractDuration(from: destinationURL)
        return CompletedVideoDownloadResult(
            fileName: finalFileName,
            fileExtension: finalExt,
            fileSizeBytes: fileSize,
            durationSeconds: duration > 0 ? duration : manifest.mediaPresentationDuration,
            isHLS: false,
            streamKind: .dash,
            subtitleFileName: subtitleFileName
        )
    }

    private static func muxTracksIfNeeded(
        videoFileURL: URL?,
        audioFileURL: URL?,
        workDir: URL,
        onStatus: @escaping @Sendable (VideoDownloadStatus) async -> Void
    ) async throws -> (URL, String) {
        if let vURL = videoFileURL, let aURL = audioFileURL {
            await onStatus(.processing)
            let muxedURL = workDir.appendingPathComponent("muxed.mp4")
            try await VideoRemuxer.muxVideoAndAudio(videoURL: vURL, audioURL: aURL, outputURL: muxedURL)
            return (muxedURL, "mp4")
        }
        if let vURL = videoFileURL { return (vURL, "mp4") }
        if let aURL = audioFileURL { return (aURL, "m4a") }
        throw DASHParserError.emptyManifest
    }

    private static func fetchAndParseManifest(
        session: URLSession,
        url: URL,
        headers: DownloadRequestHeaders
    ) async throws -> DASHManifest {
        let req = VideoHTTPTransport.makeURLRequest(url: url, headers: headers)
        let (data, response) = try await session.data(for: req)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw VideoDownloadEngineError.httpStatus(http.statusCode)
        }
        let finalBaseURL = response.url ?? url
        return try DASHManifestParser.parse(data: data, baseURL: finalBaseURL)
    }

    /// Streams initialization + ordered media segments directly to `outputURL` using a bounded
    /// sliding window (O(1) memory, ~1.0x per-track disk write amplification).
    private static func downloadRepresentation(
        session: URLSession,
        rep: DASHRepresentation,
        outputURL: URL,
        headers: DownloadRequestHeaders,
        concurrency: Int,
        progressScale: Double,
        progressOffset: Double,
        onProgress: @escaping @Sendable (Double, Int64, Int64?, String) async -> Void
    ) async throws {
        try? FileManager.default.removeItem(at: outputURL)
        guard FileManager.default.createFile(atPath: outputURL.path, contents: nil) else {
            throw VideoRemuxError.fileIOFailed("Could not create DASH track output file.")
        }
        let handle = try FileHandle(forWritingTo: outputURL)
        defer { try? handle.close() }

        var downloadedBytes: Int64 = 0
        if let initURL = rep.initializationURL {
            let initData = try await VideoHTTPTransport.fetchDataWithRetry(
                session: session,
                url: initURL,
                headers: headers,
                byteRange: rep.initializationRange?.httpRangeHeaderValue,
                maxExpectedBytes: rep.initializationRange?.length
            )
            try handle.write(contentsOf: initData)
            downloadedBytes += Int64(initData.count)
        }

        let segments = rep.segments
        let totalSegments = segments.count
        let maxParallel = max(1, min(concurrency, VideoDownloadPreferences.maxConcurrency))
        let maxWindowAhead = max(maxParallel * 2, 4)
        let meter = DownloadProgressMeter()

        var readyByIndex: [Int: Data] = [:]
        var nextToWrite = 0
        var nextToSchedule = 0
        var inFlight = 0
        var completed = 0

        try await withThrowingTaskGroup(of: (Int, Data).self) { group in
            func scheduleAvailable() {
                while inFlight < maxParallel
                        && nextToSchedule < totalSegments
                        && (nextToSchedule - nextToWrite) < maxWindowAhead {
                    let seg = segments[nextToSchedule]
                    nextToSchedule += 1
                    inFlight += 1
                    group.addTask {
                        let bytes = try await VideoHTTPTransport.fetchDataWithRetry(
                            session: session,
                            url: seg.url,
                            headers: headers,
                            byteRange: seg.byteRange?.httpRangeHeaderValue,
                            maxExpectedBytes: seg.byteRange?.length
                        )
                        return (seg.index, bytes)
                    }
                }
            }

            scheduleAvailable()

            while let (idx, segBytes) = try await group.next() {
                inFlight -= 1
                try Task.checkCancellation()
                completed += 1
                downloadedBytes += Int64(segBytes.count)
                readyByIndex[idx] = segBytes

                while let ordered = readyByIndex.removeValue(forKey: nextToWrite) {
                    try handle.write(contentsOf: ordered)
                    nextToWrite += 1
                }

                let tick = await meter.record(bytes: Int64(segBytes.count))
                if tick.shouldEmit || completed == totalSegments {
                    let frac = progressOffset + progressScale * (Double(completed) / Double(max(1, totalSegments)))
                    await onProgress(frac, downloadedBytes, nil, tick.speedText)
                }
                scheduleAvailable()
            }
        }
    }

    private static func downloadOptionalSubtitle(
        session: URLSession,
        explicitSubtitleURL: String?,
        manifest: DASHManifest,
        preferredLanguage: String?,
        headers: DownloadRequestHeaders,
        videosDir: URL,
        baseName: String
    ) async -> String? {
        if let raw = explicitSubtitleURL, let subURL = URL(string: raw) {
            return await VideoSubtitleHelper.saveSidecarSubtitle(
                session: session,
                urls: [(subURL, nil)],
                headers: headers,
                videosDir: videosDir,
                baseName: baseName
            )
        }
        guard let subRep = manifest.preferredSubtitleRepresentation(preferredLanguage: preferredLanguage) else {
            return nil
        }
        let entries = subRep.segments.map { ($0.url, $0.byteRange) }
        return await VideoSubtitleHelper.saveSidecarSubtitle(
            session: session,
            urls: entries,
            headers: headers,
            videosDir: videosDir,
            baseName: baseName
        )
    }
}
