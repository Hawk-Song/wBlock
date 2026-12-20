//
//  VideoStreamingDownloader.swift
//  wBlockCoreService
//
//  Lock-synchronized single-stream HTTP file downloader with HTTP 206 resume
//  and automatic HLS playlist magic-header detection (CR-05 safe).
//

import Foundation

internal enum StreamingDetectedManifest: Sendable {
    case none
    case hls
    case dash
}

internal final class ChunkedStreamingDownloader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let outputURL: URL
    private let existingSize: Int64
    private let progressScale: Double
    private let progressOffset: Double
    private let onProgress: @Sendable (Double, Int64, Int64?, String) async -> Void

    private let lock = NSLock()
    private var continuation: CheckedContinuation<StreamingDetectedManifest, Error>?
    private var isCancelled = false
    private var fileHandle: FileHandle?
    private var totalBytes: Int64?
    private var downloadedBytes: Int64 = 0
    private var detectedManifest: StreamingDetectedManifest = .none
    private var checkedMagic = false
    private var magicPrefix = Data()
    private var ioError: Error?
    private var lastReportTime: TimeInterval = 0
    private var bytesSinceReport: Int64 = 0
    private var lastSpeedText: String = ""

    private init(
        outputURL: URL,
        existingSize: Int64,
        expectedBytes: Int64?,
        progressScale: Double,
        progressOffset: Double,
        onProgress: @escaping @Sendable (Double, Int64, Int64?, String) async -> Void
    ) {
        self.outputURL = outputURL
        self.existingSize = existingSize
        self.progressScale = progressScale
        self.progressOffset = progressOffset
        self.onProgress = onProgress
        self.totalBytes = expectedBytes
    }

    static func download(
        request: URLRequest,
        outputURL: URL,
        existingSize: Int64,
        expectedBytes: Int64?,
        progressScale: Double,
        progressOffset: Double,
        onProgress: @escaping @Sendable (Double, Int64, Int64?, String) async -> Void
    ) async throws -> StreamingDetectedManifest {
        let loader = ChunkedStreamingDownloader(
            outputURL: outputURL,
            existingSize: existingSize,
            expectedBytes: expectedBytes,
            progressScale: progressScale,
            progressOffset: progressOffset,
            onProgress: onProgress
        )
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 3600
        let delegateQueue = OperationQueue()
        delegateQueue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: config, delegate: loader, delegateQueue: delegateQueue)
        defer { session.finishTasksAndInvalidate() }

        let task = session.dataTask(with: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                loader.lock.lock()
                if loader.isCancelled || Task.isCancelled {
                    loader.isCancelled = true
                    loader.closeHandleLocked()
                    loader.lock.unlock()
                    task.cancel()
                    cont.resume(throwing: CancellationError())
                    return
                }
                loader.continuation = cont
                loader.lock.unlock()
                task.resume()
            }
        } onCancel: {
            loader.lock.lock()
            loader.isCancelled = true
            loader.closeHandleLocked()
            let pending = loader.continuation
            loader.continuation = nil
            loader.lock.unlock()
            task.cancel()
            pending?.resume(throwing: CancellationError())
        }
    }

    private func closeHandleLocked() {
        try? fileHandle?.close()
        fileHandle = nil
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        lock.lock()
        defer { lock.unlock() }
        if isCancelled { completionHandler(.cancel); return }
        guard let http = response as? HTTPURLResponse else {
            ioError = VideoDownloadEngineError.emptyResponse
            completionHandler(.cancel)
            return
        }
        guard (200..<300).contains(http.statusCode) else {
            ioError = VideoDownloadEngineError.httpStatus(http.statusCode)
            completionHandler(.cancel)
            return
        }
        if let ct = http.value(forHTTPHeaderField: "Content-Type")?.lowercased() {
            if ct.contains("mpegurl") || ct.contains("vnd.apple.mpegurl") {
                detectedManifest = .hls
                completionHandler(.cancel)
                return
            }
            if ct.contains("dash+xml") || ct.contains("vnd.mpeg.dash") {
                detectedManifest = .dash
                completionHandler(.cancel)
                return
            }
        }

        let resumed = (http.statusCode == 206 && existingSize > 0)
        if http.expectedContentLength > 0 {
            totalBytes = resumed ? (existingSize + http.expectedContentLength) : http.expectedContentLength
        }
        downloadedBytes = resumed ? existingSize : 0
        checkedMagic = resumed

        let fm = FileManager.default
        if !resumed {
            try? fm.removeItem(at: outputURL)
            fm.createFile(atPath: outputURL.path, contents: nil)
        }
        do {
            let handle = try FileHandle(forWritingTo: outputURL)
            if resumed { try handle.seekToEnd() }
            fileHandle = handle
            completionHandler(.allow)
        } catch {
            ioError = error
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        var progressEvent: (Double, Int64, Int64?, String)?
        var shouldCancel = false

        lock.lock()
        if !isCancelled && ioError == nil && detectedManifest == .none {
            if !checkedMagic {
                magicPrefix.append(data.prefix(max(0, 64 - magicPrefix.count)))
                if let detected = detectMagicManifest(in: magicPrefix) {
                    checkedMagic = true
                    detectedManifest = detected
                    closeHandleLocked()
                    shouldCancel = true
                } else if magicPrefix.count >= 64 {
                    checkedMagic = true
                }
            }
            if !shouldCancel, let handle = fileHandle {
                do {
                    try handle.write(contentsOf: data)
                    let chunkBytes = Int64(data.count)
                    downloadedBytes += chunkBytes
                    bytesSinceReport += chunkBytes
                    let now = Date().timeIntervalSinceReferenceDate
                    if lastReportTime == 0 {
                        lastReportTime = now
                    } else if now - lastReportTime >= 0.35 {
                        let elapsed = max(now - lastReportTime, 0.001)
                        let bps = Int64(Double(bytesSinceReport) / elapsed)
                        lastSpeedText = ByteCountFormatter.string(fromByteCount: max(0, bps), countStyle: .file) + "/s"
                        lastReportTime = now
                        bytesSinceReport = 0
                        let frac = totalBytes.map { tot in
                            tot > 0 ? progressOffset + progressScale * min(1.0, Double(downloadedBytes) / Double(tot)) : progressOffset
                        } ?? progressOffset
                        progressEvent = (frac, downloadedBytes, totalBytes, lastSpeedText)
                    }
                } catch {
                    ioError = error
                    closeHandleLocked()
                    shouldCancel = true
                }
            }
        }
        lock.unlock()

        if shouldCancel { dataTask.cancel() }
        if let (frac, dl, tot, speed) = progressEvent {
            let callback = onProgress
            Task { await callback(frac, dl, tot, speed) }
        }
    }

    private func detectMagicManifest(in prefix: Data) -> StreamingDetectedManifest? {
        guard prefix.count >= 7 else { return nil }
        let raw = String(decoding: prefix, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.hasPrefix("#EXTM3U") { return .hls }
        if raw.hasPrefix("<MPD") || (raw.hasPrefix("<?xml") && raw.contains("<MPD")) { return .dash }
        return nil
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        closeHandleLocked()
        let cont = continuation
        continuation = nil
        let manifest = detectedManifest
        let err = ioError
        let dl = downloadedBytes
        let tot = totalBytes
        let speed = lastSpeedText
        lock.unlock()

        guard let cont else { return }
        if manifest != .none { cont.resume(returning: manifest); return }
        if let err { cont.resume(throwing: err); return }
        if let error {
            let nsErr = error as NSError
            if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
                cont.resume(throwing: CancellationError())
            } else {
                cont.resume(throwing: error)
            }
            return
        }
        let frac = tot.map { t in t > 0 ? progressOffset + progressScale * min(1.0, Double(dl) / Double(t)) : progressOffset + progressScale } ?? (progressOffset + progressScale)
        let callback = onProgress
        Task { await callback(frac, dl, tot, speed) }
        cont.resume(returning: .none)
    }
}
