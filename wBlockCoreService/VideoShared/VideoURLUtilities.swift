//
//  VideoURLUtilities.swift
//  wBlockCoreService
//
//  Stateless URL validation, media stream URL heuristics, title sanitization,
//  and Cookie header hygiene shared as pure primitives across video domains.
//

import Foundation

public enum VideoURLValidator {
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

    public static func looksLikeDASHURL(_ raw: String) -> Bool {
        guard let url = URL(string: raw) else {
            return raw.lowercased().contains(".mpd")
        }
        if url.pathExtension.lowercased() == "mpd" {
            return true
        }
        if url.path.lowercased().contains(".mpd") {
            return true
        }
        if let query = url.query?.lowercased(),
           (query.contains("format=mpd") || query.contains("type=mpd") || query.contains("ext=mpd") || query.contains(".mpd")) {
            return true
        }
        return false
    }

    public static func looksLikeDirectMediaURL(_ raw: String) -> Bool {
        if looksLikeHLSURL(raw) || looksLikeDASHURL(raw) { return true }
        guard let url = validatedHTTPURL(from: raw) else { return false }
        let ext = url.pathExtension.lowercased()
        if ["mp4", "m4v", "mov", "webm", "ts", "mkv", "m4a", "m4s"].contains(ext) {
            return true
        }
        if let query = url.query?.lowercased(),
           (query.contains("mime=video") || query.contains("format=mp4") || query.contains("ext=mp4")) {
            return true
        }
        return false
    }

    public static func sanitizedCookieHeader(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let stripped = raw
            .replacingOccurrences(of: "[\r\n]+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !stripped.isEmpty, stripped.utf8.count <= 8192 else { return nil }
        return stripped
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

public typealias VideoDownloadURLValidator = VideoURLValidator
