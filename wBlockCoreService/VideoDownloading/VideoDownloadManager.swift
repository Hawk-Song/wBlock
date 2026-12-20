//
//  VideoDownloadManager.swift
//  wBlockCoreService
//
//  MainActor coordinator for the video download library, folders, persistence index,
//  and task lifecycle. Delegates transport, preallocated Range downloads, and streaming
//  HLS packaging to cohesive single-responsibility engine modules.
//

import Combine
import Foundation
import os.log

private struct VideoDownloadIndexSnapshot: Codable {
    var folders: [VideoFolder]
    var items: [VideoDownloadItem]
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

    private let baseDirectory: URL
    private let videosDirectory: URL
    private let tempDirectory: URL
    private let indexFileURL: URL
    private let groupIdentifier: String?
    private let pendingQueueContainerURL: URL?
    private var urlRefresher: (any VideoURLRefreshing)?
    private var activeTasks: [UUID: Task<Void, Never>] = [:]
    private let logger = Logger(subsystem: "skula.wBlock", category: "VideoDownloadManager")

    public init(
        baseDirectory: URL? = nil,
        groupIdentifier: String? = nil,
        pendingQueueContainerURL: URL? = nil,
        urlRefresher: (any VideoURLRefreshing)? = nil
    ) {
        let resolvedBase = baseDirectory ?? Self.defaultBaseDirectory()
        self.baseDirectory = resolvedBase
        self.videosDirectory = resolvedBase.appendingPathComponent("Videos", isDirectory: true)
        self.tempDirectory = resolvedBase.appendingPathComponent("Temp", isDirectory: true)
        self.indexFileURL = resolvedBase.appendingPathComponent("downloads_index.json")
        self.groupIdentifier = groupIdentifier
        self.pendingQueueContainerURL = pendingQueueContainerURL
        self.urlRefresher = urlRefresher

        self.concurrency = VideoDownloadPreferences.m3u8Concurrency(groupIdentifier: groupIdentifier)

        ensureDirectoriesExist()
        loadIndex()
        syncSharedFolders()
    }

    public func configureURLRefresher(_ refresher: (any VideoURLRefreshing)?) {
        self.urlRefresher = refresher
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

    public func subtitleFileURL(for item: VideoDownloadItem) -> URL? {
        guard let sub = item.subtitleFileName, !sub.isEmpty else { return nil }
        return videosDirectory.appendingPathComponent(sub)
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

        let resolvedFolderID = resolveFolderID(requested: request.folderID)
        VideoDownloadPreferences.setLastFolderID(resolvedFolderID, groupIdentifier: groupIdentifier)

        if let existingIndex = items.firstIndex(where: { $0.taskKey == request.taskKey && $0.status != .completed }) {
            items[existingIndex].title = request.title
            items[existingIndex].folderID = resolvedFolderID
            items[existingIndex].errorMessage = nil
            if let cookie = request.cookieHeader, !cookie.isEmpty {
                items[existingIndex].cookieHeader = cookie
            }
            if let ua = request.userAgent, !ua.isEmpty {
                items[existingIndex].userAgent = ua
            }
            let existing = items[existingIndex]
            saveIndex()
            if startImmediately && existing.status != .downloading && existing.status != .processing {
                startDownloadTask(for: existing.id)
            }
            return items[existingIndex]
        }

        let streamKind = VideoEnginePlanner.classifyStreamKind(
            url: request.downloadURL,
            explicitKind: request.streamKind
        )
        let isHLS = (streamKind == .hls)
        let ext = VideoRangeDownloadEngine.inferredExtension(
            from: request.downloadURL,
            isHLS: isHLS || streamKind == .dash
        )
        let uniqueFileName = "\(request.taskKey.prefix(12))_\(UUID().uuidString.prefix(8)).\(ext)"

        let preferredLang = request.preferredAudioLanguage
            ?? VideoDownloadPreferences.preferredAudioLanguage(groupIdentifier: groupIdentifier)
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
            cookieHeader: request.cookieHeader,
            qualityLabel: request.qualityLabel,
            folderID: resolvedFolderID,
            status: startImmediately ? .pending : .paused,
            progress: 0,
            speedText: "",
            fileName: uniqueFileName,
            isHLS: isHLS,
            fileExtension: ext,
            subtitleURL: request.subtitleURL,
            preferredAudioLanguage: preferredLang,
            streamKind: streamKind
        )

        items.insert(item, at: 0)
        saveIndex()
        if startImmediately { startDownloadTask(for: item.id) }
        return item
    }

    private func resolveFolderID(requested: UUID?) -> UUID {
        if let requested, folders.contains(where: { $0.id == requested }) {
            return requested
        }
        let lastID = VideoDownloadPreferences.lastFolderID(groupIdentifier: groupIdentifier)
        return folders.contains(where: { $0.id == lastID }) ? lastID : VideoFolder.defaultFolderUUID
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

        try? FileManager.default.removeItem(at: fileURL(for: removed))
        if let subName = removed.subtitleFileName {
            try? FileManager.default.removeItem(at: videosDirectory.appendingPathComponent(subName))
        }
        try? FileManager.default.removeItem(at: tempDirectory.appendingPathComponent(removed.taskKey, isDirectory: true))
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

    // MARK: - Task Dispatch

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
        let refresher = urlRefresher
        let allowAutoRefresh = VideoDownloadPreferences.isAutoRefreshExpiredLinksEnabled(groupIdentifier: groupIdentifier)
        let task = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await VideoDownloadExecutionDispatcher.executeWithExpirationRefresh(
                    initialItem: item,
                    tempDir: taskTempDir,
                    videosDir: videosDir,
                    concurrency: concurrencySnapshot,
                    allowAutoRefresh: allowAutoRefresh,
                    refresher: refresher,
                    onCredentialsRefreshed: { refreshed in
                        await MainActor.run {
                            weakManager.value?.applyRefreshedCredentials(id: id, refreshed)
                        }
                    },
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
                self.markCompleted(id: id, result: result)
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

    private func applyRefreshedCredentials(id: UUID, _ creds: RefreshedVideoCredentials) {
        updateItem(id: id) {
            $0.downloadURL = creds.downloadURL
            $0.audioURL = creds.audioURL ?? $0.audioURL
            $0.cookieHeader = creds.cookieHeader ?? $0.cookieHeader
            $0.referer = creds.referer ?? $0.referer
            $0.userAgent = creds.userAgent ?? $0.userAgent
        }
        saveIndex()
    }

    private func markCompleted(id: UUID, result: CompletedVideoDownloadResult) {
        updateItem(id: id) {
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
            $0.streamKind = result.streamKind
            $0.subtitleFileName = result.subtitleFileName
            $0.completedAt = Date()
            $0.errorMessage = nil
            $0.cookieHeader = nil
        }
        saveIndex()
        activeTasks.removeValue(forKey: id)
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
        for i in loadedItems.indices where loadedItems[i].status.isActive {
            loadedItems[i].status = .paused
            loadedItems[i].speedText = ""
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
}
