//
//  ExternalVideoExtractor.swift
//  wBlockCoreService
//
//  Optional, default-off macOS external video extractor for user-installed
//  `yt-dlp` / `ffmpeg` / `N_m3u8DL-RE` tool discovery and `yt-dlp --dump-single-json`
//  stream metadata extraction. Zero dependency on video downloading or playback.
//

import Foundation

public enum ExternalVideoTool: String, CaseIterable, Codable, Sendable {
    case ytDlp = "yt-dlp"
    case ffmpeg = "ffmpeg"
    case nM3u8DLRE = "N_m3u8DL-RE"

    public var displayName: String { rawValue }
}

public struct ExternalToolDetection: Equatable, Sendable {
    public let tool: ExternalVideoTool
    public let executablePath: String?

    public var isInstalled: Bool { executablePath != nil }

    public init(tool: ExternalVideoTool, executablePath: String?) {
        self.tool = tool
        self.executablePath = executablePath
    }
}

public enum ExternalVideoExtractor {
    private static let defaultSearchDirs = [
        "/opt/homebrew/bin",
        "/usr/local/bin",
        "/usr/bin",
    ]

    public static func detectInstalledTools(customPath: String = "") -> [ExternalToolDetection] {
        ExternalVideoTool.allCases.map { tool in
            ExternalToolDetection(
                tool: tool,
                executablePath: resolveExecutablePath(for: tool, customPath: customPath)
            )
        }
    }

    public static func resolveExecutablePath(for tool: ExternalVideoTool, customPath: String = "") -> String? {
        #if os(macOS)
        let fm = FileManager.default
        let trimmed = customPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let expanded = (trimmed as NSString).expandingTildeInPath
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: expanded, isDirectory: &isDir) {
                if isDir.boolValue {
                    let candidate = (expanded as NSString).appendingPathComponent(tool.rawValue)
                    if fm.isExecutableFile(atPath: candidate) { return candidate }
                } else if (expanded as NSString).lastPathComponent.lowercased() == tool.rawValue.lowercased(),
                          fm.isExecutableFile(atPath: expanded) {
                    return expanded
                }
            }
        }
        for dir in defaultSearchDirs {
            let candidate = (dir as NSString).appendingPathComponent(tool.rawValue)
            if fm.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
        #else
        return nil
        #endif
    }

    /// Parses `yt-dlp --dump-single-json` output into normalized `SniffedWebVideo` entries,
    /// ranking Apple-native compatible video formats and pairing best audio when needed.
    public static func parseYTDLPJSON(_ data: Data, fallbackPageURL: URL) -> [SniffedWebVideo] {
        guard !data.isEmpty, data.count <= 8 * 1024 * 1024,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return []
        }
        let rawTitle = (root["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle: String
        if let rawTitle, !rawTitle.isEmpty {
            resolvedTitle = rawTitle
        } else {
            resolvedTitle = fallbackPageURL.host ?? "Video"
        }
        let poster = (root["thumbnail"] as? String)
            .flatMap { VideoURLValidator.validatedHTTPURL(from: $0)?.absoluteString }
        let rawFormats = root["formats"] as? [[String: Any]] ?? []

        let bestAudioURL = pickBestAudioURL(from: rawFormats)
        var qualities: [SniffedVideoQuality] = []
        var seenLabels = Set<String>()

        let scoredVideos = rawFormats.compactMap { fmt -> (height: Int, score: Int, tbr: Double, quality: SniffedVideoQuality)? in
            guard let rawURL = fmt["url"] as? String,
                  let validURL = VideoURLValidator.validatedHTTPURL(from: rawURL) else {
                return nil
            }
            let vcodec = (fmt["vcodec"] as? String)?.lowercased() ?? ""
            let acodec = (fmt["acodec"] as? String)?.lowercased() ?? ""
            guard vcodec != "none" else { return nil }

            let height = (fmt["height"] as? Int) ?? 0
            let tbr = (fmt["tbr"] as? Double) ?? 0
            let ext = ((fmt["ext"] as? String) ?? "mp4").uppercased()
            let fmtLabel = VideoURLValidator.looksLikeHLSURL(validURL.absoluteString) ? "HLS" : ext
            let label = height > 0 ? "\(height)p" : fmtLabel
            let audioURL: String? = (acodec == "none" && fmtLabel != "HLS") ? bestAudioURL : nil
            let codecScore = MediaCodecPolicy.appleNativeVideoCodecScore(vcodec)
            return (
                height: height,
                score: codecScore,
                tbr: tbr,
                quality: SniffedVideoQuality(label: label, downloadURL: validURL.absoluteString, audioURL: audioURL, format: fmtLabel)
            )
        }.sorted { lhs, rhs in
            let lCompat = lhs.score > 0 ? 1 : 0
            let rCompat = rhs.score > 0 ? 1 : 0
            if lCompat != rCompat { return lCompat > rCompat }
            if lhs.height != rhs.height { return lhs.height > rhs.height }
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.tbr > rhs.tbr
        }

        for item in scoredVideos {
            guard !seenLabels.contains(item.quality.label) else { continue }
            seenLabels.insert(item.quality.label)
            qualities.append(item.quality)
            if qualities.count >= 12 { break }
        }

        if qualities.isEmpty,
           let directRaw = root["url"] as? String,
           let directURL = VideoURLValidator.validatedHTTPURL(from: directRaw) {
            let fmt = VideoURLValidator.looksLikeHLSURL(directURL.absoluteString) ? "HLS" : "MP4"
            qualities.append(SniffedVideoQuality(label: fmt, downloadURL: directURL.absoluteString, format: fmt))
        }
        guard let first = qualities.first else { return [] }
        return [SniffedWebVideo(
            id: "ytdlp:\((root["id"] as? String) ?? fallbackPageURL.absoluteString)",
            title: resolvedTitle,
            downloadURL: first.downloadURL,
            audioURL: first.audioURL,
            posterURL: poster,
            format: first.format,
            host: fallbackPageURL.host,
            pageURL: fallbackPageURL.absoluteString,
            referer: fallbackPageURL.absoluteString,
            qualityList: qualities
        )]
    }

    private static func pickBestAudioURL(from formats: [[String: Any]]) -> String? {
        formats.compactMap { fmt -> (score: Int, abr: Double, url: String)? in
            guard let rawURL = fmt["url"] as? String,
                  let validURL = VideoURLValidator.validatedHTTPURL(from: rawURL) else {
                return nil
            }
            let vcodec = (fmt["vcodec"] as? String)?.lowercased() ?? ""
            let acodec = (fmt["acodec"] as? String)?.lowercased() ?? ""
            guard vcodec == "none", acodec != "none", !acodec.isEmpty else { return nil }
            let score = MediaCodecPolicy.appleNativeAudioCodecScore(acodec)
            let abr = (fmt["abr"] as? Double) ?? (fmt["tbr"] as? Double) ?? 0
            return (score, abr, validURL.absoluteString)
        }.max { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score < rhs.score }
            return lhs.abr < rhs.abr
        }?.url
    }

    #if os(macOS)
    public static func extractWithYTDLP(
        pageURL: URL,
        executablePath: String,
        timeoutSeconds: TimeInterval = 25
    ) async throws -> [SniffedWebVideo] {
        let data = try await runProcessCaptureStdout(
            executablePath: executablePath,
            arguments: ["--dump-single-json", "--no-playlist", "--no-warnings", pageURL.absoluteString],
            timeoutSeconds: timeoutSeconds
        )
        let videos = parseYTDLPJSON(data, fallbackPageURL: pageURL)
        guard !videos.isEmpty else { throw WebPageVideoParserError.noVideosFound }
        return videos
    }

    private static func runProcessCaptureStdout(
        executablePath: String,
        arguments: [String],
        timeoutSeconds: TimeInterval
    ) async throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        let outPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = FileHandle.nullDevice

        let box = ExtractorProcessHolder(process)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                let timeoutWork = DispatchWorkItem {
                    if box.process.isRunning { box.process.terminate() }
                }
                DispatchQueue.global(qos: .utility).asyncAfter(
                    deadline: .now() + max(3, min(timeoutSeconds, 60)),
                    execute: timeoutWork
                )
                box.process.terminationHandler = { proc in
                    timeoutWork.cancel()
                    let output = outPipe.fileHandleForReading.readDataToEndOfFile()
                    guard box.markFinishedIfFirst() else { return }
                    if proc.terminationStatus == 0 {
                        cont.resume(returning: output)
                    } else {
                        cont.resume(throwing: WebPageVideoParserError.noVideosFound)
                    }
                }
                do {
                    try box.process.run()
                } catch {
                    timeoutWork.cancel()
                    guard box.markFinishedIfFirst() else { return }
                    cont.resume(throwing: error)
                }
            }
        } onCancel: {
            if box.process.isRunning { box.process.terminate() }
        }
    }
    #endif
}

#if os(macOS)
private final class ExtractorProcessHolder: @unchecked Sendable {
    let process: Process
    private let lock = NSLock()
    private var finished = false

    init(_ process: Process) { self.process = process }

    func markFinishedIfFirst() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if finished { return false }
        finished = true
        return true
    }
}

public struct ExternalToolVideoExtractorAdapter: VideoStreamExtracting {
    public let id = "external-ytdlp"
    public let priority = 20
    private let groupIdentifier: String?

    public init(groupIdentifier: String? = nil) {
        self.groupIdentifier = groupIdentifier
    }

    public func canHandle(url: URL) -> Bool {
        guard VideoSnifferPreferences.isExternalExtractorEnabled(groupIdentifier: groupIdentifier) else {
            return false
        }
        let custom = VideoSnifferPreferences.customExternalToolPath(groupIdentifier: groupIdentifier)
        return ExternalVideoExtractor.resolveExecutablePath(for: .ytDlp, customPath: custom) != nil
    }

    public func extract(url: URL, timeoutSeconds: TimeInterval) async throws -> [SniffedWebVideo] {
        let custom = VideoSnifferPreferences.customExternalToolPath(groupIdentifier: groupIdentifier)
        guard let bin = ExternalVideoExtractor.resolveExecutablePath(for: .ytDlp, customPath: custom) else {
            throw WebPageVideoParserError.noVideosFound
        }
        return try await ExternalVideoExtractor.extractWithYTDLP(
            pageURL: url,
            executablePath: bin,
            timeoutSeconds: timeoutSeconds
        )
    }
}
#endif
