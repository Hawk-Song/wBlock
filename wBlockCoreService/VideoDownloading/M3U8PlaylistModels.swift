//
//  M3U8PlaylistModels.swift
//  wBlockCoreService
//
//  Data models and track selection helpers for RFC 8216 HLS (M3U8) playlists,
//  including multi-audio renditions, WebVTT subtitles, and Apple-native codec preference.
//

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

public struct M3U8SubtitleRendition: Equatable, Hashable, Codable, Sendable {
    public let groupID: String
    public let name: String
    public let language: String?
    public let isDefault: Bool
    public let isAutoSelect: Bool
    public let isForced: Bool
    public let uri: URL?

    public init(
        groupID: String,
        name: String,
        language: String?,
        isDefault: Bool,
        isAutoSelect: Bool,
        isForced: Bool = false,
        uri: URL?
    ) {
        self.groupID = groupID
        self.name = name
        self.language = language
        self.isDefault = isDefault
        self.isAutoSelect = isAutoSelect
        self.isForced = isForced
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
    public let subtitleGroupID: String?
    public let subtitleURI: URL?

    public init(
        uri: URL,
        bandwidth: Int,
        width: Int? = nil,
        height: Int? = nil,
        codecs: String? = nil,
        audioGroupID: String? = nil,
        audioURI: URL? = nil,
        subtitleGroupID: String? = nil,
        subtitleURI: URL? = nil
    ) {
        self.uri = uri
        self.bandwidth = bandwidth
        self.width = width
        self.height = height
        self.codecs = codecs
        self.audioGroupID = audioGroupID
        self.audioURI = audioURI
        self.subtitleGroupID = subtitleGroupID
        self.subtitleURI = subtitleURI
    }

    public var qualityLabel: String {
        if let height, height > 0 { return "\(height)p" }
        if bandwidth > 0 { return "\(max(1, bandwidth / 1000)) kbps" }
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
    public let subtitleRenditions: [M3U8SubtitleRendition]

    public init(
        baseURL: URL,
        variants: [M3U8VariantStream],
        audioRenditions: [M3U8AudioRendition],
        subtitleRenditions: [M3U8SubtitleRendition] = []
    ) {
        self.baseURL = baseURL
        self.variants = variants
        self.audioRenditions = audioRenditions
        self.subtitleRenditions = subtitleRenditions
    }

    /// Selects the highest quality playable stream, preferring Apple-native passthrough codecs,
    /// then resolution, then bandwidth.
    public var preferredVariant: M3U8VariantStream? {
        variants.max { lhs, rhs in
            let lCompat = VideoEnginePlanner.appleNativeVideoCodecScore(lhs.codecs) > 0 ? 1 : 0
            let rCompat = VideoEnginePlanner.appleNativeVideoCodecScore(rhs.codecs) > 0 ? 1 : 0
            if lCompat != rCompat { return lCompat < rCompat }
            let lhsHeight = lhs.height ?? 0
            let rhsHeight = rhs.height ?? 0
            if lhsHeight != rhsHeight { return lhsHeight < rhsHeight }
            let lCodec = VideoEnginePlanner.appleNativeVideoCodecScore(lhs.codecs)
            let rCodec = VideoEnginePlanner.appleNativeVideoCodecScore(rhs.codecs)
            if lCodec != rCodec { return lCodec < rCodec }
            return lhs.bandwidth < rhs.bandwidth
        }
    }

    /// Picks the best audio rendition for a variant honoring `preferredLanguage` when provided.
    public func preferredAudioRendition(
        for variant: M3U8VariantStream,
        preferredLanguage: String? = nil
    ) -> M3U8AudioRendition? {
        guard let group = variant.audioGroupID else { return nil }
        let matches = audioRenditions.filter { $0.groupID == group && $0.uri != nil }
        return matches.max { lhs, rhs in
            let lLang = VideoEnginePlanner.languageMatchScore(lhs.language, preferred: preferredLanguage)
            let rLang = VideoEnginePlanner.languageMatchScore(rhs.language, preferred: preferredLanguage)
            if lLang != rLang { return lLang < rLang }
            if lhs.isDefault != rhs.isDefault { return !lhs.isDefault && rhs.isDefault }
            if lhs.isAutoSelect != rhs.isAutoSelect { return !lhs.isAutoSelect && rhs.isAutoSelect }
            return false
        }
    }

    /// Picks the best subtitle rendition for a variant honoring `preferredLanguage` when provided.
    public func preferredSubtitleRendition(
        for variant: M3U8VariantStream,
        preferredLanguage: String? = nil
    ) -> M3U8SubtitleRendition? {
        let group = variant.subtitleGroupID
        let matches = subtitleRenditions.filter {
            $0.uri != nil && !$0.isForced && (group == nil || $0.groupID == group)
        }
        return matches.max { lhs, rhs in
            let lLang = VideoEnginePlanner.languageMatchScore(lhs.language, preferred: preferredLanguage)
            let rLang = VideoEnginePlanner.languageMatchScore(rhs.language, preferred: preferredLanguage)
            if lLang != rLang { return lLang < rLang }
            if lhs.isDefault != rhs.isDefault { return !lhs.isDefault && rhs.isDefault }
            if lhs.isAutoSelect != rhs.isAutoSelect { return !lhs.isAutoSelect && rhs.isAutoSelect }
            return false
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
