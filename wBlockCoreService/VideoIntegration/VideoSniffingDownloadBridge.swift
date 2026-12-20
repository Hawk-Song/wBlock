//
//  VideoSniffingDownloadBridge.swift
//  wBlockCoreService
//
//  Thin one-way composition glue bridging the independent VideoSniffing and
//  VideoDownloading domains (DTO mapping & 403 expired-URL refresher injection).
//

import Foundation

public extension SniffedWebVideo {
    func toDownloadRequest(
        selectedQuality: SniffedVideoQuality? = nil,
        titleOverride: String? = nil,
        folderID: UUID? = nil
    ) -> VideoDownloadRequest {
        let resolvedTitle: String = {
            let trimmed = titleOverride?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? title : trimmed
        }()
        let resolvedURL = selectedQuality?.downloadURL ?? downloadURL
        let resolvedAudio = selectedQuality != nil ? selectedQuality?.audioURL : audioURL
        let resolvedQuality = selectedQuality?.label ?? format
        return VideoDownloadRequest(
            title: resolvedTitle,
            downloadURL: resolvedURL,
            audioURL: resolvedAudio,
            posterURL: posterURL,
            sourcePageURL: pageURL,
            sourceHost: host,
            qualityLabel: resolvedQuality,
            referer: referer ?? pageURL,
            userAgent: userAgent,
            cookieHeader: cookieHeader,
            folderID: folderID
        )
    }
}

/// Bridges `VideoExtractorRegistry` (VideoSniffing) to `VideoURLRefreshing` (VideoDownloading)
/// so long downloads can recover from expired HTTP 403/410 links without coupling the two domains.
public struct SniffingVideoURLRefresher: VideoURLRefreshing {
    private let registry: VideoExtractorRegistry

    public init(registry: VideoExtractorRegistry = .shared) {
        self.registry = registry
    }

    public func refreshExpiredCredentials(for item: VideoDownloadItem) async throws -> RefreshedVideoCredentials? {
        guard let pageURL = item.sourcePageURL,
              VideoURLValidator.validatedHTTPURL(from: pageURL) != nil else {
            return nil
        }
        let candidates = try await registry.extract(
            urlString: pageURL,
            timeoutSeconds: 18,
            bypassCache: true
        )
        guard !candidates.isEmpty else { return nil }
        return Self.selectMatchingCredentials(from: candidates, for: item)
    }

    public static func selectMatchingCredentials(
        from candidates: [SniffedWebVideo],
        for item: VideoDownloadItem
    ) -> RefreshedVideoCredentials? {
        let targetQuality = item.qualityLabel?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let targetKind = item.resolvedStreamKind

        for video in candidates {
            if let targetQuality, !targetQuality.isEmpty,
               let matched = video.qualityList.first(where: { $0.label.lowercased() == targetQuality }) {
                return RefreshedVideoCredentials(
                    downloadURL: matched.downloadURL,
                    audioURL: matched.audioURL,
                    cookieHeader: video.cookieHeader ?? item.cookieHeader,
                    referer: video.referer ?? item.referer,
                    userAgent: video.userAgent ?? item.userAgent
                )
            }
        }

        if let kindMatch = candidates.first(where: {
            MediaCodecPolicy.classifyStreamKind(url: $0.downloadURL) == targetKind
        }) {
            return RefreshedVideoCredentials(
                downloadURL: kindMatch.downloadURL,
                audioURL: kindMatch.audioURL,
                cookieHeader: kindMatch.cookieHeader ?? item.cookieHeader,
                referer: kindMatch.referer ?? item.referer,
                userAgent: kindMatch.userAgent ?? item.userAgent
            )
        }

        guard let first = candidates.first else { return nil }
        return RefreshedVideoCredentials(
            downloadURL: first.downloadURL,
            audioURL: first.audioURL,
            cookieHeader: first.cookieHeader ?? item.cookieHeader,
            referer: first.referer ?? item.referer,
            userAgent: first.userAgent ?? item.userAgent
        )
    }
}

public typealias DefaultVideoURLRefresher = SniffingVideoURLRefresher

/// Composition-root installer invoked once at app launch to wire optional
/// cross-domain protocols (e.g. Sniffing-backed 403 link refresh for Downloading).
public enum VideoSubsystemIntegration {
    @MainActor
    public static func installDefaultBridges() {
        VideoDownloadManager.shared.configureURLRefresher(SniffingVideoURLRefresher())
    }
}
