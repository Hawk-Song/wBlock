//
//  M3U8PlaylistParser.swift
//  wBlockCoreService
//
//  Pure-Swift RFC 8216 HLS (M3U8) parser and AES-128-CBC segment decryptor.
//

import CommonCrypto
import Foundation

public struct M3U8ByteRange: Equatable, Hashable, Codable, Sendable {
    public let length: Int64
    public let offset: Int64

    public init(length: Int64, offset: Int64) {
        self.length = length
        self.offset = offset
    }

    public var httpRangeHeaderValue: String {
        let end = max(offset, offset + length - 1)
        return "bytes=\(offset)-\(end)"
    }
}

public struct M3U8EncryptionKey: Equatable, Hashable, Codable, Sendable {
    public enum Method: String, Codable, Sendable {
        case none = "NONE"
        case aes128 = "AES-128"
        case sampleAES = "SAMPLE-AES"
        case other = "OTHER"
    }

    public let method: Method
    public let uri: URL?
    public let ivHex: String?

    public init(method: Method, uri: URL?, ivHex: String?) {
        self.method = method
        self.uri = uri
        self.ivHex = ivHex
    }
}

public struct M3U8MapSegment: Equatable, Hashable, Codable, Sendable {
    public let uri: URL
    public let byteRange: M3U8ByteRange?

    public init(uri: URL, byteRange: M3U8ByteRange?) {
        self.uri = uri
        self.byteRange = byteRange
    }
}

public struct M3U8Segment: Equatable, Hashable, Codable, Sendable {
    public let index: Int
    public let mediaSequence: UInt64
    public let duration: Double
    public let uri: URL
    public let byteRange: M3U8ByteRange?
    public let encryptionKey: M3U8EncryptionKey?
    public let initMap: M3U8MapSegment?

    public init(
        index: Int,
        mediaSequence: UInt64,
        duration: Double,
        uri: URL,
        byteRange: M3U8ByteRange? = nil,
        encryptionKey: M3U8EncryptionKey? = nil,
        initMap: M3U8MapSegment? = nil
    ) {
        self.index = index
        self.mediaSequence = mediaSequence
        self.duration = duration
        self.uri = uri
        self.byteRange = byteRange
        self.encryptionKey = encryptionKey
        self.initMap = initMap
    }
}

public struct M3U8AudioRendition: Equatable, Hashable, Codable, Sendable {
    public let groupID: String
    public let name: String
    public let language: String?
    public let isDefault: Bool
    public let isAutoSelect: Bool
    public let uri: URL?

    public init(
        groupID: String,
        name: String,
        language: String?,
        isDefault: Bool,
        isAutoSelect: Bool,
        uri: URL?
    ) {
        self.groupID = groupID
        self.name = name
        self.language = language
        self.isDefault = isDefault
        self.isAutoSelect = isAutoSelect
        self.uri = uri
    }
}

public struct M3U8VariantStream: Equatable, Hashable, Codable, Sendable {
    public let uri: URL
    public let bandwidth: Int
    public let width: Int?
    public let height: Int?
    public let codecs: String?
    public let audioGroupID: String?
    public let audioURI: URL?

    public init(
        uri: URL,
        bandwidth: Int,
        width: Int? = nil,
        height: Int? = nil,
        codecs: String? = nil,
        audioGroupID: String? = nil,
        audioURI: URL? = nil
    ) {
        self.uri = uri
        self.bandwidth = bandwidth
        self.width = width
        self.height = height
        self.codecs = codecs
        self.audioGroupID = audioGroupID
        self.audioURI = audioURI
    }

    public var qualityLabel: String {
        if let height, height > 0 {
            return "\(height)p"
        }
        if bandwidth > 0 {
            let kbps = max(1, bandwidth / 1000)
            return "\(kbps) kbps"
        }
        return "Auto"
    }
}

public struct M3U8MediaPlaylist: Equatable, Sendable {
    public let baseURL: URL
    public let mediaSequence: UInt64
    public let targetDuration: Double
    public let segments: [M3U8Segment]
    public let isFMP4: Bool

    public init(
        baseURL: URL,
        mediaSequence: UInt64,
        targetDuration: Double,
        segments: [M3U8Segment],
        isFMP4: Bool
    ) {
        self.baseURL = baseURL
        self.mediaSequence = mediaSequence
        self.targetDuration = targetDuration
        self.segments = segments
        self.isFMP4 = isFMP4
    }

    public var totalDuration: Double {
        segments.reduce(0) { $0 + max(0, $1.duration) }
    }
}

public struct M3U8MasterPlaylist: Equatable, Sendable {
    public let baseURL: URL
    public let variants: [M3U8VariantStream]
    public let audioRenditions: [M3U8AudioRendition]

    public init(
        baseURL: URL,
        variants: [M3U8VariantStream],
        audioRenditions: [M3U8AudioRendition]
    ) {
        self.baseURL = baseURL
        self.variants = variants
        self.audioRenditions = audioRenditions
    }

    /// Selects the highest quality playable stream (preferring resolution then bandwidth).
    public var preferredVariant: M3U8VariantStream? {
        variants.max { lhs, rhs in
            let lhsHeight = lhs.height ?? 0
            let rhsHeight = rhs.height ?? 0
            if lhsHeight != rhsHeight { return lhsHeight < rhsHeight }
            return lhs.bandwidth < rhs.bandwidth
        }
    }
}

public enum M3U8ParsedPlaylist: Equatable, Sendable {
    case master(M3U8MasterPlaylist)
    case media(M3U8MediaPlaylist)
}

public enum M3U8ParserError: LocalizedError, Equatable {
    case invalidPlaylist
    case emptyPlaylist
    case unsupportedEncryption(String)
    case invalidAESKeyLength(Int)
    case decryptionFailed(Int32)

    public var errorDescription: String? {
        switch self {
        case .invalidPlaylist:
            return "Invalid M3U8 playlist format."
        case .emptyPlaylist:
            return "M3U8 playlist contains no playable streams or segments."
        case .unsupportedEncryption(let method):
            return "Unsupported HLS encryption method: \(method)."
        case .invalidAESKeyLength(let length):
            return "Invalid AES-128 key length: \(length) bytes."
        case .decryptionFailed(let status):
            return "Failed to decrypt HLS segment (status \(status))."
        }
    }
}

public enum M3U8PlaylistParser {
    public static func parse(_ content: String, baseURL: URL) throws -> M3U8ParsedPlaylist {
        let lines = content
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }

        guard lines.contains(where: { $0.hasPrefix("#EXTM3U") }) else {
            throw M3U8ParserError.invalidPlaylist
        }

        if lines.contains(where: { $0.hasPrefix("#EXT-X-STREAM-INF:") }) {
            return .master(try parseMaster(lines: lines, baseURL: baseURL))
        }
        return .media(try parseMedia(lines: lines, baseURL: baseURL))
    }

    private static func parseMaster(lines: [String], baseURL: URL) throws -> M3U8MasterPlaylist {
        var audioRenditions: [M3U8AudioRendition] = []
        for line in lines where line.hasPrefix("#EXT-X-MEDIA:") {
            let attrs = parseAttributes(String(line.dropFirst("#EXT-X-MEDIA:".count)))
            guard attrs["TYPE"]?.uppercased() == "AUDIO",
                  let groupID = attrs["GROUP-ID"], !groupID.isEmpty else {
                continue
            }
            let uri = attrs["URI"].flatMap { resolveURL($0, relativeTo: baseURL) }
            audioRenditions.append(M3U8AudioRendition(
                groupID: groupID,
                name: attrs["NAME"] ?? "Audio",
                language: attrs["LANGUAGE"],
                isDefault: attrs["DEFAULT"]?.uppercased() == "YES",
                isAutoSelect: attrs["AUTOSELECT"]?.uppercased() == "YES",
                uri: uri
            ))
        }

        var variants: [M3U8VariantStream] = []
        var pendingStreamAttrs: [String: String]?
        for line in lines {
            if line.isEmpty { continue }
            if line.hasPrefix("#EXT-X-STREAM-INF:") {
                pendingStreamAttrs = parseAttributes(String(line.dropFirst("#EXT-X-STREAM-INF:".count)))
                continue
            }
            if line.hasPrefix("#") { continue }
            if let attrs = pendingStreamAttrs {
                pendingStreamAttrs = nil
                guard let resolved = resolveURL(line, relativeTo: baseURL) else { continue }
                let bandwidth = Int(attrs["BANDWIDTH"] ?? "") ?? 0
                let (width, height) = parseResolution(attrs["RESOLUTION"])
                let audioGroup = attrs["AUDIO"]
                let matchedAudio = audioGroup.flatMap { group -> URL? in
                    let groupMatches = audioRenditions.filter { $0.groupID == group && $0.uri != nil }
                    return (groupMatches.first(where: \.isDefault)
                        ?? groupMatches.first(where: \.isAutoSelect)
                        ?? groupMatches.first)?.uri
                }
                variants.append(M3U8VariantStream(
                    uri: resolved,
                    bandwidth: bandwidth,
                    width: width,
                    height: height,
                    codecs: attrs["CODECS"],
                    audioGroupID: audioGroup,
                    audioURI: matchedAudio
                ))
            }
        }

        guard !variants.isEmpty else {
            throw M3U8ParserError.emptyPlaylist
        }
        return M3U8MasterPlaylist(baseURL: baseURL, variants: variants, audioRenditions: audioRenditions)
    }

    private static func parseMedia(lines: [String], baseURL: URL) throws -> M3U8MediaPlaylist {
        var mediaSequence: UInt64 = 0
        var targetDuration: Double = 0
        var currentKey: M3U8EncryptionKey?
        var currentMap: M3U8MapSegment?
        var pendingDuration: Double?
        var pendingByteRange: M3U8ByteRange?
        var previousRangeEndByURI: [URL: Int64] = [:]
        var segments: [M3U8Segment] = []
        var sawFMP4 = false

        for line in lines {
            if line.isEmpty { continue }
            if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                let raw = line.dropFirst("#EXT-X-MEDIA-SEQUENCE:".count).trimmingCharacters(in: .whitespaces)
                mediaSequence = UInt64(raw) ?? 0
                continue
            }
            if line.hasPrefix("#EXT-X-TARGETDURATION:") {
                let raw = line.dropFirst("#EXT-X-TARGETDURATION:".count).trimmingCharacters(in: .whitespaces)
                targetDuration = Double(raw) ?? 0
                continue
            }
            if line.hasPrefix("#EXT-X-KEY:") {
                let attrs = parseAttributes(String(line.dropFirst("#EXT-X-KEY:".count)))
                let rawMethod = attrs["METHOD"]?.uppercased() ?? "NONE"
                switch rawMethod {
                case "NONE":
                    currentKey = nil
                case "AES-128":
                    let uri = attrs["URI"].flatMap { resolveURL($0, relativeTo: baseURL) }
                    currentKey = M3U8EncryptionKey(method: .aes128, uri: uri, ivHex: attrs["IV"])
                case "SAMPLE-AES":
                    currentKey = M3U8EncryptionKey(
                        method: .sampleAES,
                        uri: attrs["URI"].flatMap { resolveURL($0, relativeTo: baseURL) },
                        ivHex: attrs["IV"]
                    )
                default:
                    currentKey = M3U8EncryptionKey(
                        method: .other,
                        uri: attrs["URI"].flatMap { resolveURL($0, relativeTo: baseURL) },
                        ivHex: attrs["IV"]
                    )
                }
                continue
            }
            if line.hasPrefix("#EXT-X-MAP:") {
                let attrs = parseAttributes(String(line.dropFirst("#EXT-X-MAP:".count)))
                if let uriRaw = attrs["URI"], let mapURL = resolveURL(uriRaw, relativeTo: baseURL) {
                    let byteRange = attrs["BYTERANGE"].flatMap { parseByteRange($0, defaultOffset: 0) }
                    currentMap = M3U8MapSegment(uri: mapURL, byteRange: byteRange)
                    sawFMP4 = true
                }
                continue
            }
            if line.hasPrefix("#EXT-X-BYTERANGE:") {
                let raw = String(line.dropFirst("#EXT-X-BYTERANGE:".count))
                // Offset may be omitted; if so, resolve when the URI line arrives.
                pendingByteRange = parseByteRange(raw, defaultOffset: -1)
                continue
            }
            if line.hasPrefix("#EXTINF:") {
                let raw = line.dropFirst("#EXTINF:".count)
                let durationStr = raw.split(separator: ",", maxSplits: 1).first.map(String.init) ?? ""
                pendingDuration = Double(durationStr.trimmingCharacters(in: .whitespaces)) ?? 0
                continue
            }
            if line.hasPrefix("#") { continue }

            // Segment URI line
            guard let segmentURL = resolveURL(line, relativeTo: baseURL) else {
                pendingDuration = nil
                pendingByteRange = nil
                continue
            }
            let duration = pendingDuration ?? 0
            pendingDuration = nil

            var resolvedRange: M3U8ByteRange?
            if let rawRange = pendingByteRange {
                let offset = rawRange.offset >= 0 ? rawRange.offset : (previousRangeEndByURI[segmentURL] ?? 0)
                resolvedRange = M3U8ByteRange(length: rawRange.length, offset: offset)
                previousRangeEndByURI[segmentURL] = offset + rawRange.length
                pendingByteRange = nil
            }

            let ext = segmentURL.pathExtension.lowercased()
            if ext == "m4s" || ext == "mp4" || ext == "m4v" || ext == "m4a" {
                sawFMP4 = true
            }

            let index = segments.count
            segments.append(M3U8Segment(
                index: index,
                mediaSequence: mediaSequence + UInt64(index),
                duration: duration,
                uri: segmentURL,
                byteRange: resolvedRange,
                encryptionKey: currentKey,
                initMap: currentMap
            ))
        }

        guard !segments.isEmpty else {
            throw M3U8ParserError.emptyPlaylist
        }
        return M3U8MediaPlaylist(
            baseURL: baseURL,
            mediaSequence: mediaSequence,
            targetDuration: targetDuration,
            segments: segments,
            isFMP4: sawFMP4 || currentMap != nil
        )
    }

    public static func resolveURL(_ raw: String, relativeTo baseURL: URL) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let direct = URL(string: trimmed), direct.scheme != nil {
            return direct
        }
        return URL(string: trimmed, relativeTo: baseURL)?.absoluteURL
    }

    public static func parseAttributes(_ raw: String) -> [String: String] {
        var result: [String: String] = [:]
        var index = raw.startIndex
        while index < raw.endIndex {
            while index < raw.endIndex && (raw[index] == "," || raw[index] == " " || raw[index] == "\t") {
                index = raw.index(after: index)
            }
            guard index < raw.endIndex else { break }

            let keyStart = index
            while index < raw.endIndex && raw[index] != "=" && raw[index] != "," {
                index = raw.index(after: index)
            }
            let key = raw[keyStart..<index].trimmingCharacters(in: .whitespaces).uppercased()
            guard index < raw.endIndex, raw[index] == "=" else { continue }
            index = raw.index(after: index) // skip '='

            let value: String
            if index < raw.endIndex && raw[index] == "\"" {
                index = raw.index(after: index)
                let valStart = index
                while index < raw.endIndex && raw[index] != "\"" {
                    index = raw.index(after: index)
                }
                value = String(raw[valStart..<index])
                if index < raw.endIndex {
                    index = raw.index(after: index)
                }
            } else {
                let valStart = index
                while index < raw.endIndex && raw[index] != "," {
                    index = raw.index(after: index)
                }
                value = raw[valStart..<index].trimmingCharacters(in: .whitespaces)
            }
            if !key.isEmpty {
                result[key] = value
            }
        }
        return result
    }

    private static func parseResolution(_ raw: String?) -> (Int?, Int?) {
        guard let raw else { return (nil, nil) }
        let parts = raw.lowercased().split(separator: "x")
        guard parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]) else {
            return (nil, nil)
        }
        return (w, h)
    }

    private static func parseByteRange(_ raw: String, defaultOffset: Int64) -> M3U8ByteRange? {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = cleaned.split(separator: "@", maxSplits: 1)
        guard let length = Int64(parts[0]), length > 0 else { return nil }
        let offset = parts.count == 2 ? (Int64(parts[1]) ?? defaultOffset) : defaultOffset
        return M3U8ByteRange(length: length, offset: offset)
    }
}

/// AES-128-CBC HLS segment decryption using Apple's CommonCrypto.
public enum M3U8AESDecryptor {
    public static func decrypt(
        _ encrypted: Data,
        key: Data,
        ivHex: String?,
        mediaSequence: UInt64
    ) throws -> Data {
        guard key.count == kCCKeySizeAES128 else {
            throw M3U8ParserError.invalidAESKeyLength(key.count)
        }
        guard !encrypted.isEmpty else { return encrypted }

        let ivData = makeIV(ivHex: ivHex, mediaSequence: mediaSequence)
        let outCapacity = encrypted.count + kCCBlockSizeAES128
        var outBytes = Data(count: outCapacity)
        var outLength: size_t = 0

        let status: CCCryptorStatus = outBytes.withUnsafeMutableBytes { outBuf in
            encrypted.withUnsafeBytes { inBuf in
                key.withUnsafeBytes { keyBuf in
                    ivData.withUnsafeBytes { ivBuf in
                        CCCrypt(
                            CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyBuf.baseAddress,
                            kCCKeySizeAES128,
                            ivBuf.baseAddress,
                            inBuf.baseAddress,
                            encrypted.count,
                            outBuf.baseAddress,
                            outCapacity,
                            &outLength
                        )
                    }
                }
            }
        }

        guard status == kCCSuccess else {
            throw M3U8ParserError.decryptionFailed(status)
        }
        outBytes.count = outLength
        return outBytes
    }

    public static func makeIV(ivHex: String?, mediaSequence: UInt64) -> Data {
        if let ivHex {
            let trimmed = ivHex.trimmingCharacters(in: .whitespacesAndNewlines)
            let stripped = trimmed.hasPrefix("0x") || trimmed.hasPrefix("0X")
                ? String(trimmed.dropFirst(2))
                : trimmed
            if !stripped.isEmpty {
                let padded = stripped.count < 32
                    ? String(repeating: "0", count: 32 - stripped.count) + stripped
                    : String(stripped.suffix(32))
                var bytes = [UInt8]()
                bytes.reserveCapacity(16)
                var idx = padded.startIndex
                for _ in 0..<16 {
                    let next = padded.index(idx, offsetBy: 2)
                    if let byte = UInt8(padded[idx..<next], radix: 16) {
                        bytes.append(byte)
                    } else {
                        bytes.append(0)
                    }
                    idx = next
                }
                if bytes.count == 16 {
                    return Data(bytes)
                }
            }
        }

        // RFC 8216 Section 5.2: 128-bit unsigned big-endian Media Sequence Number.
        var iv = Data(count: 16)
        var bigEndianSeq = mediaSequence.bigEndian
        withUnsafeBytes(of: &bigEndianSeq) { seqBytes in
            iv.replaceSubrange(8..<16, with: seqBytes)
        }
        return iv
    }
}
