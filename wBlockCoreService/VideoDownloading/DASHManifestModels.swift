//
//  DASHManifestModels.swift
//  wBlockCoreService
//
//  Pure-Swift ISO/IEC 23009-1 MPEG-DASH (.mpd) data models, Apple-native track
//  selection helpers, and ISO-8601 duration parser.
//

import Foundation

public struct DASHSegment: Equatable, Hashable, Codable, Sendable {
    public let index: Int
    public let url: URL
    public let byteRange: M3U8ByteRange?
    public let duration: Double

    public init(index: Int, url: URL, byteRange: M3U8ByteRange? = nil, duration: Double = 0) {
        self.index = index
        self.url = url
        self.byteRange = byteRange
        self.duration = duration
    }
}

public struct DASHRepresentation: Equatable, Hashable, Codable, Sendable {
    public let id: String
    public let role: MediaTrackRole
    public let mimeType: String?
    public let codecs: String?
    public let width: Int?
    public let height: Int?
    public let bandwidth: Int
    public let language: String?
    public let label: String?
    public let isDefault: Bool
    public let isDRMProtected: Bool
    public let initializationURL: URL?
    public let initializationRange: M3U8ByteRange?
    public let segments: [DASHSegment]

    public init(
        id: String,
        role: MediaTrackRole,
        mimeType: String? = nil,
        codecs: String? = nil,
        width: Int? = nil,
        height: Int? = nil,
        bandwidth: Int = 0,
        language: String? = nil,
        label: String? = nil,
        isDefault: Bool = false,
        isDRMProtected: Bool = false,
        initializationURL: URL? = nil,
        initializationRange: M3U8ByteRange? = nil,
        segments: [DASHSegment] = []
    ) {
        self.id = id
        self.role = role
        self.mimeType = mimeType
        self.codecs = codecs
        self.width = width
        self.height = height
        self.bandwidth = bandwidth
        self.language = language
        self.label = label
        self.isDefault = isDefault
        self.isDRMProtected = isDRMProtected
        self.initializationURL = initializationURL
        self.initializationRange = initializationRange
        self.segments = segments
    }

    public var isPlayableClear: Bool {
        !isDRMProtected && !segments.isEmpty
    }

    public var qualityLabel: String {
        if let height, height > 0 { return "\(height)p" }
        if bandwidth > 0 { return "\(max(1, bandwidth / 1000)) kbps" }
        return label ?? id
    }
}

public struct DASHManifest: Equatable, Sendable {
    public let baseURL: URL
    public let mediaPresentationDuration: Double
    public let isDynamic: Bool
    public let videoRepresentations: [DASHRepresentation]
    public let audioRepresentations: [DASHRepresentation]
    public let subtitleRepresentations: [DASHRepresentation]

    public init(
        baseURL: URL,
        mediaPresentationDuration: Double,
        isDynamic: Bool,
        videoRepresentations: [DASHRepresentation],
        audioRepresentations: [DASHRepresentation],
        subtitleRepresentations: [DASHRepresentation] = []
    ) {
        self.baseURL = baseURL
        self.mediaPresentationDuration = mediaPresentationDuration
        self.isDynamic = isDynamic
        self.videoRepresentations = videoRepresentations
        self.audioRepresentations = audioRepresentations
        self.subtitleRepresentations = subtitleRepresentations
    }

    /// Selects the highest quality clear video representation, prioritizing Apple-native
    /// passthrough codecs (`avc1`/`hvc1`) over VP9/AV1 to prevent re-encoding failures.
    public func preferredVideoRepresentation(preferAppleNative: Bool = true) -> DASHRepresentation? {
        let clear = videoRepresentations.filter(\.isPlayableClear)
        return clear.max { lhs, rhs in
            if preferAppleNative {
                let lCompat = VideoEnginePlanner.appleNativeVideoCodecScore(lhs.codecs) > 0 ? 1 : 0
                let rCompat = VideoEnginePlanner.appleNativeVideoCodecScore(rhs.codecs) > 0 ? 1 : 0
                if lCompat != rCompat { return lCompat < rCompat }
            }
            let lh = lhs.height ?? 0
            let rh = rhs.height ?? 0
            if lh != rh { return lh < rh }
            let lCodec = VideoEnginePlanner.appleNativeVideoCodecScore(lhs.codecs)
            let rCodec = VideoEnginePlanner.appleNativeVideoCodecScore(rhs.codecs)
            if lCodec != rCodec { return lCodec < rCodec }
            return lhs.bandwidth < rhs.bandwidth
        }
    }

    /// Selects the best clear audio representation matching `preferredLanguage` (when provided)
    /// and preferring Apple-native AAC/MP4A codecs.
    public func preferredAudioRepresentation(preferredLanguage: String? = nil) -> DASHRepresentation? {
        let clear = audioRepresentations.filter(\.isPlayableClear)
        return clear.max { lhs, rhs in
            let lCompat = VideoEnginePlanner.appleNativeAudioCodecScore(lhs.codecs) > 0 ? 1 : 0
            let rCompat = VideoEnginePlanner.appleNativeAudioCodecScore(rhs.codecs) > 0 ? 1 : 0
            if lCompat != rCompat { return lCompat < rCompat }

            let lLang = VideoEnginePlanner.languageMatchScore(lhs.language, preferred: preferredLanguage)
            let rLang = VideoEnginePlanner.languageMatchScore(rhs.language, preferred: preferredLanguage)
            if lLang != rLang { return lLang < rLang }

            if lhs.isDefault != rhs.isDefault { return !lhs.isDefault && rhs.isDefault }

            let lCodec = VideoEnginePlanner.appleNativeAudioCodecScore(lhs.codecs)
            let rCodec = VideoEnginePlanner.appleNativeAudioCodecScore(rhs.codecs)
            if lCodec != rCodec { return lCodec < rCodec }
            return lhs.bandwidth < rhs.bandwidth
        }
    }

    public func preferredSubtitleRepresentation(preferredLanguage: String? = nil) -> DASHRepresentation? {
        let clear = subtitleRepresentations.filter(\.isPlayableClear)
        return clear.max { lhs, rhs in
            let lLang = VideoEnginePlanner.languageMatchScore(lhs.language, preferred: preferredLanguage)
            let rLang = VideoEnginePlanner.languageMatchScore(rhs.language, preferred: preferredLanguage)
            if lLang != rLang { return lLang < rLang }

            let lVTT = isWebVTT(lhs) ? 1 : 0
            let rVTT = isWebVTT(rhs) ? 1 : 0
            if lVTT != rVTT { return lVTT < rVTT }

            return !lhs.isDefault && rhs.isDefault
        }
    }

    private func isWebVTT(_ rep: DASHRepresentation) -> Bool {
        let mime = (rep.mimeType ?? "").lowercased()
        let codecs = (rep.codecs ?? "").lowercased()
        if mime.contains("vtt") || codecs.contains("wvtt") { return true }
        return rep.segments.first?.url.pathExtension.lowercased() == "vtt"
    }
}

public enum DASHParserError: LocalizedError, Equatable, Sendable {
    case invalidXML
    case emptyManifest
    case drmProtected
    case unsupportedDynamicManifest

    public var errorDescription: String? {
        switch self {
        case .invalidXML:
            return "Invalid MPEG-DASH (.mpd) manifest XML."
        case .emptyManifest:
            return "MPEG-DASH manifest contains no downloadable media tracks."
        case .drmProtected:
            return "This MPEG-DASH stream is DRM-protected and cannot be downloaded."
        case .unsupportedDynamicManifest:
            return "Live dynamic MPEG-DASH streams are not supported for offline download."
        }
    }
}

public enum DASHDurationParser {
    /// Parses ISO-8601 durations such as `PT1H2M3.5S`, `P0DT0H10M0S`, or `PT45S` into seconds.
    public static func parseISO8601(_ raw: String?) -> Double? {
        guard let raw else { return nil }
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard s.hasPrefix("P"), s.count >= 2, s.count <= 64 else { return nil }

        var total: Double = 0
        var inTime = false
        var numBuf = ""
        var sawComponent = false

        for ch in s.dropFirst() {
            if ch == "T" {
                inTime = true
                numBuf.removeAll()
                continue
            }
            if ch.isNumber || ch == "." {
                numBuf.append(ch)
                continue
            }
            guard let val = Double(numBuf), val.isFinite, val >= 0 else { return nil }
            numBuf.removeAll()
            sawComponent = true
            switch (inTime, ch) {
            case (false, "D"): total += val * 86_400
            case (true, "H"): total += val * 3_600
            case (true, "M"): total += val * 60
            case (true, "S"): total += val
            case (false, "Y"): total += val * 31_536_000
            case (false, "M"): total += val * 2_592_000
            default: return nil
            }
        }
        guard sawComponent, total.isFinite, total >= 0 else { return nil }
        return min(total, 86_400 * 7)
    }
}
