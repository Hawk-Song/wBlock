//
//  M3U8PlaylistParser.swift
//  wBlockCoreService
//
//  Pure-Swift RFC 8216 HLS (M3U8) master & media playlist parser supporting
//  multi-audio renditions, WebVTT subtitle groups, byte ranges, and AES-128 keys.
//

import Foundation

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
        var subtitleRenditions: [M3U8SubtitleRendition] = []

        for line in lines where line.hasPrefix("#EXT-X-MEDIA:") {
            let attrs = parseAttributes(String(line.dropFirst("#EXT-X-MEDIA:".count)))
            let mediaType = attrs["TYPE"]?.uppercased()
            guard let groupID = attrs["GROUP-ID"], !groupID.isEmpty else { continue }
            let uri = attrs["URI"].flatMap { resolveURL($0, relativeTo: baseURL) }

            if mediaType == "AUDIO" {
                audioRenditions.append(M3U8AudioRendition(
                    groupID: groupID,
                    name: attrs["NAME"] ?? "Audio",
                    language: attrs["LANGUAGE"],
                    isDefault: attrs["DEFAULT"]?.uppercased() == "YES",
                    isAutoSelect: attrs["AUTOSELECT"]?.uppercased() == "YES",
                    uri: uri
                ))
            } else if mediaType == "SUBTITLES" {
                subtitleRenditions.append(M3U8SubtitleRendition(
                    groupID: groupID,
                    name: attrs["NAME"] ?? "Subtitle",
                    language: attrs["LANGUAGE"],
                    isDefault: attrs["DEFAULT"]?.uppercased() == "YES",
                    isAutoSelect: attrs["AUTOSELECT"]?.uppercased() == "YES",
                    isForced: attrs["FORCED"]?.uppercased() == "YES",
                    uri: uri
                ))
            }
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
                let subtitleGroup = attrs["SUBTITLES"]
                let matchedAudio = audioGroup.flatMap { group -> URL? in
                    let groupMatches = audioRenditions.filter { $0.groupID == group && $0.uri != nil }
                    return (groupMatches.first(where: \.isDefault)
                        ?? groupMatches.first(where: \.isAutoSelect)
                        ?? groupMatches.first)?.uri
                }
                let matchedSubtitle = subtitleGroup.flatMap { group -> URL? in
                    let groupMatches = subtitleRenditions.filter { $0.groupID == group && $0.uri != nil && !$0.isForced }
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
                    audioURI: matchedAudio,
                    subtitleGroupID: subtitleGroup,
                    subtitleURI: matchedSubtitle
                ))
            }
        }

        guard !variants.isEmpty else {
            throw M3U8ParserError.emptyPlaylist
        }
        return M3U8MasterPlaylist(
            baseURL: baseURL,
            variants: variants,
            audioRenditions: audioRenditions,
            subtitleRenditions: subtitleRenditions
        )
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
                currentKey = parseEncryptionKey(
                    rawAttributes: String(line.dropFirst("#EXT-X-KEY:".count)),
                    baseURL: baseURL
                )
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
            index = raw.index(after: index)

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

    private static func parseEncryptionKey(rawAttributes: String, baseURL: URL) -> M3U8EncryptionKey? {
        let attrs = parseAttributes(rawAttributes)
        let rawMethod = attrs["METHOD"]?.uppercased() ?? "NONE"
        let uri = attrs["URI"].flatMap { resolveURL($0, relativeTo: baseURL) }
        switch rawMethod {
        case "NONE":
            return nil
        case "AES-128":
            return M3U8EncryptionKey(method: .aes128, uri: uri, ivHex: attrs["IV"])
        case "SAMPLE-AES":
            return M3U8EncryptionKey(method: .sampleAES, uri: uri, ivHex: attrs["IV"])
        default:
            return M3U8EncryptionKey(method: .other, uri: uri, ivHex: attrs["IV"])
        }
    }
}
