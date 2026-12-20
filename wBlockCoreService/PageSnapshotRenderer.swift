//
//  PageSnapshotRenderer.swift
//  wBlockCoreService
//
//  Offline WebKit + CoreGraphics + ImageIO engine that renders SingleFile HTML
//  archives into crisp vector PDFs (continuous full-page or paginated A4 / US
//  Letter) and seamless full-page PNG / JPEG long screenshots with zero
//  third-party dependencies and zero outbound network access.
//

import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import WebKit

public enum PageExportFormat: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case pdf
    case png
    case jpeg

    public var id: String { rawValue }

    public var fileExtension: String {
        switch self {
        case .pdf: return "pdf"
        case .png: return "png"
        case .jpeg: return "jpg"
        }
    }

    public var mimeType: String {
        switch self {
        case .pdf: return "application/pdf"
        case .png: return "image/png"
        case .jpeg: return "image/jpeg"
        }
    }

    public var utType: UTType {
        switch self {
        case .pdf: return .pdf
        case .png: return .png
        case .jpeg: return .jpeg
        }
    }

    public var isImage: Bool {
        self == .png || self == .jpeg
    }
}

public enum PDFPageLayout: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case continuous
    case a4
    case letter

    public var id: String { rawValue }

    /// Standard PDF point dimensions (72 pt = 1 inch) for paginated layouts.
    public var pageSizePoints: CGSize? {
        switch self {
        case .continuous:
            return nil
        case .a4:
            return CGSize(width: 595.28, height: 841.89)
        case .letter:
            return CGSize(width: 612.0, height: 792.0)
        }
    }
}

public enum PageRenderWidth: String, Codable, CaseIterable, Identifiable, Hashable, Sendable {
    case original
    case mobile
    case tablet
    case desktop

    public var id: String { rawValue }

    public func resolvedPoints(capturedViewportWidth: Int?) -> CGFloat {
        switch self {
        case .original:
            if let captured = capturedViewportWidth, captured >= 320, captured <= 1800 {
                return CGFloat(captured)
            }
            #if os(macOS)
            return 1024
            #else
            return 390
            #endif
        case .mobile:
            return 390
        case .tablet:
            return 768
        case .desktop:
            return 1024
        }
    }
}

public struct PageExportOptions: Equatable, Hashable, Sendable {
    public var format: PageExportFormat
    public var pdfLayout: PDFPageLayout
    public var widthPreset: PageRenderWidth
    public var hideFixedElements: Bool
    public var imageScale: CGFloat
    public var jpegQuality: Double

    public init(
        format: PageExportFormat = .pdf,
        pdfLayout: PDFPageLayout = .continuous,
        widthPreset: PageRenderWidth = .original,
        hideFixedElements: Bool = true,
        imageScale: CGFloat = 2.0,
        jpegQuality: Double = 0.90
    ) {
        self.format = format
        self.pdfLayout = pdfLayout
        self.widthPreset = widthPreset
        self.hideFixedElements = hideFixedElements
        self.imageScale = imageScale
        self.jpegQuality = jpegQuality
    }
}

public struct PageRenderCacheKey: Equatable, Hashable, Sendable {
    public let htmlFilePath: String
    public let renderWidth: Int
    public let hideFixedElements: Bool

    public init(htmlFilePath: String, renderWidth: Int, hideFixedElements: Bool) {
        self.htmlFilePath = htmlFilePath
        self.renderWidth = renderWidth
        self.hideFixedElements = hideFixedElements
    }
}

public struct CachedContinuousPDF: Sendable {
    public let key: PageRenderCacheKey
    public let pdfData: Data
    public let contentPointSize: CGSize

    public init(key: PageRenderCacheKey, pdfData: Data, contentPointSize: CGSize) {
        self.key = key
        self.pdfData = pdfData
        self.contentPointSize = contentPointSize
    }
}

public struct PageExportResult: Sendable {
    public let format: PageExportFormat
    public let data: Data
    public let suggestedFileName: String
    public let pageCount: Int
    public let contentPointSize: CGSize
    public let pixelSize: CGSize?
    public let effectiveScale: CGFloat?

    public init(
        format: PageExportFormat,
        data: Data,
        suggestedFileName: String,
        pageCount: Int,
        contentPointSize: CGSize,
        pixelSize: CGSize? = nil,
        effectiveScale: CGFloat? = nil
    ) {
        self.format = format
        self.data = data
        self.suggestedFileName = suggestedFileName
        self.pageCount = pageCount
        self.contentPointSize = contentPointSize
        self.pixelSize = pixelSize
        self.effectiveScale = effectiveScale
    }
}

public enum PageSnapshotError: LocalizedError, Sendable {
    case fileNotFound
    case invalidHTML
    case loadFailed(String)
    case timeout
    case webProcessTerminated
    case pdfGenerationFailed(String)
    case imageRasterizationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .fileNotFound:
            return "The saved HTML archive could not be found."
        case .invalidHTML:
            return "Unable to read the saved HTML archive."
        case .loadFailed(let reason):
            return "Failed to load archived page for export: \(reason)"
        case .timeout:
            return "Rendering the page timed out."
        case .webProcessTerminated:
            return "WebKit rendering process terminated unexpectedly."
        case .pdfGenerationFailed(let reason):
            return "Failed to generate PDF: \(reason)"
        case .imageRasterizationFailed(let reason):
            return "Failed to render page image: \(reason)"
        }
    }
}

public enum PageSnapshotRenderer {
    public static let minRenderWidth: CGFloat = 320
    public static let maxRenderWidth: CGFloat = 1800
    public static let minContentHeight: CGFloat = 200
    public static let maxContentHeight: CGFloat = 120_000
    public static let maxPaginatedPages = 200
    public static let defaultMaxImagePixelHeight = 24_000
    public static let defaultMaxImageTotalPixels = 20_000_000

    private static let exportStyleTag = """
    <style data-wblock-export-style="1">
    :root, html, body {
      -webkit-print-color-adjust: exact !important;
      print-color-adjust: exact !important;
    }
    *, *::before, *::after {
      animation: none !important;
      transition: none !important;
    }
    [data-wblock-export-unfix="sticky"],
    [data-wblock-export-unfix="fixed-top"] {
      position: relative !important;
      top: auto !important;
      bottom: auto !important;
      left: auto !important;
      right: auto !important;
    }
    [data-wblock-export-unfix="fixed-float"] {
      display: none !important;
    }
    </style>
    """

    /// Builds a clean cross-platform filename for exported PDF or image files.
    public static func suggestedExportFileName(
        title: String,
        originalFileName: String = "",
        format: PageExportFormat
    ) -> String {
        let strippedOriginal: String = {
            let trimmed = originalFileName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return "" }
            let lower = trimmed.lowercased()
            if lower.hasSuffix(".html") {
                return String(trimmed.dropLast(5))
            }
            if lower.hasSuffix(".htm") {
                return String(trimmed.dropLast(4))
            }
            return trimmed
        }()
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawBase = !cleanTitle.isEmpty ? cleanTitle : strippedOriginal
        var safe = rawBase
            .replacingOccurrences(of: "[\r\n\t]+", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "[/:\\\\*?\"<>|]+", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if safe.isEmpty {
            safe = "Saved Page"
        }
        let ext = ".\(format.fileExtension)"
        let maxStem = max(16, 160 - ext.count)
        if safe.count > maxStem {
            safe = String(safe.prefix(maxStem)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return safe + ext
    }

    /// Injects deterministic print-color preservation and unfix helper classes into HTML.
    public static func prepareHTMLForExport(_ html: String, hideFixedElements: Bool) -> String {
        let styleBlock = hideFixedElements
            ? exportStyleTag
            : """
            <style data-wblock-export-style="1">
            :root, html, body {
              -webkit-print-color-adjust: exact !important;
              print-color-adjust: exact !important;
            }
            *, *::before, *::after {
              animation: none !important;
              transition: none !important;
            }
            </style>
            """
        if let headClose = html.range(of: "</head>", options: .caseInsensitive) {
            var updated = html
            updated.insert(contentsOf: "\n\(styleBlock)\n", at: headClose.lowerBound)
            return updated
        }
        if let bodyOpen = html.range(of: "<body", options: .caseInsensitive) {
            var updated = html
            updated.insert(contentsOf: "\n\(styleBlock)\n", at: bodyOpen.lowerBound)
            return updated
        }
        return styleBlock + "\n" + html
    }

    /// Computes a safe raster scale factor that keeps Retina sharpness on typical pages
    /// while stepping down smoothly for ultra-tall pages so iOS memory stays bounded.
    public static func effectiveRasterScale(
        pointSize: CGSize,
        desiredScale: CGFloat = 2.0,
        maxPixelHeight: Int = defaultMaxImagePixelHeight,
        maxTotalPixels: Int = defaultMaxImageTotalPixels
    ) -> CGFloat {
        let width = max(1.0, pointSize.width)
        let height = max(1.0, pointSize.height)
        var scale = max(0.5, min(3.0, desiredScale))

        let maxH = CGFloat(max(256, maxPixelHeight))
        if height * scale > maxH {
            scale = min(scale, maxH / height)
        }

        let maxArea = CGFloat(max(65_536, maxTotalPixels))
        let totalPixels = (width * scale) * (height * scale)
        if totalPixels > maxArea {
            scale = min(scale, sqrt(maxArea / (width * height)))
        }

        return max(0.25, scale)
    }

    /// Slices a continuous single-page vector PDF into standard A4 or US Letter pages
    /// using pure CoreGraphics vector drawing (preserves selectable text and crisp shapes).
    public static func paginateVectorPDF(
        continuousPDFData: Data,
        pageSize: CGSize,
        margin: CGFloat = 24
    ) throws -> (data: Data, pageCount: Int) {
        guard let provider = CGDataProvider(data: continuousPDFData as CFData),
              let sourceDoc = CGPDFDocument(provider),
              sourceDoc.numberOfPages >= 1,
              let sourcePage = sourceDoc.page(at: 1) else {
            throw PageSnapshotError.pdfGenerationFailed("Unable to parse source vector PDF.")
        }

        let sourceBox = sourcePage.getBoxRect(.mediaBox)
        guard sourceBox.width > 0, sourceBox.height > 0 else {
            throw PageSnapshotError.pdfGenerationFailed("Source PDF has empty dimensions.")
        }

        let safeMargin = max(0, min(margin, min(pageSize.width, pageSize.height) * 0.25))
        let printableWidth = max(1, pageSize.width - safeMargin * 2)
        let printableHeight = max(1, pageSize.height - safeMargin * 2)
        let scale = min(1.0, printableWidth / sourceBox.width)
        let scaledWidth = sourceBox.width * scale
        let scaledHeight = sourceBox.height * scale

        let rawPageCount = max(1, Int(ceil((scaledHeight - 0.5) / printableHeight)))
        let pageCount = min(rawPageCount, maxPaginatedPages)

        let outputData = NSMutableData()
        guard let consumer = CGDataConsumer(data: outputData as CFMutableData) else {
            throw PageSnapshotError.pdfGenerationFailed("Unable to allocate PDF output buffer.")
        }

        var mediaBox = CGRect(origin: .zero, size: pageSize)
        guard let pdfContext = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            throw PageSnapshotError.pdfGenerationFailed("Unable to create CoreGraphics PDF context.")
        }

        let printableRect = CGRect(
            x: safeMargin,
            y: safeMargin,
            width: printableWidth,
            height: printableHeight
        )
        let xOffset = safeMargin + max(0, (printableWidth - scaledWidth) / 2.0) - (sourceBox.origin.x * scale)

        for pageIndex in 0..<pageCount {
            pdfContext.beginPDFPage(nil)
            pdfContext.saveGState()

            // Fill crisp white page background before drawing the sliced vector region.
            pdfContext.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
            pdfContext.fill(mediaBox)

            pdfContext.clip(to: printableRect)

            // Map the top of slice `pageIndex` (in bottom-up PDF space) to `destTop = pageSize.height - safeMargin`.
            let destTop = pageSize.height - safeMargin
            let translateY = destTop - scaledHeight + (CGFloat(pageIndex) * printableHeight) - (sourceBox.origin.y * scale)
            pdfContext.translateBy(x: xOffset, y: translateY)
            pdfContext.scaleBy(x: scale, y: scale)
            pdfContext.drawPDFPage(sourcePage)

            pdfContext.restoreGState()
            pdfContext.endPDFPage()
        }

        pdfContext.closePDF()
        guard outputData.length > 0 else {
            throw PageSnapshotError.pdfGenerationFailed("Paginated PDF output was empty.")
        }
        return (outputData as Data, pageCount)
    }

    /// Rasterizes a continuous vector PDF into a seamless full-page PNG or JPEG image
    /// via CoreGraphics + ImageIO with adaptive memory bounds.
    public static func rasterizePDFToImage(
        continuousPDFData: Data,
        format: PageExportFormat,
        desiredScale: CGFloat = 2.0,
        jpegQuality: Double = 0.90,
        maxPixelHeight: Int = defaultMaxImagePixelHeight,
        maxTotalPixels: Int = defaultMaxImageTotalPixels
    ) throws -> (data: Data, pixelSize: CGSize, effectiveScale: CGFloat) {
        guard format.isImage else {
            throw PageSnapshotError.imageRasterizationFailed("Requested format is not an image.")
        }
        guard let provider = CGDataProvider(data: continuousPDFData as CFData),
              let sourceDoc = CGPDFDocument(provider),
              sourceDoc.numberOfPages >= 1,
              let sourcePage = sourceDoc.page(at: 1) else {
            throw PageSnapshotError.imageRasterizationFailed("Unable to parse source vector PDF.")
        }

        let sourceBox = sourcePage.getBoxRect(.mediaBox)
        guard sourceBox.width > 0, sourceBox.height > 0 else {
            throw PageSnapshotError.imageRasterizationFailed("Source PDF has empty dimensions.")
        }

        let scale = effectiveRasterScale(
            pointSize: sourceBox.size,
            desiredScale: desiredScale,
            maxPixelHeight: maxPixelHeight,
            maxTotalPixels: maxTotalPixels
        )
        let pixelWidth = max(1, Int(round(sourceBox.width * scale)))
        let pixelHeight = max(1, Int(round(sourceBox.height * scale)))

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let alphaInfo: CGImageAlphaInfo = (format == .jpeg) ? .noneSkipLast : .premultipliedLast
        let bitmapInfo = alphaInfo.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        guard let context = CGContext(
            data: nil,
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            throw PageSnapshotError.imageRasterizationFailed("Unable to allocate bitmap context (\(pixelWidth)×\(pixelHeight)).")
        }

        context.interpolationQuality = .high
        context.setShouldAntialias(true)
        context.setShouldSmoothFonts(true)

        // Paint opaque white fallback background so transparent page roots never turn black.
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))

        let scaleX = CGFloat(pixelWidth) / sourceBox.width
        let scaleY = CGFloat(pixelHeight) / sourceBox.height
        context.scaleBy(x: scaleX, y: scaleY)
        context.translateBy(x: -sourceBox.origin.x, y: -sourceBox.origin.y)
        context.drawPDFPage(sourcePage)

        guard let cgImage = context.makeImage() else {
            throw PageSnapshotError.imageRasterizationFailed("Failed to snapshot rendered bitmap.")
        }

        let outputData = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            outputData as CFMutableData,
            format.utType.identifier as CFString,
            1,
            nil
        ) else {
            throw PageSnapshotError.imageRasterizationFailed("Unable to initialize ImageIO encoder.")
        }

        if format == .jpeg {
            let clampedQuality = max(0.1, min(1.0, jpegQuality))
            let properties: [CFString: Any] = [
                kCGImageDestinationLossyCompressionQuality: clampedQuality
            ]
            CGImageDestinationAddImage(destination, cgImage, properties as CFDictionary)
        } else {
            CGImageDestinationAddImage(destination, cgImage, nil)
        }

        guard CGImageDestinationFinalize(destination), outputData.length > 0 else {
            throw PageSnapshotError.imageRasterizationFailed("Failed to encode \(format.fileExtension.uppercased()) image.")
        }

        return (
            data: outputData as Data,
            pixelSize: CGSize(width: pixelWidth, height: pixelHeight),
            effectiveScale: scale
        )
    }

    /// Renders a local SingleFile or SingleFileZ HTML archive into a continuous
    /// full-page vector PDF inside an isolated, strictly offline WKWebView.
    @MainActor
    public static func renderContinuousPDF(
        htmlFileURL: URL,
        renderWidth: CGFloat,
        hideFixedElements: Bool,
        timeoutSeconds: TimeInterval = 30
    ) async throws -> (pdfData: Data, contentPointSize: CGSize) {
        guard FileManager.default.fileExists(atPath: htmlFileURL.path) else {
            throw PageSnapshotError.fileNotFound
        }
        guard let rawData = try? Data(contentsOf: htmlFileURL), !rawData.isEmpty else {
            throw PageSnapshotError.invalidHTML
        }

        var cleanupURL: URL?
        defer {
            if let cleanupURL {
                try? FileManager.default.removeItem(at: cleanupURL)
            }
        }

        let targetFileURL: URL
        let readAccessRoot: URL
        if SingleFileZArchiveExtractor.isSingleFileZArchive(rawData) {
            let extracted: ExtractedSingleFileZArchive
            do {
                extracted = try SingleFileZArchiveExtractor.extractToTemporaryDirectory(from: rawData)
            } catch {
                throw PageSnapshotError.invalidHTML
            }
            cleanupURL = extracted.directoryURL
            guard let indexData = try? Data(contentsOf: extracted.indexHTMLURL), !indexData.isEmpty else {
                throw PageSnapshotError.invalidHTML
            }
            let preparedIndex = prepareHTMLForExport(
                String(decoding: indexData, as: UTF8.self),
                hideFixedElements: hideFixedElements
            )
            do {
                try Data(preparedIndex.utf8).write(to: extracted.indexHTMLURL, options: .atomic)
            } catch {
                throw PageSnapshotError.invalidHTML
            }
            targetFileURL = extracted.indexHTMLURL
            readAccessRoot = extracted.directoryURL
        } else {
            let rawHTML = String(decoding: rawData, as: UTF8.self)
            let preparedHTML = prepareHTMLForExport(rawHTML, hideFixedElements: hideFixedElements)

            let tempFileURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("wblock-export-\(UUID().uuidString).html")
            do {
                try Data(preparedHTML.utf8).write(to: tempFileURL, options: .atomic)
            } catch {
                throw PageSnapshotError.invalidHTML
            }
            cleanupURL = tempFileURL
            targetFileURL = tempFileURL
            readAccessRoot = tempFileURL
        }

        let clampedWidth = max(minRenderWidth, min(maxRenderWidth, renderWidth.rounded()))
        let ruleList = await OfflineWebViewSecurity.blockRemoteSubresourcesRuleList()
        let host = OfflineSnapshotWebViewHost(
            targetFileURL: targetFileURL,
            allowedReadRoot: readAccessRoot,
            renderWidth: clampedWidth,
            hideFixedElements: hideFixedElements,
            contentRuleList: ruleList
        )
        return try await host.renderContinuousPDF(timeoutSeconds: timeoutSeconds)
    }

    /// End-to-end export pipeline with continuous-PDF reuse so switching between
    /// Continuous PDF, A4/Letter PDF, PNG, and JPEG is near-instantaneous.
    @MainActor
    public static func exportPage(
        page: SavedPageItem,
        htmlFileURL: URL,
        options: PageExportOptions,
        cachedContinuousPDF: CachedContinuousPDF? = nil,
        timeoutSeconds: TimeInterval = 30
    ) async throws -> (result: PageExportResult, cached: CachedContinuousPDF) {
        let resolvedWidth = options.widthPreset.resolvedPoints(capturedViewportWidth: page.viewportWidth)
        let cacheKey = PageRenderCacheKey(
            htmlFilePath: htmlFileURL.standardizedFileURL.path,
            renderWidth: Int(resolvedWidth.rounded()),
            hideFixedElements: options.hideFixedElements
        )

        let activeCache: CachedContinuousPDF
        if let existing = cachedContinuousPDF, existing.key == cacheKey {
            activeCache = existing
        } else {
            let rendered = try await renderContinuousPDF(
                htmlFileURL: htmlFileURL,
                renderWidth: resolvedWidth,
                hideFixedElements: options.hideFixedElements,
                timeoutSeconds: timeoutSeconds
            )
            activeCache = CachedContinuousPDF(
                key: cacheKey,
                pdfData: rendered.pdfData,
                contentPointSize: rendered.contentPointSize
            )
        }

        let suggestedName = suggestedExportFileName(
            title: page.title,
            originalFileName: page.fileName,
            format: options.format
        )
        let continuousData = activeCache.pdfData
        let contentSize = activeCache.contentPointSize

        let result: PageExportResult = try await Task.detached(priority: .userInitiated) {
            switch options.format {
            case .pdf:
                if let pageSize = options.pdfLayout.pageSizePoints {
                    let paginated = try paginateVectorPDF(
                        continuousPDFData: continuousData,
                        pageSize: pageSize
                    )
                    return PageExportResult(
                        format: .pdf,
                        data: paginated.data,
                        suggestedFileName: suggestedName,
                        pageCount: paginated.pageCount,
                        contentPointSize: contentSize
                    )
                }
                return PageExportResult(
                    format: .pdf,
                    data: continuousData,
                    suggestedFileName: suggestedName,
                    pageCount: 1,
                    contentPointSize: contentSize
                )
            case .png, .jpeg:
                let rasterized = try rasterizePDFToImage(
                    continuousPDFData: continuousData,
                    format: options.format,
                    desiredScale: options.imageScale,
                    jpegQuality: options.jpegQuality
                )
                return PageExportResult(
                    format: options.format,
                    data: rasterized.data,
                    suggestedFileName: suggestedName,
                    pageCount: 1,
                    contentPointSize: contentSize,
                    pixelSize: rasterized.pixelSize,
                    effectiveScale: rasterized.effectiveScale
                )
            }
        }.value

        return (result, activeCache)
    }
}

// MARK: - Isolated Offline WebKit Host

@MainActor
private final class OfflineSnapshotWebViewHost: NSObject, WKNavigationDelegate {
    private let targetFileURL: URL
    private let allowedReadRoot: URL
    private let renderWidth: CGFloat
    private let hideFixedElements: Bool
    private let webView: WKWebView

    private var loadContinuation: CheckedContinuation<Void, Error>?
    private var didTerminate = false

    init(
        targetFileURL: URL,
        allowedReadRoot: URL,
        renderWidth: CGFloat,
        hideFixedElements: Bool,
        contentRuleList: WKContentRuleList?
    ) {
        self.targetFileURL = targetFileURL.standardizedFileURL
        self.allowedReadRoot = allowedReadRoot.standardizedFileURL
        self.renderWidth = renderWidth
        self.hideFixedElements = hideFixedElements

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        if let contentRuleList {
            configuration.userContentController.add(contentRuleList)
        }

        let initialFrame = CGRect(x: 0, y: 0, width: renderWidth, height: 900)
        self.webView = WKWebView(frame: initialFrame, configuration: configuration)
        super.init()
        self.webView.mediaType = "screen"
        self.webView.navigationDelegate = self
    }

    func renderContinuousPDF(timeoutSeconds: TimeInterval) async throws -> (pdfData: Data, contentPointSize: CGSize) {
        defer {
            webView.navigationDelegate = nil
        }
        let clampedTimeout = max(5.0, timeoutSeconds)
        try await loadDocument(timeoutSeconds: clampedTimeout)

        if didTerminate {
            throw PageSnapshotError.webProcessTerminated
        }

        let measuredHeight = await settleLayoutAndMeasureHeight()
        let clampedHeight = max(
            PageSnapshotRenderer.minContentHeight,
            min(PageSnapshotRenderer.maxContentHeight, measuredHeight)
        )

        let pdfConfig = WKPDFConfiguration()
        pdfConfig.rect = CGRect(x: 0, y: 0, width: renderWidth, height: clampedHeight)

        let pdfData: Data = try await withCheckedThrowingContinuation { continuation in
            webView.createPDF(configuration: pdfConfig) { result in
                switch result {
                case .success(let data):
                    if data.isEmpty {
                        continuation.resume(throwing: PageSnapshotError.pdfGenerationFailed("WebKit returned empty PDF data."))
                    } else {
                        continuation.resume(returning: data)
                    }
                case .failure(let error):
                    continuation.resume(throwing: PageSnapshotError.pdfGenerationFailed(error.localizedDescription))
                }
            }
        }

        return (pdfData, CGSize(width: renderWidth, height: clampedHeight))
    }

    private func loadDocument(timeoutSeconds: TimeInterval) async throws {
        var watchdogTask: Task<Void, Never>?
        defer { watchdogTask?.cancel() }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            self.loadContinuation = continuation
            watchdogTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                self?.settleLoad(.failure(PageSnapshotError.timeout))
            }
            self.webView.loadFileURL(self.targetFileURL, allowingReadAccessTo: self.allowedReadRoot)
        }
    }

    private func settleLoad(_ result: Result<Void, Error>) {
        guard let continuation = loadContinuation else { return }
        loadContinuation = nil
        continuation.resume(with: result)
    }

    /// Runs in `.defaultClient` content world (while page scripts remain disabled)
    /// to wait for webfonts/images, optionally neutralize fixed/sticky floating bars,
    /// and measure the exact full-page content height.
    private func settleLayoutAndMeasureHeight() async -> CGFloat {
        let script = """
        const hideFixed = Boolean(hideFixedArg);
        const targetWidth = Number(widthArg) || 390;

        const waitWithTimeout = (promise, ms) => Promise.race([
          promise.catch(() => {}),
          new Promise(resolve => setTimeout(resolve, ms))
        ]);

        if (document.fonts && document.fonts.ready) {
          await waitWithTimeout(document.fonts.ready, 1500);
        }

        const imgs = Array.from(document.images || []).filter(img => !img.complete);
        if (imgs.length > 0) {
          await waitWithTimeout(Promise.all(imgs.map(img => new Promise(resolve => {
            img.addEventListener("load", resolve, { once: true });
            img.addEventListener("error", resolve, { once: true });
          }))), 1500);
        }

        if (hideFixed && document.body) {
          const nodes = document.body.querySelectorAll("*");
          const limit = Math.min(nodes.length, 25000);
          for (let i = 0; i < limit; i += 1) {
            const el = nodes[i];
            let cs;
            try { cs = getComputedStyle(el); } catch { continue; }
            if (!cs) continue;
            if (cs.position === "sticky") {
              el.setAttribute("data-wblock-export-unfix", "sticky");
            } else if (cs.position === "fixed") {
              const rect = el.getBoundingClientRect();
              if (rect.width < 1 || rect.height < 1) continue;
              if (rect.top <= 100 && rect.height <= 160 && rect.width >= targetWidth * 0.65) {
                el.setAttribute("data-wblock-export-unfix", "fixed-top");
              } else {
                el.setAttribute("data-wblock-export-unfix", "fixed-float");
              }
            }
          }
        }

        await Promise.race([
          new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))),
          new Promise(resolve => setTimeout(resolve, 180))
        ]);

        const de = document.documentElement;
        const body = document.body;
        let maxBottom = 0;
        if (body && body.children) {
          const childLimit = Math.min(body.children.length, 400);
          for (let i = 0; i < childLimit; i += 1) {
            const rect = body.children[i].getBoundingClientRect();
            if (rect && Number.isFinite(rect.bottom)) {
              const bottom = rect.bottom + (window.scrollY || 0);
              if (bottom > maxBottom) maxBottom = bottom;
            }
          }
        }

        const height = Math.max(
          200,
          de ? (de.scrollHeight || 0) : 0,
          de ? (de.offsetHeight || 0) : 0,
          body ? (body.scrollHeight || 0) : 0,
          body ? (body.offsetHeight || 0) : 0,
          Math.ceil(maxBottom)
        );
        return Math.ceil(height);
        """

        let value = try? await webView.callAsyncJavaScript(
            script,
            arguments: [
                "hideFixedArg": hideFixedElements,
                "widthArg": Double(renderWidth)
            ],
            in: nil,
            contentWorld: .defaultClient
        )
        let measured: CGFloat? = {
            if let number = value as? NSNumber {
                return CGFloat(number.doubleValue)
            }
            if let doubleVal = value as? Double {
                return CGFloat(doubleVal)
            }
            return nil
        }()

        if let measured, measured.isFinite, measured >= PageSnapshotRenderer.minContentHeight {
            return measured
        }
        #if os(iOS)
        return max(PageSnapshotRenderer.minContentHeight, webView.scrollView.contentSize.height)
        #else
        return 1200
        #endif
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        settleLoad(.success(()))
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        settleLoad(.failure(PageSnapshotError.loadFailed(error.localizedDescription)))
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        settleLoad(.failure(PageSnapshotError.loadFailed(error.localizedDescription)))
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        didTerminate = true
        settleLoad(.failure(PageSnapshotError.webProcessTerminated))
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction
    ) async -> WKNavigationActionPolicy {
        guard let targetURL = navigationAction.request.url else { return .cancel }
        if targetURL.isFileURL {
            let candidate = targetURL.standardizedFileURL
            if candidate == allowedReadRoot || candidate.path.hasPrefix(allowedReadRoot.path + "/") {
                return .allow
            }
        }
        let scheme = targetURL.scheme?.lowercased() ?? ""
        if scheme == "about" || scheme == "data" || scheme == "blob" {
            return .allow
        }
        return .cancel
    }
}
