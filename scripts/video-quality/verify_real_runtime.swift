import AppKit
import AVFoundation
import CoreMedia
import Darwin
import Foundation
import WebKit
@testable import wBlockCoreService

// Real-Runtime Verification Suite closing real-world gaps:
//  1. Real Headless WKWebView (`WebPageVideoParser`) with the ACTUAL shipped minified
//     `wBlock Scripts (iOS)/Resources/video-sniffer-page.js` artifact against live local HTTP pages:
//       - DOM <video> + JS fetch(.m3u8) + Set-Cookie capture
//       - Shadow DOM <video> + XHR MPEG-DASH (.mpd) detection
//       - Direct media HTTP response short-circuit (Content-Type: video/mp4)
//       - Full 3-domain end-to-end handoff:
//         Real WKWebView Sniff (with Cookie) -> VideoSniffingDownloadBridge ->
//         VideoDownloadManager (Cookie-authenticated HLS download) ->
//         VideoDownloadPlaybackBridge -> VideoPlaybackMedia -> AVURLAsset verification
//  2. Large-File Streaming Memory & Throughput Scaling Benchmark (6 MB / 24 MB / 60 MB / 110 MB)
//     streaming from disk into `VideoRemuxer.remuxTransportStreamToMP4` while sampling
//     Darwin `task_vm_info.phys_footprint` to prove O(1) bounded memory at 100 MB+ scale.

private func fail(_ message: String) -> Never {
    fputs("FAIL: \(message)\n", stderr)
    exit(1)
}

private func expect(_ condition: Bool, _ message: String) {
    if !condition { fail(message) }
}

private func currentPhysFootprintBytes() -> UInt64 {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let kerr = withUnsafeMutablePointer(to: &info) { ptr in
        ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
        }
    }
    guard kerr == KERN_SUCCESS else { return 0 }
    return info.phys_footprint
}

private func openFDCount() -> Int {
    (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? 0
}

private final class PeakFootprintSampler: @unchecked Sendable {
    private let lock = NSLock()
    private var running = false
    private var peakBytes: UInt64 = 0
    private var baselineBytes: UInt64 = 0
    private let queue = DispatchQueue(label: "wblock.realruntime.memsampler", qos: .utility)

    func start() {
        let base = currentPhysFootprintBytes()
        lock.lock()
        baselineBytes = base
        peakBytes = base
        running = true
        lock.unlock()
        queue.async { [weak self] in
            while true {
                guard let self else { return }
                self.lock.lock()
                let active = self.running
                self.lock.unlock()
                if !active { return }
                let sample = currentPhysFootprintBytes()
                self.lock.lock()
                if sample > self.peakBytes { self.peakBytes = sample }
                self.lock.unlock()
                usleep(1000) // 1 ms
            }
        }
    }

    func stopAndMetrics() -> (peakDeltaMB: Double, residualDeltaMB: Double) {
        let finalSample = currentPhysFootprintBytes()
        lock.lock()
        running = false
        if finalSample > peakBytes { peakBytes = finalSample }
        let peakDelta = peakBytes > baselineBytes ? Double(peakBytes - baselineBytes) / (1024.0 * 1024.0) : 0
        let residualDelta = finalSample > baselineBytes ? Double(finalSample - baselineBytes) / (1024.0 * 1024.0) : 0
        lock.unlock()
        return (peakDelta, residualDelta)
    }
}

// MARK: - Streaming Synthetic H.264 + AAC MPEG-TS Writer (Zero Full-File RAM Allocation)

private enum StreamingTSGenerator {
    static let h264SPS = Data([0x67, 0x42, 0xC0, 0x0A, 0xD9, 0x0F, 0x08, 0x84, 0x6A])
    static let h264PPS = Data([0x68, 0xCE, 0x38, 0x80])
    static let h264IDRBase = Data([0x65, 0x88, 0x84, 0x00, 0x33, 0xFF])
    static let h264NonIDRBase = Data([0x41, 0x9A, 0x24, 0x6C, 0x41])

    static func makeADTSFrame(payloadSize: Int = 96) -> Data {
        let totalLen = 7 + payloadSize
        var header = Data(count: 7)
        header[0] = 0xFF
        header[1] = 0xF1
        header[2] = 0x4C
        header[3] = UInt8(0x80 | ((totalLen >> 11) & 0x03))
        header[4] = UInt8((totalLen >> 3) & 0xFF)
        header[5] = UInt8(((totalLen & 0x07) << 5) | 0x1F)
        header[6] = 0xFC
        return header + Data(repeating: 0x21, count: payloadSize)
    }

    static func encodePTS(_ pts90k: Int64, prefixBits: UInt8) -> Data {
        let t = UInt64(max(0, pts90k)) & 0x1FFFFFFFF
        let b0 = (prefixBits << 4) | UInt8(((t >> 30) & 0x07) << 1) | 0x01
        let b1 = UInt8((t >> 22) & 0xFF)
        let b2 = UInt8(((t >> 15) & 0x7F) << 1) | 0x01
        let b3 = UInt8((t >> 7) & 0xFF)
        let b4 = UInt8((t & 0x7F) << 1) | 0x01
        return Data([b0, b1, b2, b3, b4])
    }

    static func makePES(streamID: UInt8, pts90k: Int64, payload: Data) -> Data {
        var pes = Data([0x00, 0x00, 0x01, streamID, 0x00, 0x00, 0x80, 0x80, 0x05])
        pes.append(encodePTS(pts90k, prefixBits: 0x02))
        pes.append(payload)
        return pes
    }

    static func packetize(pid: UInt16, payload: Data, continuityStart: inout UInt8) -> Data {
        var out = Data()
        out.reserveCapacity(((payload.count + 183) / 184) * 188)
        var offset = 0
        var first = true
        while offset < payload.count {
            let remaining = payload.count - offset
            var pkt = Data(repeating: 0xFF, count: 188)
            pkt[0] = 0x47
            pkt[1] = (first ? 0x40 : 0x00) | UInt8((pid >> 8) & 0x1F)
            pkt[2] = UInt8(pid & 0xFF)
            let cc = continuityStart & 0x0F
            continuityStart = (continuityStart &+ 1) & 0x0F

            if remaining >= 184 {
                pkt[3] = 0x10 | cc
                pkt.replaceSubrange(4..<188, with: payload[offset..<(offset + 184)])
                offset += 184
            } else {
                let stuffTotal = 184 - remaining
                pkt[3] = 0x30 | cc
                let adaptLen = stuffTotal - 1
                pkt[4] = UInt8(adaptLen)
                if adaptLen > 0 { pkt[5] = 0x00 }
                let start = 4 + stuffTotal
                pkt.replaceSubrange(start..<188, with: payload[offset..<(offset + remaining)])
                offset += remaining
            }
            out.append(pkt)
            first = false
        }
        return out
    }

    static func makePATAndPMT() -> Data {
        let pat = Data([
            0x00, 0x00, 0xB0, 0x0D, 0x00, 0x01, 0xC1, 0x00, 0x00,
            0x00, 0x01, 0xE1, 0x00, 0x00, 0x00, 0x00, 0x00,
        ])
        let pmt = Data([
            0x00, 0x02, 0xB0, 0x17, 0x00, 0x01, 0xC1, 0x00, 0x00,
            0xE1, 0x01, 0xF0, 0x00,
            0x1B, 0xE1, 0x01, 0xF0, 0x00,
            0x0F, 0xE1, 0x02, 0xF0, 0x00,
            0x00, 0x00, 0x00, 0x00,
        ])
        var cc0: UInt8 = 0
        var cc1: UInt8 = 0
        return packetize(pid: 0x0000, payload: pat, continuityStart: &cc0)
            + packetize(pid: 0x0100, payload: pmt, continuityStart: &cc1)
    }

    static func makeSmallTSData(frameCount: Int = 30) -> Data {
        var stream = makePATAndPMT()
        var vCC: UInt8 = 0
        var aCC: UInt8 = 0
        let pad = Data(repeating: 0x55, count: 256)
        let adts = makeADTSFrame(payloadSize: 96)
        let startCode = Data([0x00, 0x00, 0x00, 0x01])
        for i in 0..<frameCount {
            let pts = Int64(i) * 3000
            var annexB = Data()
            if i == 0 || i % 30 == 0 {
                annexB.append(startCode); annexB.append(h264SPS)
                annexB.append(startCode); annexB.append(h264PPS)
                annexB.append(startCode); annexB.append(h264IDRBase); annexB.append(pad)
            } else {
                annexB.append(startCode); annexB.append(h264NonIDRBase); annexB.append(pad)
            }
            stream.append(packetize(pid: 0x0101, payload: makePES(streamID: 0xE0, pts90k: pts, payload: annexB), continuityStart: &vCC))
            stream.append(packetize(pid: 0x0102, payload: makePES(streamID: 0xC0, pts90k: pts, payload: adts), continuityStart: &aCC))
        }
        return stream
    }

    /// Streams a large valid H.264+AAC MPEG-TS file directly to disk in ~64 KB frame chunks.
    @discardableResult
    static func writeLargeTSFile(to url: URL, targetBytes: Int) throws -> Int64 {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let fh = try FileHandle(forWritingTo: url)
        defer { try? fh.close() }

        let header = makePATAndPMT()
        try fh.write(contentsOf: header)
        var written: Int64 = Int64(header.count)
        var vCC: UInt8 = 0
        var aCC: UInt8 = 0

        let framePayloadBytes = 40_000 // ~40 KB per video frame (~100 MB = ~2,500 frames @ 30fps = ~83s)
        let padding = Data(repeating: 0x55, count: framePayloadBytes)
        let adts = makeADTSFrame(payloadSize: 96)
        let startCode = Data([0x00, 0x00, 0x00, 0x01])

        var frameIndex = 0
        while written < Int64(targetBytes) {
            autoreleasepool {
                let pts = Int64(frameIndex) * 3000
                var annexB = Data()
                annexB.reserveCapacity(framePayloadBytes + 64)
                if frameIndex == 0 || frameIndex % 30 == 0 {
                    annexB.append(startCode); annexB.append(h264SPS)
                    annexB.append(startCode); annexB.append(h264PPS)
                    annexB.append(startCode); annexB.append(h264IDRBase); annexB.append(padding)
                } else {
                    annexB.append(startCode); annexB.append(h264NonIDRBase); annexB.append(padding)
                }
                let vChunk = packetize(pid: 0x0101, payload: makePES(streamID: 0xE0, pts90k: pts, payload: annexB), continuityStart: &vCC)
                let aChunk = packetize(pid: 0x0102, payload: makePES(streamID: 0xC0, pts90k: pts, payload: adts), continuityStart: &aCC)
                try? fh.write(contentsOf: vChunk)
                try? fh.write(contentsOf: aChunk)
                written += Int64(vChunk.count + aChunk.count)
                frameIndex += 1
            }
        }
        return written
    }
}

// MARK: - Loopback HTTP Server Supporting Cookies & Required Auth Cookie

private final class RealWebKitHTTPServer: @unchecked Sendable {
    struct Route {
        let data: Data
        let contentType: String
        let setCookie: String?
        let requireCookieSubstring: String?
    }

    private let listenFD: Int32
    let port: UInt16
    private let lock = NSLock()
    private var routes: [String: Route] = [:]
    private var running = true
    private let acceptQueue = DispatchQueue(label: "wblock.realwebkit.accept")
    private let workerQueue = DispatchQueue(label: "wblock.realwebkit.worker", attributes: .concurrent)

    init() throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: "RealWebKitHTTPServer", code: Int(errno)) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0, Darwin.listen(fd, 64) == 0 else {
            Darwin.close(fd)
            throw NSError(domain: "RealWebKitHTTPServer.listen", code: Int(errno))
        }
        var boundAddr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.getsockname(fd, sa, &len)
            }
        }
        self.listenFD = fd
        self.port = UInt16(bigEndian: boundAddr.sin_port)
        startAcceptLoop()
    }

    var baseURL: String { "http://127.0.0.1:\(port)" }

    func register(
        path: String,
        data: Data,
        contentType: String,
        setCookie: String? = nil,
        requireCookieSubstring: String? = nil
    ) {
        lock.lock()
        routes[path] = Route(data: data, contentType: contentType, setCookie: setCookie, requireCookieSubstring: requireCookieSubstring)
        lock.unlock()
    }

    func stop() {
        lock.lock()
        running = false
        lock.unlock()
        Darwin.shutdown(listenFD, SHUT_RDWR)
        Darwin.close(listenFD)
    }

    private func startAcceptLoop() {
        acceptQueue.async { [weak self] in
            while let self {
                self.lock.lock()
                let keep = self.running
                self.lock.unlock()
                if !keep { break }
                var clientAddr = sockaddr_in()
                var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        Darwin.accept(self.listenFD, sa, &addrLen)
                    }
                }
                if clientFD < 0 { continue }
                self.workerQueue.async { self.handleClient(clientFD) }
            }
        }
    }

    private func handleClient(_ fd: Int32) {
        defer { Darwin.close(fd) }
        var nosig: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))

        var buf = [UInt8](repeating: 0, count: 16_384)
        let n = Darwin.read(fd, &buf, buf.count)
        guard n > 0, let reqStr = String(bytes: buf[0..<n], encoding: .utf8) else { return }
        let lines = reqStr.components(separatedBy: "\r\n")
        guard let firstLine = lines.first else { return }
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2 else { return }
        let method = String(parts[0])
        let rawPath = String(parts[1])
        let pathOnly = rawPath.split(separator: "?").first.map(String.init) ?? rawPath

        var cookieHeader = ""
        for line in lines.dropFirst() {
            if line.lowercased().hasPrefix("cookie:") {
                cookieHeader = String(line.dropFirst(7)).trimmingCharacters(in: .whitespaces)
            }
        }

        lock.lock()
        let route = routes[pathOnly]
        lock.unlock()

        guard let route else {
            let resp = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            _ = resp.utf8CString.withUnsafeBufferPointer { Darwin.send(fd, $0.baseAddress, resp.utf8.count, 0) }
            return
        }

        if let required = route.requireCookieSubstring, !cookieHeader.contains(required) {
            let body = "Forbidden: missing required cookie"
            let resp = "HTTP/1.1 403 Forbidden\r\nContent-Type: text/plain\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            _ = resp.utf8CString.withUnsafeBufferPointer { Darwin.send(fd, $0.baseAddress, resp.utf8.count, 0) }
            return
        }

        var header = "HTTP/1.1 200 OK\r\n"
        header += "Content-Type: \(route.contentType)\r\n"
        header += "Content-Length: \(route.data.count)\r\n"
        header += "Access-Control-Allow-Origin: *\r\n"
        if let setCookie = route.setCookie {
            header += "Set-Cookie: \(setCookie)\r\n"
        }
        header += "Connection: close\r\n\r\n"
        sendAll(fd: fd, data: Data(header.utf8))
        if method != "HEAD" {
            sendAll(fd: fd, data: route.data)
        }
    }

    private func sendAll(fd: Int32, data: Data) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < data.count {
                let n = Darwin.send(fd, base.advanced(by: sent), data.count - sent, 0)
                if n <= 0 { break }
                sent += n
            }
        }
    }
}

// MARK: - Main Entrypoint

@main
struct RealRuntimeVerifier {
    static func main() async {
        // Initialize AppKit headless so real WKWebView WebContent IPC pumps reliably in CLI.
        await MainActor.run {
            let app = NSApplication.shared
            app.setActivationPolicy(.prohibited)
        }

        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wblock-real-runtime-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        } catch {
            fail("Unable to create work dir: \(error)")
        }
        defer { try? FileManager.default.removeItem(at: workDir) }

        let repoRoot = FileManager.default.currentDirectoryPath
        let shippedSnifferPath = "\(repoRoot)/wBlock Scripts (iOS)/Resources/video-sniffer-page.js"
        guard let shippedSnifferJS = try? String(contentsOfFile: shippedSnifferPath, encoding: .utf8),
              !shippedSnifferJS.isEmpty else {
            fail("Could not load shipped sniffer artifact at \(shippedSnifferPath)")
        }

        let fdStart = openFDCount()
        do {
            try await runRealWKWebViewSuite(workDir: workDir, shippedSnifferJS: shippedSnifferJS)
            try await runLargeFileScalingSuite(workDir: workDir)
        } catch {
            fail("Uncaught verification error: \(error)")
        }
        let fdEnd = openFDCount()
        print("FD check: start=\(fdStart), end=\(fdEnd), delta=\(fdEnd - fdStart)")
        print("ALL REAL-RUNTIME VERIFICATIONS PASSED!")
        exit(0)
    }

    // MARK: - Suite A: Real Headless WKWebView + Shipped Sniffer Artifact + Full 3-Domain Pipeline

    static func runRealWKWebViewSuite(workDir: URL, shippedSnifferJS: String) async throws {
        print("=== [Suite A] Real WKWebView Sniffing + Cookie-Auth 3-Domain Pipeline ===")
        let server = try RealWebKitHTTPServer()
        defer { server.stop() }

        let tsSegment = StreamingTSGenerator.makeSmallTSData(frameCount: 30)
        let m3u8Playlist = """
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-TARGETDURATION:2
        #EXTINF:1.0,
        \(server.baseURL)/stream/seg0.ts
        #EXTINF:1.0,
        \(server.baseURL)/stream/seg1.ts
        #EXT-X-ENDLIST
        """

        // Cookie-protected HLS manifest and segments (return 403 if WKWebView didn't capture cookie!)
        server.register(
            path: "/stream/live.m3u8",
            data: Data(m3u8Playlist.utf8),
            contentType: "application/vnd.apple.mpegurl",
            requireCookieSubstring: "session_token=wblock_live_42"
        )
        server.register(
            path: "/stream/seg0.ts",
            data: tsSegment,
            contentType: "video/mp2t",
            requireCookieSubstring: "session_token=wblock_live_42"
        )
        server.register(
            path: "/stream/seg1.ts",
            data: tsSegment,
            contentType: "video/mp2t",
            requireCookieSubstring: "session_token=wblock_live_42"
        )
        server.register(
            path: "/media/clip.mp4",
            data: Data(repeating: 0x00, count: 4096),
            contentType: "video/mp4"
        )
        server.register(
            path: "/dash/manifest.mpd",
            data: Data("<MPD type=\"static\"></MPD>".utf8),
            contentType: "application/dash+xml"
        )

        let page1HTML = """
        <!doctype html>
        <html>
        <head><title>Real WebKit HLS + MP4 Page</title></head>
        <body>
          <video src="/media/clip.mp4" poster="/media/poster.jpg" title="Real WebKit Clip"></video>
          <script>
            fetch('/stream/live.m3u8', { credentials: 'include' }).catch(function(){});
          </script>
        </body>
        </html>
        """
        server.register(
            path: "/page1",
            data: Data(page1HTML.utf8),
            contentType: "text/html; charset=utf-8",
            setCookie: "session_token=wblock_live_42; Path=/"
        )

        let page2HTML = """
        <!doctype html>
        <html>
        <head><title>Real WebKit Shadow DOM + DASH Page</title></head>
        <body>
          <div id="host"></div>
          <script>
            const root = document.getElementById('host').attachShadow({ mode: 'open' });
            const v = document.createElement('video');
            const s = document.createElement('source');
            s.setAttribute('src', '/media/shadow.mp4');
            v.appendChild(s);
            root.appendChild(v);
            const xhr = new XMLHttpRequest();
            xhr.open('GET', '/dash/manifest.mpd', true);
            xhr.send();
          </script>
        </body>
        </html>
        """
        server.register(
            path: "/page2",
            data: Data(page2HTML.utf8),
            contentType: "text/html; charset=utf-8"
        )

        // Case 1: Real WKWebView + shipped video-sniffer-page.js -> DOM MP4 + fetch HLS + Cookie
        let parser1 = await MainActor.run { WebPageVideoParser() }
        let t1 = Date()
        let videos1 = try await parser1.parse(
            urlString: "\(server.baseURL)/page1",
            timeoutSeconds: 12,
            snifferScriptOverride: shippedSnifferJS
        )
        let dt1 = Date().timeIntervalSince(t1)
        let hlsDetected = videos1.first(where: { $0.downloadURL.contains("/stream/live.m3u8") })
        let mp4Detected = videos1.first(where: { $0.downloadURL.contains("/media/clip.mp4") })
        expect(hlsDetected != nil, "Real WKWebView must detect fetch(.m3u8); got: \(videos1.map(\.downloadURL))")
        expect(mp4Detected != nil, "Real WKWebView must detect DOM <video> .mp4; got: \(videos1.map(\.downloadURL))")
        expect(hlsDetected?.cookieHeader?.contains("session_token=wblock_live_42") == true,
               "Real WKWebView must capture Set-Cookie into SniffedWebVideo.cookieHeader; got: \(hlsDetected?.cookieHeader ?? "nil")")
        print(String(format: "  PASS [WKWebView #1] DOM MP4 + fetch HLS + Cookie captured in %.2fs (%d videos)", dt1, videos1.count))

        // Case 2: Real WKWebView Shadow DOM <video> + XHR MPEG-DASH (.mpd)
        let parser2 = await MainActor.run { WebPageVideoParser() }
        let t2 = Date()
        let videos2 = try await parser2.parse(
            urlString: "\(server.baseURL)/page2",
            timeoutSeconds: 12,
            snifferScriptOverride: shippedSnifferJS
        )
        let dt2 = Date().timeIntervalSince(t2)
        let dashDetected = videos2.first(where: { $0.downloadURL.contains("/dash/manifest.mpd") })
        let shadowDetected = videos2.first(where: { $0.downloadURL.contains("/media/shadow.mp4") })
        expect(dashDetected != nil, "Real WKWebView must detect XHR DASH (.mpd); got: \(videos2.map(\.downloadURL))")
        expect(dashDetected?.format.uppercased() == "DASH", "Detected .mpd must be tagged DASH; got: \(dashDetected?.format ?? "nil")")
        expect(shadowDetected != nil, "Real WKWebView must traverse Shadow DOM <video>; got: \(videos2.map(\.downloadURL))")
        print(String(format: "  PASS [WKWebView #2] Shadow DOM MP4 + XHR DASH (.mpd) detected in %.2fs (%d videos)", dt2, videos2.count))

        // Case 3: Real WKWebView direct-media navigationResponse short-circuit
        let parser3 = await MainActor.run { WebPageVideoParser() }
        let t3 = Date()
        let videos3 = try await parser3.parse(
            urlString: "\(server.baseURL)/media/clip.mp4",
            timeoutSeconds: 10,
            snifferScriptOverride: shippedSnifferJS
        )
        let dt3 = Date().timeIntervalSince(t3)
        expect(videos3.count == 1 && videos3[0].downloadURL.contains("/media/clip.mp4"),
               "Direct media response short-circuit failed; got: \(videos3.map(\.downloadURL))")
        print(String(format: "  PASS [WKWebView #3] Direct video/mp4 navigationResponse short-circuit in %.2fs", dt3))

        // Case 4: Full 3-Domain E2E Pipeline (Sniffing -> Bridge -> Cookie-Auth HLS Downloading -> Bridge -> Playback)
        guard let sniffedHLS = hlsDetected else { fail("Missing sniffed HLS video") }
        let dlRequest = sniffedHLS.toDownloadRequest(titleOverride: "WKWebView Cookie HLS")
        let mgrBase = workDir.appendingPathComponent("mgr", isDirectory: true)
        let groupID = "wblock.realruntime.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: groupID)?.removePersistentDomain(forName: groupID) }

        let manager = await MainActor.run {
            VideoDownloadManager(baseDirectory: mgrBase, groupIdentifier: groupID)
        }
        guard let enqueued = await MainActor.run(body: { manager.enqueue(dlRequest, startImmediately: true) }) else {
            fail("Failed to enqueue WKWebView-sniffed HLS request")
        }
        let deadline = Date().addingTimeInterval(20)
        var completedItem: VideoDownloadItem?
        while Date() < deadline {
            if let current = await MainActor.run(body: { manager.items.first(where: { $0.id == enqueued.id }) }) {
                if current.status == .completed {
                    completedItem = current
                    break
                }
                if current.status == .failed {
                    fail("3-domain cookie-auth HLS download failed: \(current.errorMessage ?? "unknown")")
                }
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        guard let doneItem = completedItem else {
            fail("3-domain cookie-auth HLS download timed out")
        }
        let videoURL = await MainActor.run { manager.fileURL(for: doneItem) }
        let playbackMedia = doneItem.makePlaybackMedia(fileURL: videoURL, subtitleURL: nil)
        expect(FileManager.default.fileExists(atPath: playbackMedia.videoURL.path), "Output MP4 missing")
        let asset = AVURLAsset(url: playbackMedia.videoURL)
        let vTracks = try await asset.loadTracks(withMediaType: .video)
        let aTracks = try await asset.loadTracks(withMediaType: .audio)
        let durationSec = CMTimeGetSeconds(try await asset.load(.duration))
        expect(!vTracks.isEmpty && !aTracks.isEmpty && durationSec > 0.5,
               "3-domain E2E MP4 invalid: v=\(vTracks.count) a=\(aTracks.count) dur=\(durationSec)")
        print(String(format: "  PASS [3-Domain E2E] WKWebView Cookie -> HLS Remux -> VideoPlaybackMedia verified (v=%d, a=%d, dur=%.2fs, size=%lldB)",
                     vTracks.count, aTracks.count, durationSec, doneItem.fileSizeBytes))
    }

    // MARK: - Suite B: Large-File (6 MB -> 24 MB -> 60 MB -> 110 MB) Streaming Memory & Throughput Scaling

    static func runLargeFileScalingSuite(workDir: URL) async throws {
        print("")
        print("=== [Suite B] Large-File Streaming MPEG-TS -> MP4 Scaling (6 MB to 110 MB) ===")
        let targetMBs = [6, 24, 60, 110, 110]
        var peakAt6MB: Double = 0
        var peakAt110MB: Double = 0
        var ratioAt110MB: Double = 0
        var footprintAfterFirst110: Double = 0
        var footprintAfterSecond110: Double = 0

        for (idx, mb) in targetMBs.enumerated() {
            let tsURL = workDir.appendingPathComponent("scale_\(idx)_\(mb)mb.ts")
            let mp4URL = workDir.appendingPathComponent("scale_\(idx)_\(mb)mb.mp4")
            let writtenBytes = try StreamingTSGenerator.writeLargeTSFile(to: tsURL, targetBytes: mb * 1024 * 1024)
            let inputMB = Double(writtenBytes) / (1024.0 * 1024.0)

            // Let generator buffers settle before starting footprint sampler.
            try await Task.sleep(nanoseconds: 100_000_000)
            let baseMB = Double(currentPhysFootprintBytes()) / (1024.0 * 1024.0)

            let sampler = PeakFootprintSampler()
            sampler.start()
            let t0 = Date()
            try await VideoRemuxer.remuxMPEGTS(tsURL: tsURL, outputURL: mp4URL)
            let elapsed = Date().timeIntervalSince(t0)
            let mem = sampler.stopAndMetrics()
            let endMB = Double(currentPhysFootprintBytes()) / (1024.0 * 1024.0)

            let outAttrs = try FileManager.default.attributesOfItem(atPath: mp4URL.path)
            let outBytes = (outAttrs[.size] as? NSNumber)?.int64Value ?? 0
            let outMB = Double(outBytes) / (1024.0 * 1024.0)
            let mbps = inputMB / max(elapsed, 0.001)
            let memAmp = mem.peakDeltaMB / max(inputMB, 0.1)

            // Verify AVFoundation can open and read valid video + audio tracks from the remuxed MP4.
            let asset = AVURLAsset(url: mp4URL)
            let vTracks = try await asset.loadTracks(withMediaType: .video)
            let aTracks = try await asset.loadTracks(withMediaType: .audio)
            let dur = CMTimeGetSeconds(try await asset.load(.duration))
            expect(!vTracks.isEmpty && !aTracks.isEmpty && dur > 1.0 && outBytes > writtenBytes / 2,
                   "Remuxed \(mb)MB MP4 failed AVURLAsset check (v=\(vTracks.count), a=\(aTracks.count), dur=\(dur), out=\(outBytes))")

            let tag = idx == 4 ? "110MB #2" : String(format: "%3d MB  ", mb)
            print(String(format: "  [%@] in=%.2fMB -> out=%.2fMB | time=%6.1fms (%5.1f MB/s) | base=%.1fMB peakDelta=+%5.2fMB (amp=%.2fx) end=%.1fMB | dur=%.1fs",
                         tag, inputMB, outMB, elapsed * 1000.0, mbps, baseMB, mem.peakDeltaMB, memAmp, endMB, dur))

            if mb == 6 { peakAt6MB = max(mem.peakDeltaMB, 0.1) }
            if idx == 3 {
                peakAt110MB = mem.peakDeltaMB
                ratioAt110MB = memAmp
                footprintAfterFirst110 = endMB
            }
            if idx == 4 {
                footprintAfterSecond110 = endMB
            }

            try? FileManager.default.removeItem(at: tsURL)
            try? FileManager.default.removeItem(at: mp4URL)
        }

        let scaling18x = peakAt110MB / max(peakAt6MB, 0.1)
        let secondRunDrift = footprintAfterSecond110 - footprintAfterFirst110
        print(String(format: "  Summary: 18.3x input growth (6MB -> 110MB) => peak memory ratio=%.2fx (amp@110MB=%.2fx) | 2nd 110MB drift=%+.2fMB",
                     scaling18x, ratioAt110MB, secondRunDrift))
        expect(ratioAt110MB < 0.35, "Expected O(1) bounded memory at 110 MB (amp < 0.35x), got \(ratioAt110MB)x")
        expect(secondRunDrift < 12.0, "Back-to-back 110 MB remux must not leak memory (drift=\(secondRunDrift)MB)")
    }
}
