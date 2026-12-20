//
//  WebPageVideoParser.swift
//  wBlockCoreService
//
//  Headless WKWebView webpage video parser (inspired by Stay's VideoParser).
//  Loads a user-supplied webpage URL in an isolated non-persistent WKWebView,
//  injects wBlock's video sniffer across all frames, and returns detected video
//  streams with quality variants, metadata, and matching session cookies.
//

import Foundation
import WebKit

@MainActor
public final class WebPageVideoParser: NSObject {
    private static let messageHandlerName = "wblockVideoParser"

    #if os(iOS)
    private static let defaultParserUserAgent =
        "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
    #else
    private static let defaultParserUserAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"
    #endif

    private var webView: WKWebView?
    private var continuation: CheckedContinuation<[SniffedWebVideo], Error>?
    private var collectedByURL: [String: SniffedWebVideo] = [:]
    private var orderedURLs: [String] = []
    private var targetPageURL: URL?
    private var timeoutTask: Task<Void, Never>?
    private var settleTask: Task<Void, Never>?
    private var pageDidFinishLoading = false
    private var isCancelled = false
    private var activeGeneration: UInt64 = 0
    private var onUpdate: (([SniffedWebVideo]) -> Void)?

    public override init() {
        super.init()
    }

    public func parse(
        urlString: String,
        timeoutSeconds: TimeInterval = 15,
        snifferScriptOverride: String? = nil,
        onUpdate: (([SniffedWebVideo]) -> Void)? = nil
    ) async throws -> [SniffedWebVideo] {
        guard let url = VideoURLValidator.validatedHTTPURL(from: urlString) else {
            throw WebPageVideoParserError.invalidURL
        }
        cancel()

        self.targetPageURL = url
        self.onUpdate = onUpdate
        self.pageDidFinishLoading = false
        self.isCancelled = false
        self.activeGeneration &+= 1
        self.collectedByURL.removeAll()
        self.orderedURLs.removeAll()

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.mediaTypesRequiringUserActionForPlayback = []
        #if os(iOS)
        config.allowsInlineMediaPlayback = true
        #endif

        let ucc = WKUserContentController()
        let proxy = WeakScriptMessageProxy(delegate: self)
        ucc.add(proxy, name: Self.messageHandlerName)

        let bridgeScript = WKUserScript(
            source: WebPageVideoParserScripts.bridgeScriptSource,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
        ucc.addUserScript(bridgeScript)

        let snifferSource = snifferScriptOverride ?? Self.loadSnifferScript()
        let snifferScript = WKUserScript(
            source: snifferSource,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
        ucc.addUserScript(snifferScript)
        config.userContentController = ucc

        let frame = CGRect(x: 0, y: 0, width: 1280, height: 800)
        let wv = WKWebView(frame: frame, configuration: config)
        wv.navigationDelegate = self
        wv.customUserAgent = Self.defaultParserUserAgent
        self.webView = wv

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<[SniffedWebVideo], Error>) in
                self.continuation = cont

                let clampedTimeout = max(3.0, min(timeoutSeconds, 45.0))
                self.timeoutTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(clampedTimeout * 1_000_000_000))
                    guard let self, !Task.isCancelled else { return }
                    await self.finishIfActive()
                }

                var request = URLRequest(url: url)
                request.timeoutInterval = clampedTimeout
                wv.load(request)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancel()
            }
        }
    }

    public func cancel() {
        isCancelled = true
        activeGeneration &+= 1
        timeoutTask?.cancel()
        timeoutTask = nil
        settleTask?.cancel()
        settleTask = nil

        if let cont = continuation {
            continuation = nil
            cont.resume(throwing: WebPageVideoParserError.cancelled)
        }
        teardownWebView()
    }

    private func teardownWebView() {
        if let wv = webView {
            wv.stopLoading()
            wv.navigationDelegate = nil
            wv.configuration.userContentController.removeScriptMessageHandler(forName: Self.messageHandlerName)
            wv.configuration.userContentController.removeAllUserScripts()
            webView = nil
        }
        onUpdate = nil
    }

    private func scheduleSettle(delaySeconds: TimeInterval) {
        settleTask?.cancel()
        settleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            await self.finishIfActive()
        }
    }

    private func finishIfActive() async {
        guard !isCancelled, let cont = continuation else { return }
        let generation = activeGeneration
        continuation = nil
        timeoutTask?.cancel()
        timeoutTask = nil
        settleTask?.cancel()
        settleTask = nil

        let rawVideos = currentVideosSnapshot()
        let cookies = await fetchAllCookies()
        if isCancelled || generation != activeGeneration {
            teardownWebView()
            cont.resume(throwing: WebPageVideoParserError.cancelled)
            return
        }
        let enriched = Self.attachMatchingCookies(to: rawVideos, cookies: cookies)
        teardownWebView()

        if enriched.isEmpty {
            cont.resume(throwing: WebPageVideoParserError.noVideosFound)
        } else {
            cont.resume(returning: enriched)
        }
    }

    private func failIfActive(with error: Error) {
        guard let cont = continuation else { return }
        continuation = nil
        timeoutTask?.cancel()
        timeoutTask = nil
        settleTask?.cancel()
        settleTask = nil
        teardownWebView()
        cont.resume(throwing: error)
    }

    private func currentVideosSnapshot() -> [SniffedWebVideo] {
        orderedURLs.compactMap { collectedByURL[$0] }
    }

    private func fetchAllCookies() async -> [HTTPCookie] {
        guard let store = webView?.configuration.websiteDataStore.httpCookieStore else {
            return []
        }
        return await withCheckedContinuation { cont in
            store.getAllCookies { cookies in
                cont.resume(returning: cookies)
            }
        }
    }

    private func mergeIncomingVideos(_ items: [SniffedWebVideo]) {
        guard !items.isEmpty else { return }
        var changed = false
        for item in items {
            if let existing = collectedByURL[item.downloadURL] {
                if item.qualityList.count > existing.qualityList.count
                    || (existing.posterURL == nil && item.posterURL != nil) {
                    collectedByURL[item.downloadURL] = item
                    changed = true
                }
            } else {
                orderedURLs.append(item.downloadURL)
                collectedByURL[item.downloadURL] = item
                changed = true
            }
        }
        if changed {
            let snapshot = currentVideosSnapshot()
            onUpdate?(snapshot)
            if pageDidFinishLoading {
                scheduleSettle(delaySeconds: 1.2)
            } else {
                scheduleSettle(delaySeconds: 2.5)
            }
        }
    }

    // MARK: - Payload Parsing & Cookie Matching (internal for testing)

    public static func parsePayload(
        _ body: Any,
        fallbackPageURL: URL?,
        userAgent: String?
    ) -> [SniffedWebVideo] {
        guard let dict = body as? [String: Any],
              let rawList = dict["videos"] as? [[String: Any]] else {
            return []
        }
        let payloadPageURL = (dict["pageUrl"] as? String).flatMap { VideoURLValidator.validatedHTTPURL(from: $0)?.absoluteString }
            ?? fallbackPageURL?.absoluteString
        let payloadTitle = (dict["pageTitle"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

        var results: [SniffedWebVideo] = []
        var seen = Set<String>()

        for raw in rawList {
            guard let rawDownload = raw["downloadUrl"] as? String,
                  let validDownload = VideoURLValidator.validatedHTTPURL(from: rawDownload)?.absoluteString,
                  !seen.contains(validDownload) else {
                continue
            }
            seen.insert(validDownload)

            let audioURL = (raw["audioUrl"] as? String).flatMap { VideoURLValidator.validatedHTTPURL(from: $0)?.absoluteString }
            let posterURL = (raw["poster"] as? String).flatMap { VideoURLValidator.validatedHTTPURL(from: $0)?.absoluteString }
            let pageURL = (raw["pageUrl"] as? String).flatMap { VideoURLValidator.validatedHTTPURL(from: $0)?.absoluteString }
                ?? payloadPageURL
            let referer = (raw["referer"] as? String).flatMap { VideoURLValidator.validatedHTTPURL(from: $0)?.absoluteString }
                ?? pageURL
            let rawTitle = (raw["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = (rawTitle?.isEmpty == false ? rawTitle! : (payloadTitle?.isEmpty == false ? payloadTitle! : "Video"))
            let format = ((raw["format"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "MP4"
            let host = (raw["host"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                ?? pageURL.flatMap { URL(string: $0)?.host }
                ?? URL(string: validDownload)?.host

            var qualities: [SniffedVideoQuality] = []
            var seenQ = Set<String>()
            if let rawQualities = raw["qualityList"] as? [[String: Any]] {
                for q in rawQualities {
                    guard let qRaw = q["downloadUrl"] as? String,
                          let qValid = VideoURLValidator.validatedHTTPURL(from: qRaw)?.absoluteString,
                          !seenQ.contains(qValid) else {
                        continue
                    }
                    seenQ.insert(qValid)
                    let qAudio = (q["audioUrl"] as? String).flatMap { VideoURLValidator.validatedHTTPURL(from: $0)?.absoluteString }
                    let qLabel = ((q["label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? format
                    let qFormat = ((q["format"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? format
                    qualities.append(SniffedVideoQuality(label: qLabel, downloadURL: qValid, audioURL: qAudio, format: qFormat))
                }
            }

            let id = ((raw["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? validDownload
            results.append(SniffedWebVideo(
                id: id,
                title: String(title.prefix(160)),
                downloadURL: validDownload,
                audioURL: audioURL,
                posterURL: posterURL,
                format: String(format.prefix(12)),
                host: host,
                pageURL: pageURL,
                referer: referer,
                userAgent: userAgent,
                cookieHeader: nil,
                qualityList: qualities
            ))
        }
        return results
    }

    public static func cookieHeader(for url: URL, from cookies: [HTTPCookie], now: Date = Date()) -> String? {
        guard let targetHost = url.host?.lowercased(), !targetHost.isEmpty else { return nil }
        let isHTTPS = url.scheme?.lowercased() == "https"
        let targetPath = url.path.isEmpty ? "/" : url.path

        let matching = cookies.filter { cookie in
            if let expires = cookie.expiresDate, expires < now {
                return false
            }
            if cookie.isSecure && !isHTTPS {
                return false
            }
            let domain = cookie.domain.lowercased()
            let domainMatches: Bool
            if domain.hasPrefix(".") {
                let bare = String(domain.dropFirst())
                domainMatches = targetHost == bare || targetHost.hasSuffix(domain)
            } else {
                domainMatches = targetHost == domain
            }
            guard domainMatches else { return false }

            let cookiePath = cookie.path.isEmpty ? "/" : cookie.path
            if cookiePath == "/" { return true }
            return targetPath == cookiePath || targetPath.hasPrefix(cookiePath.hasSuffix("/") ? cookiePath : cookiePath + "/")
        }

        guard !matching.isEmpty else { return nil }
        let fields = HTTPCookie.requestHeaderFields(with: matching)
        return VideoURLValidator.sanitizedCookieHeader(fields["Cookie"])
    }

    private static func attachMatchingCookies(
        to videos: [SniffedWebVideo],
        cookies: [HTTPCookie]
    ) -> [SniffedWebVideo] {
        guard !cookies.isEmpty else { return videos }
        return videos.map { video in
            let url = URL(string: video.downloadURL) ?? video.pageURL.flatMap(URL.init(string:))
            let cookie = url.flatMap { cookieHeader(for: $0, from: cookies) }
                ?? video.pageURL.flatMap(URL.init(string:)).flatMap { cookieHeader(for: $0, from: cookies) }
            return SniffedWebVideo(
                id: video.id,
                title: video.title,
                downloadURL: video.downloadURL,
                audioURL: video.audioURL,
                posterURL: video.posterURL,
                format: video.format,
                host: video.host,
                pageURL: video.pageURL,
                referer: video.referer,
                userAgent: video.userAgent,
                cookieHeader: cookie,
                qualityList: video.qualityList
            )
        }
    }

    // MARK: - Script Loading

    private static func loadSnifferScript() -> String {
        let candidateURLs: [URL?] = [
            Bundle.main.url(forResource: "video-sniffer-page", withExtension: "js"),
            Bundle.main.builtInPlugInsURL?.appendingPathComponent("wBlock Scripts.appex/Contents/Resources/video-sniffer-page.js"),
            Bundle.main.builtInPlugInsURL?.appendingPathComponent("wBlock Scripts iOS.appex/video-sniffer-page.js"),
            Bundle(for: WebPageVideoParser.self).url(forResource: "video-sniffer-page", withExtension: "js"),
        ]
        for candidate in candidateURLs.compactMap({ $0 }) {
            if let source = try? String(contentsOf: candidate, encoding: .utf8), !source.isEmpty {
                return source
            }
        }
        return WebPageVideoParserScripts.fallbackSnifferScript
    }
}

extension WebPageVideoParser: WKScriptMessageHandler {
    public func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard message.name == Self.messageHandlerName else { return }
        let items = Self.parsePayload(
            message.body,
            fallbackPageURL: targetPageURL,
            userAgent: Self.defaultParserUserAgent
        )
        mergeIncomingVideos(items)
    }
}

extension WebPageVideoParser: WKNavigationDelegate {
    public func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard let scheme = navigationAction.request.url?.scheme?.lowercased(),
              ["http", "https", "about", "blob"].contains(scheme) else {
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    public func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
        if navigationResponse.isForMainFrame,
           let http = navigationResponse.response as? HTTPURLResponse,
           let responseURL = http.url,
           let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased() {
            let isHLS = contentType.contains("mpegurl")
            let isDASH = contentType.contains("dash+xml") || contentType.contains("vnd.mpeg.dash")
            let isVideo = contentType.hasPrefix("video/")
            if isHLS || isDASH || isVideo {
                let format = isHLS ? "HLS" : (isDASH ? "DASH" : (responseURL.pathExtension.isEmpty ? "MP4" : responseURL.pathExtension.uppercased()))
                let directItem = SniffedWebVideo(
                    id: "direct:\(responseURL.absoluteString)",
                    title: VideoURLValidator.sanitizeTitle("", fallbackURL: responseURL),
                    downloadURL: responseURL.absoluteString,
                    format: format,
                    host: responseURL.host,
                    pageURL: targetPageURL?.absoluteString ?? responseURL.absoluteString,
                    referer: targetPageURL?.absoluteString,
                    userAgent: Self.defaultParserUserAgent
                )
                decisionHandler(.cancel)
                mergeIncomingVideos([directItem])
                Task { @MainActor [weak self] in
                    await self?.finishIfActive()
                }
                return
            }
        }
        decisionHandler(.allow)
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        pageDidFinishLoading = true
        webView.evaluateJavaScript(
            "window.postMessage({ __wblockVideoSniffer: true, type: 'scanNow' }, '*');",
            completionHandler: nil
        )
        if orderedURLs.isEmpty {
            // Give JS-rendered players (YouTube, Bilibili, HLS.js) a moment to fetch streams.
            scheduleSettle(delaySeconds: 4.0)
        } else {
            scheduleSettle(delaySeconds: 1.2)
        }
    }

    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let nsError = error as NSError
        // Ignore WKErrorFrameLoadInterruptedByPolicyChange (102) or NSURLErrorCancelled (-999) when direct media was intercepted.
        if nsError.code == NSURLErrorCancelled || (nsError.domain == "WebKitErrorDomain" && nsError.code == 102) {
            return
        }
        if !orderedURLs.isEmpty {
            Task { @MainActor [weak self] in
                await self?.finishIfActive()
            }
            return
        }
        failIfActive(with: WebPageVideoParserError.navigationFailed(error.localizedDescription))
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        let nsError = error as NSError
        if nsError.code == NSURLErrorCancelled { return }
        if !orderedURLs.isEmpty {
            Task { @MainActor [weak self] in
                await self?.finishIfActive()
            }
        }
    }
}

private final class WeakScriptMessageProxy: NSObject, WKScriptMessageHandler {
    private weak var delegate: WKScriptMessageHandler?

    init(delegate: WKScriptMessageHandler) {
        self.delegate = delegate
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        delegate?.userContentController(userContentController, didReceive: message)
    }
}
