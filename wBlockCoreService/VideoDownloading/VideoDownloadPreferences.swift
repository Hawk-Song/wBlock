//
//  VideoDownloadPreferences.swift
//  wBlockCoreService
//
//  App Group shared video downloader preferences and pending extension download queue.
//

import Foundation

/// Shared App Group preferences dedicated to the video downloading domain.
public enum VideoDownloadPreferences {
    public static let m3u8ConcurrencyKey = "videoDownloaderM3U8Concurrency"
    public static let lastFolderIDKey = "videoDownloaderLastFolderID"
    public static let sharedFoldersKey = "videoDownloaderSharedFolders"
    public static let preferredAudioLanguageKey = "videoDownloaderPreferredAudioLanguage"
    public static let autoRefreshExpiredLinksKey = "videoDownloaderAutoRefreshExpiredLinks"
    public static let backgroundDownloadsEnabledKey = "videoDownloaderBackgroundEnabled"

    public static let defaultConcurrency = 6
    public static let minConcurrency = 1
    public static let maxConcurrency = 16

    private static func defaults(groupIdentifier: String? = nil) -> UserDefaults {
        if let groupIdentifier, let custom = GroupIdentifier.shared.userDefaults(for: groupIdentifier) {
            return custom
        }
        return GroupIdentifier.shared.sharedDefaults ?? .standard
    }

    public static func m3u8Concurrency(groupIdentifier: String? = nil) -> Int {
        let raw = defaults(groupIdentifier: groupIdentifier).integer(forKey: m3u8ConcurrencyKey)
        if raw == 0 { return defaultConcurrency }
        return min(max(raw, minConcurrency), maxConcurrency)
    }

    public static func setM3U8Concurrency(_ value: Int, groupIdentifier: String? = nil) {
        let clamped = min(max(value, minConcurrency), maxConcurrency)
        defaults(groupIdentifier: groupIdentifier).set(clamped, forKey: m3u8ConcurrencyKey)
    }

    public static func lastFolderID(groupIdentifier: String? = nil) -> UUID {
        guard let raw = defaults(groupIdentifier: groupIdentifier).string(forKey: lastFolderIDKey),
              let uuid = UUID(uuidString: raw) else {
            return VideoFolder.defaultFolderUUID
        }
        return uuid
    }

    public static func setLastFolderID(_ folderID: UUID, groupIdentifier: String? = nil) {
        defaults(groupIdentifier: groupIdentifier).set(folderID.uuidString, forKey: lastFolderIDKey)
    }

    public static func loadSharedFolders(groupIdentifier: String? = nil) -> [VideoFolder] {
        guard let data = defaults(groupIdentifier: groupIdentifier).data(forKey: sharedFoldersKey),
              let folders = try? JSONDecoder().decode([VideoFolder].self, from: data),
              !folders.isEmpty else {
            return [VideoFolder.makeDefault()]
        }
        return folders
    }

    public static func saveSharedFolders(_ folders: [VideoFolder], groupIdentifier: String? = nil) {
        let normalized = folders.isEmpty ? [VideoFolder.makeDefault()] : folders
        if let data = try? JSONEncoder().encode(normalized) {
            defaults(groupIdentifier: groupIdentifier).set(data, forKey: sharedFoldersKey)
        }
    }

    public static func preferredAudioLanguage(groupIdentifier: String? = nil) -> String? {
        VideoEnginePlanner.normalizedLanguageTag(defaults(groupIdentifier: groupIdentifier).string(forKey: preferredAudioLanguageKey))
    }

    public static func setPreferredAudioLanguage(_ language: String?, groupIdentifier: String? = nil) {
        let store = defaults(groupIdentifier: groupIdentifier)
        if let norm = VideoEnginePlanner.normalizedLanguageTag(language) {
            store.set(norm, forKey: preferredAudioLanguageKey)
        } else {
            store.removeObject(forKey: preferredAudioLanguageKey)
        }
    }

    public static func isAutoRefreshExpiredLinksEnabled(groupIdentifier: String? = nil) -> Bool {
        let store = defaults(groupIdentifier: groupIdentifier)
        if store.object(forKey: autoRefreshExpiredLinksKey) == nil { return true }
        return store.bool(forKey: autoRefreshExpiredLinksKey)
    }

    public static func setAutoRefreshExpiredLinksEnabled(_ enabled: Bool, groupIdentifier: String? = nil) {
        defaults(groupIdentifier: groupIdentifier).set(enabled, forKey: autoRefreshExpiredLinksKey)
    }

    public static func isBackgroundDownloadEnabled(groupIdentifier: String? = nil) -> Bool {
        defaults(groupIdentifier: groupIdentifier).bool(forKey: backgroundDownloadsEnabledKey)
    }

    public static func setBackgroundDownloadEnabled(_ enabled: Bool, groupIdentifier: String? = nil) {
        defaults(groupIdentifier: groupIdentifier).set(enabled, forKey: backgroundDownloadsEnabledKey)
    }
}

/// App Group file-backed queue so downloads requested via native messaging are
/// never lost if the containing app is cold-launching.
public enum VideoDownloadPendingQueue {
    private static let fileName = "pending_video_downloads.json"
    private static let lock = NSLock()

    private static func queueURL(containerURL: URL?) -> URL? {
        guard let base = containerURL ?? GroupIdentifier.shared.sharedContainerURL else { return nil }
        return base.appendingPathComponent(fileName)
    }

    public static func append(_ request: VideoDownloadRequest, containerURL: URL? = nil) {
        guard let normalized = request.normalized(),
              let url = queueURL(containerURL: containerURL) else { return }
        lock.lock()
        defer { lock.unlock() }
        var existing = readUnlocked(from: url)
        if !existing.contains(where: { $0.taskKey == normalized.taskKey }) {
            existing.append(normalized)
        }
        if let data = try? JSONEncoder().encode(existing) {
            try? data.write(to: url, options: .atomic)
        }
    }

    public static func drain(containerURL: URL? = nil) -> [VideoDownloadRequest] {
        guard let url = queueURL(containerURL: containerURL) else { return [] }
        lock.lock()
        defer { lock.unlock() }
        let items = readUnlocked(from: url)
        if !items.isEmpty {
            try? FileManager.default.removeItem(at: url)
        }
        return items
    }

    private static func readUnlocked(from url: URL) -> [VideoDownloadRequest] {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([VideoDownloadRequest].self, from: data) else {
            return []
        }
        return decoded
    }
}
