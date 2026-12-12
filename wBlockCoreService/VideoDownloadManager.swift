//
//  VideoDownloadManager.swift
//  wBlockCoreService
//
//  Native Swift video download engine supporting direct MP4 (with concurrent
//  HTTP Range chunking and streaming fallback), separate MP4+M4A muxing, and
//  HLS (.m3u8) concurrent segment downloading with AES-128 decryption and
//  pure-Swift MPEG-TS / fMP4 packaging to MP4.
//

import Combine
import Foundation
import os.log

private struct VideoDownloadIndexSnapshot: Codable {
    var folders: [VideoFolder]
    var items: [VideoDownloadItem]
}

private enum VideoDownloadEngineError: LocalizedError {
    case invalidURL
    case httpStatus(Int)
    case emptyResponse
    case segmentFailed(Int, String)
    case unsupportedEncryption(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Invalid video download URL."
        case .httpStatus(let code):
            return "Server returned HTTP \(code)."
        case .emptyResponse:
            return "Downloaded file was empty."
        case .segmentFailed(let index, let reason):
            return "Segment #\(index + 1) failed: \(reason)"
        case .unsupportedEncryption(let method):
            return "Unsupported HLS encryption: \(method)."
        }
    }
}

private actor DownloadProgressMeter {
    private var lastReportTime: TimeInterval = 0
    private var bytesSinceLastReport: Int64 = 0
    private var lastSpeedText: String = ""

    func record(bytes: Int64, now: TimeInterval = Date().timeIntervalSinceReferenceDate) -> (shouldEmit: Bool, speedText: String) {
        bytesSinceLastReport += bytes
        if lastReportTime == 0 {
            lastReportTime = now
            return (true, "")
        }
        let elapsed = now - lastReportTime
        guard elapsed >= 0.35 else {
            return (false, lastSpeedText)
        }
        let bytesPerSecond = Int64(Double(bytesSinceLastReport) / max(elapsed, 0.001))
        let formatted = ByteCountFormatter.string(fromByteCount: max(0, bytesPerSecond), countStyle: .file) + "/s"
        lastReportTime = now
        bytesSinceLastReport = 0
        lastSpeedText = formatted
        return (true, formatted)
    }

    func currentSpeedText() -> String {
        lastSpeedText
    }
}

private actor HLSKeyCache {
    private var keys: [URL: Data] = [:]

    func get(_ url: URL) -> Data? {
        keys[url]
    }

    func set(_ data: Data, for url: URL) {
        keys[url] = data
    }
}

private final class WeakDownloadManagerBox: @unchecked Sendable {
    weak var value: VideoDownloadManager?
    init(_ value: VideoDownloadManager) { self.value = value }
}

@MainActor
public final class VideoDownloadManager: ObservableObject {
    public static let shared = VideoDownloadManager()

    @Published public private(set) var items: [VideoDownloadItem] = []
    @Published public private(set) var folders: [VideoFolder] = [VideoFolder.makeDefault()]
    @Published public var concurrency: Int {
        didSet {
            let clamped = min(max(concurrency, VideoDownloadPreferences.minConcurrency), VideoDownloadPreferences.maxConcurrency)
            if clamped != concurrency {
                concurrency = clamped
                return
            }
            VideoDownloadPreferences.setM3U8Concurrency(clamped, groupIdentifier: groupIdentifier)
        }
    }
    @Published public var isSnifferEnabled: Bool {
        didSet {
            VideoDownloadPreferences.setSnifferEnabled(isSnifferEnabled, groupIdentifier: groupIdentifier)
        }
    }
    @Published public var isMobileLongPressEnabled: Bool {
        didSet {
            VideoDownloadPreferences.setMobileLongPressEnabled(isMobileLongPressEnabled, groupIdentifier: groupIdentifier)
        }
    }

    private let baseDirectory: URL
    private let videosDirectory: URL
    private let tempDirectory: URL
    private let indexFileURL: URL
    private let groupIdentifier: String?
    private let pendingQueueContainerURL: URL?
    private var activeTasks: [UUID: Task<Void, Never>] = [:]
    private let logger = Logger(subsystem: "skula.wBlock", category: "VideoDownloadManager")

    private nonisolated static let defaultUserAgent: String = {
        #if os(iOS)
        return "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
        #else
        return "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"
        #endif
    }()

    public init(
        baseDirectory: URL? = nil,
        groupIdentifier: String? = nil,
        pendingQueueContainerURL: URL? = nil
    ) {
        let resolvedBase = baseDirectory ?? Self.defaultBaseDirectory()
        self.baseDirectory = resolvedBase
        self.videosDirectory = resolvedBase.appendingPathComponent("Videos", isDirectory: true)
        self.tempDirectory = resolvedBase.appendingPathComponent("Temp", isDirectory: true)
        self.indexFileURL = resolvedBase.appendingPathComponent("downloads_index.json")
        self.groupIdentifier = groupIdentifier
        self.pendingQueueContainerURL = pendingQueueContainerURL

        self.concurrency = VideoDownloadPreferences.m3u8Concurrency(groupIdentifier: groupIdentifier)
        self.isSnifferEnabled = VideoDownloadPreferences.isSnifferEnabled(groupIdentifier: groupIdentifier)
        self.isMobileLongPressEnabled = VideoDownloadPreferences.isMobileLongPressEnabled(groupIdentifier: groupIdentifier)

        ensureDirectoriesExist()
        loadIndex()
        syncSharedFolders()
    }

    private static func defaultBaseDirectory() -> URL {
        let fm = FileManager.default
        #if os(iOS)
        let root = fm.urls(for: .documentDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory
        return root.appendingPathComponent("VideoDownloads", isDirectory: true)
        #else
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory
        return appSupport
            .appendingPathComponent("wBlock", isDirectory: true)
            .appendingPathComponent("VideoDownloads", isDirectory: true)
        #endif
    }

    private func ensureDirectoriesExist() {
        let fm = FileManager.default
        try? fm.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        try? fm.createDirectory(at: videosDirectory, withIntermediateDirectories: true)
        try? fm.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
    }

    // MARK: - Public Queries

    public var activeQueueCount: Int {
        items.filter { $0.status != .completed }.count
    }

    public var completedItems: [VideoDownloadItem] {
        items.filter { $0.status == .completed }
    }

    public var queueItems: [VideoDownloadItem] {
        items.filter { $0.status != .completed }
    }

    public func fileURL(for item: VideoDownloadItem) -> URL {
        videosDirectory.appendingPathComponent(item.fileName)
    }

    public func folderName(for folderID: UUID) -> String {
        folders.first(where: { $0.id == folderID })?.name ?? VideoFolder.makeDefault().name
    }

    // MARK: - Pending Extension Queue Handoff

    @discardableResult
    public func consumePendingExtensionDownloads() -> [VideoDownloadItem] {
        let queued = VideoDownloadPendingQueue.drain(containerURL: pendingQueueContainerURL)
        var created: [VideoDownloadItem] = []
        for request in queued {
            if let item = enqueue(request) {
                created.append(item)
            }
        }
        return created
    }

    // MARK: - Download Lifecycle

    @discardableResult
    public func enqueue(_ rawRequest: VideoDownloadRequest, startImmediately: Bool = true) -> VideoDownloadItem? {
        guard let request = rawRequest.normalized() else { return nil }
        ensureDirectoriesExist()

        let resolvedFolderID: UUID
        if let requestedFolder = request.folderID, folders.contains(where: { $0.id == requestedFolder }) {
            resolvedFolderID = requestedFolder
        } else {
            let lastID = VideoDownloadPreferences.lastFolderID(groupIdentifier: groupIdentifier)
            resolvedFolderID = folders.contains(where: { $0.id == lastID }) ? lastID : VideoFolder.defaultFolderUUID
        }
        VideoDownloadPreferences.setLastFolderID(resolvedFolderID, groupIdentifier: groupIdentifier)

        // Reuse existing non-completed entry for the same URL pair.
        if let existingIndex = items.firstIndex(where: { $0.taskKey == request.taskKey && $0.status != .completed }) {
            items[existingIndex].title = request.title
            items[existingIndex].folderID = resolvedFolderID
            items[existingIndex].errorMessage = nil
            let existing = items[existingIndex]
            saveIndex()
            if startImmediately && existing.status != .downloading && existing.status != .processing {
                startDownloadTask(for: existing.id)
            }
            return items[existingIndex]
        }

        let isHLS = VideoDownloadURLValidator.looksLikeHLSURL(request.downloadURL)
        let ext = Self.inferredExtension(from: request.downloadURL, isHLS: isHLS)
        let uniqueFileName = "\(request.taskKey.prefix(12))_\(UUID().uuidString.prefix(8)).\(ext)"

        let item = VideoDownloadItem(
            taskKey: request.taskKey,
            title: request.title,
            downloadURL: request.downloadURL,
            audioURL: request.audioURL,
            posterURL: request.posterURL,
            sourceHost: request.sourceHost,
            sourcePageURL: request.sourcePageURL,
            referer: request.referer,
            userAgent: request.userAgent,
            qualityLabel: request.qualityLabel,
            folderID: resolvedFolderID,
            status: startImmediately ? .pending : .paused,
            progress: 0,
            speedText: "",
            fileName: uniqueFileName,
            isHLS: isHLS,
            fileExtension: ext
        )

        items.insert(item, at: 0)
        saveIndex()

        if startImmediately {
            startDownloadTask(for: item.id)
        }
        return item
    }

    public func pause(id: UUID) {
        activeTasks[id]?.cancel()
        activeTasks.removeValue(forKey: id)
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        if items[index].status != .completed {
            items[index].status = .paused
            items[index].speedText = ""
            saveIndex()
        }
    }

    public func resume(id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        guard items[index].status == .paused || items[index].status == .failed else { return }
        items[index].errorMessage = nil
        items[index].status = .pending
        saveIndex()
        startDownloadTask(for: id)
    }

    public func retry(id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].errorMessage = nil
        items[index].status = .pending
        saveIndex()
        startDownloadTask(for: id)
    }

    public func delete(id: UUID) {
        activeTasks[id]?.cancel()
        activeTasks.removeValue(forKey: id)
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        let removed = items.remove(at: index)
        saveIndex()

        let videoFile = fileURL(for: removed)
        let taskTempDir = tempDirectory.appendingPathComponent(removed.taskKey, isDirectory: true)
        try? FileManager.default.removeItem(at: videoFile)
        try? FileManager.default.removeItem(at: taskTempDir)
    }

    public func renameItem(id: UUID, newTitle: String) {
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].title = String(trimmed.prefix(160))
        saveIndex()
    }

    public func moveItem(id: UUID, toFolderID folderID: UUID) {
        guard folders.contains(where: { $0.id == folderID }),
              let index = items.firstIndex(where: { $0.id == id }) else { return }
        items[index].folderID = folderID
        saveIndex()
    }

    // MARK: - Folders

    @discardableResult
    public func createFolder(name: String) -> VideoFolder? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let folder = VideoFolder(name: String(trimmed.prefix(64)), isDefault: false)
        folders.append(folder)
        saveIndex()
        syncSharedFolders()
        return folder
    }

    public func renameFolder(id: UUID, newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let index = folders.firstIndex(where: { $0.id == id }),
              !folders[index].isDefault else { return }
        folders[index].name = String(trimmed.prefix(64))
        saveIndex()
        syncSharedFolders()
    }

    public func deleteFolder(id: UUID) {
        guard let index = folders.firstIndex(where: { $0.id == id }),
              !folders[index].isDefault else { return }
        folders.remove(at: index)
        for i in items.indices where items[i].folderID == id {
            items[i].folderID = VideoFolder.defaultFolderUUID
        }
        if VideoDownloadPreferences.lastFolderID(groupIdentifier: groupIdentifier) == id {
            VideoDownloadPreferences.setLastFolderID(VideoFolder.defaultFolderUUID, groupIdentifier: groupIdentifier)
        }
        saveIndex()
        syncSharedFolders()
    }

    // MARK: - Execution Pipeline

    private func startDownloadTask(for id: UUID) {
        activeTasks[id]?.cancel()
        guard let item = items.first(where: { $0.id == id }) else { return }
        let concurrencySnapshot = concurrency
        let videosDir = videosDirectory
        let taskTempDir = tempDirectory.appendingPathComponent(item.taskKey, isDirectory: true)

        updateItem(id: id) {
            $0.status = .downloading
            $0.errorMessage = nil
        }

        let weakManager = WeakDownloadManagerBox(self)

        let task = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await Self.executeDownload(
                    item: item,
                    tempDir: taskTempDir,
                    videosDir: videosDir,
                    concurrency: concurrencySnapshot,
                    onStatus: { status in
                        await MainActor.run {
                            weakManager.value?.updateItem(id: id) {
                                $0.status = status
                                if status == .processing { $0.speedText = "" }
                            }
                        }
                    },
                    onProgress: { progress, downloaded, total, speed in
                        await MainActor.run {
                            weakManager.value?.updateItem(id: id) {
                                if $0.status == .downloading || $0.status == .pending {
                                    $0.status = .downloading
                                    $0.progress = min(max(progress, 0), 1)
                                    $0.downloadedBytes = downloaded
                                    if let total { $0.totalBytes = total }
                                    if !speed.isEmpty { $0.speedText = speed }
                                }
                            }
                        }
                    }
                )

                try Task.checkCancellation()
                try? FileManager.default.removeItem(at: taskTempDir)

                self.updateItem(id: id) {
                    $0.status = .completed
                    $0.progress = 1.0
                    $0.speedText = ""
                    $0.fileName = result.fileName
                    $0.fileExtension = result.fileExtension
                    $0.fileSizeBytes = result.fileSizeBytes
                    $0.downloadedBytes = result.fileSizeBytes
                    $0.totalBytes = result.fileSizeBytes
                    $0.durationSeconds = result.durationSeconds
                    $0.isHLS = result.isHLS
                    $0.completedAt = Date()
                    $0.errorMessage = nil
                }
                self.saveIndex()
                self.activeTasks.removeValue(forKey: id)
            } catch is CancellationError {
                self.activeTasks.removeValue(forKey: id)
            } catch {
                self.logger.error("Video download failed for \(item.title, privacy: .public): \(error.localizedDescription, privacy: .public)")
                self.updateItem(id: id) {
                    if $0.status != .paused {
                        $0.status = .failed
                        $0.speedText = ""
                        $0.errorMessage = error.localizedDescription
                    }
                }
                self.saveIndex()
                self.activeTasks.removeValue(forKey: id)
            }
        }
        activeTasks[id] = task
    }

    private func updateItem(id: UUID, mutate: (inout VideoDownloadItem) -> Void) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        mutate(&items[index])
    }

    // MARK: - Persistence

    private func loadIndex() {
        guard let data = try? Data(contentsOf: indexFileURL),
              let snapshot = try? JSONDecoder().decode(VideoDownloadIndexSnapshot.self, from: data) else {
            folders = [VideoFolder.makeDefault()]
            items = []
            return
        }

        var loadedFolders = snapshot.folders
        if !loadedFolders.contains(where: { $0.id == VideoFolder.defaultFolderUUID }) {
            loadedFolders.insert(VideoFolder.makeDefault(), at: 0)
        }
        folders = loadedFolders

        var loadedItems = snapshot.items
        for i in loadedItems.indices {
            if loadedItems[i].status.isActive {
                loadedItems[i].status = .paused
                loadedItems[i].speedText = ""
            }
        }
        items = loadedItems
    }

    private func saveIndex() {
        ensureDirectoriesExist()
        let snapshot = VideoDownloadIndexSnapshot(folders: folders, items: items)
        if let data = try? JSONEncoder().encode(snapshot) {
            try? data.write(to: indexFileURL, options: .atomic)
        }
    }

    private func syncSharedFolders() {
        VideoDownloadPreferences.saveSharedFolders(folders, groupIdentifier: groupIdentifier)
    }

    // MARK: - Nonisolated Download Worker

    private struct CompletedDownloadResult: Sendable {
        let fileName: String
        let fileExtension: String
        let fileSizeBytes: Int64
        let durationSeconds: Double
        let isHLS: Bool
    }

    private nonisolated static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 3600
        config.httpMaximumConnectionsPerHost = 16
        config.waitsForConnectivity = true
        return URLSession(configuration: config)
    }

    private nonisolated static func makeURLRequest(
        url: URL,
        referer: String?,
        userAgent: String?,
        method: String = "GET",
        byteRange: String? = nil
    ) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue(userAgent ?? defaultUserAgent, forHTTPHeaderField: "User-Agent")
        if let referer, let refURL = URL(string: referer) {
            req.setValue(referer, forHTTPHeaderField: "Referer")
            if let scheme = refURL.scheme, let host = refURL.host {
                req.setValue("\(scheme)://\(host)", forHTTPHeaderField: "Origin")
            }
        }
        if let byteRange {
            req.setValue(byteRange, forHTTPHeaderField: "Range")
        }
        return req
    }

    private nonisolated static func inferredExtension(from rawURL: String, isHLS: Bool) -> String {
        if isHLS { return "mp4" }
        if let ext = URL(string: rawURL)?.pathExtension.lowercased(),
           ["mp4", "m4v", "mov", "webm", "ts", "mkv"].contains(ext) {
            return ext
        }
        return "mp4"
    }

    private nonisolated static func executeDownload(
        item: VideoDownloadItem,
        tempDir: URL,
        videosDir: URL,
        concurrency: Int,
        onStatus: @escaping @Sendable (VideoDownloadStatus) async -> Void,
        onProgress: @escaping @Sendable (Double, Int64, Int64?, String) async -> Void
    ) async throws -> CompletedDownloadResult {
        guard let url = URL(string: item.downloadURL) else {
            throw VideoDownloadEngineError.invalidURL
        }
        let fm = FileManager.default
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: videosDir, withIntermediateDirectories: true)

        let session = makeSession()
        defer { session.finishTasksAndInvalidate() }

        var treatAsHLS = item.isHLS || VideoDownloadURLValidator.looksLikeHLSURL(item.downloadURL)
        var headInfo: (contentLength: Int64?, acceptsRanges: Bool, contentType: String?) = (nil, false, nil)

        if !treatAsHLS {
            headInfo = await probeHead(session: session, url: url, referer: item.referer, userAgent: item.userAgent)
            if let ct = headInfo.contentType?.lowercased(),
               ct.contains("mpegurl") || ct.contains("vnd.apple.mpegurl") {
                treatAsHLS = true
            }
        }

        if treatAsHLS {
            return try await executeHLSDownload(
                session: session,
                url: url,
                item: item,
                tempDir: tempDir,
                videosDir: videosDir,
                concurrency: concurrency,
                onStatus: onStatus,
                onProgress: onProgress
            )
        } else {
            return try await executeDirectDownload(
                session: session,
                url: url,
                item: item,
                headInfo: headInfo,
                tempDir: tempDir,
                videosDir: videosDir,
                concurrency: concurrency,
                onStatus: onStatus,
                onProgress: onProgress
            )
        }
    }

    private nonisolated static func probeHead(
        session: URLSession,
        url: URL,
        referer: String?,
        userAgent: String?
    ) async -> (contentLength: Int64?, acceptsRanges: Bool, contentType: String?) {
        let req = makeURLRequest(url: url, referer: referer, userAgent: userAgent, method: "HEAD")
        guard let (_, response) = try? await session.data(for: req),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else {
            return (nil, false, nil)
        }
        let contentLength: Int64? = {
            if let raw = http.value(forHTTPHeaderField: "Content-Length"),
               let parsed = Int64(raw), parsed > 0 {
                return parsed
            }
            return http.expectedContentLength > 0 ? http.expectedContentLength : nil
        }()
        let acceptsRanges = (http.value(forHTTPHeaderField: "Accept-Ranges")?.lowercased().contains("bytes") == true)
        let contentType = http.value(forHTTPHeaderField: "Content-Type")
        return (contentLength, acceptsRanges, contentType)
    }

    // MARK: - HLS (.m3u8) Engine

    private nonisolated static func executeHLSDownload(
        session: URLSession,
        url: URL,
        item: VideoDownloadItem,
        tempDir: URL,
        videosDir: URL,
        concurrency: Int,
        onStatus: @escaping @Sendable (VideoDownloadStatus) async -> Void,
        onProgress: @escaping @Sendable (Double, Int64, Int64?, String) async -> Void
    ) async throws -> CompletedDownloadResult {
        let (playlist, separateAudioPlaylistURL) = try await resolveMediaPlaylist(
            session: session,
            url: url,
            referer: item.referer,
            userAgent: item.userAgent
        )

        let videoOut = try await downloadAndPackageMediaPlaylist(
            session: session,
            playlist: playlist,
            workDir: tempDir.appendingPathComponent("video_hls", isDirectory: true),
            referer: item.referer,
            userAgent: item.userAgent,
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
                let (audioPlaylist, _) = try await resolveMediaPlaylist(
                    session: session,
                    url: audioPlaylistURL,
                    referer: item.referer,
                    userAgent: item.userAgent
                )
                let audioOut = try await downloadAndPackageMediaPlaylist(
                    session: session,
                    playlist: audioPlaylist,
                    workDir: tempDir.appendingPathComponent("audio_hls", isDirectory: true),
                    referer: item.referer,
                    userAgent: item.userAgent,
                    concurrency: concurrency,
                    progressScale: 0.15,
                    progressOffset: 0.85,
                    onStatus: onStatus,
                    onProgress: onProgress
                )
                await onStatus(.processing)
                let muxedURL = tempDir.appendingPathComponent("muxed.mp4")
                try await VideoRemuxer.muxVideoAndAudio(
                    videoURL: videoOut.url,
                    audioURL: audioOut.url,
                    outputURL: muxedURL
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

        let fileSize = (try? FileManager.default.attributesOfItem(atPath: destinationURL.path)[.size] as? Int64) ?? 0
        guard fileSize > 0 else {
            throw VideoDownloadEngineError.emptyResponse
        }
        let duration = await VideoRemuxer.extractDuration(from: destinationURL)
        return CompletedDownloadResult(
            fileName: finalFileName,
            fileExtension: finalExt,
            fileSizeBytes: fileSize,
            durationSeconds: duration > 0 ? duration : playlist.totalDuration,
            isHLS: true
        )
    }

    private nonisolated static func resolveMediaPlaylist(
        session: URLSession,
        url: URL,
        referer: String?,
        userAgent: String?
    ) async throws -> (M3U8MediaPlaylist, URL?) {
        let req = makeURLRequest(url: url, referer: referer, userAgent: userAgent)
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
            return (media, nil)
        case .master(let master):
            guard let variant = master.preferredVariant else {
                throw M3U8ParserError.emptyPlaylist
            }
            let (nestedMedia, _) = try await resolveMediaPlaylist(
                session: session,
                url: variant.uri,
                referer: referer,
                userAgent: userAgent
            )
            return (nestedMedia, variant.audioURI)
        }
    }

    private nonisolated static func downloadAndPackageMediaPlaylist(
        session: URLSession,
        playlist: M3U8MediaPlaylist,
        workDir: URL,
        referer: String?,
        userAgent: String?,
        concurrency: Int,
        progressScale: Double,
        progressOffset: Double,
        onStatus: @escaping @Sendable (VideoDownloadStatus) async -> Void,
        onProgress: @escaping @Sendable (Double, Int64, Int64?, String) async -> Void
    ) async throws -> (url: URL, fileExtension: String) {
        let fm = FileManager.default
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)

        let keyCache = HLSKeyCache()
        let meter = DownloadProgressMeter()
        let totalSegments = playlist.segments.count

        // Download unique EXT-X-MAP init segments first (if fMP4).
        var mapFileByKey: [String: URL] = [:]
        for segment in playlist.segments {
            guard let map = segment.initMap else { continue }
            let mapKey = "\(map.uri.absoluteString)|\(map.byteRange?.httpRangeHeaderValue ?? "")"
            if mapFileByKey[mapKey] != nil { continue }
            let mapFile = workDir.appendingPathComponent("init_\(mapFileByKey.count).mp4")
            if !fm.fileExists(atPath: mapFile.path) {
                let data = try await fetchDataWithRetry(
                    session: session,
                    url: map.uri,
                    referer: referer,
                    userAgent: userAgent,
                    byteRange: map.byteRange?.httpRangeHeaderValue
                )
                try data.write(to: mapFile, options: .atomic)
            }
            mapFileByKey[mapKey] = mapFile
        }

        // Count already-downloaded segments (for seamless resume after pause).
        var initialCompleted = 0
        var initialBytes: Int64 = 0
        var pendingSegments: [M3U8Segment] = []
        for seg in playlist.segments {
            let segFile = workDir.appendingPathComponent(String(format: "seg_%06d.bin", seg.index))
            if fm.fileExists(atPath: segFile.path),
               let attrs = try? fm.attributesOfItem(atPath: segFile.path),
               let size = attrs[.size] as? Int64, size > 0 {
                initialCompleted += 1
                initialBytes += size
            } else {
                pendingSegments.append(seg)
            }
        }

        if initialCompleted > 0 {
            let fraction = progressOffset + progressScale * (Double(initialCompleted) / Double(max(1, totalSegments)))
            await onProgress(fraction, initialBytes, nil, "")
        }

        var completedCount = initialCompleted
        var downloadedBytes = initialBytes
        let maxParallel = max(1, min(concurrency, VideoDownloadPreferences.maxConcurrency))

        try await withThrowingTaskGroup(of: Int64.self) { group in
            var nextIndex = 0
            while nextIndex < min(maxParallel, pendingSegments.count) {
                let seg = pendingSegments[nextIndex]
                nextIndex += 1
                group.addTask {
                    try await Self.downloadSingleHLSSegment(
                        session: session,
                        segment: seg,
                        workDir: workDir,
                        keyCache: keyCache,
                        referer: referer,
                        userAgent: userAgent
                    )
                }
            }

            while let bytes = try await group.next() {
                try Task.checkCancellation()
                completedCount += 1
                downloadedBytes += bytes
                let tick = await meter.record(bytes: bytes)
                if tick.shouldEmit || completedCount == totalSegments {
                    let fraction = progressOffset + progressScale * (Double(completedCount) / Double(max(1, totalSegments)))
                    await onProgress(fraction, downloadedBytes, nil, tick.speedText)
                }

                if nextIndex < pendingSegments.count {
                    let seg = pendingSegments[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        try await Self.downloadSingleHLSSegment(
                            session: session,
                            segment: seg,
                            workDir: workDir,
                            keyCache: keyCache,
                            referer: referer,
                            userAgent: userAgent
                        )
                    }
                }
            }
        }

        try Task.checkCancellation()
        await onStatus(.processing)

        // Assemble segment files in strict playlist order.
        var filesToConcat: [URL] = []
        var lastMapKey: String?
        for seg in playlist.segments {
            if let map = seg.initMap {
                let mapKey = "\(map.uri.absoluteString)|\(map.byteRange?.httpRangeHeaderValue ?? "")"
                if mapKey != lastMapKey, let mapFile = mapFileByKey[mapKey] {
                    filesToConcat.append(mapFile)
                    lastMapKey = mapKey
                }
            }
            filesToConcat.append(workDir.appendingPathComponent(String(format: "seg_%06d.bin", seg.index)))
        }

        if playlist.isFMP4 {
            let outMP4 = workDir.appendingPathComponent("output.mp4")
            try VideoRemuxer.concatenateFiles(filesToConcat, to: outMP4)
            return (outMP4, "mp4")
        } else {
            let combinedTS = workDir.appendingPathComponent("combined.ts")
            try VideoRemuxer.concatenateFiles(filesToConcat, to: combinedTS)
            let remuxedMP4 = workDir.appendingPathComponent("output.mp4")
            do {
                try await VideoRemuxer.remuxMPEGTS(tsURL: combinedTS, outputURL: remuxedMP4)
                try? fm.removeItem(at: combinedTS)
                return (remuxedMP4, "mp4")
            } catch {
                // Fallback: preserve playable .ts file if codec couldn't be remuxed into MP4.
                try? fm.removeItem(at: remuxedMP4)
                return (combinedTS, "ts")
            }
        }
    }

    private nonisolated static func downloadSingleHLSSegment(
        session: URLSession,
        segment: M3U8Segment,
        workDir: URL,
        keyCache: HLSKeyCache,
        referer: String?,
        userAgent: String?
    ) async throws -> Int64 {
        try Task.checkCancellation()
        var rawData = try await fetchDataWithRetry(
            session: session,
            url: segment.uri,
            referer: referer,
            userAgent: userAgent,
            byteRange: segment.byteRange?.httpRangeHeaderValue
        )

        if let keyInfo = segment.encryptionKey, keyInfo.method != .none {
            guard keyInfo.method == .aes128, let keyURL = keyInfo.uri else {
                throw VideoDownloadEngineError.unsupportedEncryption(keyInfo.method.rawValue)
            }
            let keyData: Data
            if let cached = await keyCache.get(keyURL) {
                keyData = cached
            } else {
                let fetched = try await fetchDataWithRetry(
                    session: session,
                    url: keyURL,
                    referer: referer,
                    userAgent: userAgent,
                    byteRange: nil
                )
                await keyCache.set(fetched, for: keyURL)
                keyData = fetched
            }
            rawData = try M3U8AESDecryptor.decrypt(
                rawData,
                key: keyData,
                ivHex: keyInfo.ivHex,
                mediaSequence: segment.mediaSequence
            )
        }

        let segFile = workDir.appendingPathComponent(String(format: "seg_%06d.bin", segment.index))
        try rawData.write(to: segFile, options: .atomic)
        return Int64(rawData.count)
    }

    private nonisolated static func fetchDataWithRetry(
        session: URLSession,
        url: URL,
        referer: String?,
        userAgent: String?,
        byteRange: String?,
        maxAttempts: Int = 3
    ) async throws -> Data {
        var lastError: Error = VideoDownloadEngineError.emptyResponse
        for attempt in 0..<maxAttempts {
            try Task.checkCancellation()
            do {
                let req = makeURLRequest(url: url, referer: referer, userAgent: userAgent, byteRange: byteRange)
                let (data, response) = try await session.data(for: req)
                if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    throw VideoDownloadEngineError.httpStatus(http.statusCode)
                }
                return data
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                if attempt + 1 < maxAttempts {
                    try await Task.sleep(nanoseconds: UInt64(300_000_000 * (attempt + 1)))
                }
            }
        }
        throw lastError
    }

    // MARK: - Direct File Download Engine (MP4 / MOV + Optional Separate Audio)

    private nonisolated static func executeDirectDownload(
        session: URLSession,
        url: URL,
        item: VideoDownloadItem,
        headInfo: (contentLength: Int64?, acceptsRanges: Bool, contentType: String?),
        tempDir: URL,
        videosDir: URL,
        concurrency: Int,
        onStatus: @escaping @Sendable (VideoDownloadStatus) async -> Void,
        onProgress: @escaping @Sendable (Double, Int64, Int64?, String) async -> Void
    ) async throws -> CompletedDownloadResult {
        let fm = FileManager.default
        let hasAudio = (item.audioURL.flatMap(URL.init(string:)) != nil)
        let videoScale = hasAudio ? 0.85 : 1.0

        let videoExt = inferredExtension(from: item.downloadURL, isHLS: false)
        let videoTempFile = tempDir.appendingPathComponent("video.\(videoExt)")

        if headInfo.acceptsRanges, let totalBytes = headInfo.contentLength, totalBytes >= 4 * 1024 * 1024 {
            try await downloadRangedFile(
                session: session,
                url: url,
                totalBytes: totalBytes,
                chunksDir: tempDir.appendingPathComponent("video_chunks", isDirectory: true),
                outputURL: videoTempFile,
                referer: item.referer,
                userAgent: item.userAgent,
                concurrency: min(concurrency, 6),
                progressScale: videoScale,
                progressOffset: 0.0,
                onProgress: onProgress
            )
        } else {
            let detectedHLS = try await downloadStreamingFile(
                session: session,
                url: url,
                outputURL: videoTempFile,
                referer: item.referer,
                userAgent: item.userAgent,
                expectedBytes: headInfo.contentLength,
                progressScale: videoScale,
                progressOffset: 0.0,
                onProgress: onProgress
            )
            if detectedHLS {
                try? fm.removeItem(at: videoTempFile)
                return try await executeHLSDownload(
                    session: session,
                    url: url,
                    item: item,
                    tempDir: tempDir,
                    videosDir: videosDir,
                    concurrency: concurrency,
                    onStatus: onStatus,
                    onProgress: onProgress
                )
            }
        }

        var finalSourceURL = videoTempFile
        var finalExt = videoExt

        if let rawAudio = item.audioURL, let audioURL = URL(string: rawAudio) {
            let audioExt = inferredExtension(from: rawAudio, isHLS: false)
            let audioTempFile = tempDir.appendingPathComponent("audio.\(audioExt)")
            let audioHead = await probeHead(session: session, url: audioURL, referer: item.referer, userAgent: item.userAgent)
            _ = try await downloadStreamingFile(
                session: session,
                url: audioURL,
                outputURL: audioTempFile,
                referer: item.referer,
                userAgent: item.userAgent,
                expectedBytes: audioHead.contentLength,
                progressScale: 0.15,
                progressOffset: 0.85,
                onProgress: onProgress
            )

            await onStatus(.processing)
            let muxedURL = tempDir.appendingPathComponent("muxed.mp4")
            try await VideoRemuxer.muxVideoAndAudio(
                videoURL: videoTempFile,
                audioURL: audioTempFile,
                outputURL: muxedURL
            )
            finalSourceURL = muxedURL
            finalExt = "mp4"
        }

        let baseName = (item.fileName as NSString).deletingPathExtension
        let finalFileName = "\(baseName).\(finalExt)"
        let destinationURL = videosDir.appendingPathComponent(finalFileName)
        try? fm.removeItem(at: destinationURL)
        try fm.moveItem(at: finalSourceURL, to: destinationURL)

        let fileSize = (try? fm.attributesOfItem(atPath: destinationURL.path)[.size] as? Int64) ?? 0
        guard fileSize > 0 else {
            throw VideoDownloadEngineError.emptyResponse
        }
        let duration = await VideoRemuxer.extractDuration(from: destinationURL)
        return CompletedDownloadResult(
            fileName: finalFileName,
            fileExtension: finalExt,
            fileSizeBytes: fileSize,
            durationSeconds: duration,
            isHLS: false
        )
    }

    private nonisolated static func downloadRangedFile(
        session: URLSession,
        url: URL,
        totalBytes: Int64,
        chunksDir: URL,
        outputURL: URL,
        referer: String?,
        userAgent: String?,
        concurrency: Int,
        progressScale: Double,
        progressOffset: Double,
        onProgress: @escaping @Sendable (Double, Int64, Int64?, String) async -> Void
    ) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: chunksDir, withIntermediateDirectories: true)

        let chunkSize: Int64 = 1024 * 1024 // 1 MB chunks
        var ranges: [(index: Int, start: Int64, end: Int64)] = []
        var offset: Int64 = 0
        var idx = 0
        while offset < totalBytes {
            let end = min(offset + chunkSize - 1, totalBytes - 1)
            ranges.append((index: idx, start: offset, end: end))
            offset = end + 1
            idx += 1
        }

        var downloadedBytes: Int64 = 0
        var pending: [(index: Int, start: Int64, end: Int64)] = []
        for r in ranges {
            let partURL = chunksDir.appendingPathComponent(String(format: "part_%06d.bin", r.index))
            let expectedLen = r.end - r.start + 1
            if fm.fileExists(atPath: partURL.path),
               let attrs = try? fm.attributesOfItem(atPath: partURL.path),
               let size = attrs[.size] as? Int64, size == expectedLen {
                downloadedBytes += size
            } else {
                pending.append(r)
            }
        }

        if downloadedBytes > 0 {
            let fraction = progressOffset + progressScale * (Double(downloadedBytes) / Double(totalBytes))
            await onProgress(fraction, downloadedBytes, totalBytes, "")
        }

        let meter = DownloadProgressMeter()
        let maxParallel = max(1, concurrency)

        try await withThrowingTaskGroup(of: Int64.self) { group in
            var cursor = 0
            while cursor < min(maxParallel, pending.count) {
                let chunk = pending[cursor]
                cursor += 1
                group.addTask {
                    let data = try await fetchDataWithRetry(
                        session: session,
                        url: url,
                        referer: referer,
                        userAgent: userAgent,
                        byteRange: "bytes=\(chunk.start)-\(chunk.end)"
                    )
                    let partURL = chunksDir.appendingPathComponent(String(format: "part_%06d.bin", chunk.index))
                    try data.write(to: partURL, options: .atomic)
                    return Int64(data.count)
                }
            }

            while let bytes = try await group.next() {
                try Task.checkCancellation()
                downloadedBytes += bytes
                let tick = await meter.record(bytes: bytes)
                if tick.shouldEmit || downloadedBytes >= totalBytes {
                    let fraction = progressOffset + progressScale * min(1.0, Double(downloadedBytes) / Double(totalBytes))
                    await onProgress(fraction, downloadedBytes, totalBytes, tick.speedText)
                }

                if cursor < pending.count {
                    let chunk = pending[cursor]
                    cursor += 1
                    group.addTask {
                        let data = try await fetchDataWithRetry(
                            session: session,
                            url: url,
                            referer: referer,
                            userAgent: userAgent,
                            byteRange: "bytes=\(chunk.start)-\(chunk.end)"
                        )
                        let partURL = chunksDir.appendingPathComponent(String(format: "part_%06d.bin", chunk.index))
                        try data.write(to: partURL, options: .atomic)
                        return Int64(data.count)
                    }
                }
            }
        }

        try Task.checkCancellation()
        let partFiles = ranges.map { chunksDir.appendingPathComponent(String(format: "part_%06d.bin", $0.index)) }
        try VideoRemuxer.concatenateFiles(partFiles, to: outputURL)
    }

    /// Streams a file directly to disk using `URLSessionDataDelegate` chunks (no per-byte
    /// async overhead). Returns `true` if the server actually delivered an M3U8 playlist
    /// so the caller can switch to the HLS pipeline.
    private nonisolated static func downloadStreamingFile(
        session: URLSession,
        url: URL,
        outputURL: URL,
        referer: String?,
        userAgent: String?,
        expectedBytes: Int64?,
        progressScale: Double,
        progressOffset: Double,
        onProgress: @escaping @Sendable (Double, Int64, Int64?, String) async -> Void
    ) async throws -> Bool {
        let fm = FileManager.default
        let existingSize: Int64 = (try? fm.attributesOfItem(atPath: outputURL.path)[.size] as? Int64) ?? 0
        let rangeHeader = existingSize > 0 ? "bytes=\(existingSize)-" : nil
        let req = makeURLRequest(url: url, referer: referer, userAgent: userAgent, byteRange: rangeHeader)

        return try await ChunkedStreamingDownloader.download(
            request: req,
            outputURL: outputURL,
            existingSize: existingSize,
            expectedBytes: expectedBytes,
            progressScale: progressScale,
            progressOffset: progressOffset,
            onProgress: onProgress
        )
    }
}

private final class ChunkedStreamingDownloader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let outputURL: URL
    private let existingSize: Int64
    private let expectedBytes: Int64?
    private let progressScale: Double
    private let progressOffset: Double
    private let onProgress: @Sendable (Double, Int64, Int64?, String) async -> Void

    private let lock = NSLock()
    private var continuation: CheckedContinuation<Bool, Error>?
    private var isCancelled = false
    private var fileHandle: FileHandle?
    private var totalBytes: Int64?
    private var downloadedBytes: Int64 = 0
    private var detectedHLS = false
    private var checkedMagic = false
    private var magicPrefix = Data()
    private var ioError: Error?
    private var lastReportTime: TimeInterval = 0
    private var bytesSinceReport: Int64 = 0
    private var lastSpeedText: String = ""

    private init(
        outputURL: URL,
        existingSize: Int64,
        expectedBytes: Int64?,
        progressScale: Double,
        progressOffset: Double,
        onProgress: @escaping @Sendable (Double, Int64, Int64?, String) async -> Void
    ) {
        self.outputURL = outputURL
        self.existingSize = existingSize
        self.expectedBytes = expectedBytes
        self.progressScale = progressScale
        self.progressOffset = progressOffset
        self.onProgress = onProgress
        self.totalBytes = expectedBytes
    }

    static func download(
        request: URLRequest,
        outputURL: URL,
        existingSize: Int64,
        expectedBytes: Int64?,
        progressScale: Double,
        progressOffset: Double,
        onProgress: @escaping @Sendable (Double, Int64, Int64?, String) async -> Void
    ) async throws -> Bool {
        let loader = ChunkedStreamingDownloader(
            outputURL: outputURL,
            existingSize: existingSize,
            expectedBytes: expectedBytes,
            progressScale: progressScale,
            progressOffset: progressOffset,
            onProgress: onProgress
        )
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 3600
        let delegateQueue = OperationQueue()
        delegateQueue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: config, delegate: loader, delegateQueue: delegateQueue)
        defer { session.finishTasksAndInvalidate() }

        let task = session.dataTask(with: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                loader.lock.lock()
                if loader.isCancelled || Task.isCancelled {
                    loader.isCancelled = true
                    loader.lock.unlock()
                    task.cancel()
                    cont.resume(throwing: CancellationError())
                    return
                }
                loader.continuation = cont
                loader.lock.unlock()
                task.resume()
            }
        } onCancel: {
            loader.lock.lock()
            loader.isCancelled = true
            let pendingCont = loader.continuation
            loader.continuation = nil
            loader.lock.unlock()
            task.cancel()
            pendingCont?.resume(throwing: CancellationError())
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            ioError = VideoDownloadEngineError.emptyResponse
            completionHandler(.cancel)
            return
        }
        guard (200..<300).contains(http.statusCode) else {
            ioError = VideoDownloadEngineError.httpStatus(http.statusCode)
            completionHandler(.cancel)
            return
        }
        if let ct = http.value(forHTTPHeaderField: "Content-Type")?.lowercased(),
           ct.contains("mpegurl") || ct.contains("vnd.apple.mpegurl") {
            detectedHLS = true
            completionHandler(.cancel)
            return
        }

        let resumed = (http.statusCode == 206 && existingSize > 0)
        if http.expectedContentLength > 0 {
            totalBytes = resumed ? (existingSize + http.expectedContentLength) : http.expectedContentLength
        }
        downloadedBytes = resumed ? existingSize : 0
        checkedMagic = resumed

        let fm = FileManager.default
        if !resumed {
            try? fm.removeItem(at: outputURL)
            fm.createFile(atPath: outputURL.path, contents: nil)
        }
        do {
            let handle = try FileHandle(forWritingTo: outputURL)
            if resumed {
                try handle.seekToEnd()
            }
            fileHandle = handle
            completionHandler(.allow)
        } catch {
            ioError = error
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard ioError == nil, !detectedHLS else { return }
        if !checkedMagic {
            magicPrefix.append(data.prefix(max(0, 7 - magicPrefix.count)))
            if magicPrefix.count >= 7 {
                checkedMagic = true
                if String(data: magicPrefix.prefix(7), encoding: .utf8) == "#EXTM3U" {
                    detectedHLS = true
                    dataTask.cancel()
                    return
                }
            }
        }
        do {
            try fileHandle?.write(contentsOf: data)
            let chunkBytes = Int64(data.count)
            downloadedBytes += chunkBytes
            bytesSinceReport += chunkBytes
            let now = Date().timeIntervalSinceReferenceDate
            if lastReportTime == 0 {
                lastReportTime = now
            } else if now - lastReportTime >= 0.35 {
                let elapsed = max(now - lastReportTime, 0.001)
                let bps = Int64(Double(bytesSinceReport) / elapsed)
                lastSpeedText = ByteCountFormatter.string(fromByteCount: max(0, bps), countStyle: .file) + "/s"
                lastReportTime = now
                bytesSinceReport = 0

                let dl = downloadedBytes
                let tot = totalBytes
                let speed = lastSpeedText
                let frac: Double = if let tot, tot > 0 {
                    progressOffset + progressScale * min(1.0, Double(dl) / Double(tot))
                } else {
                    progressOffset
                }
                let callback = onProgress
                Task { await callback(frac, dl, tot, speed) }
            }
        } catch {
            ioError = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        try? fileHandle?.close()
        fileHandle = nil

        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        guard let cont else { return }

        if detectedHLS {
            cont.resume(returning: true)
            return
        }
        if let ioError {
            cont.resume(throwing: ioError)
            return
        }
        if let error {
            let nsErr = error as NSError
            if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
                cont.resume(throwing: CancellationError())
            } else {
                cont.resume(throwing: error)
            }
            return
        }

        let dl = downloadedBytes
        let tot = totalBytes
        let speed = lastSpeedText
        let frac: Double = if let tot, tot > 0 {
            progressOffset + progressScale * min(1.0, Double(dl) / Double(tot))
        } else {
            progressOffset + progressScale
        }
        let callback = onProgress
        Task { await callback(frac, dl, tot, speed) }
        cont.resume(returning: false)
    }
}
