//
//  VideoRemuxer.swift
//  wBlockCoreService
//
//  Pure-Swift, Apple-native media packaging and streaming O(1)-memory remuxing:
//  - Lossless MP4 + M4A video/audio passthrough muxing (cancellation-aware, zero silent re-encode)
//  - Streaming MPEG-TS -> AVAssetWriter MP4 remuxing with backpressure and zero DispatchGroup races
//  - Sequential file concatenation helper
//

import AVFoundation
import CoreFoundation
import CoreMedia
import Foundation

public enum VideoRemuxError: LocalizedError {
    case noPlayableTracks
    case exportSessionCreationFailed
    case exportFailed(String)
    case writerFailed(String)
    case unsupportedTSStreams
    case fileIOFailed(String)

    public var errorDescription: String? {
        switch self {
        case .noPlayableTracks:
            return "No playable video or audio tracks found."
        case .exportSessionCreationFailed:
            return "Unable to create media export session."
        case .exportFailed(let reason):
            return "Media export failed: \(reason)"
        case .writerFailed(let reason):
            return "MP4 writer failed: \(reason)"
        case .unsupportedTSStreams:
            return "MPEG-TS stream uses an unsupported codec."
        case .fileIOFailed(let reason):
            return "File error while assembling video: \(reason)"
        }
    }
}

private final class ExportSessionHolder: @unchecked Sendable {
    let session: AVAssetExportSession
    init(_ session: AVAssetExportSession) { self.session = session }
}

public enum VideoRemuxer {
    /// Combines separate video and audio files (e.g. MP4 + M4A) losslessly via passthrough.
    /// Never falls back to silent lossy re-encoding.
    public static func muxVideoAndAudio(
        videoURL: URL,
        audioURL: URL,
        outputURL: URL
    ) async throws {
        let videoAsset = AVURLAsset(url: videoURL)
        let audioAsset = AVURLAsset(url: audioURL)
        let videoTracks = try await videoAsset.loadTracks(withMediaType: .video)
        let audioTracks = try await audioAsset.loadTracks(withMediaType: .audio)
        guard let sourceVideo = videoTracks.first else {
            throw VideoRemuxError.noPlayableTracks
        }

        let composition = AVMutableComposition()
        let videoDuration = try await videoAsset.load(.duration)

        if let compVideo = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) {
            try compVideo.insertTimeRange(CMTimeRange(start: .zero, duration: videoDuration), of: sourceVideo, at: .zero)
            compVideo.preferredTransform = try await sourceVideo.load(.preferredTransform)
        }

        if let sourceAudio = audioTracks.first,
           let compAudio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
            let audioDuration = try await audioAsset.load(.duration)
            let effectiveDuration = CMTimeMinimum(videoDuration, audioDuration)
            let range = CMTimeRange(
                start: .zero,
                duration: effectiveDuration.isValid && effectiveDuration.seconds > 0 ? effectiveDuration : audioDuration
            )
            try compAudio.insertTimeRange(range, of: sourceAudio, at: .zero)
        }

        try? FileManager.default.removeItem(at: outputURL)
        try await exportComposition(composition, presetName: AVAssetExportPresetPassthrough, to: outputURL)
    }

    private static func exportComposition(
        _ composition: AVAsset,
        presetName: String,
        to outputURL: URL
    ) async throws {
        guard let session = AVAssetExportSession(asset: composition, presetName: presetName) else {
            throw VideoRemuxError.exportSessionCreationFailed
        }
        session.outputURL = outputURL
        session.outputFileType = .mp4
        session.shouldOptimizeForNetworkUse = true

        let holder = ExportSessionHolder(session)
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                holder.session.exportAsynchronously {
                    continuation.resume()
                }
            }
        } onCancel: {
            holder.session.cancelExport()
        }

        switch holder.session.status {
        case .completed:
            return
        case .cancelled:
            try? FileManager.default.removeItem(at: outputURL)
            throw CancellationError()
        default:
            try? FileManager.default.removeItem(at: outputURL)
            throw VideoRemuxError.exportFailed(holder.session.error?.localizedDescription ?? "Unknown export error")
        }
    }

    /// Concatenates binary segment files sequentially into `outputURL` in 1 MB streaming chunks.
    public static func concatenateFiles(_ segmentURLs: [URL], to outputURL: URL) throws {
        let fm = FileManager.default
        try? fm.removeItem(at: outputURL)
        guard fm.createFile(atPath: outputURL.path, contents: nil, attributes: nil) else {
            throw VideoRemuxError.fileIOFailed("Could not create output file.")
        }
        let writer = try FileHandle(forWritingTo: outputURL)
        defer { try? writer.close() }

        let chunkSize = 1024 * 1024
        for segmentURL in segmentURLs where fm.fileExists(atPath: segmentURL.path) {
            let reader = try FileHandle(forReadingFrom: segmentURL)
            defer { try? reader.close() }
            while true {
                let data = try reader.read(upToCount: chunkSize)
                guard let data, !data.isEmpty else { break }
                try writer.write(contentsOf: data)
            }
        }
    }

    /// Streams an MPEG-TS file in 256 KB chunks into `AVAssetWriter` with O(1) memory footprint.
    public static func remuxMPEGTS(tsURL: URL, outputURL: URL) async throws {
        let reader = try FileHandle(forReadingFrom: tsURL)
        defer { try? reader.close() }

        let session = StreamingTSRemuxSession(outputURL: outputURL)
        do {
            while true {
                try Task.checkCancellation()
                let chunk: Data? = try autoreleasepool {
                    try reader.read(upToCount: 256 * 1024)
                }
                guard let chunk, !chunk.isEmpty else { break }
                try await session.feed(chunk)
            }
            try await session.finish()
        } catch {
            session.cancelAndCleanup()
            throw error
        }
    }

    /// Reads playable duration in seconds from a media file using AVFoundation.
    public static func extractDuration(from fileURL: URL) async -> Double {
        let asset = AVURLAsset(url: fileURL)
        do {
            let duration = try await asset.load(.duration)
            let seconds = CMTimeGetSeconds(duration)
            return seconds.isFinite && seconds > 0 ? seconds : 0
        } catch {
            return 0
        }
    }

    // MARK: - CMSampleBuffer Builders

    private static func makeBlockBuffer(from data: Data) -> CMBlockBuffer? {
        guard !data.isEmpty else { return nil }
        var blockBuffer: CMBlockBuffer?
        let status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: data.count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
            offsetToData: 0, dataLength: data.count, flags: 0, blockBufferOut: &blockBuffer
        )
        guard status == kCMBlockBufferNoErr, let blockBuffer else { return nil }
        let copyStatus: OSStatus = data.withUnsafeBytes { rawBuf in
            guard let baseAddress = rawBuf.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(
                with: baseAddress, blockBuffer: blockBuffer, offsetIntoDestination: 0, dataLength: data.count
            )
        }
        return copyStatus == kCMBlockBufferNoErr ? blockBuffer : nil
    }

    internal static func makeVideoSampleBuffer(
        sample: MPEGTSDemuxer.VideoSample,
        formatDescription: CMVideoFormatDescription
    ) -> CMSampleBuffer? {
        guard let blockBuffer = makeBlockBuffer(from: sample.data) else { return nil }
        var timing = CMSampleTimingInfo(
            duration: sample.duration, presentationTimeStamp: sample.pts, decodeTimeStamp: sample.dts
        )
        var sampleSize = sample.data.count
        var sampleBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: blockBuffer, formatDescription: formatDescription,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize, sampleBufferOut: &sampleBuffer
        )
        guard status == noErr, let sampleBuffer else { return nil }
        if !sample.isKeyFrame,
           let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }
        return sampleBuffer
    }

    internal static func makeAudioSampleBuffer(
        sample: MPEGTSDemuxer.AudioSample,
        formatDescription: CMAudioFormatDescription
    ) -> CMSampleBuffer? {
        guard let blockBuffer = makeBlockBuffer(from: sample.data) else { return nil }
        var timing = CMSampleTimingInfo(
            duration: sample.duration, presentationTimeStamp: sample.pts, decodeTimeStamp: .invalid
        )
        var sampleSize = sample.data.count
        var sampleBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: blockBuffer, formatDescription: formatDescription,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize, sampleBufferOut: &sampleBuffer
        )
        return status == noErr ? sampleBuffer : nil
    }
}
