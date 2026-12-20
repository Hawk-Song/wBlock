//
//  DASHSegmentMaterializer.swift
//  wBlockCoreService
//
//  Pure-Swift MPEG-DASH SegmentTemplate / SegmentTimeline / SegmentList / SegmentBase
//  segment materialization and `$Number$` / `$Time$` / `$RepresentationID$` template expansion.
//

import Foundation

internal struct DASHTimelineEntry {
    let startTime: Int64?
    let duration: Int64
    let repeatCount: Int64
}

internal struct DASHSegmentTemplateSpec {
    var initialization: String?
    var media: String?
    var timescale: Int64 = 1
    var duration: Int64?
    var startNumber: Int64 = 1
    var timeline: [DASHTimelineEntry] = []

    func merged(with child: DASHSegmentTemplateSpec) -> DASHSegmentTemplateSpec {
        DASHSegmentTemplateSpec(
            initialization: child.initialization ?? initialization,
            media: child.media ?? media,
            timescale: child.timescale > 0 ? child.timescale : timescale,
            duration: child.duration ?? duration,
            startNumber: child.startNumber > 0 ? child.startNumber : startNumber,
            timeline: child.timeline.isEmpty ? timeline : child.timeline
        )
    }
}

internal struct DASHSegmentListSpec {
    var initSourceURL: String?
    var initRange: M3U8ByteRange?
    var timescale: Int64 = 1
    var duration: Int64?
    var items: [(media: String?, range: M3U8ByteRange?)] = []
}

internal struct DASHSegmentBaseSpec {
    var initSourceURL: String?
    var initRange: M3U8ByteRange?
    var indexRange: M3U8ByteRange?
}

internal enum DASHSegmentMaterializer {
    static let maxSegmentsPerRepresentation = 10_000

    /// Parses DASH inclusive byte ranges like `"0-742"` into `M3U8ByteRange(length: 743, offset: 0)`.
    static func parseByteRange(_ raw: String?) -> M3U8ByteRange? {
        guard let raw else { return nil }
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = cleaned.split(separator: "-", maxSplits: 1)
        guard parts.count == 2,
              let start = Int64(parts[0]),
              let end = Int64(parts[1]),
              start >= 0,
              end >= start else {
            return nil
        }
        let length = end - start + 1
        return length > 0 ? M3U8ByteRange(length: length, offset: start) : nil
    }

    /// Expands DASH SegmentTemplate tokens (`$RepresentationID$`, `$Bandwidth$`,
    /// `$Number$`, `$Number%0Nd$`, `$Time$`, `$Time%0Nd$`, `$$`).
    static func expandTemplate(
        _ template: String,
        repID: String,
        bandwidth: Int,
        number: Int64?,
        time: Int64?
    ) -> String {
        var out = ""
        out.reserveCapacity(template.count + 16)
        var i = template.startIndex
        while i < template.endIndex {
            let ch = template[i]
            if ch != "$" {
                out.append(ch)
                i = template.index(after: i)
                continue
            }
            let nextIdx = template.index(after: i)
            guard nextIdx < template.endIndex,
                  let closeIdx = template[nextIdx...].firstIndex(of: "$") else {
                out.append(ch)
                i = nextIdx
                continue
            }
            let token = String(template[nextIdx..<closeIdx])
            if token.isEmpty {
                out.append("$")
            } else if token == "RepresentationID" {
                out.append(repID)
            } else if token == "Bandwidth" {
                out.append(String(bandwidth))
            } else if token.hasPrefix("Number"), let number {
                out.append(formatNumericToken(value: number, spec: String(token.dropFirst("Number".count))))
            } else if token.hasPrefix("Time"), let time {
                out.append(formatNumericToken(value: time, spec: String(token.dropFirst("Time".count))))
            } else {
                out.append("$\(token)$")
            }
            i = template.index(after: closeIdx)
        }
        return out
    }

    static func materializeTemplate(
        _ tpl: DASHSegmentTemplateSpec,
        repID: String,
        bandwidth: Int,
        baseURL: URL,
        periodDuration: Double
    ) -> (URL?, M3U8ByteRange?, [DASHSegment]) {
        let initURL: URL? = tpl.initialization.flatMap { rawInit in
            let expanded = expandTemplate(
                rawInit, repID: repID, bandwidth: bandwidth, number: nil, time: nil
            )
            return M3U8PlaylistParser.resolveURL(expanded, relativeTo: baseURL)
        }
        guard let mediaTpl = tpl.media else { return (initURL, nil, []) }
        let timescale = Double(max(1, tpl.timescale))
        var segments: [DASHSegment] = []

        if !tpl.timeline.isEmpty {
            var currentTime: Int64 = 0
            var segNumber = tpl.startNumber
            for entry in tpl.timeline {
                if let explicitT = entry.startTime { currentTime = explicitT }
                let repeats: Int64
                if entry.repeatCount < 0 {
                    let remTicks = max(0, Int64(periodDuration * timescale) - currentTime)
                    repeats = max(0, min(Int64(maxSegmentsPerRepresentation), (remTicks / max(1, entry.duration)) - 1))
                } else {
                    repeats = min(entry.repeatCount, Int64(maxSegmentsPerRepresentation))
                }
                for _ in 0...repeats {
                    if segments.count >= maxSegmentsPerRepresentation { break }
                    let expanded = expandTemplate(
                        mediaTpl, repID: repID, bandwidth: bandwidth, number: segNumber, time: currentTime
                    )
                    if let segURL = M3U8PlaylistParser.resolveURL(expanded, relativeTo: baseURL) {
                        segments.append(DASHSegment(
                            index: segments.count,
                            url: segURL,
                            byteRange: nil,
                            duration: Double(entry.duration) / timescale
                        ))
                    }
                    currentTime &+= entry.duration
                    segNumber &+= 1
                }
                if segments.count >= maxSegmentsPerRepresentation { break }
            }
        } else if let dur = tpl.duration, dur > 0, periodDuration > 0 {
            let segDurationSec = Double(dur) / timescale
            let rawCount = Int(ceil(periodDuration / max(segDurationSec, 0.001)))
            let count = max(1, min(rawCount, maxSegmentsPerRepresentation))
            for i in 0..<count {
                let num = tpl.startNumber + Int64(i)
                let time = Int64(i) * dur
                let expanded = expandTemplate(
                    mediaTpl, repID: repID, bandwidth: bandwidth, number: num, time: time
                )
                if let segURL = M3U8PlaylistParser.resolveURL(expanded, relativeTo: baseURL) {
                    segments.append(DASHSegment(index: i, url: segURL, byteRange: nil, duration: segDurationSec))
                }
            }
        }
        return (initURL, nil, segments)
    }

    static func materializeList(
        _ list: DASHSegmentListSpec,
        baseURL: URL
    ) -> (URL?, M3U8ByteRange?, [DASHSegment]) {
        let initURL = list.initSourceURL.flatMap { M3U8PlaylistParser.resolveURL($0, relativeTo: baseURL) }
            ?? (list.initRange != nil ? baseURL : nil)
        let segDur = list.duration.map { Double($0) / Double(max(1, list.timescale)) } ?? 0
        var segments: [DASHSegment] = []
        for item in list.items.prefix(maxSegmentsPerRepresentation) {
            let url = item.media.flatMap { M3U8PlaylistParser.resolveURL($0, relativeTo: baseURL) } ?? baseURL
            segments.append(DASHSegment(index: segments.count, url: url, byteRange: item.range, duration: segDur))
        }
        return (initURL, list.initRange, segments)
    }

    private static func formatNumericToken(value: Int64, spec: String) -> String {
        guard spec.hasPrefix("%"), spec.hasSuffix("d") else {
            return String(value)
        }
        let inner = spec.dropFirst().dropLast()
        let zeroPad = inner.hasPrefix("0")
        let widthStr = zeroPad ? String(inner.dropFirst()) : String(inner)
        guard let width = Int(widthStr), width > 0, width <= 20 else {
            return String(value)
        }
        let raw = String(value)
        guard raw.count < width else { return raw }
        let padChar: Character = zeroPad ? "0" : " "
        return String(repeating: padChar, count: width - raw.count) + raw
    }
}
