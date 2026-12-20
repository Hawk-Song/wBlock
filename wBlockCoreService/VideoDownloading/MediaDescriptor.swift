//
//  MediaDescriptor.swift
//  wBlockCoreService
//
//  Unified media stream descriptor and Apple-native codec-aware engine planner
//  shared across Progressive, HLS (.m3u8), and MPEG-DASH (.mpd) pipelines.
//

import Foundation

public struct MediaTrackDescriptor: Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let role: MediaTrackRole
    public let url: String
    public let codec: String?
    public let mimeType: String?
    public let width: Int?
    public let height: Int?
    public let bandwidth: Int
    public let language: String?
    public let label: String?
    public let isDefault: Bool

    public init(
        id: String,
        role: MediaTrackRole,
        url: String,
        codec: String? = nil,
        mimeType: String? = nil,
        width: Int? = nil,
        height: Int? = nil,
        bandwidth: Int = 0,
        language: String? = nil,
        label: String? = nil,
        isDefault: Bool = false
    ) {
        self.id = id
        self.role = role
        self.url = url
        self.codec = codec
        self.mimeType = mimeType
        self.width = width
        self.height = height
        self.bandwidth = bandwidth
        self.language = language
        self.label = label
        self.isDefault = isDefault
    }

    public var isAppleNativeCompatible: Bool {
        VideoEnginePlanner.isAppleNativeCodecCompatible(codec, role: role)
    }
}

public struct MediaDescriptor: Codable, Equatable, Sendable {
    public let kind: MediaStreamKind
    public let primaryURL: String
    public let audioURL: String?
    public let subtitleURL: String?
    public let preferredAudioLanguage: String?
    public let tracks: [MediaTrackDescriptor]
    public let sourcePageURL: String?
    public let referer: String?
    public let userAgent: String?
    public let cookieHeader: String?

    public init(
        kind: MediaStreamKind,
        primaryURL: String,
        audioURL: String? = nil,
        subtitleURL: String? = nil,
        preferredAudioLanguage: String? = nil,
        tracks: [MediaTrackDescriptor] = [],
        sourcePageURL: String? = nil,
        referer: String? = nil,
        userAgent: String? = nil,
        cookieHeader: String? = nil
    ) {
        self.kind = kind
        self.primaryURL = primaryURL
        self.audioURL = audioURL
        self.subtitleURL = subtitleURL
        self.preferredAudioLanguage = preferredAudioLanguage
        self.tracks = tracks
        self.sourcePageURL = sourcePageURL
        self.referer = referer
        self.userAgent = userAgent
        self.cookieHeader = cookieHeader
    }

    public init(from request: VideoDownloadRequest) {
        let kind = VideoEnginePlanner.classifyStreamKind(
            url: request.downloadURL,
            contentType: nil,
            explicitKind: request.streamKind
        )
        self.init(
            kind: kind,
            primaryURL: request.downloadURL,
            audioURL: request.audioURL,
            subtitleURL: request.subtitleURL,
            preferredAudioLanguage: request.preferredAudioLanguage,
            tracks: [],
            sourcePageURL: request.sourcePageURL,
            referer: request.referer,
            userAgent: request.userAgent,
            cookieHeader: request.cookieHeader
        )
    }

    public init(from item: VideoDownloadItem) {
        self.init(
            kind: item.resolvedStreamKind,
            primaryURL: item.downloadURL,
            audioURL: item.audioURL,
            subtitleURL: item.subtitleURL,
            preferredAudioLanguage: item.preferredAudioLanguage,
            tracks: [],
            sourcePageURL: item.sourcePageURL,
            referer: item.referer,
            userAgent: item.userAgent,
            cookieHeader: item.cookieHeader
        )
    }
}

public enum VideoExecutionPlan: Equatable, Sendable {
    case hls(url: URL, preferredAudioLanguage: String?)
    case dash(url: URL, preferredAudioLanguage: String?)
    case progressive(url: URL, audioURL: URL?)
}

/// Pure, deterministic planner that routes streams to Progressive, HLS, or DASH engines
/// and ranks tracks to prefer Apple-native lossless passthrough codecs (`avc1`/`hvc1` + `mp4a`).
public enum VideoEnginePlanner {
    public static func appleNativeVideoCodecScore(_ codecs: String?) -> Int {
        MediaCodecPolicy.appleNativeVideoCodecScore(codecs)
    }

    public static func appleNativeAudioCodecScore(_ codecs: String?) -> Int {
        MediaCodecPolicy.appleNativeAudioCodecScore(codecs)
    }

    public static func isAppleNativeCodecCompatible(_ codecs: String?, role: MediaTrackRole) -> Bool {
        MediaCodecPolicy.isAppleNativeCodecCompatible(codecs, role: role)
    }

    public static func languageMatchScore(_ candidate: String?, preferred: String?) -> Int {
        MediaCodecPolicy.languageMatchScore(candidate, preferred: preferred)
    }

    public static func normalizedLanguageTag(_ raw: String?) -> String? {
        MediaCodecPolicy.normalizedLanguageTag(raw)
    }

    public static func classifyStreamKind(
        url: String,
        contentType: String? = nil,
        explicitKind: MediaStreamKind? = nil
    ) -> MediaStreamKind {
        MediaCodecPolicy.classifyStreamKind(url: url, contentType: contentType, explicitKind: explicitKind)
    }

    public static func plan(
        url: URL,
        audioURL: URL? = nil,
        explicitKind: MediaStreamKind? = nil,
        contentType: String? = nil,
        preferredAudioLanguage: String? = nil
    ) -> VideoExecutionPlan {
        let kind = classifyStreamKind(
            url: url.absoluteString,
            contentType: contentType,
            explicitKind: explicitKind
        )
        switch kind {
        case .hls:
            return .hls(url: url, preferredAudioLanguage: preferredAudioLanguage)
        case .dash:
            return .dash(url: url, preferredAudioLanguage: preferredAudioLanguage)
        case .progressive:
            return .progressive(url: url, audioURL: audioURL)
        }
    }
}
