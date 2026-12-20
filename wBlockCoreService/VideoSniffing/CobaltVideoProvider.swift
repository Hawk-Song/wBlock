//
//  CobaltVideoProvider.swift
//  wBlockCoreService
//
//  Optional, default-off custom Cobalt API endpoint provider.
//  Makes zero network requests unless explicitly enabled and configured by the user.
//

import Foundation

public enum CobaltVideoProvider {
    private static let maxResponseBytes = 2 * 1024 * 1024

    /// Validates a user-configured Cobalt API endpoint. Allows `https://` anywhere,
    /// plus `http://localhost` / `http://127.0.0.1` for local self-hosted instances.
    public static func validatedEndpointURL(from raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 2048,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            return nil
        }
        if scheme == "https" { return url }
        if scheme == "http" && (host == "127.0.0.1" || host == "localhost" || host == "::1") {
            return url
        }
        return nil
    }

    public static func extract(
        pageURL: URL,
        endpointURL: URL,
        timeoutSeconds: TimeInterval = 15,
        session: URLSession? = nil
    ) async throws -> [SniffedWebVideo] {
        var req = URLRequest(url: endpointURL)
        req.httpMethod = "POST"
        req.timeoutInterval = max(3, min(timeoutSeconds, 30))
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "url": pageURL.absoluteString,
            "videoQuality": "1080",
            "filenameStyle": "basic",
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let activeSession: URLSession
        let ownsSession: Bool
        if let session {
            activeSession = session
            ownsSession = false
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = req.timeoutInterval
            activeSession = URLSession(configuration: config)
            ownsSession = true
        }
        defer { if ownsSession { activeSession.finishTasksAndInvalidate() } }

        let (data, response) = try await activeSession.data(for: req)
        guard let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              data.count <= maxResponseBytes else {
            throw WebPageVideoParserError.noVideosFound
        }
        let videos = parseResponse(data, sourcePageURL: pageURL)
        if videos.isEmpty {
            throw WebPageVideoParserError.noVideosFound
        }
        return videos
    }

    public static func parseResponse(_ data: Data, sourcePageURL: URL) -> [SniffedWebVideo] {
        guard !data.isEmpty, data.count <= maxResponseBytes,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let status = (json["status"] as? String)?.lowercased() else {
            return []
        }

        let host = sourcePageURL.host
        let fallbackTitle = (json["filename"] as? String)
            .map { ($0 as NSString).deletingPathExtension }
            .flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
            ?? (host ?? "Video")

        if status == "tunnel" || status == "redirect" {
            guard let rawURL = json["url"] as? String,
                  let validURL = VideoURLValidator.validatedHTTPURL(from: rawURL) else {
                return []
            }
            let fmt = inferFormatLabel(validURL.absoluteString)
            return [SniffedWebVideo(
                id: "cobalt:\(validURL.absoluteString)",
                title: fallbackTitle,
                downloadURL: validURL.absoluteString,
                format: fmt,
                host: host,
                pageURL: sourcePageURL.absoluteString,
                referer: sourcePageURL.absoluteString,
                qualityList: [SniffedVideoQuality(label: fmt, downloadURL: validURL.absoluteString, format: fmt)]
            )]
        }

        if status == "picker", let picker = json["picker"] as? [[String: Any]] {
            var results: [SniffedWebVideo] = []
            for (idx, item) in picker.prefix(16).enumerated() {
                if let type = (item["type"] as? String)?.lowercased(), type == "photo" { continue }
                guard let rawURL = item["url"] as? String,
                      let validURL = VideoURLValidator.validatedHTTPURL(from: rawURL) else {
                    continue
                }
                let poster = (item["thumb"] as? String)
                    .flatMap { VideoURLValidator.validatedHTTPURL(from: $0)?.absoluteString }
                let fmt = inferFormatLabel(validURL.absoluteString)
                results.append(SniffedWebVideo(
                    id: "cobalt:\(idx):\(validURL.absoluteString)",
                    title: picker.count > 1 ? "\(fallbackTitle) (\(idx + 1))" : fallbackTitle,
                    downloadURL: validURL.absoluteString,
                    posterURL: poster,
                    format: fmt,
                    host: host,
                    pageURL: sourcePageURL.absoluteString,
                    referer: sourcePageURL.absoluteString,
                    qualityList: [SniffedVideoQuality(label: fmt, downloadURL: validURL.absoluteString, format: fmt)]
                ))
            }
            return results
        }

        return []
    }

    private static func inferFormatLabel(_ url: String) -> String {
        if VideoURLValidator.looksLikeHLSURL(url) { return "HLS" }
        if VideoURLValidator.looksLikeDASHURL(url) { return "DASH" }
        return "MP4"
    }
}

public struct CobaltVideoExtractorAdapter: VideoStreamExtracting {
    public let id = "cobalt-custom"
    public let priority = 30
    private let groupIdentifier: String?

    public init(groupIdentifier: String? = nil) {
        self.groupIdentifier = groupIdentifier
    }

    public func canHandle(url: URL) -> Bool {
        guard VideoSnifferPreferences.isCobaltEnabled(groupIdentifier: groupIdentifier) else {
            return false
        }
        let rawEndpoint = VideoSnifferPreferences.cobaltEndpointURL(groupIdentifier: groupIdentifier)
        return CobaltVideoProvider.validatedEndpointURL(from: rawEndpoint) != nil
    }

    public func extract(url: URL, timeoutSeconds: TimeInterval) async throws -> [SniffedWebVideo] {
        let rawEndpoint = VideoSnifferPreferences.cobaltEndpointURL(groupIdentifier: groupIdentifier)
        guard let endpointURL = CobaltVideoProvider.validatedEndpointURL(from: rawEndpoint) else {
            throw WebPageVideoParserError.noVideosFound
        }
        return try await CobaltVideoProvider.extract(
            pageURL: url,
            endpointURL: endpointURL,
            timeoutSeconds: timeoutSeconds
        )
    }
}
