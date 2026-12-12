//
//  VideoRemuxer.swift
//  wBlockCoreService
//
//  Pure-Swift, Apple-native media packaging and remuxing:
//  - Lossless MP4 + M4A video/audio muxing via AVMutableComposition + AVAssetExportSession
//  - fMP4 HLS segment concatenation
//  - Pure-Swift MPEG-TS (H.264 / HEVC + AAC ADTS) demuxer -> AVAssetWriter MP4 remuxer
//  Zero third-party binaries or CocoaPods dependencies.
//

import AudioToolbox
import AVFoundation
import CoreFoundation
import CoreMedia
import Foundation

private final class SendableBox<Value>: @unchecked Sendable {
    var value: Value
    init(_ value: Value) { self.value = value }
}

private final class LockedErrorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var error: Error?

    func record(_ newError: Error) {
        lock.lock()
        if error == nil { error = newError }
        lock.unlock()
    }

    func get() -> Error? {
        lock.lock()
        defer { lock.unlock() }
        return error
    }
}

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

public enum VideoRemuxer {
    /// Combines separate video and audio files (e.g. MP4 + M4A) losslessly into a single `.mp4`.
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

        if let compVideo = composition.addMutableTrack(
            withMediaType: .video,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) {
            let range = CMTimeRange(start: .zero, duration: videoDuration)
            try compVideo.insertTimeRange(range, of: sourceVideo, at: .zero)
            compVideo.preferredTransform = try await sourceVideo.load(.preferredTransform)
        }

        if let sourceAudio = audioTracks.first,
           let compAudio = composition.addMutableTrack(
               withMediaType: .audio,
               preferredTrackID: kCMPersistentTrackID_Invalid
           ) {
            let audioDuration = try await audioAsset.load(.duration)
            let effectiveDuration = CMTimeMinimum(videoDuration, audioDuration)
            let range = CMTimeRange(
                start: .zero,
                duration: effectiveDuration.isValid && effectiveDuration.seconds > 0 ? effectiveDuration : audioDuration
            )
            try compAudio.insertTimeRange(range, of: sourceAudio, at: .zero)
        }

        try? FileManager.default.removeItem(at: outputURL)

        do {
            try await exportComposition(composition, presetName: AVAssetExportPresetPassthrough, to: outputURL)
        } catch {
            try? FileManager.default.removeItem(at: outputURL)
            try await exportComposition(composition, presetName: AVAssetExportPresetHighestQuality, to: outputURL)
        }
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

        let boxedSession = SendableBox(session)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            boxedSession.value.exportAsynchronously {
                continuation.resume()
            }
        }

        switch boxedSession.value.status {
        case .completed:
            return
        case .cancelled:
            throw CancellationError()
        default:
            throw VideoRemuxError.exportFailed(boxedSession.value.error?.localizedDescription ?? "Unknown export error")
        }
    }

    /// Concatenates binary segment files sequentially into `outputURL` without loading everything into RAM.
    public static func concatenateFiles(_ segmentURLs: [URL], to outputURL: URL) throws {
        let fm = FileManager.default
        try? fm.removeItem(at: outputURL)
        guard fm.createFile(atPath: outputURL.path, contents: nil, attributes: nil) else {
            throw VideoRemuxError.fileIOFailed("Could not create output file.")
        }
        let writer = try FileHandle(forWritingTo: outputURL)
        defer { try? writer.close() }

        let chunkSize = 1024 * 1024
        for segmentURL in segmentURLs {
            guard fm.fileExists(atPath: segmentURL.path) else { continue }
            let reader = try FileHandle(forReadingFrom: segmentURL)
            defer { try? reader.close() }
            while true {
                let data = try reader.read(upToCount: chunkSize)
                guard let data, !data.isEmpty else { break }
                try writer.write(contentsOf: data)
            }
        }
    }

    /// Remuxes a concatenated MPEG-TS file (H.264/HEVC video + optional AAC ADTS audio)
    /// into a standard `.mp4` file using Apple's `AVAssetWriter` with zero re-encoding.
    public static func remuxMPEGTS(tsURL: URL, outputURL: URL) async throws {
        let parsed = try MPEGTSDemuxer.demux(fileURL: tsURL)
        guard parsed.hasOutput else {
            throw VideoRemuxError.unsupportedTSStreams
        }

        try? FileManager.default.removeItem(at: outputURL)
        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true

        var videoInput: AVAssetWriterInput?
        if let videoFormat = parsed.videoFormatDescription, !parsed.videoSamples.isEmpty {
            let input = AVAssetWriterInput(
                mediaType: .video,
                outputSettings: nil,
                sourceFormatHint: videoFormat
            )
            input.expectsMediaDataInRealTime = false
            if writer.canAdd(input) {
                writer.add(input)
                videoInput = input
            }
        }

        var audioInput: AVAssetWriterInput?
        if let audioFormat = parsed.audioFormatDescription, !parsed.audioSamples.isEmpty {
            let input = AVAssetWriterInput(
                mediaType: .audio,
                outputSettings: nil,
                sourceFormatHint: audioFormat
            )
            input.expectsMediaDataInRealTime = false
            if writer.canAdd(input) {
                writer.add(input)
                audioInput = input
            }
        }

        guard videoInput != nil || audioInput != nil else {
            throw VideoRemuxError.unsupportedTSStreams
        }

        guard writer.startWriting() else {
            throw VideoRemuxError.writerFailed(writer.error?.localizedDescription ?? "startWriting failed")
        }
        writer.startSession(atSourceTime: .zero)

        let boxedWriter = SendableBox(writer)
        let boxedVideoInput = videoInput.map(SendableBox.init)
        let boxedAudioInput = audioInput.map(SendableBox.init)
        let boxedVideoFmt = parsed.videoFormatDescription.map(SendableBox.init)
        let boxedAudioFmt = parsed.audioFormatDescription.map(SendableBox.init)
        let videoSamples = parsed.videoSamples
        let audioSamples = parsed.audioSamples

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let group = DispatchGroup()
            let errorBox = LockedErrorBox()

            if let vInputBox = boxedVideoInput, let vFmtBox = boxedVideoFmt {
                group.enter()
                let vQueue = DispatchQueue(label: "wblock.remux.video")
                let cursor = SendableBox(0)
                vInputBox.value.requestMediaDataWhenReady(on: vQueue) {
                    let vInput = vInputBox.value
                    let activeWriter = boxedWriter.value
                    while vInput.isReadyForMoreMediaData {
                        if cursor.value >= videoSamples.count || activeWriter.status == .failed || activeWriter.status == .cancelled {
                            vInput.markAsFinished()
                            group.leave()
                            return
                        }
                        let sample = videoSamples[cursor.value]
                        cursor.value += 1
                        if let sampleBuffer = Self.makeVideoSampleBuffer(sample: sample, formatDescription: vFmtBox.value) {
                            if !vInput.append(sampleBuffer) {
                                if let err = activeWriter.error {
                                    errorBox.record(err)
                                }
                                vInput.markAsFinished()
                                group.leave()
                                return
                            }
                        }
                    }
                }
            }

            if let aInputBox = boxedAudioInput, let aFmtBox = boxedAudioFmt {
                group.enter()
                let aQueue = DispatchQueue(label: "wblock.remux.audio")
                let cursor = SendableBox(0)
                aInputBox.value.requestMediaDataWhenReady(on: aQueue) {
                    let aInput = aInputBox.value
                    let activeWriter = boxedWriter.value
                    while aInput.isReadyForMoreMediaData {
                        if cursor.value >= audioSamples.count || activeWriter.status == .failed || activeWriter.status == .cancelled {
                            aInput.markAsFinished()
                            group.leave()
                            return
                        }
                        let sample = audioSamples[cursor.value]
                        cursor.value += 1
                        if let sampleBuffer = Self.makeAudioSampleBuffer(sample: sample, formatDescription: aFmtBox.value) {
                            if !aInput.append(sampleBuffer) {
                                if let err = activeWriter.error {
                                    errorBox.record(err)
                                }
                                aInput.markAsFinished()
                                group.leave()
                                return
                            }
                        }
                    }
                }
            }

            group.notify(queue: DispatchQueue.global(qos: .userInitiated)) {
                let activeWriter = boxedWriter.value
                if let capturedError = errorBox.get() {
                    activeWriter.cancelWriting()
                    continuation.resume(throwing: VideoRemuxError.writerFailed(capturedError.localizedDescription))
                    return
                }

                activeWriter.finishWriting {
                    let finishedWriter = boxedWriter.value
                    if finishedWriter.status == .completed {
                        continuation.resume()
                    } else {
                        continuation.resume(
                            throwing: VideoRemuxError.writerFailed(
                                finishedWriter.error?.localizedDescription ?? "finishWriting status \(finishedWriter.status.rawValue)"
                            )
                        )
                    }
                }
            }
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
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: data.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: data.count,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard status == kCMBlockBufferNoErr, let blockBuffer else { return nil }
        let copyStatus: OSStatus = data.withUnsafeBytes { rawBuf in
            guard let baseAddress = rawBuf.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(
                with: baseAddress,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: data.count
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else { return nil }
        return blockBuffer
    }

    private static func makeVideoSampleBuffer(
        sample: MPEGTSDemuxer.VideoSample,
        formatDescription: CMVideoFormatDescription
    ) -> CMSampleBuffer? {
        guard let blockBuffer = makeBlockBuffer(from: sample.data) else { return nil }
        var timing = CMSampleTimingInfo(
            duration: sample.duration,
            presentationTimeStamp: sample.pts,
            decodeTimeStamp: sample.dts
        )
        var sampleSize = sample.data.count
        var sampleBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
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

    private static func makeAudioSampleBuffer(
        sample: MPEGTSDemuxer.AudioSample,
        formatDescription: CMAudioFormatDescription
    ) -> CMSampleBuffer? {
        guard let blockBuffer = makeBlockBuffer(from: sample.data) else { return nil }
        var timing = CMSampleTimingInfo(
            duration: sample.duration,
            presentationTimeStamp: sample.pts,
            decodeTimeStamp: .invalid
        )
        var sampleSize = sample.data.count
        var sampleBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard status == noErr else { return nil }
        return sampleBuffer
    }
}

// MARK: - Pure-Swift MPEG-TS Demuxer (H.264 / HEVC + AAC ADTS)

enum MPEGTSDemuxer {
    enum VideoCodec {
        case h264
        case hevc
    }

    struct VideoSample {
        let data: Data
        let pts: CMTime
        let dts: CMTime
        let duration: CMTime
        let isKeyFrame: Bool
    }

    struct AudioSample {
        let data: Data
        let pts: CMTime
        let duration: CMTime
    }

    struct DemuxResult {
        let videoFormatDescription: CMVideoFormatDescription?
        let audioFormatDescription: CMAudioFormatDescription?
        let videoSamples: [VideoSample]
        let audioSamples: [AudioSample]

        var hasOutput: Bool {
            (videoFormatDescription != nil && !videoSamples.isEmpty)
                || (audioFormatDescription != nil && !audioSamples.isEmpty)
        }
    }

    private struct RawPES {
        var payload = Data()
        var pts90k: Int64?
        var dts90k: Int64?
    }

    private static let tsPacketSize = 188
    private static let syncByte: UInt8 = 0x47
    private static let ptsRollover: Int64 = 1 << 33

    private static let adtsSampleRates: [Int] = [
        96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050,
        16000, 12000, 11025, 8000, 7350
    ]

    static func demux(fileURL: URL) throws -> DemuxResult {
        let tsData = try Data(contentsOf: fileURL, options: [.mappedIfSafe])
        return demux(data: tsData)
    }

    static func demux(data: Data) -> DemuxResult {
        let totalCount = data.count
        guard totalCount >= tsPacketSize else {
            return DemuxResult(videoFormatDescription: nil, audioFormatDescription: nil, videoSamples: [], audioSamples: [])
        }

        var pmtPID: UInt16?
        var videoPID: UInt16?
        var videoCodec: VideoCodec?
        var audioPID: UInt16?

        var currentVideoPES: RawPES?
        var currentAudioPES: RawPES?

        var rawVideoUnits: [(nalus: [Data], pts90k: Int64, dts90k: Int64, isKeyFrame: Bool)] = []
        var rawAudioFrames: [(frame: Data, pts90k: Int64, sampleRate: Int, channels: Int, objType: Int, srIndex: Int)] = []

        var spsData: Data?
        var ppsData: Data?
        var vpsData: Data?

        var lastVideoDTS: Int64?
        var lastAudioPTS: Int64?
        var videoRolloverOffset: Int64 = 0
        var audioRolloverOffset: Int64 = 0

        func unwrapTimestamp(_ raw: Int64, last: inout Int64?, offset: inout Int64) -> Int64 {
            let adjusted = raw + offset
            if let prev = last {
                if adjusted + (ptsRollover / 2) < prev {
                    offset += ptsRollover
                    let rolled = raw + offset
                    last = rolled
                    return rolled
                }
            }
            last = adjusted
            return adjusted
        }

        func flushVideoPES() {
            guard let pes = currentVideoPES, let codec = videoCodec, !pes.payload.isEmpty else {
                currentVideoPES = nil
                return
            }
            currentVideoPES = nil
            let parsed = parsePESHeader(pes.payload)
            guard !parsed.body.isEmpty else { return }
            let rawPTS = parsed.pts ?? pes.pts90k ?? (lastVideoDTS.map { $0 - videoRolloverOffset + 3000 } ?? 0)
            let rawDTS = parsed.dts ?? rawPTS
            let dts = unwrapTimestamp(rawDTS, last: &lastVideoDTS, offset: &videoRolloverOffset)
            var pts = rawPTS + videoRolloverOffset
            if pts + (ptsRollover / 2) < dts { pts += ptsRollover }

            let nalus = splitAnnexBNALUs(parsed.body)
            var frameNALUs: [Data] = []
            var isKeyFrame = false

            for nalu in nalus where !nalu.isEmpty {
                switch codec {
                case .h264:
                    let nalType = nalu[nalu.startIndex] & 0x1F
                    switch nalType {
                    case 7:
                        if spsData == nil { spsData = nalu }
                    case 8:
                        if ppsData == nil { ppsData = nalu }
                    case 9:
                        // Access Unit Delimiter — omit from AVCC sample
                        continue
                    case 5:
                        isKeyFrame = true
                        frameNALUs.append(nalu)
                    default:
                        frameNALUs.append(nalu)
                    }
                case .hevc:
                    let nalType = (nalu[nalu.startIndex] >> 1) & 0x3F
                    switch nalType {
                    case 32:
                        if vpsData == nil { vpsData = nalu }
                    case 33:
                        if spsData == nil { spsData = nalu }
                    case 34:
                        if ppsData == nil { ppsData = nalu }
                    case 35:
                        // AUD — omit
                        continue
                    case 19, 20, 21:
                        isKeyFrame = true
                        frameNALUs.append(nalu)
                    default:
                        frameNALUs.append(nalu)
                    }
                }
            }

            if !frameNALUs.isEmpty {
                rawVideoUnits.append((nalus: frameNALUs, pts90k: pts, dts90k: dts, isKeyFrame: isKeyFrame))
            }
        }

        func flushAudioPES() {
            guard let pes = currentAudioPES, !pes.payload.isEmpty else {
                currentAudioPES = nil
                return
            }
            currentAudioPES = nil
            let parsed = parsePESHeader(pes.payload)
            guard !parsed.body.isEmpty else { return }
            let rawPTS = parsed.pts ?? pes.pts90k ?? (lastAudioPTS.map { $0 - audioRolloverOffset + 1920 } ?? 0)
            let basePTS = unwrapTimestamp(rawPTS, last: &lastAudioPTS, offset: &audioRolloverOffset)

            let adtsFrames = parseADTSFrames(parsed.body)
            var frameOffsetTicks: Int64 = 0
            for frame in adtsFrames {
                rawAudioFrames.append((
                    frame: frame.rawAAC,
                    pts90k: basePTS + frameOffsetTicks,
                    sampleRate: frame.sampleRate,
                    channels: frame.channels,
                    objType: frame.audioObjectType,
                    srIndex: frame.samplingFrequencyIndex
                ))
                let ticksPerFrame = Int64((1024.0 * 90000.0) / Double(max(frame.sampleRate, 8000)))
                frameOffsetTicks += ticksPerFrame
            }
        }

        data.withUnsafeBytes { rawBuf in
            guard let ptr = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
            var offset = 0

            // Find first valid sync byte alignment.
            while offset + tsPacketSize <= totalCount {
                if ptr[offset] == syncByte {
                    if offset + tsPacketSize == totalCount || ptr[offset + tsPacketSize] == syncByte {
                        break
                    }
                }
                offset += 1
            }

            while offset + tsPacketSize <= totalCount {
                if ptr[offset] != syncByte {
                    offset += 1
                    continue
                }

                let pusi = (ptr[offset + 1] & 0x40) != 0
                let pid = (UInt16(ptr[offset + 1] & 0x1F) << 8) | UInt16(ptr[offset + 2])
                let adaptationControl = (ptr[offset + 3] >> 4) & 0x03

                var payloadStart = offset + 4
                if adaptationControl == 2 {
                    offset += tsPacketSize
                    continue
                } else if adaptationControl == 3 {
                    let adaptLen = Int(ptr[payloadStart])
                    payloadStart += 1 + adaptLen
                }

                let packetEnd = offset + tsPacketSize
                if payloadStart < packetEnd {
                    if pid == 0x0000 {
                        if let parsedPMTPID = parsePAT(ptr: ptr, start: payloadStart, end: packetEnd, pusi: pusi) {
                            pmtPID = parsedPMTPID
                        }
                    } else if let targetPMT = pmtPID, pid == targetPMT {
                        let streams = parsePMT(ptr: ptr, start: payloadStart, end: packetEnd, pusi: pusi)
                        if videoPID == nil, let v = streams.videoPID, let c = streams.videoCodec {
                            videoPID = v
                            videoCodec = c
                        }
                        if audioPID == nil, let a = streams.audioPID {
                            audioPID = a
                        }
                    } else if let targetVideo = videoPID, pid == targetVideo {
                        if pusi {
                            flushVideoPES()
                            currentVideoPES = RawPES()
                        }
                        if currentVideoPES != nil {
                            currentVideoPES?.payload.append(ptr + payloadStart, count: packetEnd - payloadStart)
                        }
                    } else if let targetAudio = audioPID, pid == targetAudio {
                        if pusi {
                            flushAudioPES()
                            currentAudioPES = RawPES()
                        }
                        if currentAudioPES != nil {
                            currentAudioPES?.payload.append(ptr + payloadStart, count: packetEnd - payloadStart)
                        }
                    }
                }

                offset += tsPacketSize
            }
        }

        flushVideoPES()
        flushAudioPES()

        // Build format descriptions.
        var videoFormat: CMVideoFormatDescription?
        if let codec = videoCodec, let sps = spsData, let pps = ppsData {
            switch codec {
            case .h264:
                videoFormat = createH264FormatDescription(sps: sps, pps: pps)
            case .hevc:
                if let vps = vpsData {
                    videoFormat = createHEVCFormatDescription(vps: vps, sps: sps, pps: pps)
                }
            }
        }

        var audioFormat: CMAudioFormatDescription?
        if let firstAudio = rawAudioFrames.first {
            audioFormat = createAACFormatDescription(
                audioObjectType: firstAudio.objType,
                samplingFreqIndex: firstAudio.srIndex,
                sampleRate: firstAudio.sampleRate,
                channelConfig: firstAudio.channels
            )
        }

        // Normalize timestamps so the MP4 timeline starts cleanly at 0.
        let minVideoTS = rawVideoUnits.map { min($0.pts90k, $0.dts90k) }.min()
        let minAudioTS = rawAudioFrames.map(\.pts90k).min()
        let baseTS: Int64
        switch (minVideoTS, minAudioTS) {
        case let (v?, a?): baseTS = min(v, a)
        case let (v?, nil): baseTS = v
        case let (nil, a?): baseTS = a
        case (nil, nil): baseTS = 0
        }

        // Convert video NALUs into length-prefixed AVCC/HVCC samples.
        var videoSamples: [VideoSample] = []
        videoSamples.reserveCapacity(rawVideoUnits.count)
        var lastEmittedDTS: Int64 = -1
        for i in 0..<rawVideoUnits.count {
            let unit = rawVideoUnits[i]
            var dts = max(0, unit.dts90k - baseTS)
            if dts <= lastEmittedDTS {
                dts = lastEmittedDTS + 1
            }
            lastEmittedDTS = dts
            let pts = max(dts, unit.pts90k - baseTS)
            let nextDTS: Int64 = (i + 1 < rawVideoUnits.count)
                ? max(dts + 1, rawVideoUnits[i + 1].dts90k - baseTS)
                : (dts + 3000)
            let durationTicks = max(1, min(nextDTS - dts, 90000))

            var avccData = Data()
            for nalu in unit.nalus {
                var bigEndianLen = UInt32(nalu.count).bigEndian
                withUnsafeBytes(of: &bigEndianLen) { avccData.append(contentsOf: $0) }
                avccData.append(nalu)
            }

            videoSamples.append(VideoSample(
                data: avccData,
                pts: CMTime(value: pts, timescale: 90000),
                dts: CMTime(value: dts, timescale: 90000),
                duration: CMTime(value: durationTicks, timescale: 90000),
                isKeyFrame: unit.isKeyFrame
            ))
        }

        // Convert audio frames into CMSample timing.
        var audioSamples: [AudioSample] = []
        audioSamples.reserveCapacity(rawAudioFrames.count)
        var lastAudioEmittedPTS: Int64 = -1
        for frame in rawAudioFrames {
            let sr = max(frame.sampleRate, 8000)
            let ticksPerFrame = max(1, Int64((1024.0 * 90000.0) / Double(sr)))
            var pts = max(0, frame.pts90k - baseTS)
            if pts <= lastAudioEmittedPTS {
                pts = lastAudioEmittedPTS + ticksPerFrame
            }
            lastAudioEmittedPTS = pts
            audioSamples.append(AudioSample(
                data: frame.frame,
                pts: CMTime(value: pts, timescale: 90000),
                duration: CMTime(value: 1024, timescale: CMTimeScale(sr))
            ))
        }

        return DemuxResult(
            videoFormatDescription: videoFormat,
            audioFormatDescription: audioFormat,
            videoSamples: videoSamples,
            audioSamples: audioSamples
        )
    }

    // MARK: - PSI (PAT / PMT)

    private static func parsePAT(ptr: UnsafePointer<UInt8>, start: Int, end: Int, pusi: Bool) -> UInt16? {
        var idx = start
        if pusi {
            let pointerField = Int(ptr[idx])
            idx += 1 + pointerField
        }
        guard idx + 12 <= end else { return nil }
        guard ptr[idx] == 0x00 else { return nil } // PAT table_id
        let sectionLen = Int(((UInt16(ptr[idx + 1] & 0x0F)) << 8) | UInt16(ptr[idx + 2]))
        let sectionEnd = min(end, idx + 3 + sectionLen - 4) // exclude 4-byte CRC
        var pos = idx + 8
        while pos + 4 <= sectionEnd {
            let programNum = (UInt16(ptr[pos]) << 8) | UInt16(ptr[pos + 1])
            let pid = (UInt16(ptr[pos + 2] & 0x1F) << 8) | UInt16(ptr[pos + 3])
            if programNum != 0 {
                return pid
            }
            pos += 4
        }
        return nil
    }

    private static func parsePMT(
        ptr: UnsafePointer<UInt8>,
        start: Int,
        end: Int,
        pusi: Bool
    ) -> (videoPID: UInt16?, videoCodec: VideoCodec?, audioPID: UInt16?) {
        var idx = start
        if pusi {
            let pointerField = Int(ptr[idx])
            idx += 1 + pointerField
        }
        guard idx + 12 <= end else { return (nil, nil, nil) }
        guard ptr[idx] == 0x02 else { return (nil, nil, nil) } // PMT table_id
        let sectionLen = Int(((UInt16(ptr[idx + 1] & 0x0F)) << 8) | UInt16(ptr[idx + 2]))
        let programInfoLen = Int(((UInt16(ptr[idx + 10] & 0x0F)) << 8) | UInt16(ptr[idx + 11]))
        let sectionEnd = min(end, idx + 3 + sectionLen - 4)
        var pos = idx + 12 + programInfoLen

        var videoPID: UInt16?
        var videoCodec: VideoCodec?
        var audioPID: UInt16?

        while pos + 5 <= sectionEnd {
            let streamType = ptr[pos]
            let elemPID = (UInt16(ptr[pos + 1] & 0x1F) << 8) | UInt16(ptr[pos + 2])
            let esInfoLen = Int(((UInt16(ptr[pos + 3] & 0x0F)) << 8) | UInt16(ptr[pos + 4]))
            if streamType == 0x1B && videoPID == nil {
                videoPID = elemPID
                videoCodec = .h264
            } else if streamType == 0x24 && videoPID == nil {
                videoPID = elemPID
                videoCodec = .hevc
            } else if streamType == 0x0F && audioPID == nil {
                audioPID = elemPID
            }
            pos += 5 + esInfoLen
        }
        return (videoPID, videoCodec, audioPID)
    }

    // MARK: - PES Header & Timestamps

    private static func parsePESHeader(_ data: Data) -> (pts: Int64?, dts: Int64?, body: Data) {
        guard data.count >= 9 else { return (nil, nil, Data()) }
        return data.withUnsafeBytes { rawBuf in
            guard let p = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return (nil, nil, Data()) }
            guard p[0] == 0x00, p[1] == 0x00, p[2] == 0x01 else { return (nil, nil, Data()) }
            let ptsDtsFlags = (p[7] >> 6) & 0x03
            let headerDataLen = Int(p[8])
            let payloadOffset = 9 + headerDataLen
            guard payloadOffset <= data.count else { return (nil, nil, Data()) }

            var pts: Int64?
            var dts: Int64?
            if (ptsDtsFlags == 0x02 || ptsDtsFlags == 0x03) && data.count >= 14 {
                pts = read33BitTimestamp(p + 9)
            }
            if ptsDtsFlags == 0x03 && data.count >= 19 {
                dts = read33BitTimestamp(p + 14)
            }
            return (pts, dts, data.subdata(in: payloadOffset..<data.count))
        }
    }

    private static func read33BitTimestamp(_ p: UnsafePointer<UInt8>) -> Int64 {
        let part1 = Int64(p[0] & 0x0E) << 29
        let part2 = Int64(p[1]) << 22
        let part3 = Int64(p[2] & 0xFE) << 14
        let part4 = Int64(p[3]) << 7
        let part5 = Int64(p[4] >> 1)
        return part1 | part2 | part3 | part4 | part5
    }

    // MARK: - Annex-B NALU Splitting

    private static func splitAnnexBNALUs(_ data: Data) -> [Data] {
        var nalus: [Data] = []
        let count = data.count
        guard count >= 4 else { return nalus }

        data.withUnsafeBytes { rawBuf in
            guard let p = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
            var i = 0
            var naluStart: Int?

            while i < count {
                var startCodeLen = 0
                if i + 3 < count && p[i] == 0 && p[i + 1] == 0 && p[i + 2] == 0 && p[i + 3] == 1 {
                    startCodeLen = 4
                } else if i + 2 < count && p[i] == 0 && p[i + 1] == 0 && p[i + 2] == 1 {
                    startCodeLen = 3
                }

                if startCodeLen > 0 {
                    if let start = naluStart, i > start {
                        nalus.append(Data(bytes: p + start, count: i - start))
                    }
                    i += startCodeLen
                    naluStart = i
                } else {
                    i += 1
                }
            }

            if let start = naluStart, count > start {
                nalus.append(Data(bytes: p + start, count: count - start))
            }
        }
        return nalus
    }

    // MARK: - ADTS Audio Parsing

    private struct ADTSFrame {
        let rawAAC: Data
        let audioObjectType: Int
        let samplingFrequencyIndex: Int
        let sampleRate: Int
        let channels: Int
    }

    private static func parseADTSFrames(_ data: Data) -> [ADTSFrame] {
        var frames: [ADTSFrame] = []
        let count = data.count
        guard count >= 7 else { return frames }

        data.withUnsafeBytes { rawBuf in
            guard let p = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
            var pos = 0
            while pos + 7 <= count {
                // 12-bit syncword 0xFFF
                guard p[pos] == 0xFF && (p[pos + 1] & 0xF0) == 0xF0 else {
                    pos += 1
                    continue
                }
                let protectionAbsent = (p[pos + 1] & 0x01) == 1
                let headerSize = protectionAbsent ? 7 : 9
                let profile = Int((p[pos + 2] >> 6) & 0x03)
                let srIndex = Int((p[pos + 2] >> 2) & 0x0F)
                let channelConfig = Int(((p[pos + 2] & 0x01) << 2) | ((p[pos + 3] >> 6) & 0x03))
                let frameLength = (Int(p[pos + 3] & 0x03) << 11)
                    | (Int(p[pos + 4]) << 3)
                    | (Int(p[pos + 5] >> 5) & 0x07)

                guard frameLength > headerSize,
                      pos + frameLength <= count,
                      srIndex < adtsSampleRates.count,
                      channelConfig > 0 else {
                    pos += 1
                    continue
                }

                let rawAAC = Data(bytes: p + pos + headerSize, count: frameLength - headerSize)
                frames.append(ADTSFrame(
                    rawAAC: rawAAC,
                    audioObjectType: profile + 1,
                    samplingFrequencyIndex: srIndex,
                    sampleRate: adtsSampleRates[srIndex],
                    channels: channelConfig
                ))
                pos += frameLength
            }
        }
        return frames
    }

    // MARK: - CoreMedia Format Descriptions

    private static func createH264FormatDescription(sps: Data, pps: Data) -> CMVideoFormatDescription? {
        var formatDesc: CMVideoFormatDescription?
        let status: OSStatus = sps.withUnsafeBytes { spsRaw in
            pps.withUnsafeBytes { ppsRaw in
                guard let spsPtr = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                      let ppsPtr = ppsRaw.bindMemory(to: UInt8.self).baseAddress else {
                    return -1
                }
                let pointers: [UnsafePointer<UInt8>] = [spsPtr, ppsPtr]
                let sizes: [Int] = [sps.count, pps.count]
                return pointers.withUnsafeBufferPointer { ptrBuf in
                    sizes.withUnsafeBufferPointer { sizeBuf in
                        CMVideoFormatDescriptionCreateFromH264ParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: 2,
                            parameterSetPointers: ptrBuf.baseAddress!,
                            parameterSetSizes: sizeBuf.baseAddress!,
                            nalUnitHeaderLength: 4,
                            formatDescriptionOut: &formatDesc
                        )
                    }
                }
            }
        }
        return status == noErr ? formatDesc : nil
    }

    private static func createHEVCFormatDescription(vps: Data, sps: Data, pps: Data) -> CMVideoFormatDescription? {
        var formatDesc: CMVideoFormatDescription?
        let status: OSStatus = vps.withUnsafeBytes { vpsRaw in
            sps.withUnsafeBytes { spsRaw in
                pps.withUnsafeBytes { ppsRaw in
                    guard let vpsPtr = vpsRaw.bindMemory(to: UInt8.self).baseAddress,
                          let spsPtr = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                          let ppsPtr = ppsRaw.bindMemory(to: UInt8.self).baseAddress else {
                        return -1
                    }
                    let pointers: [UnsafePointer<UInt8>] = [vpsPtr, spsPtr, ppsPtr]
                    let sizes: [Int] = [vps.count, sps.count, pps.count]
                    return pointers.withUnsafeBufferPointer { ptrBuf in
                        sizes.withUnsafeBufferPointer { sizeBuf in
                            CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                                allocator: kCFAllocatorDefault,
                                parameterSetCount: 3,
                                parameterSetPointers: ptrBuf.baseAddress!,
                                parameterSetSizes: sizeBuf.baseAddress!,
                                nalUnitHeaderLength: 4,
                                extensions: nil,
                                formatDescriptionOut: &formatDesc
                            )
                        }
                    }
                }
            }
        }
        return status == noErr ? formatDesc : nil
    }

    private static func createAACFormatDescription(
        audioObjectType: Int,
        samplingFreqIndex: Int,
        sampleRate: Int,
        channelConfig: Int
    ) -> CMAudioFormatDescription? {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: Double(sampleRate),
            mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: UInt32(audioObjectType),
            mBytesPerPacket: 0,
            mFramesPerPacket: 1024,
            mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(channelConfig),
            mBitsPerChannel: 0,
            mReserved: 0
        )

        // ISO/IEC 14496-1 ES_Descriptor wrapping 2-byte AudioSpecificConfig.
        let asc0 = UInt8(((audioObjectType & 0x1F) << 3) | ((samplingFreqIndex & 0x0E) >> 1))
        let asc1 = UInt8(((samplingFreqIndex & 0x01) << 7) | ((channelConfig & 0x0F) << 3))
        let esds: [UInt8] = [
            0x03, 0x19,
            0x00, 0x01,
            0x00,
            0x04, 0x11,
            0x40,
            0x15,
            0x00, 0x00, 0x00,
            0x00, 0x01, 0xF4, 0x00,
            0x00, 0x01, 0xF4, 0x00,
            0x05, 0x02,
            asc0, asc1,
            0x06, 0x01, 0x02,
        ]

        var formatDesc: CMAudioFormatDescription?
        let status = esds.withUnsafeBytes { cookieBuf in
            CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                asbd: &asbd,
                layoutSize: 0,
                layout: nil,
                magicCookieSize: esds.count,
                magicCookie: cookieBuf.baseAddress,
                extensions: nil,
                formatDescriptionOut: &formatDesc
            )
        }
        return status == noErr ? formatDesc : nil
    }
}
