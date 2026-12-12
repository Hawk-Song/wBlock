import CommonCrypto
import Foundation
@testable import wBlockCoreService

// Native Core Service test suite for the Safari Video Downloader:
// 1. VideoDownloadURLValidator, VideoDownloadRequest & VideoDownloadLink deep-link codec
// 2. M3U8PlaylistParser (master variants, audio renditions, media AES-128, EXT-X-MAP, EXT-X-BYTERANGE)
// 3. M3U8AESDecryptor (CommonCrypto AES-128-CBC roundtrip with explicit hex IV & media-sequence IV)
// 4. VideoDownloadPendingQueue (App Group queue append, dedupe, atomic drain)
// 5. VideoDownloadManager (folder CRUD, item lifecycle, deduplication, persistence, pending queue drain)
// 6. VideoRemuxer file concatenation & MPEGTSDemuxer PAT/PMT/PES H.264 + AAC ADTS extraction

private func fail(_ message: String) -> Never {
    fputs("FAIL: \(message)\n", stderr)
    exit(1)
}

private func expect(_ condition: Bool, _ message: String) {
    if !condition { fail(message) }
}

private func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String) {
    if actual != expected { fail("\(message)\nactual: \(actual)\nexpected: \(expected)") }
}

@main
@MainActor
struct VideoDownloaderSuite {
    static func main() throws {
        testURLValidatorAndDeepLinks()
        try testM3U8Parser()
        try testAESDecryptor()
        try testPendingQueue()
        try testDownloadManagerLifecycleAndPersistence()
        try testConcatenationAndMPEGTSDemuxer()
        print("PASS: video downloader suite (6 sections)")
    }

    // MARK: - 1. URL Validator & Deep-Link Codec

    private static func testURLValidatorAndDeepLinks() {
        expect(VideoDownloadURLValidator.validatedHTTPURL(from: "https://cdn.example.com/v.mp4") != nil, "valid https")
        expect(VideoDownloadURLValidator.validatedHTTPURL(from: "http://cdn.example.com/v.m3u8") != nil, "valid http")
        expect(VideoDownloadURLValidator.validatedHTTPURL(from: "javascript:alert(1)") == nil, "reject javascript")
        expect(VideoDownloadURLValidator.validatedHTTPURL(from: "file:///etc/passwd") == nil, "reject file")
        expect(VideoDownloadURLValidator.validatedHTTPURL(from: "blob:https://example.com/abc") == nil, "reject blob")
        expect(VideoDownloadURLValidator.validatedHTTPURL(from: "   ") == nil, "reject empty")

        expect(VideoDownloadURLValidator.looksLikeHLSURL("https://cdn.example.com/live/master.m3u8?token=1"), "detect .m3u8")
        expect(VideoDownloadURLValidator.looksLikeHLSURL("https://cdn.example.com/play?format=m3u8"), "detect query m3u8")
        expect(!VideoDownloadURLValidator.looksLikeHLSURL("https://cdn.example.com/clip.mp4"), "mp4 is not HLS")

        let folderID = UUID()
        let req = VideoDownloadRequest(
            title: "My: Invalid/Chars\nVideo?",
            downloadURL: "https://cdn.example.com/1080p.mp4",
            audioURL: "https://cdn.example.com/audio.m4a",
            posterURL: "https://cdn.example.com/poster.jpg",
            sourcePageURL: "https://watch.example.com/v/99",
            sourceHost: "watch.example.com",
            qualityLabel: "1080p",
            referer: "https://watch.example.com/v/99",
            userAgent: "TestUA/1.0",
            folderID: folderID
        )
        let normalized = req.normalized()!
        expect(!normalized.title.contains("/") && !normalized.title.contains("\n"), "sanitizes title characters")

        guard let deepURL = VideoDownloadLink.appURL(for: req) else {
            fail("expected non-nil deep link URL")
        }
        expectEqual(deepURL.scheme, VideoDownloadLink.scheme, "deep link scheme")
        expectEqual(deepURL.host, VideoDownloadLink.downloadHost, "deep link host")

        let parsed = VideoDownloadLink.parse(deepURL)
        expectEqual(parsed, normalized, "payload roundtrip matches normalized request")

        let queryFallbackURL = URL(string: "wblockapp://download-video?url=https%3A%2F%2Fcdn.example.com%2Fclip.m3u8&title=Fallback&quality=720p&folderId=\(folderID.uuidString)")!
        let parsedFallback = VideoDownloadLink.parse(queryFallbackURL)
        expectEqual(parsedFallback?.downloadURL, "https://cdn.example.com/clip.m3u8", "query fallback downloadURL")
        expectEqual(parsedFallback?.title, "Fallback", "query fallback title")
        expectEqual(parsedFallback?.qualityLabel, "720p", "query fallback quality")
        expectEqual(parsedFallback?.folderID, folderID, "query fallback folderID")

        let badDeepURL = URL(string: "wblockapp://download-video?url=javascript%3Aalert(1)")!
        expect(VideoDownloadLink.parse(badDeepURL) == nil, "deep link rejects non-HTTP URL")

        let dupReq = VideoDownloadRequest(title: "Other Title", downloadURL: req.downloadURL, audioURL: req.audioURL)
        expectEqual(req.taskKey, dupReq.taskKey, "deterministic taskKey for same video+audio pair")
    }

    // MARK: - 2. M3U8 Master & Media Playlist Parser

    private static func testM3U8Parser() throws {
        let baseMaster = URL(string: "https://cdn.example.com/hls/master.m3u8")!
        let masterText = """
        #EXTM3U
        #EXT-X-VERSION:4
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="English",LANGUAGE="en",DEFAULT=YES,AUTOSELECT=YES,URI="audio/en.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=1200000,RESOLUTION=1280x720,CODECS="avc1.4d401f",AUDIO="aud"
        720p/index.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=4500000,RESOLUTION=1920x1080,CODECS="avc1.640028",AUDIO="aud"
        1080p/index.m3u8
        """

        let parsedMaster = try M3U8PlaylistParser.parse(masterText, baseURL: baseMaster)
        guard case .master(let master) = parsedMaster else {
            fail("expected master playlist")
        }
        expectEqual(master.variants.count, 2, "master variant count")
        expectEqual(master.audioRenditions.count, 1, "audio rendition count")
        let best = master.preferredVariant!
        expectEqual(best.uri.absoluteString, "https://cdn.example.com/hls/1080p/index.m3u8", "preferred variant selects 1080p")
        expectEqual(best.audioURI?.absoluteString, "https://cdn.example.com/hls/audio/en.m3u8", "matches default audio group URI")
        expectEqual(best.qualityLabel, "1080p", "qualityLabel formatting")

        let baseMedia = URL(string: "https://cdn.example.com/hls/1080p/index.m3u8")!
        let mediaText = """
        #EXTM3U
        #EXT-X-VERSION:7
        #EXT-X-TARGETDURATION:6
        #EXT-X-MEDIA-SEQUENCE:10
        #EXT-X-MAP:URI="init.mp4",BYTERANGE="720@0"
        #EXT-X-KEY:METHOD=AES-128,URI="../keys/enc.key",IV=0x0000000000000000000000000000002A
        #EXTINF:6.0,
        #EXT-X-BYTERANGE:1000@720
        media.m4s
        #EXTINF:5.5,
        #EXT-X-BYTERANGE:2000
        media.m4s
        #EXT-X-KEY:METHOD=NONE
        #EXTINF:4.0,
        tail.m4s
        #EXT-X-ENDLIST
        """

        let parsedMedia = try M3U8PlaylistParser.parse(mediaText, baseURL: baseMedia)
        guard case .media(let media) = parsedMedia else {
            fail("expected media playlist")
        }
        expect(media.isFMP4, "detects fMP4 via EXT-X-MAP / .m4s")
        expectEqual(media.mediaSequence, 10, "media sequence")
        expectEqual(media.segments.count, 3, "segment count")
        expectEqual(media.segments[0].mediaSequence, 10, "seg 0 sequence")
        expectEqual(media.segments[1].mediaSequence, 11, "seg 1 sequence")
        expectEqual(media.segments[0].initMap?.uri.absoluteString, "https://cdn.example.com/hls/1080p/init.mp4", "EXT-X-MAP URI")
        expectEqual(media.segments[0].initMap?.byteRange?.httpRangeHeaderValue, "bytes=0-719", "EXT-X-MAP byte range")
        expectEqual(media.segments[0].byteRange?.httpRangeHeaderValue, "bytes=720-1719", "seg 0 explicit byte range")
        expectEqual(media.segments[1].byteRange?.httpRangeHeaderValue, "bytes=1720-3719", "seg 1 implicit consecutive byte range")
        expectEqual(media.segments[0].encryptionKey?.method, .aes128, "seg 0 AES-128")
        expectEqual(media.segments[0].encryptionKey?.uri?.absoluteString, "https://cdn.example.com/hls/keys/enc.key", "relative key URI resolution")
        expect(media.segments[2].encryptionKey == nil, "METHOD=NONE clears encryption key")
        expect(abs(media.totalDuration - 15.5) < 0.001, "total duration sum")

        do {
            _ = try M3U8PlaylistParser.parse("not a playlist", baseURL: baseMedia)
            fail("expected invalidPlaylist error")
        } catch let error as M3U8ParserError {
            expectEqual(error, .invalidPlaylist, "invalid header throws invalidPlaylist")
        }

        do {
            _ = try M3U8PlaylistParser.parse("#EXTM3U\n#EXT-X-ENDLIST\n", baseURL: baseMedia)
            fail("expected emptyPlaylist error")
        } catch let error as M3U8ParserError {
            expectEqual(error, .emptyPlaylist, "empty media playlist throws emptyPlaylist")
        }
    }

    // MARK: - 3. AES-128-CBC Decryptor

    private static func aesEncrypt(plaintext: Data, key: Data, iv: Data) -> Data {
        let outCapacity = plaintext.count + kCCBlockSizeAES128
        var out = Data(count: outCapacity)
        var outLen: size_t = 0
        let status = out.withUnsafeMutableBytes { outBuf in
            plaintext.withUnsafeBytes { inBuf in
                key.withUnsafeBytes { keyBuf in
                    iv.withUnsafeBytes { ivBuf in
                        CCCrypt(
                            CCOperation(kCCEncrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyBuf.baseAddress, kCCKeySizeAES128,
                            ivBuf.baseAddress,
                            inBuf.baseAddress, plaintext.count,
                            outBuf.baseAddress, outCapacity,
                            &outLen
                        )
                    }
                }
            }
        }
        expectEqual(status, CCCryptorStatus(kCCSuccess), "test encrypt succeeds")
        out.count = outLen
        return out
    }

    private static func testAESDecryptor() throws {
        let key = Data((0..<16).map { UInt8($0 + 1) })
        let plaintext = Data("wBlock HLS AES-128 segment payload verification 0123456789!".utf8)

        // Explicit hex IV
        let explicitHex = "0x00112233445566778899AABBCCDDEEFF"
        let explicitIV = M3U8AESDecryptor.makeIV(ivHex: explicitHex, mediaSequence: 99)
        expectEqual(explicitIV.count, 16, "explicit IV length")
        expectEqual(explicitIV[0], 0x00, "explicit IV byte 0")
        expectEqual(explicitIV[15], 0xFF, "explicit IV byte 15")
        let encryptedExplicit = aesEncrypt(plaintext: plaintext, key: key, iv: explicitIV)
        let decryptedExplicit = try M3U8AESDecryptor.decrypt(encryptedExplicit, key: key, ivHex: explicitHex, mediaSequence: 99)
        expectEqual(decryptedExplicit, plaintext, "AES-128 decrypt with explicit IV")

        // Implicit media-sequence IV
        let seqIV = M3U8AESDecryptor.makeIV(ivHex: nil, mediaSequence: 42)
        expectEqual(seqIV.count, 16, "sequence IV length")
        expectEqual(seqIV[15], 42, "sequence IV low byte")
        let encryptedSeq = aesEncrypt(plaintext: plaintext, key: key, iv: seqIV)
        let decryptedSeq = try M3U8AESDecryptor.decrypt(encryptedSeq, key: key, ivHex: nil, mediaSequence: 42)
        expectEqual(decryptedSeq, plaintext, "AES-128 decrypt with media-sequence IV")

        // Reject invalid key length
        do {
            _ = try M3U8AESDecryptor.decrypt(encryptedSeq, key: Data([1, 2, 3]), ivHex: nil, mediaSequence: 42)
            fail("expected invalidAESKeyLength error")
        } catch let error as M3U8ParserError {
            expectEqual(error, .invalidAESKeyLength(3), "invalid key length error")
        }
    }

    // MARK: - 4. Pending Extension Queue

    private static func testPendingQueue() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("wblock-video-queue-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let req1 = VideoDownloadRequest(title: "First", downloadURL: "https://cdn.example.com/1.mp4")
        let req1Dup = VideoDownloadRequest(title: "First Duplicate", downloadURL: "https://cdn.example.com/1.mp4")
        let req2 = VideoDownloadRequest(title: "Second", downloadURL: "https://cdn.example.com/2.m3u8")

        VideoDownloadPendingQueue.append(req1, containerURL: tempDir)
        VideoDownloadPendingQueue.append(req1Dup, containerURL: tempDir)
        VideoDownloadPendingQueue.append(req2, containerURL: tempDir)

        let drained = VideoDownloadPendingQueue.drain(containerURL: tempDir)
        expectEqual(drained.count, 2, "deduplicates identical taskKey in pending queue")
        expectEqual(drained[0].downloadURL, "https://cdn.example.com/1.mp4", "first queued item")
        expectEqual(drained[1].downloadURL, "https://cdn.example.com/2.m3u8", "second queued item")

        let drainedAgain = VideoDownloadPendingQueue.drain(containerURL: tempDir)
        expect(drainedAgain.isEmpty, "drain removes queue file")
    }

    // MARK: - 5. VideoDownloadManager Lifecycle & Persistence

    private static func testDownloadManagerLifecycleAndPersistence() throws {
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("wblock-video-mgr-\(UUID().uuidString)", isDirectory: true)
        let queueDir = FileManager.default.temporaryDirectory.appendingPathComponent("wblock-video-extq-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: queueDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: baseDir)
            try? FileManager.default.removeItem(at: queueDir)
        }

        let suiteName = "wblock.video.test.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }

        let manager = VideoDownloadManager(baseDirectory: baseDir, groupIdentifier: suiteName, pendingQueueContainerURL: queueDir)
        expectEqual(manager.folders.count, 1, "starts with default Downloads folder")
        expect(manager.folders[0].isDefault, "default folder flag")

        let customFolder = manager.createFolder(name: "Lectures")!
        expectEqual(manager.folders.count, 2, "created custom folder")
        manager.renameFolder(id: customFolder.id, newName: "Saved Clips")
        expectEqual(manager.folderName(for: customFolder.id), "Saved Clips", "renamed custom folder")

        // Default folder cannot be renamed or deleted
        manager.renameFolder(id: VideoFolder.defaultFolderUUID, newName: "Hacked")
        manager.deleteFolder(id: VideoFolder.defaultFolderUUID)
        expectEqual(manager.folderName(for: VideoFolder.defaultFolderUUID), "Downloads", "default folder protected")

        // Enqueue without starting network I/O
        let item = manager.enqueue(
            VideoDownloadRequest(title: "Sample Clip", downloadURL: "https://cdn.example.com/clip.mp4", folderID: customFolder.id),
            startImmediately: false
        )!
        expectEqual(manager.items.count, 1, "enqueued one item")
        expectEqual(item.folderID, customFolder.id, "assigned to custom folder")
        expectEqual(item.status, .paused, "startImmediately=false creates paused item")

        // Duplicate enqueue updates title instead of duplicating row
        let updated = manager.enqueue(
            VideoDownloadRequest(title: "Updated Clip", downloadURL: "https://cdn.example.com/clip.mp4", folderID: customFolder.id),
            startImmediately: false
        )!
        expectEqual(manager.items.count, 1, "deduplicated active enqueue")
        expectEqual(updated.id, item.id, "reuses item ID")
        expectEqual(updated.title, "Updated Clip", "updates item title")

        manager.renameItem(id: item.id, newTitle: "Renamed Clip")
        expectEqual(manager.items[0].title, "Renamed Clip", "renameItem persists")

        // Reload manager from disk and verify folders + items survived
        let reloaded = VideoDownloadManager(baseDirectory: baseDir, groupIdentifier: suiteName, pendingQueueContainerURL: queueDir)
        expectEqual(reloaded.folders.count, 2, "folders persisted across restart")
        expectEqual(reloaded.items.count, 1, "items persisted across restart")
        expectEqual(reloaded.items[0].title, "Renamed Clip", "renamed item persisted")
        expectEqual(reloaded.items[0].folderID, customFolder.id, "item folder persisted")

        // Deleting custom folder moves its videos back to default Downloads folder
        reloaded.deleteFolder(id: customFolder.id)
        expectEqual(reloaded.folders.count, 1, "custom folder deleted")
        expectEqual(reloaded.items[0].folderID, VideoFolder.defaultFolderUUID, "item moved back to default folder")

        reloaded.delete(id: item.id)
        expect(reloaded.items.isEmpty, "delete removes item")
    }

    // MARK: - 6. Concatenation & Synthetic MPEG-TS Demuxer

    private static func makeTSPacket(pid: UInt16, pusi: Bool, payload: Data, stuffAdaptation: Bool = false) -> Data {
        var packet = Data(repeating: 0xFF, count: 188)
        packet[0] = 0x47
        packet[1] = (pusi ? 0x40 : 0x00) | UInt8((pid >> 8) & 0x1F)
        packet[2] = UInt8(pid & 0xFF)
        if stuffAdaptation && payload.count < 184 {
            let stuffingNeeded = 184 - payload.count
            packet[3] = 0x30 // adaptation field + payload
            let adaptLen = stuffingNeeded - 1
            packet[4] = UInt8(adaptLen)
            if adaptLen > 0 {
                packet[5] = 0x00 // adaptation flags
            }
            let payloadStart = 4 + stuffingNeeded
            packet.replaceSubrange(payloadStart..<188, with: payload)
        } else {
            packet[3] = 0x10 // payload only, continuity counter 0
            let copyLen = min(payload.count, 184)
            packet.replaceSubrange(4..<(4 + copyLen), with: payload.prefix(copyLen))
        }
        return packet
    }

    private static func testConcatenationAndMPEGTSDemuxer() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wblock-video-remux-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let p1 = dir.appendingPathComponent("a.bin")
        let p2 = dir.appendingPathComponent("b.bin")
        let out = dir.appendingPathComponent("combined.bin")
        try Data("hello-".utf8).write(to: p1)
        try Data("world".utf8).write(to: p2)
        try VideoRemuxer.concatenateFiles([p1, p2], to: out)
        expectEqual(try Data(contentsOf: out), Data("hello-world".utf8), "concatenateFiles combines chunks in order")

        // Build minimal synthetic MPEG-TS: PAT -> PMT (H.264 PID 0x101, AAC PID 0x102) -> AAC ADTS PES packet
        let patSection = Data([
            0x00,             // pointer_field
            0x00,             // table_id = PAT
            0xB0, 0x0D,       // section_length = 13 (5 header + 4 entry + 4 CRC)
            0x00, 0x01,       // transport_stream_id
            0xC1,             // version 0, current_next=1
            0x00, 0x00,       // section / last_section
            0x00, 0x01,       // program_number = 1
            0xE1, 0x00,       // PMT PID = 0x0100
            0x00, 0x00, 0x00, 0x00, // dummy CRC
        ])

        let pmtSection = Data([
            0x00,             // pointer_field
            0x02,             // table_id = PMT
            0xB0, 0x17,       // section_length = 23 (9 header + 5 video + 5 audio + 4 CRC)
            0x00, 0x01,       // program_number = 1
            0xC1,             // version 0, current_next=1
            0x00, 0x00,       // section / last_section
            0xE1, 0x01,       // PCR PID = 0x0101
            0xF0, 0x00,       // program_info_length = 0
            0x1B, 0xE1, 0x01, 0xF0, 0x00, // H.264 on PID 0x0101
            0x0F, 0xE1, 0x02, 0xF0, 0x00, // AAC ADTS on PID 0x0102
            0x00, 0x00, 0x00, 0x00,       // dummy CRC
        ])

        // Build a valid 7-byte ADTS header (AAC-LC, 48kHz index=3, 2 channels, total frameLen=11 bytes = 7 header + 4 raw bytes)
        let adtsFrame = Data([
            0xFF, 0xF1,       // syncword + MPEG-4 + no CRC
            0x4C,             // profile=1 (AAC-LC -> objType 2), srIndex=3 (48000Hz), private=0, chan high=0
            0x80,             // chan low=2 (stereo), frameLen top 2 bits=0
            0x01, 0x7F, 0xFC, // frameLen = 11
            0xDE, 0xAD, 0xBE, 0xEF,
        ])
        // PES packet with PTS = 90000 (1.0s)
        let audioPES = Data([
            0x00, 0x00, 0x01, 0xC0, // audio stream start code
            0x00, 0x00,             // length
            0x80, 0x80, 0x05,       // PTS only, headerLen=5
            0x21, 0x00, 0x05, 0xBF, 0x21, // PTS = 90000
        ]) + adtsFrame

        var tsStream = Data()
        tsStream.append(makeTSPacket(pid: 0x0000, pusi: true, payload: patSection))
        tsStream.append(makeTSPacket(pid: 0x0100, pusi: true, payload: pmtSection))
        tsStream.append(makeTSPacket(pid: 0x0102, pusi: true, payload: audioPES, stuffAdaptation: true))

        let demuxed = MPEGTSDemuxer.demux(data: tsStream)
        expect(demuxed.audioFormatDescription != nil, "demux builds CMAudioFormatDescription from ADTS")
        expectEqual(demuxed.audioSamples.count, 1, "demux extracts 1 AAC audio sample")
        expectEqual(demuxed.audioSamples[0].data, Data([0xDE, 0xAD, 0xBE, 0xEF]), "demux strips 7-byte ADTS header to raw AAC payload")
    }
}
