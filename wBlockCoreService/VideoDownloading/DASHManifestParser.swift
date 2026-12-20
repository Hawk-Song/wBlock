//
//  DASHManifestParser.swift
//  wBlockCoreService
//
//  Pure-Swift ISO/IEC 23009-1 MPEG-DASH (.mpd) XML parser using Foundation.XMLParser.
//  Handles BaseURL inheritance, DRM detection, XXE/DoS guards, and delegates segment
//  materialization to `DASHSegmentMaterializer`.
//

import Foundation

public enum DASHManifestParser {
    private static let maxXMLBytes = 10 * 1024 * 1024

    public static func parse(_ xml: String, baseURL: URL) throws -> DASHManifest {
        guard xml.utf8.count <= maxXMLBytes else { throw DASHParserError.invalidXML }
        let trimmed = xml.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else {
            throw DASHParserError.invalidXML
        }
        return try parse(data: data, baseURL: baseURL)
    }

    public static func parse(data: Data, baseURL: URL) throws -> DASHManifest {
        guard !data.isEmpty, data.count <= maxXMLBytes else { throw DASHParserError.invalidXML }
        // Defensively reject DTD/entity declarations to block XXE & Billion Laughs XML bombs.
        let prefixUpper = String(decoding: data.prefix(4096), as: UTF8.self).uppercased()
        if prefixUpper.contains("<!DOCTYPE") || prefixUpper.contains("<!ENTITY") {
            throw DASHParserError.invalidXML
        }
        let delegate = MPDXMLDelegate(baseURL: baseURL)
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = false
        parser.shouldReportNamespacePrefixes = false
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        guard parser.parse(), delegate.sawMPD else {
            throw DASHParserError.invalidXML
        }
        return try delegate.buildManifest()
    }

    public static func parseDashByteRange(_ raw: String?) -> M3U8ByteRange? {
        DASHSegmentMaterializer.parseByteRange(raw)
    }

    public static func expandTemplate(
        _ template: String,
        repID: String,
        bandwidth: Int,
        number: Int64?,
        time: Int64?
    ) -> String {
        DASHSegmentMaterializer.expandTemplate(
            template, repID: repID, bandwidth: bandwidth, number: number, time: time
        )
    }
}

// MARK: - Internal XML Parser State Machine

private struct AdaptationContext {
    var baseURL: URL
    var contentType: String?
    var mimeType: String?
    var codecs: String?
    var language: String?
    var label: String?
    var width: Int?
    var height: Int?
    var isDefault = false
    var isDRMProtected = false
    var segmentTemplate: DASHSegmentTemplateSpec?
    var segmentList: DASHSegmentListSpec?
    var segmentBase: DASHSegmentBaseSpec?
}

private struct RepresentationContext {
    var id: String
    var baseURL: URL
    var mimeType: String?
    var codecs: String?
    var width: Int?
    var height: Int?
    var bandwidth: Int
    var isDRMProtected: Bool
    var segmentTemplate: DASHSegmentTemplateSpec?
    var segmentList: DASHSegmentListSpec?
    var segmentBase: DASHSegmentBaseSpec?
}

private final class MPDXMLDelegate: NSObject, XMLParserDelegate {
    private let rootBaseURL: URL
    var sawMPD = false
    private var mpdDuration: Double = 0
    private var isDynamic = false
    private var mpdBaseURL: URL
    private var periodBaseURL: URL
    private var periodDuration: Double = 0
    private var inPeriod = false

    private var adaptation: AdaptationContext?
    private var representation: RepresentationContext?
    private var activeSegmentContainer: String?
    private var currentTextElement: String?
    private var textBuffer = ""

    private var videos: [DASHRepresentation] = []
    private var audios: [DASHRepresentation] = []
    private var subtitles: [DASHRepresentation] = []
    private var sawAnyDRM = false

    init(baseURL: URL) {
        self.rootBaseURL = baseURL
        self.mpdBaseURL = baseURL
        self.periodBaseURL = baseURL
    }

    func buildManifest() throws -> DASHManifest {
        let hasClear = videos.contains(where: \.isPlayableClear)
            || audios.contains(where: \.isPlayableClear)
            || subtitles.contains(where: \.isPlayableClear)
        if !hasClear {
            if sawAnyDRM { throw DASHParserError.drmProtected }
            if isDynamic { throw DASHParserError.unsupportedDynamicManifest }
            throw DASHParserError.emptyManifest
        }
        return DASHManifest(
            baseURL: mpdBaseURL,
            mediaPresentationDuration: mpdDuration,
            isDynamic: isDynamic,
            videoRepresentations: videos,
            audioRepresentations: audios,
            subtitleRepresentations: subtitles
        )
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attrs: [String: String] = [:]
    ) {
        let name = stripNamespace(elementName)
        switch name {
        case "MPD":
            sawMPD = true
            isDynamic = (attrs["type"]?.lowercased() == "dynamic")
            mpdDuration = DASHDurationParser.parseISO8601(attrs["mediaPresentationDuration"]) ?? 0
        case "Period":
            inPeriod = true
            periodBaseURL = mpdBaseURL
            periodDuration = DASHDurationParser.parseISO8601(attrs["duration"]) ?? mpdDuration
        case "AdaptationSet":
            startAdaptationSet(attrs)
        case "Representation":
            startRepresentation(attrs)
        case "BaseURL", "Label":
            currentTextElement = name
            textBuffer = ""
        case "Role":
            if attrs["value"]?.lowercased() == "main" { adaptation?.isDefault = true }
        case "ContentProtection":
            handleContentProtection(attrs)
        case "SegmentTemplate":
            startSegmentTemplate(attrs)
        case "SegmentList":
            startSegmentList(attrs)
        case "SegmentBase":
            startSegmentBase(attrs)
        case "Initialization":
            handleInitialization(attrs)
        case "SegmentURL":
            handleSegmentURL(attrs)
        case "S":
            handleTimelineEntry(attrs)
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if currentTextElement != nil, textBuffer.count < 4096 {
            textBuffer.append(string)
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let name = stripNamespace(elementName)
        switch name {
        case "BaseURL":
            applyBaseURL(textBuffer.trimmingCharacters(in: .whitespacesAndNewlines))
            currentTextElement = nil
            textBuffer = ""
        case "Label":
            let cleaned = textBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty { adaptation?.label = cleaned }
            currentTextElement = nil
            textBuffer = ""
        case "SegmentTemplate", "SegmentList", "SegmentBase":
            activeSegmentContainer = nil
        case "Representation":
            finishRepresentation()
        case "AdaptationSet":
            adaptation = nil
        case "Period":
            inPeriod = false
        default:
            break
        }
    }

    private func startAdaptationSet(_ attrs: [String: String]) {
        adaptation = AdaptationContext(
            baseURL: inPeriod ? periodBaseURL : mpdBaseURL,
            contentType: attrs["contentType"]?.lowercased(),
            mimeType: attrs["mimeType"]?.lowercased(),
            codecs: attrs["codecs"],
            language: attrs["lang"],
            label: attrs["label"],
            width: attrs["width"].flatMap(Int.init),
            height: attrs["height"].flatMap(Int.init)
        )
    }

    private func startRepresentation(_ attrs: [String: String]) {
        guard let adapt = adaptation else { return }
        representation = RepresentationContext(
            id: attrs["id"] ?? UUID().uuidString,
            baseURL: adapt.baseURL,
            mimeType: attrs["mimeType"]?.lowercased() ?? adapt.mimeType,
            codecs: attrs["codecs"] ?? adapt.codecs,
            width: attrs["width"].flatMap(Int.init) ?? adapt.width,
            height: attrs["height"].flatMap(Int.init) ?? adapt.height,
            bandwidth: attrs["bandwidth"].flatMap(Int.init) ?? 0,
            isDRMProtected: adapt.isDRMProtected
        )
    }

    private func applyBaseURL(_ raw: String) {
        guard !raw.isEmpty else { return }
        if var rep = representation {
            if let resolved = M3U8PlaylistParser.resolveURL(raw, relativeTo: rep.baseURL) {
                rep.baseURL = resolved
                representation = rep
            }
        } else if var adapt = adaptation {
            if let resolved = M3U8PlaylistParser.resolveURL(raw, relativeTo: adapt.baseURL) {
                adapt.baseURL = resolved
                adaptation = adapt
            }
        } else if inPeriod {
            if let resolved = M3U8PlaylistParser.resolveURL(raw, relativeTo: periodBaseURL) {
                periodBaseURL = resolved
            }
        } else if let resolved = M3U8PlaylistParser.resolveURL(raw, relativeTo: rootBaseURL) {
            mpdBaseURL = resolved
        }
    }

    private func handleContentProtection(_ attrs: [String: String]) {
        let scheme = (attrs["schemeIdUri"] ?? "").lowercased()
        let val = (attrs["value"] ?? "").lowercased()
        let isClear = scheme.contains("clearkey") || val == "none"
        let isKnownDRM = scheme.contains("edef8ba9-79d6-4ace-a3c8-27dcd51d21ed")
            || scheme.contains("9a04f079-9840-4286-ab92-e65be0885f95")
            || scheme.contains("94ce86fb-07ff-4f43-adb8-93d2fa968ca2")
            || (scheme.contains("mp4protection") && (val.contains("cenc") || val.contains("cbcs")))
        guard !isClear && isKnownDRM else { return }
        sawAnyDRM = true
        if representation != nil {
            representation?.isDRMProtected = true
        } else {
            adaptation?.isDRMProtected = true
        }
    }

    private func startSegmentTemplate(_ attrs: [String: String]) {
        activeSegmentContainer = "SegmentTemplate"
        let spec = DASHSegmentTemplateSpec(
            initialization: attrs["initialization"],
            media: attrs["media"],
            timescale: max(1, attrs["timescale"].flatMap(Int64.init) ?? 1),
            duration: attrs["duration"].flatMap(Int64.init),
            startNumber: attrs["startNumber"].flatMap(Int64.init) ?? 1
        )
        if representation != nil {
            representation?.segmentTemplate = spec
        } else {
            adaptation?.segmentTemplate = spec
        }
    }

    private func startSegmentList(_ attrs: [String: String]) {
        activeSegmentContainer = "SegmentList"
        let spec = DASHSegmentListSpec(
            timescale: max(1, attrs["timescale"].flatMap(Int64.init) ?? 1),
            duration: attrs["duration"].flatMap(Int64.init)
        )
        if representation != nil {
            representation?.segmentList = spec
        } else {
            adaptation?.segmentList = spec
        }
    }

    private func startSegmentBase(_ attrs: [String: String]) {
        activeSegmentContainer = "SegmentBase"
        let spec = DASHSegmentBaseSpec(indexRange: DASHSegmentMaterializer.parseByteRange(attrs["indexRange"]))
        if representation != nil {
            representation?.segmentBase = spec
        } else {
            adaptation?.segmentBase = spec
        }
    }

    private func handleInitialization(_ attrs: [String: String]) {
        let src = attrs["sourceURL"]
        let range = DASHSegmentMaterializer.parseByteRange(attrs["range"])
        if activeSegmentContainer == "SegmentList" {
            if representation != nil {
                representation?.segmentList?.initSourceURL = src
                representation?.segmentList?.initRange = range
            } else {
                adaptation?.segmentList?.initSourceURL = src
                adaptation?.segmentList?.initRange = range
            }
        } else if activeSegmentContainer == "SegmentBase" {
            if representation != nil {
                representation?.segmentBase?.initSourceURL = src
                representation?.segmentBase?.initRange = range
            } else {
                adaptation?.segmentBase?.initSourceURL = src
                adaptation?.segmentBase?.initRange = range
            }
        }
    }

    private func handleSegmentURL(_ attrs: [String: String]) {
        guard activeSegmentContainer == "SegmentList" else { return }
        let entry = (media: attrs["media"], range: DASHSegmentMaterializer.parseByteRange(attrs["mediaRange"]))
        if representation != nil {
            representation?.segmentList?.items.append(entry)
        } else {
            adaptation?.segmentList?.items.append(entry)
        }
    }

    private func handleTimelineEntry(_ attrs: [String: String]) {
        guard activeSegmentContainer == "SegmentTemplate",
              let dur = attrs["d"].flatMap(Int64.init), dur > 0 else { return }
        let entry = DASHTimelineEntry(
            startTime: attrs["t"].flatMap(Int64.init),
            duration: dur,
            repeatCount: attrs["r"].flatMap(Int64.init) ?? 0
        )
        let cap = DASHSegmentMaterializer.maxSegmentsPerRepresentation
        if representation != nil {
            if (representation?.segmentTemplate?.timeline.count ?? 0) < cap {
                representation?.segmentTemplate?.timeline.append(entry)
            }
        } else if (adaptation?.segmentTemplate?.timeline.count ?? 0) < cap {
            adaptation?.segmentTemplate?.timeline.append(entry)
        }
    }

    private func finishRepresentation() {
        guard let rep = representation, let adapt = adaptation else {
            representation = nil
            return
        }
        defer { representation = nil }

        guard let role = inferRole(adapt: adapt, rep: rep) else { return }
        let (initURL, initRange, segments) = materializeSegments(adapt: adapt, rep: rep)
        let built = DASHRepresentation(
            id: rep.id,
            role: role,
            mimeType: rep.mimeType,
            codecs: rep.codecs,
            width: rep.width,
            height: rep.height,
            bandwidth: rep.bandwidth,
            language: adapt.language,
            label: adapt.label,
            isDefault: adapt.isDefault,
            isDRMProtected: rep.isDRMProtected,
            initializationURL: initURL,
            initializationRange: initRange,
            segments: segments
        )
        switch role {
        case .video: videos.append(built)
        case .audio: audios.append(built)
        case .subtitle: subtitles.append(built)
        }
    }

    private func inferRole(adapt: AdaptationContext, rep: RepresentationContext) -> MediaTrackRole? {
        if let ct = adapt.contentType {
            if ct == "video" { return .video }
            if ct == "audio" { return .audio }
            if ct == "text" || ct == "subtitle" { return .subtitle }
        }
        let mime = (rep.mimeType ?? adapt.mimeType ?? "").lowercased()
        if mime.hasPrefix("video/") { return .video }
        if mime.hasPrefix("audio/") { return .audio }
        if mime.hasPrefix("text/") || mime.contains("ttml") || mime.contains("vtt") { return .subtitle }
        let codecs = (rep.codecs ?? adapt.codecs ?? "").lowercased()
        if codecs.contains("avc") || codecs.contains("hvc") || codecs.contains("hev") || codecs.contains("vp0") || codecs.contains("av01") {
            return .video
        }
        if codecs.contains("mp4a") || codecs.contains("opus") || codecs.contains("ac-3") || codecs.contains("ec-3") {
            return .audio
        }
        if codecs.contains("wvtt") || codecs.contains("stpp") { return .subtitle }
        return nil
    }

    private func materializeSegments(
        adapt: AdaptationContext,
        rep: RepresentationContext
    ) -> (URL?, M3U8ByteRange?, [DASHSegment]) {
        if let merged = mergeTemplates(adapt.segmentTemplate, rep.segmentTemplate) {
            return DASHSegmentMaterializer.materializeTemplate(
                merged,
                repID: rep.id,
                bandwidth: rep.bandwidth,
                baseURL: rep.baseURL,
                periodDuration: periodDuration
            )
        }
        if let list = rep.segmentList ?? adapt.segmentList {
            return DASHSegmentMaterializer.materializeList(list, baseURL: rep.baseURL)
        }
        if rep.baseURL != rootBaseURL || rep.segmentBase != nil || adapt.segmentBase != nil {
            return (nil, nil, [DASHSegment(index: 0, url: rep.baseURL, byteRange: nil, duration: periodDuration)])
        }
        return (nil, nil, [])
    }

    private func mergeTemplates(_ parent: DASHSegmentTemplateSpec?, _ child: DASHSegmentTemplateSpec?) -> DASHSegmentTemplateSpec? {
        switch (parent, child) {
        case let (p?, c?): return p.merged(with: c)
        case let (p?, nil): return p
        case let (nil, c?): return c
        case (nil, nil): return nil
        }
    }

    private func stripNamespace(_ name: String) -> String {
        if let idx = name.lastIndex(of: ":") {
            return String(name[name.index(after: idx)...])
        }
        return name
    }
}
