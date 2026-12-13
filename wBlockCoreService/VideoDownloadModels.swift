//
//  VideoDownloadModels.swift
//  wBlockCoreService
//
//  Data models, URL deep-link codec, preferences, and extension handoff queue
//  for the built-in Safari video sniffer and native downloader.
//

import CryptoKit
import Foundation

public enum VideoDownloadStatus: String, Codable, CaseIterable, Sendable {
    case pending
    case downloading
    case paused
    case processing
    case completed
    case failed

    public var isActive: Bool {
        switch self {
        case .pending, .downloading, .processing:
            return true
        case .paused, .completed, .failed:
            return false
        }
    }

    public var isInQueue: Bool {
        self != .completed
    }
}

public struct VideoFolder: Codable, Identifiable, Equatable, Hashable, Sendable {
    public static let defaultFolderUUID = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!

    public let id: UUID
    public var name: String
    public let createdAt: Date
    public let isDefault: Bool

    public init(
        id: UUID = UUID(),
        name: String,
        createdAt: Date = Date(),
        isDefault: Bool = false
    ) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.isDefault = isDefault
    }

    public static func makeDefault() -> VideoFolder {
        VideoFolder(
            id: defaultFolderUUID,
            name: "Downloads",
            createdAt: Date(timeIntervalSince1970: 0),
            isDefault: true
        )
    }
}

public struct VideoDownloadRequest: Codable, Equatable, Sendable {
    public var title: String
    public var downloadURL: String
    public var audioURL: String?
    public var posterURL: String?
    public var sourcePageURL: String?
    public var sourceHost: String?
    public var qualityLabel: String?
    public var referer: String?
    public var userAgent: String?
    public var folderID: UUID?

    public init(
        title: String,
        downloadURL: String,
        audioURL: String? = nil,
        posterURL: String? = nil,
        sourcePageURL: String? = nil,
        sourceHost: String? = nil,
        qualityLabel: String? = nil,
        referer: String? = nil,
        userAgent: String? = nil,
        folderID: UUID? = nil
    ) {
        self.title = title
        self.downloadURL = downloadURL
        self.audioURL = audioURL
        self.posterURL = posterURL
        self.sourcePageURL = sourcePageURL
        self.sourceHost = sourceHost
        self.qualityLabel = qualityLabel
        self.referer = referer
        self.userAgent = userAgent
        self.folderID = folderID
    }

    /// Computes a deterministic key from the media URL(s) so duplicate enqueue
    /// requests reuse or resume the same download task.
    public var taskKey: String {
        let combined = [downloadURL.trimmingCharacters(in: .whitespacesAndNewlines),
                        audioURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""]
            .joined(separator: "|")
        let digest = SHA256.hash(data: Data(combined.utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    public func normalized() -> VideoDownloadRequest? {
        guard let validVideoURL = VideoDownloadURLValidator.validatedHTTPURL(from: downloadURL) else {
            return nil
        }
        let validAudio = audioURL.flatMap { VideoDownloadURLValidator.validatedHTTPURL(from: $0)?.absoluteString }
        let validPoster = posterURL.flatMap { VideoDownloadURLValidator.validatedHTTPURL(from: $0)?.absoluteString }
        let validPage = sourcePageURL.flatMap { VideoDownloadURLValidator.validatedHTTPURL(from: $0)?.absoluteString }
        let validReferer = referer.flatMap { VideoDownloadURLValidator.validatedHTTPURL(from: $0)?.absoluteString }
            ?? validPage

        let cleanedTitle = Self.sanitizeTitle(title, fallbackURL: validVideoURL)
        let resolvedHost: String? = {
            if let sourceHost {
                let trimmed = sourceHost.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
            if let validPage, let pageHost = URL(string: validPage)?.host, !pageHost.isEmpty {
                return pageHost
            }
            return validVideoURL.host
        }()

        let cleanedQuality = qualityLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedUA = userAgent?.trimmingCharacters(in: .whitespacesAndNewlines)

        return VideoDownloadRequest(
            title: cleanedTitle,
            downloadURL: validVideoURL.absoluteString,
            audioURL: validAudio,
            posterURL: validPoster,
            sourcePageURL: validPage,
            sourceHost: resolvedHost,
            qualityLabel: (cleanedQuality?.isEmpty == false) ? cleanedQuality : nil,
            referer: validReferer,
            userAgent: (cleanedUA?.isEmpty == false) ? cleanedUA : nil,
            folderID: folderID
        )
    }

    public static func sanitizeTitle(_ raw: String, fallbackURL: URL) -> String {
        let stripped = raw
            .replacingOccurrences(of: "[\r\n\t]+", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "[/:\\\\*?\"<>|]+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !stripped.isEmpty {
            return String(stripped.prefix(160))
        }
        let lastComponent = fallbackURL.deletingPathExtension().lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !lastComponent.isEmpty && lastComponent != "/" {
            return String(lastComponent.prefix(120))
        }
        return fallbackURL.host ?? "Video"
    }
}

public struct VideoDownloadItem: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public let taskKey: String
    public var title: String
    public var downloadURL: String
    public var audioURL: String?
    public var posterURL: String?
    public var sourceHost: String?
    public var sourcePageURL: String?
    public var referer: String?
    public var userAgent: String?
    public var qualityLabel: String?
    public var folderID: UUID
    public var status: VideoDownloadStatus
    public var progress: Double
    public var speedText: String
    public var downloadedBytes: Int64
    public var totalBytes: Int64?
    public var fileName: String
    public var fileSizeBytes: Int64
    public var durationSeconds: Double
    public var errorMessage: String?
    public let createdAt: Date
    public var completedAt: Date?
    public var isHLS: Bool
    public var fileExtension: String

    public init(
        id: UUID = UUID(),
        taskKey: String,
        title: String,
        downloadURL: String,
        audioURL: String? = nil,
        posterURL: String? = nil,
        sourceHost: String? = nil,
        sourcePageURL: String? = nil,
        referer: String? = nil,
        userAgent: String? = nil,
        qualityLabel: String? = nil,
        folderID: UUID = VideoFolder.defaultFolderUUID,
        status: VideoDownloadStatus = .pending,
        progress: Double = 0,
        speedText: String = "",
        downloadedBytes: Int64 = 0,
        totalBytes: Int64? = nil,
        fileName: String,
        fileSizeBytes: Int64 = 0,
        durationSeconds: Double = 0,
        errorMessage: String? = nil,
        createdAt: Date = Date(),
        completedAt: Date? = nil,
        isHLS: Bool = false,
        fileExtension: String = "mp4"
    ) {
        self.id = id
        self.taskKey = taskKey
        self.title = title
        self.downloadURL = downloadURL
        self.audioURL = audioURL
        self.posterURL = posterURL
        self.sourceHost = sourceHost
        self.sourcePageURL = sourcePageURL
        self.referer = referer
        self.userAgent = userAgent
        self.qualityLabel = qualityLabel
        self.folderID = folderID
        self.status = status
        self.progress = progress
        self.speedText = speedText
        self.downloadedBytes = downloadedBytes
        self.totalBytes = totalBytes
        self.fileName = fileName
        self.fileSizeBytes = fileSizeBytes
        self.durationSeconds = durationSeconds
        self.errorMessage = errorMessage
        self.createdAt = createdAt
        self.completedAt = completedAt
        self.isHLS = isHLS
        self.fileExtension = fileExtension
    }
}

public enum VideoDownloadURLValidator {
    public static func validatedHTTPURL(from raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 8192 else { return nil }
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = url.host,
              !host.isEmpty else {
            return nil
        }
        return url
    }

    public static func looksLikeHLSURL(_ raw: String) -> Bool {
        guard let url = URL(string: raw) else {
            return raw.lowercased().contains(".m3u8")
        }
        let pathExt = url.pathExtension.lowercased()
        if pathExt == "m3u8" || pathExt == "m3u" {
            return true
        }
        let loweredPath = url.path.lowercased()
        if loweredPath.contains(".m3u8") {
            return true
        }
        if let query = url.query?.lowercased(), query.contains("m3u8") {
            return true
        }
        return false
    }
}

/// Encodes and decodes `<scheme>://download-video?...` deep links between the
/// Safari Web Extension and the containing wBlock app.
public enum VideoDownloadLink {
    public static var scheme: String { WBlockAppConfiguration.appURLScheme }
    public static let downloadHost = "download-video"
    public static let downloadsTabHost = "downloads"

    public static func appURL(for request: VideoDownloadRequest, scheme customScheme: String? = nil) -> URL? {
        guard let normalized = request.normalized() else { return nil }
        var components = URLComponents()
        components.scheme = customScheme ?? scheme
        components.host = downloadHost
        if let data = try? JSONEncoder().encode(normalized) {
            let payload = base64URLEncode(data)
            components.queryItems = [URLQueryItem(name: "payload", value: payload)]
            if let url = components.url, url.absoluteString.count <= 16_384 {
                return url
            }
        }
        var items = [
            URLQueryItem(name: "url", value: normalized.downloadURL),
            URLQueryItem(name: "title", value: normalized.title),
        ]
        if let audio = normalized.audioURL { items.append(URLQueryItem(name: "audioUrl", value: audio)) }
        if let poster = normalized.posterURL { items.append(URLQueryItem(name: "poster", value: poster)) }
        if let host = normalized.sourceHost { items.append(URLQueryItem(name: "host", value: host)) }
        if let page = normalized.sourcePageURL { items.append(URLQueryItem(name: "pageUrl", value: page)) }
        if let quality = normalized.qualityLabel { items.append(URLQueryItem(name: "quality", value: quality)) }
        if let referer = normalized.referer { items.append(URLQueryItem(name: "referer", value: referer)) }
        if let folderID = normalized.folderID { items.append(URLQueryItem(name: "folderId", value: folderID.uuidString)) }
        components.queryItems = items
        return components.url
    }

    public static func parse(_ url: URL) -> VideoDownloadRequest? {
        guard WBlockAppConfiguration.isAcceptedURLScheme(url.scheme),
              url.host?.lowercased() == downloadHost,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let queryItems = components.queryItems else {
            return nil
        }

        if let payload = queryItems.first(where: { $0.name == "payload" })?.value,
           let data = base64URLDecode(payload),
           let decoded = try? JSONDecoder().decode(VideoDownloadRequest.self, from: data) {
            return decoded.normalized()
        }

        func value(_ name: String) -> String? {
            queryItems.first(where: { $0.name == name })?.value
        }

        guard let rawDownloadURL = value("url") ?? value("downloadUrl") else {
            return nil
        }
        let folderUUID = (value("folderId") ?? value("folderID")).flatMap(UUID.init(uuidString:))
        let request = VideoDownloadRequest(
            title: value("title") ?? "",
            downloadURL: rawDownloadURL,
            audioURL: value("audioUrl"),
            posterURL: value("poster"),
            sourcePageURL: value("pageUrl"),
            sourceHost: value("host"),
            qualityLabel: value("quality"),
            referer: value("referer"),
            userAgent: value("userAgent"),
            folderID: folderUUID
        )
        return request.normalized()
    }

    public static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func base64URLDecode(_ string: String) -> Data? {
        var base64 = string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder > 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }
        return Data(base64Encoded: base64)
    }
}

/// Shared App Group preferences read by both the Safari extension handler and
/// the containing app.
public enum VideoDownloadPreferences {
    public static let snifferEnabledKey = "videoSnifferEnabled"
    public static let mobileLongPressEnabledKey = "videoSnifferMobileLongPressEnabled"
    public static let m3u8ConcurrencyKey = "videoDownloaderM3U8Concurrency"
    public static let lastFolderIDKey = "videoDownloaderLastFolderID"
    public static let sharedFoldersKey = "videoDownloaderSharedFolders"

    public static let defaultConcurrency = 6
    public static let minConcurrency = 1
    public static let maxConcurrency = 16

    private static func defaults(groupIdentifier: String? = nil) -> UserDefaults {
        if let groupIdentifier, let custom = GroupIdentifier.shared.userDefaults(for: groupIdentifier) {
            return custom
        }
        return GroupIdentifier.shared.sharedDefaults ?? .standard
    }

    public static func isSnifferEnabled(groupIdentifier: String? = nil) -> Bool {
        let store = defaults(groupIdentifier: groupIdentifier)
        if store.object(forKey: snifferEnabledKey) == nil {
            return true
        }
        return store.bool(forKey: snifferEnabledKey)
    }

    public static func setSnifferEnabled(_ enabled: Bool, groupIdentifier: String? = nil) {
        defaults(groupIdentifier: groupIdentifier).set(enabled, forKey: snifferEnabledKey)
    }

    public static func isMobileLongPressEnabled(groupIdentifier: String? = nil) -> Bool {
        let store = defaults(groupIdentifier: groupIdentifier)
        if store.object(forKey: mobileLongPressEnabledKey) == nil {
            return false
        }
        return store.bool(forKey: mobileLongPressEnabledKey)
    }

    public static func setMobileLongPressEnabled(_ enabled: Bool, groupIdentifier: String? = nil) {
        defaults(groupIdentifier: groupIdentifier).set(enabled, forKey: mobileLongPressEnabledKey)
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
