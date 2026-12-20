//
//  MediaCodecPolicy.swift
//  wBlockCoreService
//
//  Pure, stateless media stream classification, Apple-native codec scoring,
//  and BCP-47 language normalization shared across video domains.
//

import Foundation

public enum MediaStreamKind: String, Codable, Equatable, Hashable, Sendable {
    case progressive
    case hls
    case dash
}

public enum MediaTrackRole: String, Codable, Equatable, Hashable, Sendable {
    case video
    case audio
    case subtitle
}

public enum MediaCodecPolicy {
    public static func appleNativeVideoCodecScore(_ codecs: String?) -> Int {
        guard let raw = codecs?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty else {
            return 1
        }
        let tokens = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        var sawKnownVideo = false
        var best = 0
        for token in tokens {
            if token.hasPrefix("avc1") || token.hasPrefix("avc3") || token.contains("h264") {
                sawKnownVideo = true
                best = max(best, 3)
            } else if token.hasPrefix("hvc1") || token.hasPrefix("hev1") || token.contains("hevc") {
                sawKnownVideo = true
                best = max(best, 2)
            } else if token.hasPrefix("vp09") || token.hasPrefix("vp9") || token.hasPrefix("vp08")
                        || token.hasPrefix("av01") || token.hasPrefix("av1") {
                sawKnownVideo = true
                best = max(best, 0)
            }
        }
        return sawKnownVideo ? best : 1
    }

    public static func appleNativeAudioCodecScore(_ codecs: String?) -> Int {
        guard let raw = codecs?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty else {
            return 1
        }
        let tokens = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        var sawKnownAudio = false
        var best = 0
        for token in tokens {
            if token.hasPrefix("mp4a") || token.contains("aac") {
                sawKnownAudio = true
                best = max(best, 3)
            } else if token.hasPrefix("ac-3") || token.hasPrefix("ec-3") || token.hasPrefix("alac") || token.hasPrefix("flac") {
                sawKnownAudio = true
                best = max(best, 2)
            } else if token.hasPrefix("opus") || token.hasPrefix("vorbis") {
                sawKnownAudio = true
                best = max(best, 0)
            }
        }
        return sawKnownAudio ? best : 1
    }

    public static func isAppleNativeCodecCompatible(_ codecs: String?, role: MediaTrackRole) -> Bool {
        switch role {
        case .video:
            return appleNativeVideoCodecScore(codecs) >= 1
        case .audio:
            return appleNativeAudioCodecScore(codecs) >= 1
        case .subtitle:
            return true
        }
    }

    public static func languageMatchScore(_ candidate: String?, preferred: String?) -> Int {
        guard let pref = normalizedLanguageTag(preferred),
              let cand = normalizedLanguageTag(candidate) else {
            return 0
        }
        if cand == pref { return 3 }
        let prefPrimary = pref.split(separator: "-").first
        let candPrimary = cand.split(separator: "-").first
        if let prefPrimary, let candPrimary, prefPrimary == candPrimary {
            return 2
        }
        return 0
    }

    public static func normalizedLanguageTag(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let cleaned = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: "-")
            .lowercased()
        return cleaned.isEmpty ? nil : cleaned
    }

    public static func classifyStreamKind(
        url: String,
        contentType: String? = nil,
        explicitKind: MediaStreamKind? = nil
    ) -> MediaStreamKind {
        if let explicitKind, explicitKind != .progressive {
            return explicitKind
        }
        let ct = (contentType ?? "").lowercased()
        if ct.contains("dash+xml") || ct.contains("vnd.mpeg.dash") {
            return .dash
        }
        if ct.contains("mpegurl") || ct.contains("vnd.apple.mpegurl") {
            return .hls
        }
        if VideoURLValidator.looksLikeDASHURL(url) {
            return .dash
        }
        if VideoURLValidator.looksLikeHLSURL(url) {
            return .hls
        }
        return explicitKind ?? .progressive
    }
}
