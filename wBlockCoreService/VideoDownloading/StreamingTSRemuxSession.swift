//
//  StreamingTSRemuxSession.swift
//  wBlockCoreService
//
//  Incremental, O(1)-memory MPEG-TS -> MP4 remuxing session backed by `AVAssetWriter`.
//  Uses serial-queue-isolated `requestMediaDataWhenReady` pull draining with deadlock-free
//  multi-track backpressure, zero `DispatchGroup` races (CR-01), and cancellation-safe
//  teardown (CR-03).
//

import AVFoundation
import CoreMedia
import Foundation

internal final class StreamingTSRemuxSession: @unchecked Sendable {
    private let outputURL: URL
    private let writerQueue = DispatchQueue(label: "wblock.video.remux.writer")
    private var demuxer = MPEGTSStreamDemuxer()

    // Producer-side pre-start buffer (accessed only by the sequential feed/finish caller)
    private var preStartVideos: [MPEGTSDemuxer.VideoSample] = []
    private var preStartAudios: [MPEGTSDemuxer.AudioSample] = []
    private var preStartBytes: Int = 0
    private var writerStarted = false

    // Queue-isolated AVAssetWriter state (accessed exclusively on `writerQueue`)
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var videoFormat: CMVideoFormatDescription?
    private var audioFormat: CMAudioFormatDescription?
    private var pendingVideos: [MPEGTSDemuxer.VideoSample] = []
    private var pendingAudios: [MPEGTSDemuxer.AudioSample] = []
    private var videoCursor = 0
    private var audioCursor = 0
    private var queuedBytes = 0
    private var eofReached = false
    private var videoFinished = false
    private var audioFinished = false
    private var finishWritingStarted = false
    private var wroteAnySample = false
    private var isCancelled = false
    private var terminalError: Error?
    private var spaceContinuation: CheckedContinuation<Void, Error>?
    private var finishContinuation: CheckedContinuation<Void, Error>?

    private static let maxPreStartSamples = 120
    private static let maxPreStartBytes = 3 * 1024 * 1024
    private static let highWaterBytes = 1024 * 1024

    init(outputURL: URL) {
        self.outputURL = outputURL
    }

    func feed(_ chunk: Data) async throws {
        guard !chunk.isEmpty else { return }
        try Task.checkCancellation()

        var batchVideos: [MPEGTSDemuxer.VideoSample] = []
        var batchAudios: [MPEGTSDemuxer.AudioSample] = []
        autoreleasepool {
            demuxer.feed(
                chunk,
                onVideo: { batchVideos.append($0) },
                onAudio: { batchAudios.append($0) }
            )
        }
        try await consume(videos: batchVideos, audios: batchAudios, forceStart: false)
    }

    func finish() async throws {
        try Task.checkCancellation()

        var tailVideos: [MPEGTSDemuxer.VideoSample] = []
        var tailAudios: [MPEGTSDemuxer.AudioSample] = []
        autoreleasepool {
            demuxer.finish(
                onVideo: { tailVideos.append($0) },
                onAudio: { tailAudios.append($0) }
            )
        }
        try await consume(videos: tailVideos, audios: tailAudios, forceStart: true)
        guard writerStarted else {
            cancelAndCleanup()
            throw VideoRemuxError.unsupportedTSStreams
        }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                writerQueue.async {
                    if self.isCancelled || Task.isCancelled {
                        self.abortOnQueue(CancellationError())
                        cont.resume(throwing: CancellationError())
                        return
                    }
                    if let err = self.terminalError {
                        cont.resume(throwing: err)
                        return
                    }
                    self.eofReached = true
                    self.finishContinuation = cont
                    self.drainOnQueue()
                }
            }
        } onCancel: {
            self.cancelAndCleanup()
        }
    }

    func cancelAndCleanup() {
        writerQueue.async {
            self.abortOnQueue(CancellationError())
        }
    }

    private func consume(
        videos: [MPEGTSDemuxer.VideoSample],
        audios: [MPEGTSDemuxer.AudioSample],
        forceStart: Bool
    ) async throws {
        if !writerStarted {
            preStartVideos.append(contentsOf: videos)
            preStartAudios.append(contentsOf: audios)
            for v in videos { preStartBytes += v.data.count }
            for a in audios { preStartBytes += a.data.count }

            let allDeclaredReady =
                (!demuxer.expectsVideoTrack || demuxer.videoFormatDescription != nil)
                && (!demuxer.expectsAudioTrack || demuxer.audioFormatDescription != nil)
                && (demuxer.videoFormatDescription != nil || demuxer.audioFormatDescription != nil)
            let preBufferExceeded = (preStartVideos.count + preStartAudios.count) >= Self.maxPreStartSamples
                || preStartBytes >= Self.maxPreStartBytes

            guard forceStart || allDeclaredReady || preBufferExceeded else { return }

            let vFmt = demuxer.videoFormatDescription
            let aFmt = demuxer.audioFormatDescription
            guard vFmt != nil || aFmt != nil else {
                if forceStart {
                    preStartVideos.removeAll(keepingCapacity: false)
                    preStartAudios.removeAll(keepingCapacity: false)
                    preStartBytes = 0
                    throw VideoRemuxError.unsupportedTSStreams
                }
                return
            }

            let queuedVideos = preStartVideos
            let queuedAudios = preStartAudios
            preStartVideos.removeAll(keepingCapacity: false)
            preStartAudios.removeAll(keepingCapacity: false)
            preStartBytes = 0

            try await startWriter(vFmt: vFmt, aFmt: aFmt, videos: queuedVideos, audios: queuedAudios)
            writerStarted = true
        } else if !videos.isEmpty || !audios.isEmpty {
            try await enqueueSamples(videos: videos, audios: audios)
        }
    }

    private func startWriter(
        vFmt: CMVideoFormatDescription?,
        aFmt: CMAudioFormatDescription?,
        videos: [MPEGTSDemuxer.VideoSample],
        audios: [MPEGTSDemuxer.AudioSample]
    ) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                writerQueue.async {
                    if self.isCancelled || Task.isCancelled {
                        self.abortOnQueue(CancellationError())
                        cont.resume(throwing: CancellationError())
                        return
                    }
                    do {
                        try self.configureWriterOnQueue(vFmt: vFmt, aFmt: aFmt)
                        self.appendPendingOnQueue(videos: videos, audios: audios)
                        self.drainOnQueue()
                        if let err = self.terminalError {
                            cont.resume(throwing: err)
                        } else {
                            cont.resume()
                        }
                    } catch {
                        self.abortOnQueue(error)
                        cont.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            self.cancelAndCleanup()
        }
    }

    private func configureWriterOnQueue(
        vFmt: CMVideoFormatDescription?,
        aFmt: CMAudioFormatDescription?
    ) throws {
        try? FileManager.default.removeItem(at: outputURL)
        let newWriter = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        newWriter.shouldOptimizeForNetworkUse = true

        if let vFmt {
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: vFmt)
            input.expectsMediaDataInRealTime = false
            if newWriter.canAdd(input) {
                newWriter.add(input)
                videoInput = input
                videoFormat = vFmt
            }
        }
        if let aFmt {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: aFmt)
            input.expectsMediaDataInRealTime = false
            if newWriter.canAdd(input) {
                newWriter.add(input)
                audioInput = input
                audioFormat = aFmt
            }
        }
        guard videoInput != nil || audioInput != nil else {
            throw VideoRemuxError.unsupportedTSStreams
        }
        guard newWriter.startWriting() else {
            throw VideoRemuxError.writerFailed(newWriter.error?.localizedDescription ?? "startWriting failed")
        }
        newWriter.startSession(atSourceTime: .zero)
        writer = newWriter

        videoInput?.requestMediaDataWhenReady(on: writerQueue) { [weak self] in
            self?.drainOnQueue()
        }
        audioInput?.requestMediaDataWhenReady(on: writerQueue) { [weak self] in
            self?.drainOnQueue()
        }
    }

    private func enqueueSamples(
        videos: [MPEGTSDemuxer.VideoSample],
        audios: [MPEGTSDemuxer.AudioSample]
    ) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                writerQueue.async {
                    if self.isCancelled || Task.isCancelled {
                        self.abortOnQueue(CancellationError())
                        cont.resume(throwing: CancellationError())
                        return
                    }
                    if let err = self.terminalError {
                        cont.resume(throwing: err)
                        return
                    }
                    self.appendPendingOnQueue(videos: videos, audios: audios)
                    self.drainOnQueue()
                    if let err = self.terminalError {
                        cont.resume(throwing: err)
                    } else if self.shouldBackpressureOnQueue() {
                        self.spaceContinuation = cont
                    } else {
                        cont.resume()
                    }
                }
            }
        } onCancel: {
            self.cancelAndCleanup()
        }
    }

    private func appendPendingOnQueue(
        videos: [MPEGTSDemuxer.VideoSample],
        audios: [MPEGTSDemuxer.AudioSample]
    ) {
        if videoInput != nil && !videos.isEmpty {
            pendingVideos.append(contentsOf: videos)
            for v in videos { queuedBytes += v.data.count }
        }
        if audioInput != nil && !audios.isEmpty {
            pendingAudios.append(contentsOf: audios)
            for a in audios { queuedBytes += a.data.count }
        }
    }

    private func drainOnQueue() {
        guard !isCancelled, terminalError == nil else { return }
        if let status = writer?.status, status == .failed || status == .cancelled {
            let err: Error = status == .cancelled
                ? CancellationError()
                : VideoRemuxError.writerFailed(writer?.error?.localizedDescription ?? "writer failed")
            abortOnQueue(err)
            return
        }

        while true {
            let vReady = (videoInput?.isReadyForMoreMediaData == true) && !videoFinished && videoCursor < pendingVideos.count
            let aReady = (audioInput?.isReadyForMoreMediaData == true) && !audioFinished && audioCursor < pendingAudios.count
            guard vReady || aReady else { break }

            let pickVideo: Bool
            if vReady && aReady {
                pickVideo = CMTimeCompare(pendingVideos[videoCursor].dts, pendingAudios[audioCursor].pts) <= 0
            } else {
                pickVideo = vReady
            }

            if pickVideo {
                guard appendNextVideoOnQueue() else { return }
            } else {
                guard appendNextAudioOnQueue() else { return }
            }
        }

        if eofReached { finalizeEOFOnQueue() }
        if let waiter = spaceContinuation, !shouldBackpressureOnQueue() {
            spaceContinuation = nil
            waiter.resume()
        }
    }

    private func appendNextVideoOnQueue() -> Bool {
        guard let input = videoInput, let fmt = videoFormat else { return false }
        let sample = pendingVideos[videoCursor]
        videoCursor += 1
        queuedBytes = max(0, queuedBytes - sample.data.count)
        compactVideoQueueIfNeeded()

        var failedMsg: String?
        autoreleasepool {
            guard let sb = VideoRemuxer.makeVideoSampleBuffer(sample: sample, formatDescription: fmt) else { return }
            if input.append(sb) {
                wroteAnySample = true
            } else {
                failedMsg = writer?.error?.localizedDescription ?? "video append failed"
            }
        }
        if let failedMsg {
            abortOnQueue(VideoRemuxError.writerFailed(failedMsg))
            return false
        }
        return true
    }

    private func appendNextAudioOnQueue() -> Bool {
        guard let input = audioInput, let fmt = audioFormat else { return false }
        let sample = pendingAudios[audioCursor]
        audioCursor += 1
        queuedBytes = max(0, queuedBytes - sample.data.count)
        compactAudioQueueIfNeeded()

        var failedMsg: String?
        autoreleasepool {
            guard let sb = VideoRemuxer.makeAudioSampleBuffer(sample: sample, formatDescription: fmt) else { return }
            if input.append(sb) {
                wroteAnySample = true
            } else {
                failedMsg = writer?.error?.localizedDescription ?? "audio append failed"
            }
        }
        if let failedMsg {
            abortOnQueue(VideoRemuxError.writerFailed(failedMsg))
            return false
        }
        return true
    }

    private func compactVideoQueueIfNeeded() {
        if videoCursor >= pendingVideos.count {
            pendingVideos.removeAll(keepingCapacity: true)
            videoCursor = 0
        } else if videoCursor >= 64 {
            pendingVideos.removeFirst(videoCursor)
            videoCursor = 0
        }
    }

    private func compactAudioQueueIfNeeded() {
        if audioCursor >= pendingAudios.count {
            pendingAudios.removeAll(keepingCapacity: true)
            audioCursor = 0
        } else if audioCursor >= 64 {
            pendingAudios.removeFirst(audioCursor)
            audioCursor = 0
        }
    }

    private func shouldBackpressureOnQueue() -> Bool {
        guard queuedBytes >= Self.highWaterBytes else { return false }
        // After drainOnQueue(), any active track still reporting isReadyForMoreMediaData
        // has an empty queue and is awaiting producer data; never block the producer then.
        if let vIn = videoInput, !videoFinished, vIn.isReadyForMoreMediaData { return false }
        if let aIn = audioInput, !audioFinished, aIn.isReadyForMoreMediaData { return false }
        return true
    }

    private func finalizeEOFOnQueue() {
        if videoInput != nil && !videoFinished && videoCursor >= pendingVideos.count {
            videoFinished = true
            videoInput?.markAsFinished()
        }
        if audioInput != nil && !audioFinished && audioCursor >= pendingAudios.count {
            audioFinished = true
            audioInput?.markAsFinished()
        }
        guard (videoInput == nil || videoFinished), (audioInput == nil || audioFinished) else { return }
        guard wroteAnySample else {
            abortOnQueue(VideoRemuxError.unsupportedTSStreams)
            return
        }
        guard !finishWritingStarted, let activeWriter = writer else { return }
        finishWritingStarted = true
        activeWriter.finishWriting { [weak self] in
            self?.writerQueue.async {
                self?.completeFinishOnQueue()
            }
        }
    }

    private func completeFinishOnQueue() {
        guard let cont = finishContinuation else { return }
        finishContinuation = nil
        let status = writer?.status
        let writerErrMsg = writer?.error?.localizedDescription ?? "finishWriting failed"
        pendingVideos.removeAll(keepingCapacity: false)
        pendingAudios.removeAll(keepingCapacity: false)
        videoCursor = 0
        audioCursor = 0
        queuedBytes = 0
        writer = nil
        videoInput = nil
        audioInput = nil

        if isCancelled || status == .cancelled {
            try? FileManager.default.removeItem(at: outputURL)
            cont.resume(throwing: CancellationError())
            return
        }
        if status == .completed {
            cont.resume()
        } else {
            try? FileManager.default.removeItem(at: outputURL)
            cont.resume(throwing: VideoRemuxError.writerFailed(writerErrMsg))
        }
    }

    private func abortOnQueue(_ error: Error) {
        if error is CancellationError { isCancelled = true }
        if terminalError == nil { terminalError = error }
        pendingVideos.removeAll(keepingCapacity: false)
        pendingAudios.removeAll(keepingCapacity: false)
        videoCursor = 0
        audioCursor = 0
        queuedBytes = 0
        if let activeWriter = writer, activeWriter.status == .writing {
            activeWriter.cancelWriting()
        }
        writer = nil
        videoInput = nil
        audioInput = nil
        try? FileManager.default.removeItem(at: outputURL)
        if let waiter = spaceContinuation {
            spaceContinuation = nil
            waiter.resume(throwing: error)
        }
        if let waiter = finishContinuation {
            finishContinuation = nil
            waiter.resume(throwing: error)
        }
    }
}
