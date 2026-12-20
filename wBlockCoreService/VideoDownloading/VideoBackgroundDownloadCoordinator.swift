//
//  VideoBackgroundDownloadCoordinator.swift
//  wBlockCoreService
//
//  Cross-platform background download routing & system session bridges:
//  - Progressive MP4: optional `URLSessionConfiguration.background` downloadTask
//  - iOS HLS: optional `AVAssetDownloadURLSession` with lossless passthrough export
//  - Foreground / macOS HLS & DASH: stays on the fast concurrent streaming engines
//

import AVFoundation
import Foundation

public enum VideoBackgroundStrategy {
    /// Determines whether a download should be delegated to a system-managed background
    /// session instead of the foreground concurrent engine.
    public static func shouldUseBackgroundSession(
        streamKind: MediaStreamKind,
        expectedBytes: Int64?,
        hasSeparateAudio: Bool,
        preferBackground: Bool
    ) -> Bool {
        guard preferBackground else { return false }
        switch streamKind {
        case .progressive:
            // Avoid background URLSession overhead for tiny clips or dual-track muxes.
            guard !hasSeparateAudio else { return false }
            if let expectedBytes, expectedBytes > 0, expectedBytes < 8 * 1024 * 1024 {
                return false
            }
            return true
        case .hls:
            #if os(iOS)
            return true
            #else
            return false
            #endif
        case .dash:
            // System background sessions do not natively understand MPEG-DASH MPD.
            return false
        }
    }
}

/// Manages a system-scheduled `URLSessionConfiguration.background` session for large
/// progressive MP4 files when the user enables background downloads.
public final class VideoBackgroundDownloadCoordinator: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    public static let defaultSessionIdentifier = "skula.wBlock.video.background.progressive"

    private struct ActiveDownload {
        let destinationURL: URL
        let continuation: CheckedContinuation<URL, Error>
        let onProgress: @Sendable (Double, Int64, Int64?) async -> Void
    }

    private let lock = NSLock()
    private var activeByTaskID: [Int: ActiveDownload] = [:]
    private var systemEventsCompletionHandler: (() -> Void)?
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.background(withIdentifier: sessionIdentifier)
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        config.waitsForConnectivity = true
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        return URLSession(configuration: config, delegate: self, delegateQueue: queue)
    }()

    public let sessionIdentifier: String

    public init(sessionIdentifier: String = defaultSessionIdentifier) {
        self.sessionIdentifier = sessionIdentifier
        super.init()
    }

    public func registerBackgroundEventsCompletionHandler(_ handler: @escaping () -> Void) {
        lock.lock()
        systemEventsCompletionHandler = handler
        lock.unlock()
        _ = session
    }

    public func downloadProgressiveInBackground(
        request: URLRequest,
        destinationURL: URL,
        onProgress: @escaping @Sendable (Double, Int64, Int64?) async -> Void
    ) async throws -> URL {
        let task = session.downloadTask(with: request)
        let taskID = task.taskIdentifier

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<URL, Error>) in
                lock.lock()
                if Task.isCancelled {
                    lock.unlock()
                    task.cancel()
                    cont.resume(throwing: CancellationError())
                    return
                }
                activeByTaskID[taskID] = ActiveDownload(
                    destinationURL: destinationURL,
                    continuation: cont,
                    onProgress: onProgress
                )
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            lock.lock()
            let pending = activeByTaskID.removeValue(forKey: taskID)
            lock.unlock()
            task.cancel()
            pending?.continuation.resume(throwing: CancellationError())
        }
    }

    public func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        lock.lock()
        let entry = activeByTaskID[downloadTask.taskIdentifier]
        lock.unlock()
        guard let entry else { return }
        let total: Int64? = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil
        let frac = total.map { min(1.0, Double(totalBytesWritten) / Double(max(1, $0))) } ?? 0
        Task { await entry.onProgress(frac, totalBytesWritten, total) }
    }

    public func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        lock.lock()
        let entry = activeByTaskID.removeValue(forKey: downloadTask.taskIdentifier)
        lock.unlock()
        guard let entry else { return }

        if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            entry.continuation.resume(throwing: VideoDownloadEngineError.httpStatus(http.statusCode))
            return
        }
        do {
            let fm = FileManager.default
            try? fm.removeItem(at: entry.destinationURL)
            try fm.moveItem(at: location, to: entry.destinationURL)
            entry.continuation.resume(returning: entry.destinationURL)
        } catch {
            entry.continuation.resume(throwing: error)
        }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let entry = activeByTaskID.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
        guard let entry else { return }
        if let error {
            let nsErr = error as NSError
            if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
                entry.continuation.resume(throwing: CancellationError())
            } else {
                entry.continuation.resume(throwing: error)
            }
        } else {
            entry.continuation.resume(throwing: VideoDownloadEngineError.emptyResponse)
        }
    }

    public func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        lock.lock()
        let handler = systemEventsCompletionHandler
        systemEventsCompletionHandler = nil
        lock.unlock()
        if let handler {
            DispatchQueue.main.async { handler() }
        }
    }
}

#if os(iOS)
/// System-managed iOS background HLS downloader using `AVAssetDownloadURLSession`.
/// Exports completed `.movpkg` bundles losslessly via `AVAssetExportPresetPassthrough` to `.mp4`.
public final class IOSBackgroundHLSDownloader: NSObject, AVAssetDownloadDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<URL, Error>?
    private var downloadedLocation: URL?
    private var onProgress: (@Sendable (Double) async -> Void)?

    public func downloadAndExportHLS(
        url: URL,
        title: String,
        cookies: [HTTPCookie],
        outputMP4URL: URL,
        onProgress: @escaping @Sendable (Double) async -> Void
    ) async throws -> URL {
        let config = URLSessionConfiguration.background(withIdentifier: "skula.wBlock.hls.\(UUID().uuidString)")
        config.waitsForConnectivity = true
        let session = AVAssetDownloadURLSession(configuration: config, assetDownloadDelegate: self, delegateQueue: .main)
        defer { session.finishTasksAndInvalidate() }

        var options: [String: Any] = [:]
        if !cookies.isEmpty { options[AVURLAssetHTTPCookiesKey] = cookies }
        let asset = AVURLAsset(url: url, options: options)
        guard let task = session.makeAssetDownloadTask(
            asset: asset,
            assetTitle: title,
            assetArtworkData: nil,
            options: nil
        ) else {
            throw VideoRemuxError.exportSessionCreationFailed
        }

        self.onProgress = onProgress
        let movpkgURL = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<URL, Error>) in
                lock.lock()
                if Task.isCancelled {
                    lock.unlock()
                    task.cancel()
                    cont.resume(throwing: CancellationError())
                    return
                }
                self.continuation = cont
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            lock.lock()
            let pending = self.continuation
            self.continuation = nil
            lock.unlock()
            task.cancel()
            pending?.resume(throwing: CancellationError())
        }

        defer { try? FileManager.default.removeItem(at: movpkgURL) }
        try await exportMovpkgPassthrough(from: movpkgURL, to: outputMP4URL)
        return outputMP4URL
    }

    public func urlSession(
        _ session: URLSession,
        assetDownloadTask: AVAssetDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        lock.lock()
        downloadedLocation = location
        lock.unlock()
    }

    public func urlSession(
        _ session: URLSession,
        assetDownloadTask: AVAssetDownloadTask,
        didLoad timeRange: CMTimeRange,
        totalTimeRangesLoaded loadedTimeRanges: [NSValue],
        timeRangeExpectedToLoad: CMTimeRange
    ) {
        let expected = CMTimeGetSeconds(timeRangeExpectedToLoad.duration)
        guard expected.isFinite, expected > 0 else { return }
        let loaded = loadedTimeRanges.reduce(0.0) { acc, val in
            acc + max(0, CMTimeGetSeconds(val.timeRangeValue.duration))
        }
        let frac = min(1.0, max(0.0, loaded / expected))
        if let cb = onProgress { Task { await cb(frac) } }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let cont = continuation
        continuation = nil
        let loc = downloadedLocation
        lock.unlock()
        guard let cont else { return }
        if let error {
            cont.resume(throwing: error)
        } else if let loc {
            cont.resume(returning: loc)
        } else {
            cont.resume(throwing: VideoDownloadEngineError.emptyResponse)
        }
    }

    private func exportMovpkgPassthrough(from movpkgURL: URL, to outputURL: URL) async throws {
        let asset = AVURLAsset(url: movpkgURL)
        guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else {
            throw VideoRemuxError.exportSessionCreationFailed
        }
        try? FileManager.default.removeItem(at: outputURL)
        export.outputURL = outputURL
        export.outputFileType = .mp4
        export.shouldOptimizeForNetworkUse = true
        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                export.exportAsynchronously { cont.resume() }
            }
        } onCancel: {
            export.cancelExport()
        }
        if export.status != .completed {
            try? FileManager.default.removeItem(at: outputURL)
            throw VideoRemuxError.exportFailed(export.error?.localizedDescription ?? "Background HLS export failed")
        }
    }
}
#endif
