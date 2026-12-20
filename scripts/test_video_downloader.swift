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
    static func main() async throws {
        testURLValidatorAndDeepLinks()
        try testM3U8Parser()
        try testAESDecryptor()
        try testPendingQueue()
        try testDownloadManagerLifecycleAndPersistence()
        try testConcatenationAndMPEGTSDemuxer()
        testCookiePolicyAndWebPageVideoParser()
        testMediaDescriptorAndEnginePlanner()
        try testDASHManifestParser()
        try testHLSMultiAudioAndSubtitles()
        try await testAdaptiveHostConcurrencyGovernor()
        try await testExtractorRegistryAndURLRefresher()
        try testCobaltExternalBridgeAndBackgroundStrategy()
        testWebVTTSubtitleParser()
        print("PASS: video downloader suite (14 sections)")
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

    // MARK: - 7. Cookie Scope Policy, Direct-Media Classifier & WebPageVideoParser

    private static func testCookiePolicyAndWebPageVideoParser() {
        // Direct media vs webpage URL classification
        expect(VideoDownloadURLValidator.looksLikeDirectMediaURL("https://cdn.example.com/clip.mp4"), "mp4 is direct media")
        expect(VideoDownloadURLValidator.looksLikeDirectMediaURL("https://cdn.example.com/live/index.m3u8"), "m3u8 is direct media")
        expect(VideoDownloadURLValidator.looksLikeDirectMediaURL("https://cdn.example.com/stream?format=mp4"), "query format=mp4 is direct media")
        expect(!VideoDownloadURLValidator.looksLikeDirectMediaURL("https://www.youtube.com/watch?v=dQw4w9WgXcQ"), "YouTube watch page is webpage")
        expect(!VideoDownloadURLValidator.looksLikeDirectMediaURL("https://www.bilibili.com/video/BV1xx411c7mD"), "Bilibili page is webpage")

        // Same-site cookie attachment policy
        expect(
            VideoDownloadURLValidator.shouldAttachCookie(
                to: URL(string: "https://media.example.com/v.mp4")!,
                sourcePageURL: "https://www.example.com/watch/1",
                fallbackHost: nil
            ),
            "allows cookies across subdomains of same registrable domain"
        )
        expect(
            !VideoDownloadURLValidator.shouldAttachCookie(
                to: URL(string: "https://evil.other-domain.net/v.mp4")!,
                sourcePageURL: "https://www.example.com/watch/1",
                fallbackHost: nil
            ),
            "blocks cookie leakage to third-party domains"
        )
        expect(
            !VideoDownloadURLValidator.shouldAttachCookie(
                to: URL(string: "http://www.example.com/v.mp4")!,
                sourcePageURL: "https://www.example.com/watch/1",
                fallbackHost: nil
            ),
            "blocks HTTPS-to-HTTP cookie downgrade"
        )

        // Deep-link URL strips cookieHeader while pending queue preserves it
        let authReq = VideoDownloadRequest(
            title: "Auth Video",
            downloadURL: "https://www.example.com/private.mp4",
            sourcePageURL: "https://www.example.com/watch/9",
            cookieHeader: "session=secret\r\nInjected: bad"
        )
        let normAuth = authReq.normalized()!
        expectEqual(normAuth.cookieHeader, "session=secret Injected: bad", "sanitizes CR/LF from cookie header")
        let deepURL = VideoDownloadLink.appURL(for: authReq)!
        let parsedFromDeep = VideoDownloadLink.parse(deepURL)!
        expect(parsedFromDeep.cookieHeader == nil, "deep link strips cookieHeader")
        expect(!deepURL.absoluteString.contains("secret"), "deep link URL never contains cookie value")

        // WebPageVideoParser payload normalization & cookie matching
        let rawPayload: [String: Any] = [
            "pageUrl": "https://watch.example.com/v/7",
            "pageTitle": "Parsed Page Title",
            "videos": [
                [
                    "id": "v1",
                    "title": "Parsed Video",
                    "downloadUrl": "https://cdn.example.com/1080.mp4",
                    "audioUrl": "https://cdn.example.com/audio.m4a",
                    "poster": "https://cdn.example.com/thumb.jpg",
                    "format": "MP4",
                    "qualityList": [
                        ["label": "1080p", "downloadUrl": "https://cdn.example.com/1080.mp4", "audioUrl": "https://cdn.example.com/audio.m4a", "format": "MP4"],
                        ["label": "720p", "downloadUrl": "https://cdn.example.com/720.m3u8", "format": "HLS"],
                        ["label": "Bad", "downloadUrl": "javascript:alert(1)", "format": "MP4"],
                    ],
                ],
                [
                    "title": "Blocked",
                    "downloadUrl": "blob:https://watch.example.com/abc",
                ],
            ],
        ]
        let parsedVideos = WebPageVideoParser.parsePayload(
            rawPayload,
            fallbackPageURL: URL(string: "https://watch.example.com/v/7"),
            userAgent: "ParserUA/1.0"
        )
        expectEqual(parsedVideos.count, 1, "filters out non-HTTP blob video")
        expectEqual(parsedVideos[0].qualityList.count, 2, "filters out javascript: quality entry")
        let reqFromParsed = parsedVideos[0].toDownloadRequest(selectedQuality: parsedVideos[0].qualityList[1])
        expectEqual(reqFromParsed.downloadURL, "https://cdn.example.com/720.m3u8", "quality selection overrides URL")
        expect(reqFromParsed.audioURL == nil, "HLS quality clears separate audioURL")

        let cookieDomain = HTTPCookie(properties: [
            .domain: ".example.com",
            .path: "/",
            .name: "sid",
            .value: "xyz",
            .secure: "TRUE",
        ])!
        let cookieOther = HTTPCookie(properties: [
            .domain: "other.net",
            .path: "/",
            .name: "leak",
            .value: "no",
        ])!
        let matchedHeader = WebPageVideoParser.cookieHeader(
            for: URL(string: "https://cdn.example.com/1080.mp4")!,
            from: [cookieDomain, cookieOther]
        )
        expectEqual(matchedHeader, "sid=xyz", "matches secure subdomain cookie and excludes other domains")
        let downgradedHeader = WebPageVideoParser.cookieHeader(
            for: URL(string: "http://cdn.example.com/1080.mp4")!,
            from: [cookieDomain]
        )
        expect(downgradedHeader == nil, "does not emit secure cookie for plaintext HTTP URL")
    }

    // MARK: - 8. MediaDescriptor & VideoEnginePlanner

    private static func testMediaDescriptorAndEnginePlanner() {
        expect(VideoDownloadURLValidator.looksLikeDASHURL("https://cdn.example.com/vod/stream.mpd?sig=1"), "detect .mpd")
        expect(VideoDownloadURLValidator.looksLikeDASHURL("https://cdn.example.com/play?format=mpd"), "detect query format=mpd")
        expect(VideoDownloadURLValidator.looksLikeDirectMediaURL("https://cdn.example.com/vod/stream.mpd"), "mpd is direct media")
        expect(!VideoDownloadURLValidator.looksLikeDASHURL("https://cdn.example.com/clip.mp4"), "mp4 is not DASH")

        expect(VideoEnginePlanner.appleNativeVideoCodecScore("avc1.640028") > VideoEnginePlanner.appleNativeVideoCodecScore("hvc1.1.6.L93"), "H.264 scores highest")
        expect(VideoEnginePlanner.appleNativeVideoCodecScore("hvc1.1.6.L93") > VideoEnginePlanner.appleNativeVideoCodecScore("av01.0.08M.08"), "HEVC scores above AV1")
        expectEqual(VideoEnginePlanner.appleNativeVideoCodecScore("vp09.00.41.08"), 0, "VP9 is non-native")
        expect(VideoEnginePlanner.appleNativeAudioCodecScore("mp4a.40.2") > VideoEnginePlanner.appleNativeAudioCodecScore("opus"), "AAC scores above Opus")

        expectEqual(VideoEnginePlanner.languageMatchScore("en-US", preferred: "en_us"), 3, "exact language match")
        expectEqual(VideoEnginePlanner.languageMatchScore("zh-Hans", preferred: "zh"), 2, "primary subtag match")
        expectEqual(VideoEnginePlanner.languageMatchScore("ja", preferred: "en"), 0, "non-matching language")

        let mpdPlan = VideoEnginePlanner.plan(
            url: URL(string: "https://cdn.example.com/manifest")!,
            contentType: "application/dash+xml",
            preferredAudioLanguage: "ja"
        )
        if case .dash(_, let lang) = mpdPlan {
            expectEqual(lang, "ja", "plan preserves preferred audio language")
        } else {
            fail("expected .dash plan for application/dash+xml")
        }
    }

    // MARK: - 9. MPEG-DASH Manifest Parser (SegmentTemplate, SegmentList, SegmentBase, DRM & XXE)

    private static func testDASHManifestParser() throws {
        expectEqual(DASHDurationParser.parseISO8601("PT1H2M3.5S"), 3723.5, "ISO8601 HMS duration")
        expectEqual(DASHDurationParser.parseISO8601("PT45S"), 45.0, "ISO8601 seconds duration")
        expect(DASHDurationParser.parseISO8601("not-a-duration") == nil, "invalid ISO8601 returns nil")

        let baseURL = URL(string: "https://cdn.example.com/vod/stream.mpd")!
        let timelineMPD = """
        <?xml version="1.0" encoding="UTF-8"?>
        <MPD type="static" mediaPresentationDuration="PT12S">
          <BaseURL>media/</BaseURL>
          <Period duration="PT12S">
            <AdaptationSet mimeType="video/mp4" contentType="video">
              <SegmentTemplate timescale="1000" initialization="$RepresentationID$/init.mp4" media="$RepresentationID$/seg-$Number%04d$.m4s" startNumber="1">
                <SegmentTimeline>
                  <S t="0" d="4000" r="2"/>
                </SegmentTimeline>
              </SegmentTemplate>
              <Representation id="v_av1_4k" codecs="av01.0.12M.08" width="3840" height="2160" bandwidth="8000000"/>
              <Representation id="v_avc_1080" codecs="avc1.640028" width="1920" height="1080" bandwidth="4000000"/>
            </AdaptationSet>
            <AdaptationSet mimeType="audio/mp4" contentType="audio" lang="en">
              <Role value="main"/>
              <SegmentTemplate timescale="1000" duration="4000" startNumber="1" initialization="a_en/init.m4a" media="a_en/seg-$Number$.m4s"/>
              <Representation id="a_en" codecs="mp4a.40.2" bandwidth="128000"/>
            </AdaptationSet>
            <AdaptationSet mimeType="audio/mp4" contentType="audio" lang="ja">
              <SegmentTemplate timescale="1000" duration="4000" startNumber="1" initialization="a_ja/init.m4a" media="a_ja/seg-$Number$.m4s"/>
              <Representation id="a_ja" codecs="mp4a.40.2" bandwidth="192000"/>
            </AdaptationSet>
            <AdaptationSet mimeType="text/vtt" contentType="text" lang="ja">
              <Representation id="sub_ja"><BaseURL>subs/ja.vtt</BaseURL></Representation>
            </AdaptationSet>
          </Period>
        </MPD>
        """
        let manifest = try DASHManifestParser.parse(timelineMPD, baseURL: baseURL)
        expectEqual(manifest.videoRepresentations.count, 2, "parsed 2 DASH video reps")
        expectEqual(manifest.audioRepresentations.count, 2, "parsed 2 DASH audio reps")
        expectEqual(manifest.subtitleRepresentations.count, 1, "parsed 1 DASH subtitle rep")

        let bestVideo = manifest.preferredVideoRepresentation(preferAppleNative: true)
        expectEqual(bestVideo?.id, "v_avc_1080", "Apple-native H.264 1080p preferred over AV1 4K")
        expectEqual(bestVideo?.initializationURL?.absoluteString, "https://cdn.example.com/vod/media/v_avc_1080/init.mp4", "expanded init template")
        expectEqual(bestVideo?.segments.count, 3, "SegmentTimeline r=2 produces 3 segments")
        expectEqual(bestVideo?.segments[0].url.absoluteString, "https://cdn.example.com/vod/media/v_avc_1080/seg-0001.m4s", "zero-padded %04d segment URL")

        let jaAudio = manifest.preferredAudioRepresentation(preferredLanguage: "ja")
        expectEqual(jaAudio?.id, "a_ja", "selects requested Japanese audio track")
        expectEqual(jaAudio?.segments.count, 3, "duration template produces 3 audio segments")

        let defaultAudio = manifest.preferredAudioRepresentation(preferredLanguage: nil)
        expectEqual(defaultAudio?.id, "a_en", "Role=main English audio selected by default")

        let jaSub = manifest.preferredSubtitleRepresentation(preferredLanguage: "ja")
        expectEqual(jaSub?.segments.first?.url.absoluteString, "https://cdn.example.com/vod/media/subs/ja.vtt", "subtitle URL resolved")

        // SegmentList + byteRange test
        let listMPD = """
        <MPD type="static" mediaPresentationDuration="PT8S">
          <Period>
            <AdaptationSet mimeType="video/mp4">
              <Representation id="list1" codecs="avc1.64001F" height="720" bandwidth="1500000">
                <SegmentList timescale="1000" duration="4000">
                  <Initialization sourceURL="init.mp4" range="0-799"/>
                  <SegmentURL media="part1.m4s" mediaRange="800-1599"/>
                  <SegmentURL media="part2.m4s"/>
                </SegmentList>
              </Representation>
            </AdaptationSet>
          </Period>
        </MPD>
        """
        let listManifest = try DASHManifestParser.parse(listMPD, baseURL: baseURL)
        expectEqual(listManifest.videoRepresentations.first?.initializationRange?.httpRangeHeaderValue, "bytes=0-799", "DASH init range parsed")
        expectEqual(listManifest.videoRepresentations.first?.segments.first?.byteRange?.httpRangeHeaderValue, "bytes=800-1599", "DASH segment range parsed")

        // DRM rejection test
        let drmMPD = """
        <MPD type="static" mediaPresentationDuration="PT10S">
          <Period>
            <AdaptationSet mimeType="video/mp4">
              <ContentProtection schemeIdUri="urn:uuid:edef8ba9-79d6-4ace-a3c8-27dcd51d21ed"/>
              <Representation id="v1" codecs="avc1.640028"><BaseURL>enc.mp4</BaseURL></Representation>
            </AdaptationSet>
          </Period>
        </MPD>
        """
        do {
            _ = try DASHManifestParser.parse(drmMPD, baseURL: baseURL)
            fail("DRM-only MPD should throw drmProtected")
        } catch let err as DASHParserError {
            expectEqual(err, .drmProtected, "DRM-only MPD throws .drmProtected")
        }

        // XXE / DOCTYPE rejection test
        let xxeMPD = "<!DOCTYPE mpd [<!ENTITY xxe SYSTEM \"file:///etc/passwd\">]><MPD>&xxe;</MPD>"
        do {
            _ = try DASHManifestParser.parse(xxeMPD, baseURL: baseURL)
            fail("XXE DOCTYPE MPD must be rejected")
        } catch let err as DASHParserError {
            expectEqual(err, .invalidXML, "XXE MPD throws .invalidXML")
        }
    }

    // MARK: - 10. HLS Multi-Audio Language & Subtitle Renditions

    private static func testHLSMultiAudioAndSubtitles() throws {
        let hlsMaster = """
        #EXTM3U
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="English",LANGUAGE="en",DEFAULT=YES,AUTOSELECT=YES,URI="aud_en.m3u8"
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="Japanese",LANGUAGE="ja",DEFAULT=NO,AUTOSELECT=YES,URI="aud_ja.m3u8"
        #EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="English",LANGUAGE="en",DEFAULT=YES,URI="sub_en.m3u8"
        #EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="Chinese",LANGUAGE="zh-Hans",DEFAULT=NO,URI="sub_zh.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=6000000,RESOLUTION=3840x2160,CODECS="av01.0.08M.08,mp4a.40.2",AUDIO="aud",SUBTITLES="subs"
        4k_av1.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=3500000,RESOLUTION=1920x1080,CODECS="avc1.640028,mp4a.40.2",AUDIO="aud",SUBTITLES="subs"
        1080p_h264.m3u8
        """
        let parsed = try M3U8PlaylistParser.parse(hlsMaster, baseURL: URL(string: "https://cdn.example.com/hls/master.m3u8")!)
        guard case .master(let master) = parsed else { fail("expected HLS master playlist") }
        expectEqual(master.subtitleRenditions.count, 2, "parsed 2 HLS subtitle renditions")

        let preferred = master.preferredVariant
        expectEqual(preferred?.uri.lastPathComponent, "1080p_h264.m3u8", "HLS prefers Apple-native H.264 variant over AV1")
        let jaAud = preferred.flatMap { master.preferredAudioRendition(for: $0, preferredLanguage: "ja") }
        expectEqual(jaAud?.uri?.lastPathComponent, "aud_ja.m3u8", "HLS selects requested Japanese audio rendition")
        let zhSub = preferred.flatMap { master.preferredSubtitleRendition(for: $0, preferredLanguage: "zh") }
        expectEqual(zhSub?.uri?.lastPathComponent, "sub_zh.m3u8", "HLS selects requested Chinese subtitle rendition")
    }

    // MARK: - 11. Adaptive Host Concurrency Governor

    private static func testAdaptiveHostConcurrencyGovernor() async throws {
        let gov = VideoHostConcurrencyGovernor()
        expectEqual(await gov.currentLimit(for: "cdn.example.com", defaultMax: 6), 6, "initial limit equals defaultMax")

        await gov.recordRateLimit(host: "cdn.example.com", retryAfterSeconds: 0.05)
        expectEqual(await gov.currentLimit(for: "cdn.example.com", defaultMax: 6), 3, "429 halves limit 6 -> 3")

        await gov.recordRateLimit(host: "cdn.example.com", retryAfterSeconds: 0.05)
        expectEqual(await gov.currentLimit(for: "cdn.example.com", defaultMax: 6), 1, "second 429 halves limit 3 -> 1")

        try await Task.sleep(nanoseconds: 70_000_000)
        try await gov.acquire(host: "cdn.example.com", maxLimit: 6)
        await gov.release(host: "cdn.example.com")

        for _ in 0..<8 {
            await gov.recordSuccess(host: "cdn.example.com")
        }
        expectEqual(await gov.currentLimit(for: "cdn.example.com", defaultMax: 6), 2, "8 consecutive successes recover limit 1 -> 2")
        await gov.reset()
    }

    // MARK: - 12. Pluggable Extractor Registry & Expired-URL Refresher Selection

    private struct MockFailingExtractor: VideoStreamExtracting {
        let id = "mock-fail"
        let priority = 5
        func canHandle(url: URL) -> Bool { true }
        func extract(url: URL, timeoutSeconds: TimeInterval) async throws -> [SniffedWebVideo] {
            throw WebPageVideoParserError.noVideosFound
        }
    }

    private final class MockCountingExtractor: VideoStreamExtracting, @unchecked Sendable {
        let id = "mock-ok"
        let priority = 15
        private let lock = NSLock()
        private var _calls = 0
        var calls: Int { lock.lock(); defer { lock.unlock() }; return _calls }
        private func incrementCalls() {
            lock.lock()
            _calls += 1
            lock.unlock()
        }
        func canHandle(url: URL) -> Bool { true }
        func extract(url: URL, timeoutSeconds: TimeInterval) async throws -> [SniffedWebVideo] {
            incrementCalls()
            return [SniffedWebVideo(
                id: "v1",
                title: "Extracted Clip",
                downloadURL: "https://cdn.example.com/fresh_1080.mp4",
                audioURL: "https://cdn.example.com/fresh_a.m4a",
                format: "MP4",
                qualityList: [
                    SniffedVideoQuality(label: "1080p", downloadURL: "https://cdn.example.com/fresh_1080.mp4", audioURL: "https://cdn.example.com/fresh_a.m4a", format: "MP4"),
                    SniffedVideoQuality(label: "720p", downloadURL: "https://cdn.example.com/fresh_720.mp4", format: "MP4"),
                ]
            )]
        }
    }

    private static func testExtractorRegistryAndURLRefresher() async throws {
        let okExt = MockCountingExtractor()
        let registry = VideoExtractorRegistry(extractors: [MockFailingExtractor(), okExt], cacheTTL: 60)

        let first = try await registry.extract(urlString: "https://watch.example.com/v/99")
        expectEqual(first.count, 1, "registry falls back from failing extractor to next priority")
        expectEqual(okExt.calls, 1, "mock extractor called once")

        let cached = try await registry.extract(urlString: "https://watch.example.com/v/99")
        expectEqual(cached.count, 1, "registry returns cached result")
        expectEqual(okExt.calls, 1, "TTL cache avoided second invocation")

        _ = try await registry.extract(urlString: "https://watch.example.com/v/99", bypassCache: true)
        expectEqual(okExt.calls, 2, "bypassCache forces fresh extraction")

        let staleItem = VideoDownloadItem(
            taskKey: "k1",
            title: "Clip",
            downloadURL: "https://cdn.example.com/old_720.mp4",
            sourcePageURL: "https://watch.example.com/v/99",
            qualityLabel: "720p",
            fileName: "clip.mp4"
        )
        let refreshed = DefaultVideoURLRefresher.selectMatchingCredentials(from: first, for: staleItem)
        expectEqual(refreshed?.downloadURL, "https://cdn.example.com/fresh_720.mp4", "refresher matches exact quality label 720p")
    }

    // MARK: - 13. Cobalt Provider, External Engine Bridge & Background Strategy

    private static func testCobaltExternalBridgeAndBackgroundStrategy() throws {
        expect(CobaltVideoProvider.validatedEndpointURL(from: "https://cobalt.example.com/") != nil, "https Cobalt endpoint accepted")
        expect(CobaltVideoProvider.validatedEndpointURL(from: "http://127.0.0.1:9000/") != nil, "localhost Cobalt endpoint accepted")
        expect(CobaltVideoProvider.validatedEndpointURL(from: "http://insecure.example.com/") == nil, "plaintext remote HTTP Cobalt rejected")
        expect(CobaltVideoProvider.validatedEndpointURL(from: "javascript:alert(1)") == nil, "javascript scheme rejected")

        let pageURL = URL(string: "https://social.example.com/post/42")!
        let tunnelJSON = Data(#"{"status":"tunnel","url":"https://cobalt.example.com/dl/video.mp4","filename":"clip.mp4"}"#.utf8)
        let tunnelOut = CobaltVideoProvider.parseResponse(tunnelJSON, sourcePageURL: pageURL)
        expectEqual(tunnelOut.count, 1, "Cobalt tunnel response parsed")
        expectEqual(tunnelOut[0].downloadURL, "https://cobalt.example.com/dl/video.mp4", "Cobalt tunnel URL extracted")

        let pickerJSON = Data(#"{"status":"picker","picker":[{"type":"photo","url":"https://x/a.jpg"},{"type":"video","url":"https://x/v.mp4","thumb":"https://x/t.jpg"}]}"#.utf8)
        let pickerOut = CobaltVideoProvider.parseResponse(pickerJSON, sourcePageURL: pageURL)
        expectEqual(pickerOut.count, 1, "Cobalt picker skips photos and keeps video")
        expectEqual(pickerOut[0].posterURL, "https://x/t.jpg", "Cobalt picker extracts thumb")

        expectEqual(ExternalDownloadProcessHelper.parseProgressFraction(from: "[download]  42.5% of 100MiB"), 0.425, "yt-dlp progress parsed")
        expect(ExternalDownloadProcessHelper.parseProgressFraction(from: "no percent here") == nil, "non-progress line returns nil")

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wblock-cookie-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cookieFile = ExternalDownloadProcessHelper.writeEphemeralCookieFile(cookieHeader: "sid=secret; theme=dark", host: "example.com", in: dir)
        expect(cookieFile != nil, "ephemeral cookie file created")
        if let cookieFile {
            let perms = (try FileManager.default.attributesOfItem(atPath: cookieFile.path)[.posixPermissions] as? Int) ?? 0
            expectEqual(perms & 0o777, 0o600, "ephemeral cookie file has strict 0600 permissions")
            let contents = try String(contentsOf: cookieFile, encoding: .utf8)
            expect(contents.contains(".example.com\tTRUE\t/\tTRUE\t0\tsid\tsecret"), "Netscape cookie format valid")
        }

        let ytdlpJSON = Data("""
        {
          "id": "yt123",
          "title": "YTDLP Clip",
          "thumbnail": "https://img.example.com/t.jpg",
          "formats": [
            {"url": "https://cdn.example.com/4k_av1.mp4", "vcodec": "av01.0.12M.08", "acodec": "none", "height": 2160, "ext": "mp4", "tbr": 8000.0},
            {"url": "https://cdn.example.com/1080_h264.mp4", "vcodec": "avc1.640028", "acodec": "none", "height": 1080, "ext": "mp4", "tbr": 4000.0},
            {"url": "https://cdn.example.com/audio_opus.webm", "vcodec": "none", "acodec": "opus", "abr": 160.0},
            {"url": "https://cdn.example.com/audio_aac.m4a", "vcodec": "none", "acodec": "mp4a.40.2", "abr": 128.0}
          ]
        }
        """.utf8)
        let ytdlpOut = ExternalVideoExtractor.parseYTDLPJSON(ytdlpJSON, fallbackPageURL: pageURL)
        expectEqual(ytdlpOut.count, 1, "yt-dlp JSON parsed")
        expectEqual(ytdlpOut[0].downloadURL, "https://cdn.example.com/1080_h264.mp4", "yt-dlp prefers Apple-native H.264 over AV1")
        expectEqual(ytdlpOut[0].audioURL, "https://cdn.example.com/audio_aac.m4a", "yt-dlp pairs AAC audio over Opus")

        expect(VideoBackgroundStrategy.shouldUseBackgroundSession(streamKind: .progressive, expectedBytes: 50 * 1024 * 1024, hasSeparateAudio: false, preferBackground: true), "large single MP4 uses background session when opted in")
        expect(!VideoBackgroundStrategy.shouldUseBackgroundSession(streamKind: .dash, expectedBytes: 50 * 1024 * 1024, hasSeparateAudio: false, preferBackground: true), "DASH never routed to system URLSession background")
        expect(!VideoBackgroundStrategy.shouldUseBackgroundSession(streamKind: .progressive, expectedBytes: 50 * 1024 * 1024, hasSeparateAudio: false, preferBackground: false), "background disabled when preferBackground=false")
    }

    // MARK: - 14. WebVTT Subtitle Parser & Active Cue Lookup

    private static func testWebVTTSubtitleParser() {
        let vtt = """
        WEBVTT

        1
        00:00:01.000 --> 00:00:03.500 align:center
        <v Speaker>Hello <b>World</b> &amp; Friends!</v>

        00:05.000 --> 00:07.250
        Second Cue Line 1
        Second Cue Line 2
        """
        let cues = WebVTTSubtitleParser.parse(vtt)
        expectEqual(cues.count, 2, "parsed 2 WebVTT cues")
        expectEqual(cues[0].text, "Hello World & Friends!", "strips VTT tags and decodes entities")
        expectEqual(WebVTTSubtitleParser.activeCueText(in: cues, at: 0.5), nil, "no cue before start")
        expectEqual(WebVTTSubtitleParser.activeCueText(in: cues, at: 2.0), "Hello World & Friends!", "finds first active cue")
        expectEqual(WebVTTSubtitleParser.activeCueText(in: cues, at: 4.0), nil, "no cue in gap")
        expectEqual(WebVTTSubtitleParser.activeCueText(in: cues, at: 6.0), "Second Cue Line 1\nSecond Cue Line 2", "finds second multiline cue")

        // Verify standalone VideoPlaybackMedia + Download->Playback bridge + Sniffer prefs isolation.
        let localVideo = URL(fileURLWithPath: "/tmp/demo.mp4")
        let localSub = URL(fileURLWithPath: "/tmp/demo.vtt")
        let media = VideoPlaybackMedia(title: "Standalone Clip", subtitle: "local", videoURL: localVideo, subtitleURL: localSub, initialPlaybackRate: 9.0)
        expectEqual(media.initialPlaybackRate, VideoPlaybackRatePolicy.maxRate, "playback rate clamped safely")
        expect(media.isLocalFile, "file URL detected as local media")
        expectEqual(VideoPlaybackRatePolicy.formatted(1.25), "1.25×", "rate formatted cleanly")
        expectEqual(VideoPlaybackRatePolicy.formatted(2.0), "2×", "integer rate formatted cleanly")

        let dlItem = VideoDownloadItem(
            taskKey: "bridge-key",
            title: "Bridged Video",
            downloadURL: "https://cdn.example.com/bridged.mp4",
            sourceHost: "cdn.example.com",
            fileName: "bridged.mp4",
            subtitleFileName: "bridged.vtt"
        )
        let bridgedMedia = dlItem.makePlaybackMedia(fileURL: localVideo, subtitleURL: localSub)
        expectEqual(bridgedMedia.title, "Bridged Video", "bridge maps download title to playback media")
        expectEqual(bridgedMedia.subtitle, "cdn.example.com", "bridge maps host to playback subtitle")
        expectEqual(bridgedMedia.subtitleURL, localSub, "bridge preserves sidecar subtitle URL")

        let testSuite = "wblock.test.sniffer.\(UUID().uuidString)"
        VideoSnifferPreferences.setSnifferEnabled(false, groupIdentifier: testSuite)
        expectEqual(VideoSnifferPreferences.isSnifferEnabled(groupIdentifier: testSuite), false, "VideoSnifferPreferences persists sniffer toggle")
        VideoSnifferPreferences.setCobaltEnabled(true, groupIdentifier: testSuite)
        VideoSnifferPreferences.setCobaltEndpointURL("https://cobalt.example.com/", groupIdentifier: testSuite)
        expectEqual(VideoSnifferPreferences.isCobaltEnabled(groupIdentifier: testSuite), true, "VideoSnifferPreferences persists Cobalt toggle")
        expectEqual(VideoSnifferPreferences.cobaltEndpointURL(groupIdentifier: testSuite), "https://cobalt.example.com/", "VideoSnifferPreferences persists Cobalt endpoint")
        UserDefaults(suiteName: testSuite)?.removePersistentDomain(forName: testSuite)
    }
}
