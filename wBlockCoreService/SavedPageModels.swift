//
//  SavedPageModels.swift
//  wBlockCoreService
//
//  Data models, URL deep-link codec, metadata parser, and atomic chunked
//  storage for SingleFile offline HTML page archives.
//

import Foundation
#if os(iOS)
import UIKit
#endif

public enum PageExportIntent: String, Codable, CaseIterable, Hashable, Sendable {
    case pdf
    case image
}

public struct SavedPageNavigationRequest: Equatable, Hashable, Sendable {
    public let pageID: UUID?
    public let exportIntent: PageExportIntent?

    public init(pageID: UUID? = nil, exportIntent: PageExportIntent? = nil) {
        self.pageID = pageID
        self.exportIntent = exportIntent
    }
}

public struct SavedPageItem: Codable, Identifiable, Equatable, Hashable, Sendable {
    public let id: UUID
    public var title: String
    public var sourceURL: String
    public var sourceHost: String?
    public var fileName: String
    public var relativeFilePath: String
    public var fileSizeBytes: Int64
    public var resourceCount: Int
    public var selectionOnly: Bool
    public var viewportWidth: Int?
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        title: String,
        sourceURL: String,
        sourceHost: String? = nil,
        fileName: String,
        relativeFilePath: String,
        fileSizeBytes: Int64,
        resourceCount: Int = 0,
        selectionOnly: Bool = false,
        viewportWidth: Int? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.title = title
        self.sourceURL = sourceURL
        self.sourceHost = sourceHost
        self.fileName = fileName
        self.relativeFilePath = relativeFilePath
        self.fileSizeBytes = fileSizeBytes
        self.resourceCount = resourceCount
        self.selectionOnly = selectionOnly
        self.viewportWidth = viewportWidth
        self.createdAt = createdAt
    }

    public var displayHost: String {
        if let sourceHost, !sourceHost.isEmpty { return sourceHost }
        if let host = URL(string: sourceURL)?.host, !host.isEmpty { return host }
        return "Local Archive"
    }
}

/// Self-contained archived HTML handoff envelope transferred between the Safari
/// Web Extension and the containing app via local-only expiring `UIPasteboard`
/// when an iOS free-signed build has no granted App Group container.
public struct SavedPagePasteboardHandoff: Codable, Equatable, Sendable {
    public static let pasteboardType = "com.wblock.saved-page-handoff"
    public static let handoffTTL: TimeInterval = 180

    public let token: String
    public let pageID: UUID
    public let title: String
    public let sourceURL: String
    public let sourceHost: String?
    public let fileName: String
    public let resourceCount: Int
    public let selectionOnly: Bool
    public let viewportWidth: Int?
    public let savedAt: Date
    public let payloadData: Data
    public let isCompressed: Bool

    public init(
        token: String = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased(),
        pageID: UUID,
        title: String,
        sourceURL: String,
        sourceHost: String?,
        fileName: String,
        resourceCount: Int,
        selectionOnly: Bool,
        viewportWidth: Int?,
        savedAt: Date,
        htmlData: Data
    ) {
        self.token = token
        self.pageID = pageID
        self.title = title
        self.sourceURL = sourceURL
        self.sourceHost = sourceHost
        self.fileName = fileName
        self.resourceCount = resourceCount
        self.selectionOnly = selectionOnly
        self.viewportWidth = viewportWidth
        self.savedAt = savedAt

        if let compressed = try? (htmlData as NSData).compressed(using: .lzfse) as Data,
           compressed.count < htmlData.count {
            self.payloadData = compressed
            self.isCompressed = true
        } else {
            self.payloadData = htmlData
            self.isCompressed = false
        }
    }

    public func decodedHTMLData() throws -> Data {
        let raw: Data
        if isCompressed {
            raw = try (payloadData as NSData).decompressed(using: .lzfse) as Data
        } else {
            raw = payloadData
        }
        guard !raw.isEmpty else {
            throw SavedPageStorageError.invalidHTMLFile
        }
        guard Int64(raw.count) <= SavedPageStorage.maxArchiveBytes else {
            throw SavedPageStorageError.payloadTooLarge
        }
        return raw
    }

    public func encodedEnvelope() throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(self)
    }

    public static func decodedEnvelope(from data: Data) throws -> SavedPagePasteboardHandoff {
        let decoder = PropertyListDecoder()
        return try decoder.decode(SavedPagePasteboardHandoff.self, from: data)
    }

    #if os(iOS)
    @discardableResult
    public static func writeToPasteboard(_ handoff: SavedPagePasteboardHandoff) throws -> String {
        let data = try handoff.encodedEnvelope()
        UIPasteboard.general.setItems(
            [[pasteboardType: data]],
            options: [
                .localOnly: true,
                .expirationDate: Date().addingTimeInterval(handoffTTL),
            ]
        )
        return handoff.token
    }

    public static func consumeFromPasteboard(expectedToken: String) -> SavedPagePasteboardHandoff? {
        guard !expectedToken.isEmpty,
              let data = UIPasteboard.general.data(forPasteboardType: pasteboardType),
              let handoff = try? decodedEnvelope(from: data),
              handoff.token == expectedToken else {
            return nil
        }
        // Clear our temporary handoff payload so archived HTML never lingers on the clipboard.
        UIPasteboard.general.setItems([], options: [:])
        return handoff
    }
    #endif
}

/// Deep-link builder and parser for `<scheme>://saved-pages`,
/// `<scheme>://saved-pages?id=<uuid>`, `<scheme>://saved-pages?id=<uuid>&export=pdf|image`,
/// and optional `handoff=pasteboard&token=<token>` parameters.
public enum SavedPageLink {
    public static var scheme: String { WBlockAppConfiguration.appURLScheme }
    public static let savedPagesHost = "saved-pages"

    public static func appURL(
        pageID: UUID? = nil,
        exportIntent: PageExportIntent? = nil,
        pasteboardToken: String? = nil,
        scheme customScheme: String? = nil
    ) -> URL {
        let resolvedScheme = customScheme ?? scheme
        var components = URLComponents()
        components.scheme = resolvedScheme
        components.host = savedPagesHost
        var queryItems: [URLQueryItem] = []
        if let pageID {
            queryItems.append(URLQueryItem(name: "id", value: pageID.uuidString))
        }
        if let pasteboardToken, !pasteboardToken.isEmpty {
            queryItems.append(URLQueryItem(name: "handoff", value: "pasteboard"))
            queryItems.append(URLQueryItem(name: "token", value: pasteboardToken))
        }
        if let exportIntent {
            queryItems.append(URLQueryItem(name: "export", value: exportIntent.rawValue))
        }
        if !queryItems.isEmpty {
            components.queryItems = queryItems
        }
        return components.url ?? URL(string: "\(resolvedScheme)://\(savedPagesHost)")!
    }

    /// Returns `(matched, pageID, exportIntent, pasteboardToken)` so callers can
    /// distinguish "not a saved-pages link" from "open saved-pages tab" and consume
    /// an optional local pasteboard handoff payload on free-signed iOS builds.
    public static func parse(_ url: URL) -> (
        matched: Bool,
        pageID: UUID?,
        exportIntent: PageExportIntent?,
        pasteboardToken: String?
    ) {
        guard WBlockAppConfiguration.isAcceptedURLScheme(url.scheme),
              url.host?.lowercased() == savedPagesHost else {
            return (false, nil, nil, nil)
        }
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let items = components?.queryItems ?? []
        let rawID = items.first(where: { $0.name == "id" })?.value
        let pageID = rawID.flatMap(UUID.init(uuidString:))
        let rawExport = items.first(where: { $0.name == "export" })?.value?.lowercased()
        let exportIntent = rawExport.flatMap(PageExportIntent.init(rawValue:))
        let handoffKind = items.first(where: { $0.name == "handoff" })?.value?.lowercased()
        let rawToken = items.first(where: { $0.name == "token" })?.value?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let pasteboardToken = (handoffKind == "pasteboard" && rawToken?.isEmpty == false) ? rawToken : nil
        return (true, pageID, exportIntent, pasteboardToken)
    }
}

public enum SavedPageStorageError: LocalizedError, Sendable {
    case unavailableContainer
    case invalidUploadID
    case invalidUploadParameters
    case uploadNotFound
    case invalidChunk
    case incompleteUpload(received: Int, expected: Int)
    case payloadTooLarge
    case invalidHTMLFile

    public var errorDescription: String? {
        switch self {
        case .unavailableContainer:
            return "Unable to access shared storage for saved pages."
        case .invalidUploadID:
            return "Invalid saved page upload identifier."
        case .invalidUploadParameters:
            return "Invalid saved page upload parameters."
        case .uploadNotFound:
            return "Saved page upload session not found."
        case .invalidChunk:
            return "Invalid chunk payload while saving page."
        case .incompleteUpload(let received, let expected):
            return "Incomplete saved page upload (\(received)/\(expected) chunks)."
        case .payloadTooLarge:
            return "Archived page exceeds the maximum allowed size."
        case .invalidHTMLFile:
            return "Selected file is not a valid HTML archive."
        }
    }
}

private struct SavedPageUploadManifest: Codable, Sendable {
    let uploadID: String
    let title: String
    let sourceURL: String
    let sourceHost: String?
    let fileName: String
    let totalChunks: Int
    let expectedTotalBytes: Int64
    let resourceCount: Int
    let selectionOnly: Bool
    let viewportWidth: Int?
    let savedAt: Date
    let createdAt: Date
}

/// Thread-safe disk storage shared by `WebExtensionRequestHandler` (inside the
/// Safari Web Extension process) and `SavedPageManager` (inside the main app).
private final class SavedPageContainerOverrideBox: @unchecked Sendable {
    private let lock = NSLock()
    private var overrideURL: URL?

    func get() -> URL? {
        lock.lock()
        defer { lock.unlock() }
        return overrideURL
    }

    func set(_ url: URL?) {
        lock.lock()
        overrideURL = url
        lock.unlock()
    }
}

public enum SavedPageStorage {
    public static let maxArchiveBytes: Int64 = 50 * 1024 * 1024
    public static let maxChunks = 512
    private static let archiveFolderName = "SavedPages"
    private static let uploadsFolderName = "SavedPagesPendingUploads"
    private static let indexFileName = "saved_pages.json"
    private static let staleUploadTTL: TimeInterval = 3600
    private static let lock = NSLock()
    private static let containerOverride = SavedPageContainerOverrideBox()
    private static let lockFileName = ".saved_pages.lock"

    /// Acquires both an in-process mutex and a cross-process POSIX advisory file lock
    /// so the Safari Web Extension and main app never lose updates on `saved_pages.json`.
    private static func withCrossProcessLock<T>(containerURL: URL?, _ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }

        var fd: Int32 = -1
        if let baseDir = baseDirectory(containerURL: containerURL) {
            try? FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
            let lockPath = baseDir.appendingPathComponent(lockFileName).path
            fd = open(lockPath, O_CREAT | O_RDWR, 0o600)
            if fd >= 0 {
                flock(fd, LOCK_EX)
            }
        }
        defer {
            if fd >= 0 {
                flock(fd, LOCK_UN)
                close(fd)
            }
        }
        return try body()
    }

    public static func setContainerURLOverride(_ url: URL?) {
        containerOverride.set(url)
    }

    static var hasContainerURLOverride: Bool {
        containerOverride.get() != nil
    }

    public static func baseDirectory(containerURL: URL? = nil) -> URL? {
        if let containerURL {
            return containerURL
        }
        if let testOverride = containerOverride.get() {
            return testOverride
        }
        if let shared = GroupIdentifier.shared.sharedContainerURL {
            return shared
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("wBlock", isDirectory: true)
    }

    public static func archivesDirectory(containerURL: URL? = nil) -> URL? {
        baseDirectory(containerURL: containerURL)?.appendingPathComponent(archiveFolderName, isDirectory: true)
    }

    private static func uploadsDirectory(containerURL: URL? = nil) -> URL? {
        baseDirectory(containerURL: containerURL)?.appendingPathComponent(uploadsFolderName, isDirectory: true)
    }

    private static func indexURL(containerURL: URL? = nil) -> URL? {
        archivesDirectory(containerURL: containerURL)?.appendingPathComponent(indexFileName)
    }

    public static func sanitizeTitle(_ raw: String, fallbackURL: String? = nil) -> String {
        let cleaned = raw
            .replacingOccurrences(of: "[\r\n\t]+", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleaned.isEmpty {
            return String(cleaned.prefix(180))
        }
        if let fallbackURL, let host = URL(string: fallbackURL)?.host, !host.isEmpty {
            return host
        }
        return "Saved Page"
    }

    public static func sanitizeFileName(_ raw: String, fallbackTitle: String) -> String {
        let candidate = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = candidate.isEmpty ? fallbackTitle : candidate
        var safe = base
            .replacingOccurrences(of: "[\r\n\t]+", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "[/:\\\\*?\"<>|]+", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if safe.isEmpty {
            safe = "Saved Page"
        }
        if !safe.lowercased().hasSuffix(".html") && !safe.lowercased().hasSuffix(".htm") {
            safe += ".html"
        }
        if safe.count > 160 {
            let ext = ".html"
            safe = String(safe.prefix(160 - ext.count)).trimmingCharacters(in: .whitespacesAndNewlines) + ext
        }
        return safe
    }

    private static func isValidUploadID(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= 64 else { return false }
        return id.unicodeScalars.allSatisfy { scalar in
            (scalar >= "a" && scalar <= "z")
                || (scalar >= "A" && scalar <= "Z")
                || (scalar >= "0" && scalar <= "9")
                || scalar == "_" || scalar == "-"
        }
    }

    /// Parses SingleFile / SingleFileZ metadata (`manifest.json`, `url: ...`,
    /// `saved date: ...`) and `<title>` from an HTML archive when importing files.
    public static func extractMetadata(fromHTMLData data: Data) -> (title: String?, sourceURL: String?, savedAt: Date?) {
        if let sfzMeta = SingleFileZArchiveExtractor.extractMetadata(from: data) {
            return sfzMeta
        }

        let prefixData = data.prefix(256 * 1024)
        let snippet = String(decoding: prefixData, as: UTF8.self)

        var extractedURL: String?
        var extractedDate: Date?
        if let commentRange = snippet.range(of: "<!--([\\s\\S]*?)-->", options: .regularExpression) {
            let comment = String(snippet[commentRange])
            for line in comment.components(separatedBy: .newlines) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.lowercased().hasPrefix("url:") {
                    let candidate = String(trimmed.dropFirst(4)).trimmingCharacters(in: .whitespaces)
                    if let valid = VideoDownloadURLValidator.validatedHTTPURL(from: candidate) {
                        extractedURL = valid.absoluteString
                    }
                } else if trimmed.lowercased().hasPrefix("saved date:") {
                    let dateStr = String(trimmed.dropFirst(11)).trimmingCharacters(in: .whitespaces)
                    if let parsed = ISO8601DateFormatter().date(from: dateStr) {
                        extractedDate = parsed
                    } else {
                        let isoFrac = ISO8601DateFormatter()
                        isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                        extractedDate = isoFrac.date(from: dateStr)
                    }
                }
            }
        }

        var extractedTitle: String?
        if let titleRange = snippet.range(of: "<title[^>]*>([\\s\\S]*?)</title>", options: [.regularExpression, .caseInsensitive]) {
            let fullTag = String(snippet[titleRange])
            if let openEnd = fullTag.firstIndex(of: ">"),
               let closeStart = fullTag.range(of: "</title>", options: [.caseInsensitive, .backwards])?.lowerBound,
               openEnd < closeStart {
                let rawTitle = String(fullTag[fullTag.index(after: openEnd)..<closeStart])
                    .replacingOccurrences(of: "&amp;", with: "&")
                    .replacingOccurrences(of: "&lt;", with: "<")
                    .replacingOccurrences(of: "&gt;", with: ">")
                    .replacingOccurrences(of: "&quot;", with: "\"")
                    .replacingOccurrences(of: "&#39;", with: "'")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !rawTitle.isEmpty {
                    extractedTitle = rawTitle
                }
            }
        }

        return (extractedTitle, extractedURL, extractedDate)
    }

    public static func loadIndex(containerURL: URL? = nil) -> [SavedPageItem] {
        withCrossProcessLock(containerURL: containerURL) {
            loadIndexLocked(containerURL: containerURL)
        }
    }

    private static func loadIndexLocked(containerURL: URL?) -> [SavedPageItem] {
        guard let url = indexURL(containerURL: containerURL),
              let data = try? Data(contentsOf: url) else {
            return []
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let items = (try? decoder.decode([SavedPageItem].self, from: data)) ?? []
        return items.sorted { $0.createdAt > $1.createdAt }
    }

    private static func saveIndexLocked(_ items: [SavedPageItem], containerURL: URL?) throws {
        guard let dir = archivesDirectory(containerURL: containerURL),
              let url = indexURL(containerURL: containerURL) else {
            throw SavedPageStorageError.unavailableContainer
        }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(items)
        try data.write(to: url, options: .atomic)
    }

    public static func fileURL(for item: SavedPageItem, containerURL: URL? = nil) -> URL? {
        guard let dir = archivesDirectory(containerURL: containerURL) else { return nil }
        let safeComponent = URL(fileURLWithPath: item.relativeFilePath).lastPathComponent
        guard !safeComponent.isEmpty, safeComponent == item.relativeFilePath else { return nil }
        let resolved = dir.appendingPathComponent(safeComponent)
        return FileManager.default.fileExists(atPath: resolved.path) ? resolved : nil
    }

    public static func beginUpload(
        uploadID: String,
        title: String,
        sourceURL: String,
        sourceHost: String?,
        fileName: String,
        totalChunks: Int,
        expectedTotalBytes: Int64,
        resourceCount: Int,
        selectionOnly: Bool,
        viewportWidth: Int? = nil,
        savedAt: Date = Date(),
        containerURL: URL? = nil
    ) throws {
        guard isValidUploadID(uploadID) else {
            throw SavedPageStorageError.invalidUploadID
        }
        guard totalChunks >= 1, totalChunks <= maxChunks,
              expectedTotalBytes > 0, expectedTotalBytes <= maxArchiveBytes else {
            throw SavedPageStorageError.invalidUploadParameters
        }
        guard let uploadsDir = uploadsDirectory(containerURL: containerURL) else {
            throw SavedPageStorageError.unavailableContainer
        }

        try withCrossProcessLock(containerURL: containerURL) {
            cleanupStaleUploadsLocked(in: uploadsDir)
            let sessionDir = uploadsDir.appendingPathComponent(uploadID, isDirectory: true)
            try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)

            let cleanTitle = sanitizeTitle(title, fallbackURL: sourceURL)
            let cleanFile = sanitizeFileName(fileName, fallbackTitle: cleanTitle)
            let cleanHost = sourceHost?.trimmingCharacters(in: .whitespacesAndNewlines)
            let sanitizedViewportWidth: Int? = viewportWidth.flatMap { width in
                width >= 240 && width <= 4096 ? width : nil
            }
            let manifest = SavedPageUploadManifest(
                uploadID: uploadID,
                title: cleanTitle,
                sourceURL: sourceURL,
                sourceHost: (cleanHost?.isEmpty == false) ? cleanHost : URL(string: sourceURL)?.host,
                fileName: cleanFile,
                totalChunks: totalChunks,
                expectedTotalBytes: expectedTotalBytes,
                resourceCount: max(0, resourceCount),
                selectionOnly: selectionOnly,
                viewportWidth: sanitizedViewportWidth,
                savedAt: savedAt,
                createdAt: Date()
            )
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(manifest)
            try data.write(to: sessionDir.appendingPathComponent("manifest.json"), options: .atomic)
        }
    }

    public static func appendChunk(
        uploadID: String,
        chunkIndex: Int,
        base64Data: String,
        containerURL: URL? = nil
    ) throws {
        guard isValidUploadID(uploadID) else {
            throw SavedPageStorageError.invalidUploadID
        }
        guard chunkIndex >= 0, chunkIndex < maxChunks else {
            throw SavedPageStorageError.invalidChunk
        }
        guard let uploadsDir = uploadsDirectory(containerURL: containerURL) else {
            throw SavedPageStorageError.unavailableContainer
        }
        guard let chunkBytes = Data(base64Encoded: base64Data, options: .ignoreUnknownCharacters) else {
            throw SavedPageStorageError.invalidChunk
        }

        try withCrossProcessLock(containerURL: containerURL) {
            let sessionDir = uploadsDir.appendingPathComponent(uploadID, isDirectory: true)
            let manifestURL = sessionDir.appendingPathComponent("manifest.json")
            guard let manifestData = try? Data(contentsOf: manifestURL) else {
                throw SavedPageStorageError.uploadNotFound
            }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            guard let manifest = try? decoder.decode(SavedPageUploadManifest.self, from: manifestData) else {
                throw SavedPageStorageError.uploadNotFound
            }
            guard chunkIndex < manifest.totalChunks else {
                throw SavedPageStorageError.invalidChunk
            }
            let chunkURL = sessionDir.appendingPathComponent(String(format: "chunk_%05d.bin", chunkIndex))
            try chunkBytes.write(to: chunkURL, options: .atomic)
        }
    }

    private static func assembleUploadLocked(
        uploadID: String,
        uploadsDir: URL
    ) throws -> (manifest: SavedPageUploadManifest, htmlData: Data) {
        let sessionDir = uploadsDir.appendingPathComponent(uploadID, isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: sessionDir)
        }

        let manifestURL = sessionDir.appendingPathComponent("manifest.json")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let manifestData = try? Data(contentsOf: manifestURL),
              let manifest = try? decoder.decode(SavedPageUploadManifest.self, from: manifestData) else {
            throw SavedPageStorageError.uploadNotFound
        }

        var combined = Data()
        combined.reserveCapacity(Int(min(manifest.expectedTotalBytes, maxArchiveBytes)))
        var receivedCount = 0
        for idx in 0..<manifest.totalChunks {
            let chunkURL = sessionDir.appendingPathComponent(String(format: "chunk_%05d.bin", idx))
            guard let chunkData = try? Data(contentsOf: chunkURL) else {
                throw SavedPageStorageError.incompleteUpload(received: receivedCount, expected: manifest.totalChunks)
            }
            if Int64(combined.count) + Int64(chunkData.count) > maxArchiveBytes {
                throw SavedPageStorageError.payloadTooLarge
            }
            combined.append(chunkData)
            receivedCount += 1
        }
        guard !combined.isEmpty else {
            throw SavedPageStorageError.invalidHTMLFile
        }
        return (manifest, combined)
    }

    /// Reassembles a staged chunked upload into a `SavedPagePasteboardHandoff` and
    /// cleans up the extension's temporary upload directory without writing an orphan
    /// archive file into the extension's private sandbox.
    public static func assembleUploadForHandoff(
        uploadID: String,
        containerURL: URL? = nil
    ) throws -> (item: SavedPageItem, handoff: SavedPagePasteboardHandoff) {
        guard isValidUploadID(uploadID) else {
            throw SavedPageStorageError.invalidUploadID
        }
        guard let uploadsDir = uploadsDirectory(containerURL: containerURL) else {
            throw SavedPageStorageError.unavailableContainer
        }

        let assembled = try withCrossProcessLock(containerURL: containerURL) {
            try assembleUploadLocked(uploadID: uploadID, uploadsDir: uploadsDir)
        }

        let pageID = UUID()
        let relativeName = "\(pageID.uuidString).html"
        let item = SavedPageItem(
            id: pageID,
            title: assembled.manifest.title,
            sourceURL: assembled.manifest.sourceURL,
            sourceHost: assembled.manifest.sourceHost,
            fileName: assembled.manifest.fileName,
            relativeFilePath: relativeName,
            fileSizeBytes: Int64(assembled.htmlData.count),
            resourceCount: assembled.manifest.resourceCount,
            selectionOnly: assembled.manifest.selectionOnly,
            viewportWidth: assembled.manifest.viewportWidth,
            createdAt: assembled.manifest.savedAt
        )
        let handoff = SavedPagePasteboardHandoff(
            pageID: pageID,
            title: assembled.manifest.title,
            sourceURL: assembled.manifest.sourceURL,
            sourceHost: assembled.manifest.sourceHost,
            fileName: assembled.manifest.fileName,
            resourceCount: assembled.manifest.resourceCount,
            selectionOnly: assembled.manifest.selectionOnly,
            viewportWidth: assembled.manifest.viewportWidth,
            savedAt: assembled.manifest.savedAt,
            htmlData: assembled.htmlData
        )
        return (item, handoff)
    }

    public static func finishUpload(
        uploadID: String,
        containerURL: URL? = nil
    ) throws -> SavedPageItem {
        guard isValidUploadID(uploadID) else {
            throw SavedPageStorageError.invalidUploadID
        }
        guard let uploadsDir = uploadsDirectory(containerURL: containerURL),
              let archivesDir = archivesDirectory(containerURL: containerURL) else {
            throw SavedPageStorageError.unavailableContainer
        }

        return try withCrossProcessLock(containerURL: containerURL) {
            let (manifest, combined) = try assembleUploadLocked(uploadID: uploadID, uploadsDir: uploadsDir)

            try FileManager.default.createDirectory(at: archivesDir, withIntermediateDirectories: true)
            let pageID = UUID()
            let relativeName = "\(pageID.uuidString).html"
            let destURL = archivesDir.appendingPathComponent(relativeName)
            try combined.write(to: destURL, options: .atomic)

            let item = SavedPageItem(
                id: pageID,
                title: manifest.title,
                sourceURL: manifest.sourceURL,
                sourceHost: manifest.sourceHost,
                fileName: manifest.fileName,
                relativeFilePath: relativeName,
                fileSizeBytes: Int64(combined.count),
                resourceCount: manifest.resourceCount,
                selectionOnly: manifest.selectionOnly,
                viewportWidth: manifest.viewportWidth,
                createdAt: manifest.savedAt
            )
            var items = loadIndexLocked(containerURL: containerURL)
            items.insert(item, at: 0)
            try saveIndexLocked(items, containerURL: containerURL)
            return item
        }
    }

    public static func cancelUpload(uploadID: String, containerURL: URL? = nil) {
        guard isValidUploadID(uploadID),
              let uploadsDir = uploadsDirectory(containerURL: containerURL) else { return }
        withCrossProcessLock(containerURL: containerURL) {
            try? FileManager.default.removeItem(at: uploadsDir.appendingPathComponent(uploadID, isDirectory: true))
        }
    }

    public static func saveArchiveData(
        _ data: Data,
        id: UUID = UUID(),
        title: String? = nil,
        sourceURL: String? = nil,
        sourceHost: String? = nil,
        fileName: String? = nil,
        resourceCount: Int = 0,
        selectionOnly: Bool = false,
        viewportWidth: Int? = nil,
        savedAt: Date? = nil,
        containerURL: URL? = nil
    ) throws -> SavedPageItem {
        guard !data.isEmpty else {
            throw SavedPageStorageError.invalidHTMLFile
        }
        guard Int64(data.count) <= maxArchiveBytes else {
            throw SavedPageStorageError.payloadTooLarge
        }
        guard let archivesDir = archivesDirectory(containerURL: containerURL) else {
            throw SavedPageStorageError.unavailableContainer
        }

        let extracted = extractMetadata(fromHTMLData: data)
        let resolvedURL = sourceURL ?? extracted.sourceURL ?? ""
        let explicitTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let fileStem = fileName.map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent }
        let rawTitle = (explicitTitle?.isEmpty == false ? explicitTitle : nil)
            ?? extracted.title
            ?? fileStem
            ?? ""
        let resolvedTitle = sanitizeTitle(rawTitle, fallbackURL: resolvedURL)
        let resolvedFile = sanitizeFileName(fileName ?? "", fallbackTitle: resolvedTitle)
        let explicitHost = sourceHost?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedHost = (explicitHost?.isEmpty == false ? explicitHost : nil) ?? URL(string: resolvedURL)?.host
        let resolvedDate = savedAt ?? extracted.savedAt ?? Date()
        let sanitizedViewportWidth: Int? = viewportWidth.flatMap { width in
            width >= 240 && width <= 4096 ? width : nil
        }

        return try withCrossProcessLock(containerURL: containerURL) {
            try FileManager.default.createDirectory(at: archivesDir, withIntermediateDirectories: true)
            let pageID = id
            let relativeName = "\(pageID.uuidString).html"
            let destURL = archivesDir.appendingPathComponent(relativeName)
            try data.write(to: destURL, options: .atomic)

            let item = SavedPageItem(
                id: pageID,
                title: resolvedTitle,
                sourceURL: resolvedURL,
                sourceHost: resolvedHost,
                fileName: resolvedFile,
                relativeFilePath: relativeName,
                fileSizeBytes: Int64(data.count),
                resourceCount: max(0, resourceCount),
                selectionOnly: selectionOnly,
                viewportWidth: sanitizedViewportWidth,
                createdAt: resolvedDate
            )
            var items = loadIndexLocked(containerURL: containerURL)
            items.removeAll { $0.id == pageID }
            items.insert(item, at: 0)
            try saveIndexLocked(items, containerURL: containerURL)
            return item
        }
    }

    @discardableResult
    public static func rename(id: UUID, newTitle: String, containerURL: URL? = nil) -> [SavedPageItem] {
        withCrossProcessLock(containerURL: containerURL) {
            var items = loadIndexLocked(containerURL: containerURL)
            if let idx = items.firstIndex(where: { $0.id == id }) {
                let cleanTitle = sanitizeTitle(newTitle, fallbackURL: items[idx].sourceURL)
                items[idx].title = cleanTitle
                items[idx].fileName = sanitizeFileName(cleanTitle, fallbackTitle: cleanTitle)
                try? saveIndexLocked(items, containerURL: containerURL)
            }
            return items
        }
    }

    @discardableResult
    public static func delete(id: UUID, containerURL: URL? = nil) -> [SavedPageItem] {
        withCrossProcessLock(containerURL: containerURL) {
            var items = loadIndexLocked(containerURL: containerURL)
            if let idx = items.firstIndex(where: { $0.id == id }) {
                let removed = items.remove(at: idx)
                if let dir = archivesDirectory(containerURL: containerURL) {
                    let safeName = URL(fileURLWithPath: removed.relativeFilePath).lastPathComponent
                    if !safeName.isEmpty && safeName == removed.relativeFilePath {
                        try? FileManager.default.removeItem(at: dir.appendingPathComponent(safeName))
                    }
                }
                try? saveIndexLocked(items, containerURL: containerURL)
            }
            return items
        }
    }

    public static func deleteAll(containerURL: URL? = nil) {
        withCrossProcessLock(containerURL: containerURL) {
            let items = loadIndexLocked(containerURL: containerURL)
            if let dir = archivesDirectory(containerURL: containerURL) {
                for item in items {
                    let safeName = URL(fileURLWithPath: item.relativeFilePath).lastPathComponent
                    if !safeName.isEmpty && safeName == item.relativeFilePath {
                        try? FileManager.default.removeItem(at: dir.appendingPathComponent(safeName))
                    }
                }
            }
            try? saveIndexLocked([], containerURL: containerURL)
        }
    }

    private static func cleanupStaleUploadsLocked(in uploadsDir: URL) {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: uploadsDir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: .skipsHiddenFiles
        ) else { return }
        let cutoff = Date().addingTimeInterval(-staleUploadTTL)
        for entry in entries {
            let modDate = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if modDate < cutoff {
                try? FileManager.default.removeItem(at: entry)
            }
        }
    }
}
