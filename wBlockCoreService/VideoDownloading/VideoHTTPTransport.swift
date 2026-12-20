//
//  VideoHTTPTransport.swift
//  wBlockCoreService
//
//  HTTP request construction, retry/backoff transport, strict HTTP 206 Range enforcement
//  (preventing multi-GB OOM/corruption on servers ignoring Range headers), and lock-safe
//  streaming file downloader.
//

import Foundation

internal enum VideoDownloadEngineError: LocalizedError {
    case invalidURL
    case httpStatus(Int)
    case rangeNotHonored(Int)
    case emptyResponse
    case segmentFailed(Int, String)
    case unsupportedEncryption(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Invalid video download URL."
        case .httpStatus(let code):
            return "Server returned HTTP \(code)."
        case .rangeNotHonored(let code):
            return "Server ignored HTTP Range request (HTTP \(code))."
        case .emptyResponse:
            return "Downloaded file was empty."
        case .segmentFailed(let index, let reason):
            return "Segment #\(index + 1) failed: \(reason)"
        case .unsupportedEncryption(let method):
            return "Unsupported HLS encryption: \(method)."
        }
    }
}

internal actor DownloadProgressMeter {
    private var lastReportTime: TimeInterval = 0
    private var bytesSinceLastReport: Int64 = 0
    private var lastSpeedText: String = ""

    func record(
        bytes: Int64,
        now: TimeInterval = Date().timeIntervalSinceReferenceDate
    ) -> (shouldEmit: Bool, speedText: String) {
        bytesSinceLastReport += bytes
        if lastReportTime == 0 {
            lastReportTime = now
            return (true, "")
        }
        let elapsed = now - lastReportTime
        guard elapsed >= 0.35 else {
            return (false, lastSpeedText)
        }
        let bytesPerSecond = Int64(Double(bytesSinceLastReport) / max(elapsed, 0.001))
        let formatted = ByteCountFormatter.string(fromByteCount: max(0, bytesPerSecond), countStyle: .file) + "/s"
        lastReportTime = now
        bytesSinceLastReport = 0
        lastSpeedText = formatted
        return (true, formatted)
    }
}

internal struct DownloadRequestHeaders: Sendable {
    let referer: String?
    let userAgent: String?
    let cookieHeader: String?
    let cookieOriginURL: String?
    let cookieOriginHost: String?

    init(item: VideoDownloadItem) {
        self.referer = item.referer
        self.userAgent = item.userAgent
        self.cookieHeader = item.cookieHeader
        self.cookieOriginURL = item.sourcePageURL ?? item.referer
        self.cookieOriginHost = item.sourceHost
    }
}

internal enum VideoHTTPTransport {
    static let defaultUserAgent: String = {
        #if os(iOS)
        return "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
        #else
        return "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"
        #endif
    }()

    static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 3600
        config.httpMaximumConnectionsPerHost = 16
        config.waitsForConnectivity = true
        return URLSession(configuration: config)
    }

    static func makeURLRequest(
        url: URL,
        headers: DownloadRequestHeaders,
        method: String = "GET",
        byteRange: String? = nil
    ) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue(headers.userAgent ?? defaultUserAgent, forHTTPHeaderField: "User-Agent")
        if let referer = headers.referer, let refURL = URL(string: referer) {
            req.setValue(referer, forHTTPHeaderField: "Referer")
            if let scheme = refURL.scheme, let host = refURL.host {
                req.setValue("\(scheme)://\(host)", forHTTPHeaderField: "Origin")
            }
        }
        if let cookie = headers.cookieHeader,
           VideoDownloadURLValidator.shouldAttachCookie(
               to: url,
               sourcePageURL: headers.cookieOriginURL,
               fallbackHost: headers.cookieOriginHost
           ) {
            req.setValue(cookie, forHTTPHeaderField: "Cookie")
        }
        if let byteRange {
            req.setValue(byteRange, forHTTPHeaderField: "Range")
        }
        return req
    }

    static func probeHead(
        session: URLSession,
        url: URL,
        headers: DownloadRequestHeaders
    ) async -> (contentLength: Int64?, acceptsRanges: Bool, contentType: String?) {
        let req = makeURLRequest(url: url, headers: headers, method: "HEAD")
        guard let (_, response) = try? await session.data(for: req),
              let http = response as? HTTPURLResponse,
              (200..<400).contains(http.statusCode) else {
            return (nil, false, nil)
        }
        let lengthHeader = http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init)
        let contentLength = (lengthHeader ?? (http.expectedContentLength > 0 ? http.expectedContentLength : nil))
        let acceptRanges = (http.value(forHTTPHeaderField: "Accept-Ranges") ?? "").lowercased().contains("bytes")
        let contentType = http.value(forHTTPHeaderField: "Content-Type")
        return (contentLength, acceptRanges, contentType)
    }

    /// Fetches response bytes with per-host adaptive concurrency governance and retry/backoff.
    /// When `byteRange != nil`, strictly enforces HTTP 206 Partial Content BEFORE buffering any
    /// body bytes (CR-02 defense). HTTP 403/410 fail fast so expired signed URLs can be refreshed.
    static func fetchDataWithRetry(
        session: URLSession,
        url: URL,
        headers: DownloadRequestHeaders,
        byteRange: String?,
        maxExpectedBytes: Int64? = nil,
        maxAttempts: Int = 3,
        governor: VideoHostConcurrencyGovernor? = VideoHostConcurrencyGovernor.shared,
        maxHostConcurrency: Int = VideoDownloadPreferences.defaultConcurrency
    ) async throws -> Data {
        let host = url.host ?? "default"
        var lastError: Error = VideoDownloadEngineError.emptyResponse
        for attempt in 0..<maxAttempts {
            try Task.checkCancellation()
            if let governor {
                try await governor.acquire(host: host, maxLimit: maxHostConcurrency)
            }
            var retryAfterDelay: TimeInterval?
            do {
                let req = makeURLRequest(url: url, headers: headers, byteRange: byteRange)
                let fetchedData: Data
                if byteRange != nil {
                    fetchedData = try await fetchValidatedRangeChunk(
                        request: req,
                        maxExpectedBytes: maxExpectedBytes
                    )
                } else {
                    let (data, response) = try await session.data(for: req)
                    if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                        if http.statusCode == 429 || http.statusCode == 503 {
                            retryAfterDelay = parseRetryAfterSeconds(http)
                        }
                        throw VideoDownloadEngineError.httpStatus(http.statusCode)
                    }
                    fetchedData = data
                }
                if let governor {
                    await governor.recordSuccess(host: host)
                    await governor.release(host: host)
                }
                return fetchedData
            } catch is CancellationError {
                if let governor { await governor.release(host: host) }
                throw CancellationError()
            } catch let engineErr as VideoDownloadEngineError {
                if let governor {
                    if case .httpStatus(let code) = engineErr, code == 429 || code == 503 {
                        await governor.recordRateLimit(host: host, retryAfterSeconds: retryAfterDelay)
                    }
                    await governor.release(host: host)
                }
                if case .rangeNotHonored = engineErr { throw engineErr }
                if case .httpStatus(let code) = engineErr, code == 403 || code == 410 {
                    throw engineErr
                }
                lastError = engineErr
            } catch {
                if let governor { await governor.release(host: host) }
                lastError = error
            }
            if attempt + 1 < maxAttempts {
                let baseWait = retryAfterDelay ?? (0.3 * Double(attempt + 1))
                try await Task.sleep(nanoseconds: UInt64(min(max(baseWait, 0.1), 10.0) * 1_000_000_000))
            }
        }
        throw lastError
    }

    private static func parseRetryAfterSeconds(_ http: HTTPURLResponse) -> TimeInterval? {
        guard let raw = http.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespaces),
              let seconds = Double(raw), seconds.isFinite, seconds > 0 else {
            return nil
        }
        return min(seconds, 15.0)
    }

    private static func fetchValidatedRangeChunk(
        request: URLRequest,
        maxExpectedBytes: Int64?
    ) async throws -> Data {
        let loader = StrictRangeChunkLoader(maxExpectedBytes: maxExpectedBytes)
        return try await loader.run(request: request)
    }
}

/// Validates HTTP 206 status in `didReceive response` BEFORE reading any body bytes,
/// preventing multi-GB OOM when a server ignores `Range` and replies with `200 OK`.
private final class StrictRangeChunkLoader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let maxExpectedBytes: Int64?
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Data, Error>?
    private var isCancelled = false
    private var buffer = Data()
    private var failureError: Error?

    init(maxExpectedBytes: Int64?) {
        self.maxExpectedBytes = maxExpectedBytes
    }

    func run(request: URLRequest) async throws -> Data {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 300
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: config, delegate: self, delegateQueue: queue)
        defer { session.finishTasksAndInvalidate() }

        let task = session.dataTask(with: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                lock.lock()
                if isCancelled || Task.isCancelled {
                    isCancelled = true
                    lock.unlock()
                    task.cancel()
                    cont.resume(throwing: CancellationError())
                    return
                }
                continuation = cont
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            lock.lock()
            isCancelled = true
            let pending = continuation
            continuation = nil
            buffer.removeAll(keepingCapacity: false)
            lock.unlock()
            task.cancel()
            pending?.resume(throwing: CancellationError())
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        lock.lock()
        defer { lock.unlock() }
        if isCancelled {
            completionHandler(.cancel)
            return
        }
        guard let http = response as? HTTPURLResponse else {
            failureError = VideoDownloadEngineError.emptyResponse
            completionHandler(.cancel)
            return
        }
        guard http.statusCode == 206 else {
            failureError = (200..<300).contains(http.statusCode)
                ? VideoDownloadEngineError.rangeNotHonored(http.statusCode)
                : VideoDownloadEngineError.httpStatus(http.statusCode)
            completionHandler(.cancel)
            return
        }
        if let maxExpectedBytes, http.expectedContentLength > 0, http.expectedContentLength > maxExpectedBytes + 1024 {
            failureError = VideoDownloadEngineError.rangeNotHonored(http.statusCode)
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        defer { lock.unlock() }
        guard !isCancelled, failureError == nil else { return }
        if let maxExpectedBytes, Int64(buffer.count + data.count) > maxExpectedBytes + 1024 {
            failureError = VideoDownloadEngineError.rangeNotHonored(206)
            buffer.removeAll(keepingCapacity: false)
            dataTask.cancel()
            return
        }
        buffer.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let cont = continuation
        continuation = nil
        let err = failureError
        let out = buffer
        buffer.removeAll(keepingCapacity: false)
        lock.unlock()
        guard let cont else { return }

        if let err {
            cont.resume(throwing: err)
        } else if let error {
            let nsErr = error as NSError
            if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
                cont.resume(throwing: CancellationError())
            } else {
                cont.resume(throwing: error)
            }
        } else {
            cont.resume(returning: out)
        }
    }
}
