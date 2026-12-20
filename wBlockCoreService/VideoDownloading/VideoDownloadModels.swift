//
//  VideoDownloadModels.swift
//  wBlockCoreService
//
//  Data models, URL deep-link codec, preferences, and extension handoff queue
//  for the built-in Safari video sniffer and native downloader.
//

import CryptoKit
import Foundation
internal import WBEngine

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
    public var cookieHeader: String?
    public var folderID: UUID?
    public var subtitleURL: String?
    public var preferredAudioLanguage: String?
    public var streamKind: MediaStreamKind?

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
        cookieHeader: String? = nil,
        folderID: UUID? = nil,
        subtitleURL: String? = nil,
        preferredAudioLanguage: String? = nil,
        streamKind: MediaStreamKind? = nil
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
        self.cookieHeader = cookieHeader
        self.folderID = folderID
        self.subtitleURL = subtitleURL
        self.preferredAudioLanguage = preferredAudioLanguage
        self.streamKind = streamKind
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
        let cleanedCookie = VideoDownloadURLValidator.sanitizedCookieHeader(cookieHeader)
        let validSubtitle = subtitleURL.flatMap { VideoDownloadURLValidator.validatedHTTPURL(from: $0)?.absoluteString }
        let cleanedAudioLang = VideoEnginePlanner.normalizedLanguageTag(preferredAudioLanguage)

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
            cookieHeader: cleanedCookie,
            folderID: folderID,
            subtitleURL: validSubtitle,
            preferredAudioLanguage: cleanedAudioLang,
            streamKind: streamKind
        )
    }

    public static func sanitizeTitle(_ raw: String, fallbackURL: URL) -> String {
        VideoURLValidator.sanitizeTitle(raw, fallbackURL: fallbackURL)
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
    public var cookieHeader: String?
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
    public var subtitleURL: String?
    public var subtitleFileName: String?
    public var preferredAudioLanguage: String?
    public var streamKind: MediaStreamKind?

    public var resolvedStreamKind: MediaStreamKind {
        if let streamKind { return streamKind }
        if isHLS { return .hls }
        return VideoEnginePlanner.classifyStreamKind(url: downloadURL)
    }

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
        cookieHeader: String? = nil,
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
        fileExtension: String = "mp4",
        subtitleURL: String? = nil,
        subtitleFileName: String? = nil,
        preferredAudioLanguage: String? = nil,
        streamKind: MediaStreamKind? = nil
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
        self.cookieHeader = cookieHeader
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
        self.subtitleURL = subtitleURL
        self.subtitleFileName = subtitleFileName
        self.preferredAudioLanguage = preferredAudioLanguage
        self.streamKind = streamKind
    }
}

public extension VideoURLValidator {
    /// Ensures cookies captured from a webpage are only sent to the same host or
    /// registrable domain, and never downgraded from HTTPS to plaintext HTTP.
    static func shouldAttachCookie(
        to targetURL: URL,
        sourcePageURL: String?,
        fallbackHost: String?
    ) -> Bool {
        guard let targetHost = targetURL.host?.lowercased(), !targetHost.isEmpty else {
            return false
        }
        let targetScheme = targetURL.scheme?.lowercased()
        let parsedSource = sourcePageURL.flatMap(URL.init(string:))
        if parsedSource?.scheme?.lowercased() == "https", targetScheme != "https" {
            return false
        }
        let originHost = (parsedSource?.host ?? fallbackHost)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard let originHost, !originHost.isEmpty else { return false }

        if targetHost == originHost { return true }
        if targetHost.hasSuffix("." + originHost) || originHost.hasSuffix("." + targetHost) {
            return true
        }
        if let targetSite = WBEngine.registrableDomain(of: targetHost),
           let originSite = WBEngine.registrableDomain(of: originHost),
           targetSite == originSite {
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
        guard var normalized = request.normalized() else { return nil }
        // Never leak session cookies into inter-app URL deep links.
        normalized.cookieHeader = nil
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
