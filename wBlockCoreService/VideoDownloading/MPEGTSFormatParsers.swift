//
//  MPEGTSFormatParsers.swift
//  wBlockCoreService
//
//  Bounds-safe PSI (PAT/PMT), PES header, H.264/HEVC Annex-B NALU, AAC ADTS
//  parsers, and CoreMedia format description builders (zero force-unwraps).
//

import AudioToolbox
import CoreFoundation
import CoreMedia
import Foundation

internal enum MPEGTSFormatParsers {
    struct ADTSFrame {
        let rawAAC: Data
        let audioObjectType: Int
        let samplingFrequencyIndex: Int
        let sampleRate: Int
        let channels: Int
    }

    private static let adtsSampleRates: [Int] = [
        96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050,
        16000, 12000, 11025, 8000, 7350
    ]

    static func parsePAT(_ slice: Data, pusi: Bool) -> UInt16? {
        let base = slice.startIndex
        let end = slice.endIndex
        var idx = base
        if pusi {
            guard idx < end else { return nil }
            idx += 1 + Int(slice[idx])
        }
        guard idx + 12 <= end, slice[idx] == 0x00 else { return nil }
        let sectionLen = Int((UInt16(slice[idx + 1] & 0x0F) << 8) | UInt16(slice[idx + 2]))
        let sectionEnd = min(end, idx + 3 + sectionLen - 4)
        var pos = idx + 8
        while pos + 4 <= sectionEnd {
            let programNum = (UInt16(slice[pos]) << 8) | UInt16(slice[pos + 1])
            let pid = (UInt16(slice[pos + 2] & 0x1F) << 8) | UInt16(slice[pos + 3])
            if programNum != 0 { return pid }
            pos += 4
        }
        return nil
    }

    static func parsePMT(
        _ slice: Data,
        pusi: Bool
    ) -> (videoPID: UInt16?, videoCodec: MPEGTSDemuxer.VideoCodec?, audioPID: UInt16?) {
        let base = slice.startIndex
        let end = slice.endIndex
        var idx = base
        if pusi {
            guard idx < end else { return (nil, nil, nil) }
            idx += 1 + Int(slice[idx])
        }
        guard idx + 12 <= end, slice[idx] == 0x02 else { return (nil, nil, nil) }
        let sectionLen = Int((UInt16(slice[idx + 1] & 0x0F) << 8) | UInt16(slice[idx + 2]))
        let programInfoLen = Int((UInt16(slice[idx + 10] & 0x0F) << 8) | UInt16(slice[idx + 11]))
        let sectionEnd = min(end, idx + 3 + sectionLen - 4)
        var pos = idx + 12 + programInfoLen

        var videoPID: UInt16?
        var videoCodec: MPEGTSDemuxer.VideoCodec?
        var audioPID: UInt16?
        while pos + 5 <= sectionEnd {
            let streamType = slice[pos]
            let elemPID = (UInt16(slice[pos + 1] & 0x1F) << 8) | UInt16(slice[pos + 2])
            let esInfoLen = Int((UInt16(slice[pos + 3] & 0x0F) << 8) | UInt16(slice[pos + 4]))
            if streamType == 0x1B && videoPID == nil { videoPID = elemPID; videoCodec = .h264 }
            else if streamType == 0x24 && videoPID == nil { videoPID = elemPID; videoCodec = .hevc }
            else if streamType == 0x0F && audioPID == nil { audioPID = elemPID }
            pos += 5 + esInfoLen
        }
        return (videoPID, videoCodec, audioPID)
    }

    static func parsePESHeader(_ data: Data) -> (pts: Int64?, dts: Int64?, body: Data) {
        let count = data.count
        guard count >= 9 else { return (nil, nil, Data()) }
        let s = data.startIndex
        guard data[s] == 0x00, data[s + 1] == 0x00, data[s + 2] == 0x01 else { return (nil, nil, Data()) }
        let ptsDtsFlags = (data[s + 7] >> 6) & 0x03
        let headerDataLen = Int(data[s + 8])
        let payloadOffset = 9 + headerDataLen
        guard payloadOffset <= count else { return (nil, nil, Data()) }

        var pts: Int64?
        var dts: Int64?
        if (ptsDtsFlags == 0x02 || ptsDtsFlags == 0x03) && headerDataLen >= 5 && count >= 14 {
            pts = read33BitTimestamp(data, at: s + 9)
        }
        if ptsDtsFlags == 0x03 && headerDataLen >= 10 && count >= 19 {
            dts = read33BitTimestamp(data, at: s + 14)
        }
        return (pts, dts, data[(s + payloadOffset)..<data.endIndex])
    }

    private static func read33BitTimestamp(_ data: Data, at i: Int) -> Int64 {
        let p1 = Int64(data[i] & 0x0E) << 29
        let p2 = Int64(data[i + 1]) << 22
        let p3 = Int64(data[i + 2] & 0xFE) << 14
        let p4 = Int64(data[i + 3]) << 7
        let p5 = Int64(data[i + 4] >> 1)
        return p1 | p2 | p3 | p4 | p5
    }

    static func splitAnnexBNALUs(_ data: Data) -> [Data] {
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

    static func parseADTSFrames(_ data: Data) -> [ADTSFrame] {
        var frames: [ADTSFrame] = []
        let count = data.count
        guard count >= 7 else { return frames }
        data.withUnsafeBytes { rawBuf in
            guard let p = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return }
            var pos = 0
            while pos + 7 <= count {
                guard p[pos] == 0xFF && (p[pos + 1] & 0xF0) == 0xF0 else { pos += 1; continue }
                let headerSize = (p[pos + 1] & 0x01) == 1 ? 7 : 9
                let profile = Int((p[pos + 2] >> 6) & 0x03)
                let srIndex = Int((p[pos + 2] >> 2) & 0x0F)
                let channelConfig = Int(((p[pos + 2] & 0x01) << 2) | ((p[pos + 3] >> 6) & 0x03))
                let frameLength = (Int(p[pos + 3] & 0x03) << 11) | (Int(p[pos + 4]) << 3) | (Int(p[pos + 5] >> 5) & 0x07)
                guard frameLength > headerSize, pos + frameLength <= count,
                      srIndex < adtsSampleRates.count, channelConfig > 0 else {
                    pos += 1
                    continue
                }
                frames.append(ADTSFrame(
                    rawAAC: Data(bytes: p + pos + headerSize, count: frameLength - headerSize),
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

    static func createH264FormatDescription(sps: Data, pps: Data) -> CMVideoFormatDescription? {
        var formatDesc: CMVideoFormatDescription?
        let status: OSStatus = sps.withUnsafeBytes { spsRaw in
            pps.withUnsafeBytes { ppsRaw in
                guard let spsPtr = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                      let ppsPtr = ppsRaw.bindMemory(to: UInt8.self).baseAddress else { return -1 }
                let pointers: [UnsafePointer<UInt8>] = [spsPtr, ppsPtr]
                let sizes: [Int] = [sps.count, pps.count]
                return pointers.withUnsafeBufferPointer { ptrBuf in
                    sizes.withUnsafeBufferPointer { sizeBuf in
                        guard let ptrBase = ptrBuf.baseAddress, let sizeBase = sizeBuf.baseAddress else { return -1 }
                        return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: 2,
                            parameterSetPointers: ptrBase,
                            parameterSetSizes: sizeBase,
                            nalUnitHeaderLength: 4,
                            formatDescriptionOut: &formatDesc
                        )
                    }
                }
            }
        }
        return status == noErr ? formatDesc : nil
    }

    static func createHEVCFormatDescription(vps: Data, sps: Data, pps: Data) -> CMVideoFormatDescription? {
        var formatDesc: CMVideoFormatDescription?
        let status: OSStatus = vps.withUnsafeBytes { vpsRaw in
            sps.withUnsafeBytes { spsRaw in
                pps.withUnsafeBytes { ppsRaw in
                    guard let vpsPtr = vpsRaw.bindMemory(to: UInt8.self).baseAddress,
                          let spsPtr = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                          let ppsPtr = ppsRaw.bindMemory(to: UInt8.self).baseAddress else { return -1 }
                    let pointers: [UnsafePointer<UInt8>] = [vpsPtr, spsPtr, ppsPtr]
                    let sizes: [Int] = [vps.count, sps.count, pps.count]
                    return pointers.withUnsafeBufferPointer { ptrBuf in
                        sizes.withUnsafeBufferPointer { sizeBuf in
                            guard let ptrBase = ptrBuf.baseAddress, let sizeBase = sizeBuf.baseAddress else { return -1 }
                            return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                                allocator: kCFAllocatorDefault,
                                parameterSetCount: 3,
                                parameterSetPointers: ptrBase,
                                parameterSetSizes: sizeBase,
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

    static func createAACFormatDescription(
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
        let asc0 = UInt8(((audioObjectType & 0x1F) << 3) | ((samplingFreqIndex & 0x0E) >> 1))
        let asc1 = UInt8(((samplingFreqIndex & 0x01) << 7) | ((channelConfig & 0x0F) << 3))
        let esds: [UInt8] = [
            0x03, 0x19, 0x00, 0x01, 0x00, 0x04, 0x11, 0x40, 0x15,
            0x00, 0x00, 0x00, 0x00, 0x01, 0xF4, 0x00, 0x00, 0x01, 0xF4, 0x00,
            0x05, 0x02, asc0, asc1, 0x06, 0x01, 0x02,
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
