//
//  MPEGTSStreamDemuxer.swift
//  wBlockCoreService
//
//  Pure-Swift, streaming O(1)-memory MPEG-TS demuxer supporting H.264/HEVC Annex-B
//  video and AAC ADTS audio. Processes arbitrary byte chunks incrementally without
//  buffering whole-file sample arrays or using unsafe force-unwraps.
//

import AudioToolbox
import CoreFoundation
import CoreMedia
import Foundation

internal enum MPEGTSDemuxer {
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

    static func demux(fileURL: URL) throws -> DemuxResult {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var stream = MPEGTSStreamDemuxer()
        var videos: [VideoSample] = []
        var audios: [AudioSample] = []
        while let chunk = try handle.read(upToCount: 256 * 1024), !chunk.isEmpty {
            stream.feed(chunk, onVideo: { videos.append($0) }, onAudio: { audios.append($0) })
        }
        stream.finish(onVideo: { videos.append($0) }, onAudio: { audios.append($0) })
        return DemuxResult(
            videoFormatDescription: stream.videoFormatDescription,
            audioFormatDescription: stream.audioFormatDescription,
            videoSamples: videos,
            audioSamples: audios
        )
    }

    static func demux(data: Data) -> DemuxResult {
        var stream = MPEGTSStreamDemuxer()
        var videos: [VideoSample] = []
        var audios: [AudioSample] = []
        stream.feed(data, onVideo: { videos.append($0) }, onAudio: { audios.append($0) })
        stream.finish(onVideo: { videos.append($0) }, onAudio: { audios.append($0) })
        return DemuxResult(
            videoFormatDescription: stream.videoFormatDescription,
            audioFormatDescription: stream.audioFormatDescription,
            videoSamples: videos,
            audioSamples: audios
        )
    }
}

internal struct MPEGTSStreamDemuxer {
    private struct RawPES {
        var payload = Data()
        var pts90k: Int64?
        var dts90k: Int64?
    }

    private struct PendingVideoUnit {
        let avccData: Data
        let pts90k: Int64
        let dts90k: Int64
        let isKeyFrame: Bool
    }

    private struct PendingAudioUnit {
        let rawAAC: Data
        let pts90k: Int64
        let sampleRate: Int
    }

    private static let tsPacketSize = 188
    private static let syncByte: UInt8 = 0x47
    private static let ptsRollover: Int64 = 1 << 33
    private static let maxStartupBufferUnits = 24
    private static let maxPESPayloadBytes = 16 * 1024 * 1024

    private var carryover = Data()
    private var synced = false
    private var pmtPID: UInt16?
    private var videoPID: UInt16?
    private var videoCodec: MPEGTSDemuxer.VideoCodec?
    private var audioPID: UInt16?
    private var currentVideoPES: RawPES?
    private var currentAudioPES: RawPES?

    private var spsData: Data?
    private var ppsData: Data?
    private var vpsData: Data?
    private(set) var videoFormatDescription: CMVideoFormatDescription?
    private(set) var audioFormatDescription: CMAudioFormatDescription?
    var expectsVideoTrack: Bool { videoPID != nil }
    var expectsAudioTrack: Bool { audioPID != nil }

    private var lastVideoDTS: Int64?
    private var lastAudioPTS: Int64?
    private var videoRolloverOffset: Int64 = 0
    private var audioRolloverOffset: Int64 = 0

    private var baseTS: Int64?
    private var startupVideos: [PendingVideoUnit] = []
    private var startupAudios: [PendingAudioUnit] = []
    private var heldVideoUnit: PendingVideoUnit?
    private var lastEmittedVideoDTS: Int64 = -1
    private var lastEmittedAudioPTS: Int64 = -1

    mutating func feed(
        _ chunk: Data,
        onVideo: (MPEGTSDemuxer.VideoSample) -> Void,
        onAudio: (MPEGTSDemuxer.AudioSample) -> Void
    ) {
        guard !chunk.isEmpty else { return }
        if carryover.isEmpty {
            processBuffer(chunk, onVideo: onVideo, onAudio: onAudio)
        } else {
            carryover.append(chunk)
            let combined = carryover
            carryover.removeAll(keepingCapacity: true)
            processBuffer(combined, onVideo: onVideo, onAudio: onAudio)
        }
    }

    mutating func finish(
        onVideo: (MPEGTSDemuxer.VideoSample) -> Void,
        onAudio: (MPEGTSDemuxer.AudioSample) -> Void
    ) {
        carryover.removeAll(keepingCapacity: false)
        flushVideoPES(onVideo: onVideo, onAudio: onAudio)
        flushAudioPES(onVideo: onVideo, onAudio: onAudio)
        lockBaseTimestampIfNeeded(force: true, onVideo: onVideo, onAudio: onAudio)
        if let tail = heldVideoUnit, let base = baseTS {
            heldVideoUnit = nil
            emitVideoUnit(tail, nextDTS90k: nil, baseTS: base, onVideo: onVideo)
        }
    }

    // MARK: - Packet Framing

    private mutating func processBuffer(
        _ data: Data,
        onVideo: (MPEGTSDemuxer.VideoSample) -> Void,
        onAudio: (MPEGTSDemuxer.AudioSample) -> Void
    ) {
        let total = data.count
        guard total >= Self.tsPacketSize else {
            carryover = data
            return
        }

        var offset = 0
        if !synced {
            offset = findInitialSyncOffset(in: data)
            if offset + Self.tsPacketSize > total {
                carryover = Data(data.suffix(min(total, Self.tsPacketSize - 1)))
                return
            }
            synced = true
        }

        while offset + Self.tsPacketSize <= total {
            let b0 = data[data.startIndex + offset]
            if b0 != Self.syncByte {
                offset += 1
                continue
            }
            processPacket(data: data, offset: offset, onVideo: onVideo, onAudio: onAudio)
            offset += Self.tsPacketSize
        }

        if offset < total {
            carryover = Data(data[(data.startIndex + offset)..<data.endIndex])
        }
    }

    private func findInitialSyncOffset(in data: Data) -> Int {
        let total = data.count
        let base = data.startIndex
        var offset = 0
        while offset + Self.tsPacketSize <= total {
            if data[base + offset] == Self.syncByte {
                if offset + Self.tsPacketSize == total
                    || data[base + offset + Self.tsPacketSize] == Self.syncByte {
                    return offset
                }
            }
            offset += 1
        }
        return total
    }

    private mutating func processPacket(
        data: Data,
        offset: Int,
        onVideo: (MPEGTSDemuxer.VideoSample) -> Void,
        onAudio: (MPEGTSDemuxer.AudioSample) -> Void
    ) {
        let base = data.startIndex + offset
        let b1 = data[base + 1]
        let b2 = data[base + 2]
        let b3 = data[base + 3]

        let pusi = (b1 & 0x40) != 0
        let pid = (UInt16(b1 & 0x1F) << 8) | UInt16(b2)
        let adaptationControl = (b3 >> 4) & 0x03

        var payloadStart = offset + 4
        if adaptationControl == 2 || adaptationControl == 0 {
            return
        } else if adaptationControl == 3 {
            let adaptLen = Int(data[data.startIndex + payloadStart])
            payloadStart += 1 + adaptLen
        }

        let packetEnd = offset + Self.tsPacketSize
        guard payloadStart < packetEnd else { return }
        let slice = data[(data.startIndex + payloadStart)..<(data.startIndex + packetEnd)]

        if pid == 0x0000 {
            if let parsedPMT = MPEGTSFormatParsers.parsePAT(slice, pusi: pusi) { pmtPID = parsedPMT }
        } else if let targetPMT = pmtPID, pid == targetPMT {
            let streams = MPEGTSFormatParsers.parsePMT(slice, pusi: pusi)
            if videoPID == nil, let v = streams.videoPID, let c = streams.videoCodec {
                videoPID = v
                videoCodec = c
            }
            if audioPID == nil, let a = streams.audioPID {
                audioPID = a
            }
        } else if let targetVideo = videoPID, pid == targetVideo {
            if pusi {
                flushVideoPES(onVideo: onVideo, onAudio: onAudio)
                currentVideoPES = RawPES()
            }
            if let currentCount = currentVideoPES?.payload.count, currentCount < Self.maxPESPayloadBytes {
                currentVideoPES?.payload.append(slice)
            }
        } else if let targetAudio = audioPID, pid == targetAudio {
            if pusi {
                flushAudioPES(onVideo: onVideo, onAudio: onAudio)
                currentAudioPES = RawPES()
            }
            if let currentCount = currentAudioPES?.payload.count, currentCount < Self.maxPESPayloadBytes {
                currentAudioPES?.payload.append(slice)
            }
        }
    }

    // MARK: - PES Flushing & Streaming Emission

    private static func unwrapTimestamp(_ raw: Int64, last: inout Int64?, offset: inout Int64) -> Int64 {
        let adjusted = raw &+ offset
        if let prev = last, adjusted &+ (ptsRollover / 2) < prev {
            offset &+= ptsRollover
            let rolled = raw &+ offset
            last = rolled
            return rolled
        }
        last = adjusted
        return adjusted
    }

    private mutating func flushVideoPES(
        onVideo: (MPEGTSDemuxer.VideoSample) -> Void,
        onAudio: (MPEGTSDemuxer.AudioSample) -> Void
    ) {
        guard let pes = currentVideoPES, let codec = videoCodec, !pes.payload.isEmpty else {
            currentVideoPES = nil
            return
        }
        currentVideoPES = nil
        let parsed = MPEGTSFormatParsers.parsePESHeader(pes.payload)
        guard !parsed.body.isEmpty else { return }

        let fallbackPTS = lastVideoDTS.map { $0 &- videoRolloverOffset &+ 3000 } ?? 0
        let rawPTS = parsed.pts ?? pes.pts90k ?? fallbackPTS
        let rawDTS = parsed.dts ?? rawPTS
        let dts = Self.unwrapTimestamp(rawDTS, last: &lastVideoDTS, offset: &videoRolloverOffset)
        var pts = rawPTS &+ videoRolloverOffset
        if pts &+ (Self.ptsRollover / 2) < dts { pts &+= Self.ptsRollover }

        let (avccData, isKeyFrame) = extractVideoAVCC(from: parsed.body, codec: codec)
        guard !avccData.isEmpty else { return }

        let unit = PendingVideoUnit(avccData: avccData, pts90k: pts, dts90k: dts, isKeyFrame: isKeyFrame)
        if let base = baseTS {
            pushOrderedVideoUnit(unit, baseTS: base, onVideo: onVideo)
        } else {
            startupVideos.append(unit)
            lockBaseTimestampIfNeeded(force: false, onVideo: onVideo, onAudio: onAudio)
        }
    }

    private mutating func extractVideoAVCC(from body: Data, codec: MPEGTSDemuxer.VideoCodec) -> (Data, Bool) {
        let nalus = MPEGTSFormatParsers.splitAnnexBNALUs(body)
        var avcc = Data()
        avcc.reserveCapacity(body.count)
        var isKeyFrame = false

        for nalu in nalus where !nalu.isEmpty {
            let firstByte = nalu[nalu.startIndex]
            var include = true
            switch codec {
            case .h264:
                let nalType = firstByte & 0x1F
                if nalType == 7 { if spsData == nil { spsData = nalu }; include = false }
                else if nalType == 8 { if ppsData == nil { ppsData = nalu }; include = false }
                else if nalType == 9 { include = false }
                else if nalType == 5 { isKeyFrame = true }
            case .hevc:
                let nalType = (firstByte >> 1) & 0x3F
                if nalType == 32 { if vpsData == nil { vpsData = nalu }; include = false }
                else if nalType == 33 { if spsData == nil { spsData = nalu }; include = false }
                else if nalType == 34 { if ppsData == nil { ppsData = nalu }; include = false }
                else if nalType == 35 { include = false }
                else if nalType == 19 || nalType == 20 || nalType == 21 { isKeyFrame = true }
            }
            if include, nalu.count <= Int(UInt32.max) {
                var lenBE = UInt32(nalu.count).bigEndian
                withUnsafeBytes(of: &lenBE) { avcc.append(contentsOf: $0) }
                avcc.append(nalu)
            }
        }
        buildVideoFormatIfReady(codec: codec)
        return (avcc, isKeyFrame)
    }

    private mutating func buildVideoFormatIfReady(codec: MPEGTSDemuxer.VideoCodec) {
        guard videoFormatDescription == nil, let sps = spsData, let pps = ppsData else { return }
        switch codec {
        case .h264:
            videoFormatDescription = MPEGTSFormatParsers.createH264FormatDescription(sps: sps, pps: pps)
        case .hevc:
            if let vps = vpsData {
                videoFormatDescription = MPEGTSFormatParsers.createHEVCFormatDescription(vps: vps, sps: sps, pps: pps)
            }
        }
    }

    private mutating func flushAudioPES(
        onVideo: (MPEGTSDemuxer.VideoSample) -> Void,
        onAudio: (MPEGTSDemuxer.AudioSample) -> Void
    ) {
        guard let pes = currentAudioPES, !pes.payload.isEmpty else {
            currentAudioPES = nil
            return
        }
        currentAudioPES = nil
        let parsed = MPEGTSFormatParsers.parsePESHeader(pes.payload)
        guard !parsed.body.isEmpty else { return }

        let fallbackPTS = lastAudioPTS.map { $0 &- audioRolloverOffset &+ 1920 } ?? 0
        let rawPTS = parsed.pts ?? pes.pts90k ?? fallbackPTS
        let basePTS = Self.unwrapTimestamp(rawPTS, last: &lastAudioPTS, offset: &audioRolloverOffset)

        let frames = MPEGTSFormatParsers.parseADTSFrames(parsed.body)
        var offsetTicks: Int64 = 0
        for frame in frames {
            if audioFormatDescription == nil {
                audioFormatDescription = MPEGTSFormatParsers.createAACFormatDescription(
                    audioObjectType: frame.audioObjectType,
                    samplingFreqIndex: frame.samplingFrequencyIndex,
                    sampleRate: frame.sampleRate,
                    channelConfig: frame.channels
                )
            }
            let unit = PendingAudioUnit(
                rawAAC: frame.rawAAC,
                pts90k: basePTS &+ offsetTicks,
                sampleRate: frame.sampleRate
            )
            let ticksPerFrame = Int64((1024.0 * 90000.0) / Double(max(frame.sampleRate, 8000)))
            offsetTicks &+= ticksPerFrame

            if let base = baseTS {
                emitAudioUnit(unit, baseTS: base, onAudio: onAudio)
            } else {
                startupAudios.append(unit)
            }
        }
        if baseTS == nil {
            lockBaseTimestampIfNeeded(force: false, onVideo: onVideo, onAudio: onAudio)
        }
    }

    private mutating func lockBaseTimestampIfNeeded(
        force: Bool,
        onVideo: (MPEGTSDemuxer.VideoSample) -> Void,
        onAudio: (MPEGTSDemuxer.AudioSample) -> Void
    ) {
        guard baseTS == nil else { return }
        let expectVideo = videoPID != nil
        let expectAudio = audioPID != nil
        let videoReady = !expectVideo || (videoFormatDescription != nil && !startupVideos.isEmpty)
        let audioReady = !expectAudio || (audioFormatDescription != nil && !startupAudios.isEmpty)
        let bufferFull = (startupVideos.count + startupAudios.count) >= Self.maxStartupBufferUnits

        guard force || (videoReady && audioReady) || bufferFull else { return }

        let minV = startupVideos.map { min($0.pts90k, $0.dts90k) }.min()
        let minA = startupAudios.map(\.pts90k).min()
        let chosenBase: Int64
        switch (minV, minA) {
        case let (v?, a?): chosenBase = min(v, a)
        case let (v?, nil): chosenBase = v
        case let (nil, a?): chosenBase = a
        case (nil, nil): chosenBase = 0
        }
        baseTS = chosenBase

        let bufferedVideos = startupVideos
        let bufferedAudios = startupAudios
        startupVideos.removeAll(keepingCapacity: false)
        startupAudios.removeAll(keepingCapacity: false)

        for v in bufferedVideos { pushOrderedVideoUnit(v, baseTS: chosenBase, onVideo: onVideo) }
        for a in bufferedAudios { emitAudioUnit(a, baseTS: chosenBase, onAudio: onAudio) }
    }

    private mutating func pushOrderedVideoUnit(
        _ unit: PendingVideoUnit,
        baseTS: Int64,
        onVideo: (MPEGTSDemuxer.VideoSample) -> Void
    ) {
        if let prev = heldVideoUnit {
            emitVideoUnit(prev, nextDTS90k: unit.dts90k, baseTS: baseTS, onVideo: onVideo)
        }
        heldVideoUnit = unit
    }

    private mutating func emitVideoUnit(
        _ unit: PendingVideoUnit,
        nextDTS90k: Int64?,
        baseTS: Int64,
        onVideo: (MPEGTSDemuxer.VideoSample) -> Void
    ) {
        var dts = max(0, unit.dts90k &- baseTS)
        if dts <= lastEmittedVideoDTS { dts = lastEmittedVideoDTS &+ 1 }
        lastEmittedVideoDTS = dts
        let pts = max(dts, unit.pts90k &- baseTS)
        let nextDTS = nextDTS90k.map { max(dts &+ 1, $0 &- baseTS) } ?? (dts &+ 3000)
        let durationTicks = max(1, min(nextDTS &- dts, 90000))
        onVideo(MPEGTSDemuxer.VideoSample(
            data: unit.avccData,
            pts: CMTime(value: pts, timescale: 90000),
            dts: CMTime(value: dts, timescale: 90000),
            duration: CMTime(value: durationTicks, timescale: 90000),
            isKeyFrame: unit.isKeyFrame
        ))
    }

    private mutating func emitAudioUnit(
        _ unit: PendingAudioUnit,
        baseTS: Int64,
        onAudio: (MPEGTSDemuxer.AudioSample) -> Void
    ) {
        let sr = max(unit.sampleRate, 8000)
        let ticksPerFrame = max(1, Int64((1024.0 * 90000.0) / Double(sr)))
        var pts = max(0, unit.pts90k &- baseTS)
        if pts <= lastEmittedAudioPTS { pts = lastEmittedAudioPTS &+ ticksPerFrame }
        lastEmittedAudioPTS = pts
        onAudio(MPEGTSDemuxer.AudioSample(
            data: unit.rawAAC,
            pts: CMTime(value: pts, timescale: 90000),
            duration: CMTime(value: 1024, timescale: CMTimeScale(sr))
        ))
    }
}
