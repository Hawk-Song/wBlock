//
//  VideoDownloadResilience.swift
//  wBlockCoreService
//
//  Download resilience primitives:
//  - Per-host adaptive concurrency governor with HTTP 429/503 throttling & smooth recovery
//  - Pluggable 403/410 expired-URL credential refresh protocol for long downloads
//

import Foundation

/// Adaptive per-host concurrency governor that scales concurrency down on HTTP 429/503
/// responses and recovers smoothly after sustained successful transfers.
public actor VideoHostConcurrencyGovernor {
    public static let shared = VideoHostConcurrencyGovernor()

    private struct HostState {
        var effectiveLimit: Int
        var maxLimit: Int
        var inFlight: Int = 0
        var consecutiveSuccesses: Int = 0
        var backoffUntil: TimeInterval = 0
        var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []
    }

    private var hosts: [String: HostState] = [:]

    public init() {}

    public func currentLimit(for host: String, defaultMax: Int) -> Int {
        let key = normalizedHost(host)
        guard let state = hosts[key] else { return max(1, defaultMax) }
        return min(max(1, state.effectiveLimit), max(1, defaultMax))
    }

    public func acquire(host: String, maxLimit: Int) async throws {
        let key = normalizedHost(host)
        let clampedMax = max(1, maxLimit)

        while true {
            try Task.checkCancellation()
            var state = hosts[key] ?? HostState(effectiveLimit: clampedMax, maxLimit: clampedMax)
            state.maxLimit = clampedMax
            state.effectiveLimit = min(max(1, state.effectiveLimit), clampedMax)

            let now = Date().timeIntervalSinceReferenceDate
            if state.backoffUntil > now {
                hosts[key] = state
                let waitSeconds = min(state.backoffUntil - now, 15.0)
                try await Task.sleep(nanoseconds: UInt64(max(waitSeconds, 0.05) * 1_000_000_000))
                continue
            }

            if state.inFlight < state.effectiveLimit {
                state.inFlight += 1
                hosts[key] = state
                return
            }

            let waiterID = UUID()
            hosts[key] = state
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    var latest = self.hosts[key] ?? HostState(effectiveLimit: clampedMax, maxLimit: clampedMax)
                    if Task.isCancelled {
                        cont.resume(throwing: CancellationError())
                        return
                    }
                    if latest.inFlight < latest.effectiveLimit && latest.backoffUntil <= Date().timeIntervalSinceReferenceDate {
                        latest.inFlight += 1
                        self.hosts[key] = latest
                        cont.resume()
                        return
                    }
                    latest.waiters.append((id: waiterID, continuation: cont))
                    self.hosts[key] = latest
                }
            } onCancel: {
                Task { await self.cancelWaiter(hostKey: key, id: waiterID) }
            }
            return
        }
    }

    public func release(host: String) {
        let key = normalizedHost(host)
        guard var state = hosts[key] else { return }
        state.inFlight = max(0, state.inFlight - 1)
        let now = Date().timeIntervalSinceReferenceDate
        while state.inFlight < state.effectiveLimit,
              state.backoffUntil <= now,
              !state.waiters.isEmpty {
            let next = state.waiters.removeFirst()
            state.inFlight += 1
            next.continuation.resume()
        }
        hosts[key] = state
    }

    public func recordSuccess(host: String) {
        let key = normalizedHost(host)
        guard var state = hosts[key] else { return }
        state.consecutiveSuccesses += 1
        if state.consecutiveSuccesses >= 8 && state.effectiveLimit < state.maxLimit {
            state.effectiveLimit += 1
            state.consecutiveSuccesses = 0
        }
        hosts[key] = state
    }

    public func recordRateLimit(host: String, retryAfterSeconds: TimeInterval? = nil) {
        let key = normalizedHost(host)
        var state = hosts[key] ?? HostState(effectiveLimit: VideoDownloadPreferences.defaultConcurrency, maxLimit: VideoDownloadPreferences.defaultConcurrency)
        state.effectiveLimit = max(1, state.effectiveLimit / 2)
        state.consecutiveSuccesses = 0
        let delay = min(max(retryAfterSeconds ?? 1.0, 0.2), 15.0)
        let now = Date().timeIntervalSinceReferenceDate
        state.backoffUntil = max(state.backoffUntil, now + delay)
        hosts[key] = state
    }

    public func reset(host: String? = nil) {
        if let host {
            let key = normalizedHost(host)
            if let existing = hosts.removeValue(forKey: key) {
                for waiter in existing.waiters {
                    waiter.continuation.resume(throwing: CancellationError())
                }
            }
        } else {
            let all = hosts
            hosts.removeAll()
            for (_, state) in all {
                for waiter in state.waiters {
                    waiter.continuation.resume(throwing: CancellationError())
                }
            }
        }
    }

    private func cancelWaiter(hostKey: String, id: UUID) {
        guard var state = hosts[hostKey],
              let idx = state.waiters.firstIndex(where: { $0.id == id }) else {
            return
        }
        let waiter = state.waiters.remove(at: idx)
        hosts[hostKey] = state
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func normalizedHost(_ host: String) -> String {
        let cleaned = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return cleaned.isEmpty ? "default" : cleaned
    }
}

public struct RefreshedVideoCredentials: Equatable, Sendable {
    public let downloadURL: String
    public let audioURL: String?
    public let cookieHeader: String?
    public let referer: String?
    public let userAgent: String?

    public init(
        downloadURL: String,
        audioURL: String? = nil,
        cookieHeader: String? = nil,
        referer: String? = nil,
        userAgent: String? = nil
    ) {
        self.downloadURL = downloadURL
        self.audioURL = audioURL
        self.cookieHeader = cookieHeader
        self.referer = referer
        self.userAgent = userAgent
    }
}

public protocol VideoURLRefreshing: Sendable {
    func refreshExpiredCredentials(for item: VideoDownloadItem) async throws -> RefreshedVideoCredentials?
}

internal extension Error {
    var isExpiredMediaHTTPError: Bool {
        guard let engineErr = self as? VideoDownloadEngineError else { return false }
        if case .httpStatus(let code) = engineErr {
            return code == 403 || code == 410
        }
        return false
    }
}

/// Dispatches planned video downloads (Progressive / HLS / DASH) with one automatic
/// expired-URL refresh cycle on HTTP 403/410 while preserving partial temp files.
internal enum VideoDownloadExecutionDispatcher {
    static func executeWithExpirationRefresh(
        initialItem: VideoDownloadItem,
        tempDir: URL,
        videosDir: URL,
        concurrency: Int,
        allowAutoRefresh: Bool,
        refresher: (any VideoURLRefreshing)?,
        onCredentialsRefreshed: @escaping @Sendable (RefreshedVideoCredentials) async -> Void,
        onStatus: @escaping @Sendable (VideoDownloadStatus) async -> Void,
        onProgress: @escaping @Sendable (Double, Int64, Int64?, String) async -> Void
    ) async throws -> CompletedVideoDownloadResult {
        do {
            return try await executeSingleAttempt(
                item: initialItem, tempDir: tempDir, videosDir: videosDir,
                concurrency: concurrency, onStatus: onStatus, onProgress: onProgress
            )
        } catch {
            guard allowAutoRefresh,
                  error.isExpiredMediaHTTPError,
                  let refresher,
                  initialItem.sourcePageURL != nil,
                  let refreshed = try? await refresher.refreshExpiredCredentials(for: initialItem),
                  refreshed.downloadURL != initialItem.downloadURL else {
                throw error
            }
            var updatedItem = initialItem
            updatedItem.downloadURL = refreshed.downloadURL
            updatedItem.audioURL = refreshed.audioURL ?? initialItem.audioURL
            updatedItem.cookieHeader = refreshed.cookieHeader ?? initialItem.cookieHeader
            updatedItem.referer = refreshed.referer ?? initialItem.referer
            updatedItem.userAgent = refreshed.userAgent ?? initialItem.userAgent
            await onCredentialsRefreshed(refreshed)
            return try await executeSingleAttempt(
                item: updatedItem, tempDir: tempDir, videosDir: videosDir,
                concurrency: concurrency, onStatus: onStatus, onProgress: onProgress
            )
        }
    }

    private static func executeSingleAttempt(
        item: VideoDownloadItem,
        tempDir: URL,
        videosDir: URL,
        concurrency: Int,
        onStatus: @escaping @Sendable (VideoDownloadStatus) async -> Void,
        onProgress: @escaping @Sendable (Double, Int64, Int64?, String) async -> Void
    ) async throws -> CompletedVideoDownloadResult {
        guard let url = URL(string: item.downloadURL) else {
            throw VideoDownloadEngineError.invalidURL
        }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: videosDir, withIntermediateDirectories: true)

        let session = VideoHTTPTransport.makeSession()
        defer { session.finishTasksAndInvalidate() }

        let headers = DownloadRequestHeaders(item: item)
        let initialKind = item.resolvedStreamKind
        var headInfo: (contentLength: Int64?, acceptsRanges: Bool, contentType: String?) = (nil, false, nil)
        if initialKind == .progressive {
            headInfo = await VideoHTTPTransport.probeHead(session: session, url: url, headers: headers)
        }

        let plan = VideoEnginePlanner.plan(
            url: url,
            audioURL: item.audioURL.flatMap(URL.init(string:)),
            explicitKind: initialKind,
            contentType: headInfo.contentType,
            preferredAudioLanguage: item.preferredAudioLanguage
        )
        switch plan {
        case .hls(let hlsURL, _):
            return try await VideoHLSDownloadEngine.executeHLSDownload(
                session: session, url: hlsURL, item: item, headers: headers,
                tempDir: tempDir, videosDir: videosDir, concurrency: concurrency,
                onStatus: onStatus, onProgress: onProgress
            )
        case .dash(let dashURL, _):
            return try await VideoDASHDownloadEngine.executeDASHDownload(
                session: session, url: dashURL, item: item, headers: headers,
                tempDir: tempDir, videosDir: videosDir, concurrency: concurrency,
                onStatus: onStatus, onProgress: onProgress
            )
        case .progressive(let directURL, _):
            return try await VideoRangeDownloadEngine.downloadDirect(
                session: session, url: directURL, item: item, headers: headers,
                headInfo: headInfo, tempDir: tempDir, videosDir: videosDir,
                concurrency: concurrency, onStatus: onStatus, onProgress: onProgress
            )
        }
    }
}
