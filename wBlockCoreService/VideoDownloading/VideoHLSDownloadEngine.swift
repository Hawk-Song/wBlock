//
//  VideoHLSDownloadEngine.swift
//  wBlockCoreService
//
//  Streaming HLS (.m3u8) download engine with bounded concurrency, AES-128-CBC
//  decryption, and ordered in-flight packaging directly into fMP4 or streaming
//  MPEG-TS -> AVAssetWriter MP4 (eliminating combined.ts and 3x write amplification).
//

import Foundation

internal struct CompletedVideoDownloadResult: Sendable {
    let fileName: String
    let fileExtension: String
    let fileSizeBytes: Int64
    let durationSeconds: Double
    let isHLS: Bool
    let streamKind: MediaStreamKind
    let subtitleFileName: String?

    init(
        fileName: String,
        fileExtension: String,
        fileSizeBytes: Int64,
        durationSeconds: Double,
        isHLS: Bool,
        streamKind: MediaStreamKind? = nil,
        subtitleFileName: String? = nil
    ) {
        self.fileName = fileName
        self.fileExtension = fileExtension
        self.fileSizeBytes = fileSizeBytes
        self.durationSeconds = durationSeconds
        self.isHLS = isHLS
        self.streamKind = streamKind ?? (isHLS ? .hls : .progressive)
        self.subtitleFileName = subtitleFileName
    }
}

private actor HLSKeyCache {
    private var keys: [URL: Data] = [:]
    func get(_ url: URL) -> Data? { keys[url] }
    func set(_ data: Data, for url: URL) { keys[url] = data }
}

internal enum VideoHLSDownloadEngine {
    static func executeHLSDownload(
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
        let (playlist, separateAudioPlaylistURL, matchedSubtitleURL) = try await resolveMediaPlaylist(
            session: session,
            url: url,
            headers: headers,
            preferredAudioLanguage: item.preferredAudioLanguage
        )

        let videoOut = try await downloadAndStreamPackagePlaylist(
            session: session,
            playlist: playlist,
            workDir: tempDir.appendingPathComponent("video_hls", isDirectory: true),
            headers: headers,
            concurrency: concurrency,
            progressScale: separateAudioPlaylistURL == nil ? 1.0 : 0.85,
            progressOffset: 0.0,
            onStatus: onStatus,
            onProgress: onProgress
        )

        var finalLocalURL = videoOut.url
        var finalExt = videoOut.fileExtension

        if let audioPlaylistURL = separateAudioPlaylistURL {
            do {
                let (audioPlaylist, _, _) = try await resolveMediaPlaylist(
                    session: session,
                    url: audioPlaylistURL,
                    headers: headers,
                    preferredAudioLanguage: item.preferredAudioLanguage
                )
                let audioOut = try await downloadAndStreamPackagePlaylist(
                    session: session,
                    playlist: audioPlaylist,
                    workDir: tempDir.appendingPathComponent("audio_hls", isDirectory: true),
                    headers: headers,
                    concurrency: concurrency,
                    progressScale: 0.15,
                    progressOffset: 0.85,
                    onStatus: onStatus,
                    onProgress: onProgress
                )
                await onStatus(.processing)
                let muxedURL = tempDir.appendingPathComponent("muxed.mp4")
                try await VideoRemuxer.muxVideoAndAudio(
                    videoURL: videoOut.url, audioURL: audioOut.url, outputURL: muxedURL
                )
                finalLocalURL = muxedURL
                finalExt = "mp4"
            } catch {
                // Keep video track if auxiliary audio rendition fails.
            }
        }

        let baseName = (item.fileName as NSString).deletingPathExtension
        let finalFileName = "\(baseName).\(finalExt)"
        let destinationURL = videosDir.appendingPathComponent(finalFileName)
        try? FileManager.default.removeItem(at: destinationURL)
        try FileManager.default.moveItem(at: finalLocalURL, to: destinationURL)

        let subtitleFileName = await downloadOptionalHLSSubtitle(
            session: session,
            explicitSubtitleURL: item.subtitleURL,
            matchedSubtitlePlaylistURL: matchedSubtitleURL,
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
            durationSeconds: duration > 0 ? duration : playlist.totalDuration,
            isHLS: true,
            streamKind: .hls,
            subtitleFileName: subtitleFileName
        )
    }

    static func resolveMediaPlaylist(
        session: URLSession,
        url: URL,
        headers: DownloadRequestHeaders,
        preferredAudioLanguage: String? = nil
    ) async throws -> (M3U8MediaPlaylist, URL?, URL?) {
        let req = VideoHTTPTransport.makeURLRequest(url: url, headers: headers)
        let (data, response) = try await session.data(for: req)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw VideoDownloadEngineError.httpStatus(http.statusCode)
        }
        let finalBaseURL = response.url ?? url
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            throw M3U8ParserError.invalidPlaylist
        }
        let parsed = try M3U8PlaylistParser.parse(text, baseURL: finalBaseURL)
        switch parsed {
        case .media(let media):
            return (media, nil, nil)
        case .master(let master):
            guard let variant = master.preferredVariant else { throw M3U8ParserError.emptyPlaylist }
            let selectedAudio = master.preferredAudioRendition(
                for: variant, preferredLanguage: preferredAudioLanguage
            )?.uri ?? variant.audioURI
            let selectedSubtitle = master.preferredSubtitleRendition(
                for: variant, preferredLanguage: preferredAudioLanguage
            )?.uri ?? variant.subtitleURI
            let (nestedMedia, _, _) = try await resolveMediaPlaylist(
                session: session,
                url: variant.uri,
                headers: headers,
                preferredAudioLanguage: preferredAudioLanguage
            )
            return (nestedMedia, selectedAudio, selectedSubtitle)
        }
    }

    private static func downloadOptionalHLSSubtitle(
        session: URLSession,
        explicitSubtitleURL: String?,
        matchedSubtitlePlaylistURL: URL?,
        headers: DownloadRequestHeaders,
        videosDir: URL,
        baseName: String
    ) async -> String? {
        if let raw = explicitSubtitleURL, let directURL = URL(string: raw) {
            return await VideoSubtitleHelper.saveSidecarSubtitle(
                session: session, urls: [(directURL, nil)], headers: headers, videosDir: videosDir, baseName: baseName
            )
        }
        guard let subURL = matchedSubtitlePlaylistURL else { return nil }
        if VideoDownloadURLValidator.looksLikeHLSURL(subURL.absoluteString),
           let (subMedia, _, _) = try? await resolveMediaPlaylist(session: session, url: subURL, headers: headers) {
            let entries = subMedia.segments.map { ($0.uri, $0.byteRange) }
            return await VideoSubtitleHelper.saveSidecarSubtitle(
                session: session, urls: entries, headers: headers, videosDir: videosDir, baseName: baseName
            )
        }
        return await VideoSubtitleHelper.saveSidecarSubtitle(
            session: session, urls: [(subURL, nil)], headers: headers, videosDir: videosDir, baseName: baseName
        )
    }

    /// Concurrently downloads and decrypts HLS segments using a bounded sliding window,
    /// feeding ready in-order segments directly into the final fMP4 file or streaming
    /// `StreamingTSRemuxSession` without intermediate `seg_*.bin` or `combined.ts` copies.
    private static func downloadAndStreamPackagePlaylist(
        session: URLSession,
        playlist: M3U8MediaPlaylist,
        workDir: URL,
        headers: DownloadRequestHeaders,
        concurrency: Int,
        progressScale: Double,
        progressOffset: Double,
        onStatus: @escaping @Sendable (VideoDownloadStatus) async -> Void,
        onProgress: @escaping @Sendable (Double, Int64, Int64?, String) async -> Void
    ) async throws -> (url: URL, fileExtension: String) {
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        let initMaps = try await fetchInitMaps(session: session, playlist: playlist, headers: headers)

        let sink = try HLSSegmentSink(workDir: workDir, isFMP4: playlist.isFMP4, initMaps: initMaps)
        let keyCache = HLSKeyCache()
        let meter = DownloadProgressMeter()
        let segments = playlist.segments
        let totalSegments = segments.count
        let maxParallel = max(1, min(concurrency, VideoDownloadPreferences.maxConcurrency))
        let maxWindowAhead = max(maxParallel * 2, 4)

        var readyByIndex: [Int: Data] = [:]
        var nextToEmit = 0
        var nextToSchedule = 0
        var inFlight = 0
        var completedCount = 0
        var downloadedBytes: Int64 = 0

        do {
            try await withThrowingTaskGroup(of: (Int, Data).self) { group in
                func scheduleAvailable() {
                    while inFlight < maxParallel
                            && nextToSchedule < totalSegments
                            && (nextToSchedule - nextToEmit) < maxWindowAhead {
                        let seg = segments[nextToSchedule]
                        nextToSchedule += 1
                        inFlight += 1
                        group.addTask {
                            let bytes = try await fetchAndDecryptSegment(
                                session: session, segment: seg, keyCache: keyCache, headers: headers
                            )
                            return (seg.index, bytes)
                        }
                    }
                }

                scheduleAvailable()

                while let (segIdx, segBytes) = try await group.next() {
                    inFlight -= 1
                    try Task.checkCancellation()

                    completedCount += 1
                    downloadedBytes += Int64(segBytes.count)
                    readyByIndex[segIdx] = segBytes

                    while let orderedBytes = readyByIndex.removeValue(forKey: nextToEmit) {
                        let seg = segments[nextToEmit]
                        try await sink.consume(segment: seg, data: orderedBytes)
                        nextToEmit += 1
                    }

                    let tick = await meter.record(bytes: Int64(segBytes.count))
                    if tick.shouldEmit || completedCount == totalSegments {
                        let frac = progressOffset + progressScale * (Double(completedCount) / Double(max(1, totalSegments)))
                        await onProgress(frac, downloadedBytes, nil, tick.speedText)
                    }
                    scheduleAvailable()
                }
            }

            try Task.checkCancellation()
            await onStatus(.processing)
            return try await sink.finish()
        } catch {
            sink.cancelAndCleanup()
            throw error
        }
    }

    private static func fetchInitMaps(
        session: URLSession,
        playlist: M3U8MediaPlaylist,
        headers: DownloadRequestHeaders
    ) async throws -> [String: Data] {
        var mapDataByKey: [String: Data] = [:]
        for seg in playlist.segments {
            guard let map = seg.initMap else { continue }
            let key = "\(map.uri.absoluteString)|\(map.byteRange?.httpRangeHeaderValue ?? "")"
            if mapDataByKey[key] != nil { continue }
            let data = try await VideoHTTPTransport.fetchDataWithRetry(
                session: session,
                url: map.uri,
                headers: headers,
                byteRange: map.byteRange?.httpRangeHeaderValue,
                maxExpectedBytes: map.byteRange?.length
            )
            mapDataByKey[key] = data
        }
        return mapDataByKey
    }

    private static func fetchAndDecryptSegment(
        session: URLSession,
        segment: M3U8Segment,
        keyCache: HLSKeyCache,
        headers: DownloadRequestHeaders
    ) async throws -> Data {
        try Task.checkCancellation()
        var rawData = try await VideoHTTPTransport.fetchDataWithRetry(
            session: session,
            url: segment.uri,
            headers: headers,
            byteRange: segment.byteRange?.httpRangeHeaderValue,
            maxExpectedBytes: segment.byteRange?.length
        )
        if let keyInfo = segment.encryptionKey, keyInfo.method != .none {
            guard keyInfo.method == .aes128, let keyURL = keyInfo.uri else {
                throw VideoDownloadEngineError.unsupportedEncryption(keyInfo.method.rawValue)
            }
            let keyData: Data
            if let cached = await keyCache.get(keyURL) {
                keyData = cached
            } else {
                let fetched = try await VideoHTTPTransport.fetchDataWithRetry(
                    session: session, url: keyURL, headers: headers, byteRange: nil
                )
                await keyCache.set(fetched, for: keyURL)
                keyData = fetched
            }
            rawData = try M3U8AESDecryptor.decrypt(
                rawData, key: keyData, ivHex: keyInfo.ivHex, mediaSequence: segment.mediaSequence
            )
        }
        return rawData
    }
}

/// Streams ordered HLS segments directly into the final `.mp4` (either fMP4 byte stream
/// or `StreamingTSRemuxSession`), falling back cleanly to `.ts` if TS codec is unsupported.
private final class HLSSegmentSink {
    private let workDir: URL
    private let isFMP4: Bool
    private let initMaps: [String: Data]
    private var lastMapKey: String?

    private var fmp4URL: URL?
    private var fmp4Handle: FileHandle?
    private var tsRemuxURL: URL?
    private var tsSession: StreamingTSRemuxSession?
    private var rawTSFallbackURL: URL?
    private var rawTSFallbackHandle: FileHandle?

    init(workDir: URL, isFMP4: Bool, initMaps: [String: Data]) throws {
        self.workDir = workDir
        self.isFMP4 = isFMP4
        self.initMaps = initMaps
        if isFMP4 {
            let outURL = workDir.appendingPathComponent("output.mp4")
            try? FileManager.default.removeItem(at: outURL)
            guard FileManager.default.createFile(atPath: outURL.path, contents: nil) else {
                throw VideoRemuxError.fileIOFailed("Could not create fMP4 output file.")
            }
            self.fmp4URL = outURL
            self.fmp4Handle = try FileHandle(forWritingTo: outURL)
        } else {
            let outURL = workDir.appendingPathComponent("output.mp4")
            self.tsRemuxURL = outURL
            self.tsSession = StreamingTSRemuxSession(outputURL: outURL)
        }
    }

    func consume(segment: M3U8Segment, data: Data) async throws {
        if isFMP4 {
            if let map = segment.initMap {
                let key = "\(map.uri.absoluteString)|\(map.byteRange?.httpRangeHeaderValue ?? "")"
                if key != lastMapKey, let mapBytes = initMaps[key] {
                    try fmp4Handle?.write(contentsOf: mapBytes)
                    lastMapKey = key
                }
            }
            try fmp4Handle?.write(contentsOf: data)
            return
        }

        if let rawHandle = rawTSFallbackHandle {
            try rawHandle.write(contentsOf: data)
            return
        }
        if let session = tsSession {
            do {
                try await session.feed(data)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Switch to raw TS preservation if stream uses unsupported codec.
                session.cancelAndCleanup()
                tsSession = nil
                let tsURL = workDir.appendingPathComponent("output.ts")
                try? FileManager.default.removeItem(at: tsURL)
                FileManager.default.createFile(atPath: tsURL.path, contents: nil)
                let handle = try FileHandle(forWritingTo: tsURL)
                try handle.write(contentsOf: data)
                rawTSFallbackURL = tsURL
                rawTSFallbackHandle = handle
            }
        }
    }

    func finish() async throws -> (url: URL, fileExtension: String) {
        if isFMP4 {
            try? fmp4Handle?.close()
            fmp4Handle = nil
            guard let url = fmp4URL else { throw VideoDownloadEngineError.emptyResponse }
            return (url, "mp4")
        }
        if let rawHandle = rawTSFallbackHandle, let tsURL = rawTSFallbackURL {
            try? rawHandle.close()
            rawTSFallbackHandle = nil
            return (tsURL, "ts")
        }
        guard let session = tsSession, let mp4URL = tsRemuxURL else {
            throw VideoRemuxError.unsupportedTSStreams
        }
        try await session.finish()
        tsSession = nil
        return (mp4URL, "mp4")
    }

    func cancelAndCleanup() {
        try? fmp4Handle?.close()
        fmp4Handle = nil
        try? rawTSFallbackHandle?.close()
        rawTSFallbackHandle = nil
        tsSession?.cancelAndCleanup()
        tsSession = nil
        if let u = fmp4URL { try? FileManager.default.removeItem(at: u) }
        if let u = rawTSFallbackURL { try? FileManager.default.removeItem(at: u) }
    }
}
