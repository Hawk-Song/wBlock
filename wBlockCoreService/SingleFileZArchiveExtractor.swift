//
//  SingleFileZArchiveExtractor.swift
//  wBlockCoreService
//
//  Zero-dependency native Swift unpacker for SingleFileZ self-extracting HTML/ZIP
//  archives and shared offline WKContentRuleList helper so archived pages render
//  with JavaScript completely disabled and zero outbound network requests.
//

import Compression
import Foundation
import WebKit

public struct ExtractedSingleFileZArchive: Sendable {
    public let directoryURL: URL
    public let indexHTMLURL: URL
    public let sourceURL: String?
    public let savedAt: Date?

    public func cleanup() {
        try? FileManager.default.removeItem(at: directoryURL)
    }
}

public enum SingleFileZExtractionError: LocalizedError, Sendable {
    case notASingleFileZArchive
    case corruptedArchive(String)
    case unsupportedCompressionMethod(UInt16)
    case entryLimitExceeded
    case sizeLimitExceeded
    case unsafeEntryPath(String)
    case missingIndexHTML

    public var errorDescription: String? {
        switch self {
        case .notASingleFileZArchive:
            return "File is not a SingleFileZ self-extracting ZIP archive."
        case .corruptedArchive(let reason):
            return "Corrupted SingleFileZ archive: \(reason)"
        case .unsupportedCompressionMethod(let method):
            return "Unsupported ZIP compression method (\(method))."
        case .entryLimitExceeded:
            return "SingleFileZ archive contains too many entries."
        case .sizeLimitExceeded:
            return "SingleFileZ archive exceeds maximum safe extracted size."
        case .unsafeEntryPath(let path):
            return "Unsafe path inside SingleFileZ archive: \(path)"
        case .missingIndexHTML:
            return "SingleFileZ archive does not contain index.html."
        }
    }
}

public enum SingleFileZArchiveExtractor {
    public static let maxEntryCount = 2_500
    public static let maxTotalUncompressedBytes: Int64 = 128 * 1024 * 1024
    public static let maxSingleEntryBytes: Int64 = 40 * 1024 * 1024

    private static let eocdSignature: UInt32 = 0x06054b50
    private static let cdSignature: UInt32 = 0x02014b50
    private static let localSignature: UInt32 = 0x04034b50

    private struct ZipEntryRecord {
        let name: String
        let method: UInt16
        let compressedSize: Int
        let uncompressedSize: Int
        let localHeaderOffset: Int
    }

    private struct ManifestPayload: Decodable {
        let url: String?
        let archiveTime: String?
    }

    /// Fast heuristic check for SingleFileZ self-extracting HTML/ZIP files.
    public static func isSingleFileZArchive(_ data: Data) -> Bool {
        guard data.count >= 64 else { return false }
        let prefix = String(decoding: data.prefix(2048), as: UTF8.self).lowercased()
        let hasSFZMarker = prefix.contains("data-sfz") || prefix.contains("singlefilez")
        guard hasSFZMarker else { return false }
        return findEndOfCentralDirectory(in: data) != nil
    }

    public static func isSingleFileZArchive(at fileURL: URL) -> Bool {
        guard let data = try? Data(contentsOf: fileURL, options: .mappedIfSafe) else { return false }
        return isSingleFileZArchive(data)
    }

    /// Extracts `(title, sourceURL, savedAt)` from a SingleFileZ archive without writing to disk.
    public static func extractMetadata(from data: Data) -> (title: String?, sourceURL: String?, savedAt: Date?)? {
        guard isSingleFileZArchive(data),
              let entries = try? parseCentralDirectory(in: data) else {
            return nil
        }

        var sourceURL: String?
        var savedAt: Date?
        if let manifestEntry = entries.first(where: { $0.name == "manifest.json" || $0.name.hasSuffix("/manifest.json") }),
           let manifestData = try? inflateEntry(manifestEntry, from: data),
           let manifest = try? JSONDecoder().decode(ManifestPayload.self, from: manifestData) {
            if let rawURL = manifest.url,
               let valid = VideoDownloadURLValidator.validatedHTTPURL(from: rawURL) {
                sourceURL = valid.absoluteString
            }
            if let rawTime = manifest.archiveTime {
                let isoFrac = ISO8601DateFormatter()
                isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                savedAt = isoFrac.date(from: rawTime) ?? ISO8601DateFormatter().date(from: rawTime)
            }
        }

        var title: String?
        let prologueSnippet = String(decoding: data.prefix(4096), as: UTF8.self)
        title = extractTitleTag(from: prologueSnippet)
        if title == nil,
           let indexEntry = entries.first(where: { $0.name == "index.html" || $0.name.hasSuffix("/index.html") }),
           let indexData = try? inflateEntry(indexEntry, from: data) {
            let headSnippet = String(decoding: indexData.prefix(64 * 1024), as: UTF8.self)
            title = extractTitleTag(from: headSnippet)
        }

        return (title, sourceURL, savedAt)
    }

    /// Unpacks a SingleFileZ `.html` archive into a private temporary directory so
    /// `WKWebView` can render `index.html` and all local assets with JavaScript disabled.
    public static func extractToTemporaryDirectory(from fileURL: URL) throws -> ExtractedSingleFileZArchive {
        let data = try Data(contentsOf: fileURL, options: .mappedIfSafe)
        return try extractToTemporaryDirectory(from: data)
    }

    public static func extractToTemporaryDirectory(from data: Data) throws -> ExtractedSingleFileZArchive {
        guard isSingleFileZArchive(data) else {
            throw SingleFileZExtractionError.notASingleFileZArchive
        }
        let entries = try parseCentralDirectory(in: data)
        guard entries.count <= maxEntryCount else {
            throw SingleFileZExtractionError.entryLimitExceeded
        }

        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("wblock-sfz-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)

        var totalWritten: Int64 = 0
        var indexHTMLURL: URL?
        var sourceURL: String?
        var savedAt: Date?

        do {
            for entry in entries {
                let cleanRelative = try sanitizedRelativePath(entry.name)
                guard !cleanRelative.isEmpty else { continue }
                if entry.name.hasSuffix("/") {
                    let dirURL = tempRoot.appendingPathComponent(cleanRelative, isDirectory: true)
                    try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
                    continue
                }

                let inflated = try inflateEntry(entry, from: data)
                totalWritten += Int64(inflated.count)
                guard totalWritten <= maxTotalUncompressedBytes else {
                    throw SingleFileZExtractionError.sizeLimitExceeded
                }

                let destURL = tempRoot.appendingPathComponent(cleanRelative, isDirectory: false).standardizedFileURL
                let standardizedRoot = tempRoot.standardizedFileURL.path
                guard destURL.path.hasPrefix(standardizedRoot + "/") else {
                    throw SingleFileZExtractionError.unsafeEntryPath(entry.name)
                }

                try FileManager.default.createDirectory(
                    at: destURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try inflated.write(to: destURL, options: .atomic)

                if cleanRelative == "index.html" || (indexHTMLURL == nil && cleanRelative.hasSuffix("/index.html")) {
                    indexHTMLURL = destURL
                }
                if cleanRelative == "manifest.json" || cleanRelative.hasSuffix("/manifest.json"),
                   let manifest = try? JSONDecoder().decode(ManifestPayload.self, from: inflated) {
                    if let rawURL = manifest.url,
                       let valid = VideoDownloadURLValidator.validatedHTTPURL(from: rawURL) {
                        sourceURL = valid.absoluteString
                    }
                    if let rawTime = manifest.archiveTime {
                        let isoFrac = ISO8601DateFormatter()
                        isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                        savedAt = isoFrac.date(from: rawTime) ?? ISO8601DateFormatter().date(from: rawTime)
                    }
                }
            }

            guard let resolvedIndex = indexHTMLURL else {
                throw SingleFileZExtractionError.missingIndexHTML
            }
            return ExtractedSingleFileZArchive(
                directoryURL: tempRoot,
                indexHTMLURL: resolvedIndex,
                sourceURL: sourceURL,
                savedAt: savedAt
            )
        } catch {
            try? FileManager.default.removeItem(at: tempRoot)
            throw error
        }
    }

    // MARK: - Low-Level ZIP Parser & Raw DEFLATE Inflater

    private static func readUInt16LE(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private static func findEndOfCentralDirectory(in data: Data) -> (eocdOffset: Int, entryCount: Int, cdSize: Int, cdOffset: Int)? {
        let count = data.count
        guard count >= 22 else { return nil }
        // SingleFileZ appends `--></body></html>` after EOCD, so scan back from count - 22.
        let minOffset = max(0, count - 65_557 - 512)
        var pos = count - 22
        while pos >= minOffset {
            if readUInt32LE(data, at: pos) == eocdSignature {
                let entryCount = Int(readUInt16LE(data, at: pos + 10))
                let cdSize = Int(readUInt32LE(data, at: pos + 12))
                let cdOffset = Int(readUInt32LE(data, at: pos + 16))
                let actualCDStart = pos - cdSize
                if actualCDStart >= 0 && actualCDStart + 4 <= pos {
                    if entryCount == 0 || readUInt32LE(data, at: actualCDStart) == cdSignature {
                        return (pos, entryCount, cdSize, cdOffset)
                    }
                }
            }
            pos -= 1
        }
        return nil
    }

    private static func parseCentralDirectory(in data: Data) throws -> [ZipEntryRecord] {
        guard let eocd = findEndOfCentralDirectory(in: data) else {
            throw SingleFileZExtractionError.corruptedArchive("End of central directory not found.")
        }
        guard eocd.entryCount <= maxEntryCount else {
            throw SingleFileZExtractionError.entryLimitExceeded
        }

        let actualCDStart = eocd.eocdOffset - eocd.cdSize
        let baseDelta = actualCDStart - eocd.cdOffset
        var cursor = actualCDStart
        let cdEnd = eocd.eocdOffset
        var records: [ZipEntryRecord] = []
        records.reserveCapacity(eocd.entryCount)

        for _ in 0..<eocd.entryCount {
            guard cursor + 46 <= cdEnd else {
                throw SingleFileZExtractionError.corruptedArchive("Truncated central directory entry.")
            }
            guard readUInt32LE(data, at: cursor) == cdSignature else {
                throw SingleFileZExtractionError.corruptedArchive("Invalid central directory signature.")
            }
            let method = readUInt16LE(data, at: cursor + 10)
            let compressedSize = Int(readUInt32LE(data, at: cursor + 20))
            let uncompressedSize = Int(readUInt32LE(data, at: cursor + 24))
            let nameLen = Int(readUInt16LE(data, at: cursor + 28))
            let extraLen = Int(readUInt16LE(data, at: cursor + 30))
            let commentLen = Int(readUInt16LE(data, at: cursor + 32))
            let rawLocalOffset = Int(readUInt32LE(data, at: cursor + 42))
            let absLocalOffset = rawLocalOffset + baseDelta

            let nameStart = cursor + 46
            let nameEnd = nameStart + nameLen
            guard nameEnd <= cdEnd else {
                throw SingleFileZExtractionError.corruptedArchive("Truncated entry filename.")
            }
            let name = String(decoding: data[nameStart..<nameEnd], as: UTF8.self)
            guard absLocalOffset >= 0, absLocalOffset + 30 <= data.count else {
                throw SingleFileZExtractionError.corruptedArchive("Invalid local header offset.")
            }

            records.append(ZipEntryRecord(
                name: name,
                method: method,
                compressedSize: compressedSize,
                uncompressedSize: uncompressedSize,
                localHeaderOffset: absLocalOffset
            ))
            cursor = nameEnd + extraLen + commentLen
        }

        return records
    }

    private static func inflateEntry(_ entry: ZipEntryRecord, from data: Data) throws -> Data {
        guard Int64(entry.uncompressedSize) <= maxSingleEntryBytes else {
            throw SingleFileZExtractionError.sizeLimitExceeded
        }
        let localOffset = entry.localHeaderOffset
        guard localOffset + 30 <= data.count,
              readUInt32LE(data, at: localOffset) == localSignature else {
            throw SingleFileZExtractionError.corruptedArchive("Invalid local file header for \(entry.name).")
        }
        let localNameLen = Int(readUInt16LE(data, at: localOffset + 26))
        let localExtraLen = Int(readUInt16LE(data, at: localOffset + 28))
        let payloadStart = localOffset + 30 + localNameLen + localExtraLen
        let payloadEnd = payloadStart + entry.compressedSize
        guard payloadStart >= 0, payloadEnd <= data.count else {
            throw SingleFileZExtractionError.corruptedArchive("Truncated payload for \(entry.name).")
        }

        let compressedSlice = data.subdata(in: payloadStart..<payloadEnd)
        switch entry.method {
        case 0:
            return compressedSlice
        case 8:
            return try inflateRawDeflate(compressedSlice, expectedSize: entry.uncompressedSize)
        default:
            throw SingleFileZExtractionError.unsupportedCompressionMethod(entry.method)
        }
    }

    private static func inflateRawDeflate(_ compressed: Data, expectedSize: Int) throws -> Data {
        if compressed.isEmpty {
            return Data()
        }
        let dummy = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        defer { dummy.deallocate() }

        var stream = compression_stream(
            dst_ptr: dummy,
            dst_size: 0,
            src_ptr: dummy,
            src_size: 0,
            state: nil
        )
        let initStatus = compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB)
        guard initStatus != COMPRESSION_STATUS_ERROR else {
            throw SingleFileZExtractionError.corruptedArchive("Failed to initialize DEFLATE decoder.")
        }
        defer { compression_stream_destroy(&stream) }

        let chunkCapacity = 65_536
        let dstBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkCapacity)
        defer { dstBuffer.deallocate() }

        var output = Data()
        if expectedSize > 0 && Int64(expectedSize) <= maxSingleEntryBytes {
            output.reserveCapacity(expectedSize)
        }

        try compressed.withUnsafeBytes { rawBuf in
            guard let basePtr = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
            stream.src_ptr = basePtr
            stream.src_size = compressed.count

            while true {
                stream.dst_ptr = dstBuffer
                stream.dst_size = chunkCapacity
                let status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let produced = chunkCapacity - stream.dst_size
                if produced > 0 {
                    if Int64(output.count + produced) > maxSingleEntryBytes {
                        throw SingleFileZExtractionError.sizeLimitExceeded
                    }
                    output.append(dstBuffer, count: produced)
                }
                if status == COMPRESSION_STATUS_END {
                    break
                }
                if status == COMPRESSION_STATUS_ERROR {
                    throw SingleFileZExtractionError.corruptedArchive("Raw DEFLATE decompression failed.")
                }
                if produced == 0 && stream.src_size == 0 {
                    break
                }
            }
        }

        return output
    }

    private static func sanitizedRelativePath(_ rawPath: String) throws -> String {
        if rawPath.contains("\0") || rawPath.hasPrefix("/") || rawPath.hasPrefix("\\") {
            throw SingleFileZExtractionError.unsafeEntryPath(rawPath)
        }
        let normalized = rawPath.replacingOccurrences(of: "\\", with: "/")
        let segments = normalized.split(separator: "/").map(String.init)
        var safe: [String] = []
        for seg in segments {
            if seg.isEmpty || seg == "." { continue }
            if seg == ".." {
                throw SingleFileZExtractionError.unsafeEntryPath(rawPath)
            }
            safe.append(seg)
        }
        return safe.joined(separator: "/")
    }

    private static func extractTitleTag(from snippet: String) -> String? {
        guard let titleRange = snippet.range(of: "<title[^>]*>([\\s\\S]*?)</title>", options: [.regularExpression, .caseInsensitive]) else {
            return nil
        }
        let fullTag = String(snippet[titleRange])
        guard let openEnd = fullTag.firstIndex(of: ">"),
              let closeStart = fullTag.range(of: "</title>", options: [.caseInsensitive, .backwards])?.lowerBound,
              openEnd < closeStart else {
            return nil
        }
        let rawTitle = String(fullTag[fullTag.index(after: openEnd)..<closeStart])
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return rawTitle.isEmpty ? nil : rawTitle
    }
}

/// Shared WebKit content rule list blocking every `http://` and `https://` subresource
/// request so offline readers and PDF/Image exporters stay 100% network-isolated even
/// when viewing externally imported HTML archives that lack a CSP meta tag.
@MainActor
public enum OfflineWebViewSecurity {
    private static var cachedRuleList: WKContentRuleList?
    private static let ruleIdentifier = "com.wblock.offline-block-remote-v1"
    private static let ruleJSON = """
    [
      {
        "trigger": {
          "url-filter": "^https?://"
        },
        "action": {
          "type": "block"
        }
      }
    ]
    """

    public static func blockRemoteSubresourcesRuleList() async -> WKContentRuleList? {
        if let cached = cachedRuleList {
            return cached
        }
        guard let store = WKContentRuleListStore.default() else {
            return nil
        }
        let compiled: WKContentRuleList? = await withCheckedContinuation { continuation in
            store.compileContentRuleList(forIdentifier: ruleIdentifier, encodedContentRuleList: ruleJSON) { list, _ in
                continuation.resume(returning: list)
            }
        }
        if let compiled {
            cachedRuleList = compiled
        }
        return compiled
    }
}
