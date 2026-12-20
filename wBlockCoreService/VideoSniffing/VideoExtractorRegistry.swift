//
//  VideoExtractorRegistry.swift
//  wBlockCoreService
//
//  Pluggable video extractor protocol, TTL-bounded result cache, and ordered
//  fallback pipeline (Page-native WKWebView -> optional macOS External Engine -> optional Cobalt).
//

import Foundation

public protocol VideoStreamExtracting: Sendable {
    var id: String { get }
    var priority: Int { get }
    func canHandle(url: URL) -> Bool
    func extract(url: URL, timeoutSeconds: TimeInterval) async throws -> [SniffedWebVideo]
}

/// Primary page-native extractor backed by headless `WebPageVideoParser`.
/// Running inside WebKit means the site's own player resolves signatures & PO tokens.
public struct WebPageVideoExtractorAdapter: VideoStreamExtracting {
    public let id = "webpage-native"
    public let priority = 10

    public init() {}

    public func canHandle(url: URL) -> Bool {
        let scheme = url.scheme?.lowercased()
        return scheme == "http" || scheme == "https"
    }

    public func extract(url: URL, timeoutSeconds: TimeInterval) async throws -> [SniffedWebVideo] {
        try await MainActor.run {
            WebPageVideoParser()
        }.parse(urlString: url.absoluteString, timeoutSeconds: timeoutSeconds)
    }
}

/// Coordinates pluggable extractors with ordered fallback and bounded TTL caching.
public actor VideoExtractorRegistry {
    public static let shared: VideoExtractorRegistry = {
        let registry = VideoExtractorRegistry()
        return registry
    }()

    private struct CacheEntry {
        let videos: [SniffedWebVideo]
        let expiresAt: Date
    }

    private var extractors: [any VideoStreamExtracting]
    private var cache: [String: CacheEntry] = [:]
    private let cacheTTL: TimeInterval
    private let maxCacheEntries = 64

    public init(
        extractors: [any VideoStreamExtracting]? = nil,
        cacheTTL: TimeInterval = 300
    ) {
        if let extractors {
            self.extractors = extractors.sorted { $0.priority < $1.priority }
        } else {
            self.extractors = Self.defaultExtractors().sorted { $0.priority < $1.priority }
        }
        self.cacheTTL = max(5, cacheTTL)
    }

    private static func defaultExtractors() -> [any VideoStreamExtracting] {
        var list: [any VideoStreamExtracting] = [
            WebPageVideoExtractorAdapter(),
            CobaltVideoExtractorAdapter(),
        ]
        #if os(macOS)
        list.append(ExternalToolVideoExtractorAdapter())
        #endif
        return list
    }

    public func register(_ extractor: any VideoStreamExtracting) {
        extractors.removeAll { $0.id == extractor.id }
        extractors.append(extractor)
        extractors.sort { $0.priority < $1.priority }
    }

    public func unregister(id: String) {
        extractors.removeAll { $0.id == id }
    }

    public func registeredIDs() -> [String] {
        extractors.map(\.id)
    }

    public func clearCache() {
        cache.removeAll()
    }

    public func extract(
        urlString: String,
        timeoutSeconds: TimeInterval = 16,
        bypassCache: Bool = false,
        skipExtractorIDs: Set<String> = []
    ) async throws -> [SniffedWebVideo] {
        guard let url = VideoURLValidator.validatedHTTPURL(from: urlString) else {
            throw WebPageVideoParserError.invalidURL
        }
        let cacheKey = url.absoluteString
        let now = Date()

        if !bypassCache, let hit = cache[cacheKey], hit.expiresAt > now {
            return hit.videos
        }

        var lastError: Error?
        for extractor in extractors where !skipExtractorIDs.contains(extractor.id) && extractor.canHandle(url: url) {
            try Task.checkCancellation()
            do {
                let videos = try await extractor.extract(url: url, timeoutSeconds: timeoutSeconds)
                if !videos.isEmpty {
                    storeCache(videos, for: cacheKey, now: now)
                    return videos
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch WebPageVideoParserError.cancelled {
                throw WebPageVideoParserError.cancelled
            } catch {
                lastError = error
            }
        }

        if let lastError {
            throw lastError
        }
        throw WebPageVideoParserError.noVideosFound
    }

    private func storeCache(_ videos: [SniffedWebVideo], for key: String, now: Date) {
        cache = cache.filter { $0.value.expiresAt > now }
        if cache.count >= maxCacheEntries {
            if let oldestKey = cache.min(by: { $0.value.expiresAt < $1.value.expiresAt })?.key {
                cache.removeValue(forKey: oldestKey)
            }
        }
        cache[key] = CacheEntry(videos: videos, expiresAt: now.addingTimeInterval(cacheTTL))
    }
}
