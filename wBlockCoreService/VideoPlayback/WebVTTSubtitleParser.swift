//
//  WebVTTSubtitleParser.swift
//  wBlockCoreService
//
//  Pure-Swift, crash-safe WebVTT/SRT subtitle cue parser and binary-search lookup
//  for sidecar `.vtt` tracks downloaded alongside HLS and MPEG-DASH videos.
//

import Foundation

public struct WebVTTCue: Equatable, Hashable, Codable, Sendable {
    public let startTime: Double
    public let endTime: Double
    public let text: String

    public init(startTime: Double, endTime: Double, text: String) {
        self.startTime = startTime
        self.endTime = endTime
        self.text = text
    }
}

public enum WebVTTSubtitleParser {
    private static let maxCues = 50_000
    private static let maxInputBytes = 8 * 1024 * 1024

    public static func parse(fileURL: URL) -> [WebVTTCue] {
        guard let data = try? Data(contentsOf: fileURL),
              data.count <= maxInputBytes,
              let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            return []
        }
        return parse(text)
    }

    public static func parse(_ raw: String) -> [WebVTTCue] {
        guard !raw.isEmpty, raw.utf8.count <= maxInputBytes else { return [] }
        let normalized = raw
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)

        var cues: [WebVTTCue] = []
        var i = 0
        while i < lines.count && cues.count < maxCues {
            let line = lines[i].trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.uppercased().hasPrefix("WEBVTT") || line.hasPrefix("NOTE") || line.hasPrefix("STYLE") {
                i += 1
                continue
            }
            if let (start, end) = parseTimingLine(line) {
                i += 1
                var textLines: [String] = []
                while i < lines.count {
                    let bodyLine = lines[i].trimmingCharacters(in: .whitespaces)
                    if bodyLine.isEmpty { break }
                    textLines.append(bodyLine)
                    i += 1
                }
                let cleaned = sanitizeCueText(textLines.joined(separator: "\n"))
                if !cleaned.isEmpty && end > start {
                    cues.append(WebVTTCue(startTime: start, endTime: end, text: cleaned))
                }
            } else {
                i += 1
            }
        }
        return cues.sorted { $0.startTime < $1.startTime }
    }

    /// O(log N) lookup of active subtitle text at `timeSeconds`.
    public static func activeCueText(in cues: [WebVTTCue], at timeSeconds: Double) -> String? {
        guard !cues.isEmpty, timeSeconds.isFinite, timeSeconds >= 0 else { return nil }
        var lo = 0
        var hi = cues.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if cues[mid].startTime <= timeSeconds {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        let candidateEnd = lo
        var idx = candidateEnd - 1
        var matched: [String] = []
        var checked = 0
        while idx >= 0 && checked < 8 {
            let cue = cues[idx]
            if timeSeconds >= cue.startTime && timeSeconds <= cue.endTime {
                matched.append(cue.text)
            } else if cue.startTime + 30 < timeSeconds {
                break
            }
            idx -= 1
            checked += 1
        }
        guard !matched.isEmpty else { return nil }
        return matched.reversed().joined(separator: "\n")
    }

    public static func parseTimestamp(_ raw: String) -> Double? {
        let cleaned = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ",", with: ".")
        let parts = cleaned.split(separator: ":")
        guard parts.count == 2 || parts.count == 3 else { return nil }

        let seconds: Double
        if parts.count == 3 {
            guard let h = Double(parts[0]), let m = Double(parts[1]), let s = Double(parts[2]),
                  h.isFinite, m.isFinite, s.isFinite, h >= 0, m >= 0, s >= 0 else { return nil }
            seconds = h * 3600 + m * 60 + s
        } else {
            guard let m = Double(parts[0]), let s = Double(parts[1]),
                  m.isFinite, s.isFinite, m >= 0, s >= 0 else { return nil }
            seconds = m * 60 + s
        }
        return seconds.isFinite && seconds >= 0 ? seconds : nil
    }

    private static func parseTimingLine(_ line: String) -> (Double, Double)? {
        guard let arrow = line.range(of: "-->") else { return nil }
        let lhs = String(line[..<arrow.lowerBound]).trimmingCharacters(in: .whitespaces)
        let rhsRaw = String(line[arrow.upperBound...]).trimmingCharacters(in: .whitespaces)
        let rhsToken = rhsRaw.split(whereSeparator: { $0 == " " || $0 == "\t" }).first.map(String.init) ?? ""
        guard let start = parseTimestamp(lhs), let end = parseTimestamp(rhsToken) else {
            return nil
        }
        return (start, end)
    }

    private static func sanitizeCueText(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(raw.count)
        var inTag = false
        for ch in raw {
            if ch == "<" {
                inTag = true
            } else if ch == ">" {
                inTag = false
            } else if !inTag {
                out.append(ch)
            }
        }
        return out
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
