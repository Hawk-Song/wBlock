// Automated tests for SingleFile SavedPageModels, SavedPageStorage,
// SavedPageManager, and WebExtensionRequestHandler chunked archive uploads.
// Run via scripts/run-ci-tests.sh.

import CoreGraphics
import Foundation
import ImageIO
import wBlockCoreService

private func assertCheck(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
    print("PASS: \(message)")
}

private func respondAsync(_ message: [String: Any]) async -> [String: Any] {
    await withCheckedContinuation { continuation in
        WebExtensionRequestHandler.respond(to: message) { reply in
            continuation.resume(returning: reply as? [String: Any] ?? [:])
        }
    }
}

private func makeSyntheticVectorPDF(width: CGFloat, height: CGFloat) -> Data {
    let data = NSMutableData()
    let consumer = CGDataConsumer(data: data as CFMutableData)!
    var mediaBox = CGRect(x: 0, y: 0, width: width, height: height)
    let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil)!
    ctx.beginPDFPage(nil)
    // Top half (in bottom-up PDF coordinates): RED
    ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
    ctx.fill(CGRect(x: 0, y: height / 2, width: width, height: height / 2))
    // Bottom half (in bottom-up PDF coordinates): BLUE
    ctx.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height / 2))
    ctx.endPDFPage()
    ctx.closePDF()
    return data as Data
}

private func sampleRGBA(imageData: Data, x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8, width: Int, height: Int)? {
    guard let src = CGImageSourceCreateWithData(imageData as CFData, nil),
          let cgImage = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
        return nil
    }
    let w = cgImage.width
    let h = cgImage.height
    guard x >= 0, x < w, y >= 0, y < h else { return nil }
    var pixels = [UInt8](repeating: 0, count: w * h * 4)
    let cs = CGColorSpaceCreateDeviceRGB()
    let info = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    guard let ctx = CGContext(
        data: &pixels,
        width: w,
        height: h,
        bitsPerComponent: 8,
        bytesPerRow: w * 4,
        space: cs,
        bitmapInfo: info
    ) else {
        return nil
    }
    ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
    let offset = (y * w + x) * 4
    return (pixels[offset], pixels[offset + 1], pixels[offset + 2], w, h)
}

@main
struct SavedPagesTestRunner {
    static func main() async {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wblock-saved-pages-test-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            SavedPageStorage.setContainerURLOverride(nil)
            try? FileManager.default.removeItem(at: tempDir)
        }

        // 1. SavedPageLink encode/decode (including PDF & Image export intents)
        do {
            let id = UUID()
            let listURL = SavedPageLink.appURL()
            let detailURL = SavedPageLink.appURL(pageID: id)
            let pdfURL = SavedPageLink.appURL(pageID: id, exportIntent: .pdf)
            let imageURL = SavedPageLink.appURL(pageID: id, exportIntent: .image)
            let parsedList = SavedPageLink.parse(listURL)
            let parsedDetail = SavedPageLink.parse(detailURL)
            let parsedPDF = SavedPageLink.parse(pdfURL)
            let parsedImage = SavedPageLink.parse(imageURL)
            let parsedOther = SavedPageLink.parse(URL(string: "wblockapp://downloads")!)
            let parsedHttp = SavedPageLink.parse(URL(string: "https://example.com/saved-pages")!)

            assertCheck(parsedList.matched && parsedList.pageID == nil && parsedList.exportIntent == nil, "SavedPageLink parses wblockapp://saved-pages")
            assertCheck(parsedDetail.matched && parsedDetail.pageID == id && parsedDetail.exportIntent == nil, "SavedPageLink round-trips page UUID")
            assertCheck(parsedPDF.matched && parsedPDF.pageID == id && parsedPDF.exportIntent == .pdf, "SavedPageLink round-trips PDF export intent")
            assertCheck(parsedImage.matched && parsedImage.pageID == id && parsedImage.exportIntent == .image, "SavedPageLink round-trips image export intent")
            assertCheck(!parsedOther.matched && !parsedHttp.matched, "SavedPageLink ignores unrelated hosts and schemes")
        }

        // 2. HTML metadata extraction
        do {
            let html = """
            <!DOCTYPE html>
            <!--
             Page saved with wBlock SingleFile
             url: https://example.com/posts/deep-dive
             saved date: 2026-12-12T20:15:30.000Z
            -->
            <html><head><title>Deep Dive &amp; Audit</title></head><body>Hi</body></html>
            """
            let meta = SavedPageStorage.extractMetadata(fromHTMLData: Data(html.utf8))
            assertCheck(meta.title == "Deep Dive & Audit", "extractMetadata decodes HTML title entities")
            assertCheck(meta.sourceURL == "https://example.com/posts/deep-dive", "extractMetadata extracts SingleFile source URL")
            assertCheck(meta.savedAt != nil, "extractMetadata parses ISO-8601 saved date")
        }

        // 3. Chunked upload lifecycle, persistence, rename, delete
        do {
            let fullHTML = "<!DOCTYPE html><html><head><title>Chunked Page</title></head><body>" + String(repeating: "Hello Offline! ", count: 500) + "</body></html>"
            let rawData = Data(fullHTML.utf8)
            let chunkSize = 2048
            var chunks: [Data] = []
            var offset = 0
            while offset < rawData.count {
                let end = min(rawData.count, offset + chunkSize)
                chunks.append(rawData.subdata(in: offset..<end))
                offset = end
            }

            try SavedPageStorage.beginUpload(
                uploadID: "sf_test_001",
                title: "Chunked Page",
                sourceURL: "https://example.com/chunked",
                sourceHost: "example.com",
                fileName: "Chunked Page.html",
                totalChunks: chunks.count,
                expectedTotalBytes: Int64(rawData.count),
                resourceCount: 7,
                selectionOnly: false,
                containerURL: tempDir
            )
            // Append chunks out-of-order to verify index-based reassembly.
            for idx in chunks.indices.reversed() {
                try SavedPageStorage.appendChunk(
                    uploadID: "sf_test_001",
                    chunkIndex: idx,
                    base64Data: chunks[idx].base64EncodedString(),
                    containerURL: tempDir
                )
            }
            let item = try SavedPageStorage.finishUpload(uploadID: "sf_test_001", containerURL: tempDir)
            let fileURL = SavedPageStorage.fileURL(for: item, containerURL: tempDir)
            let readBack = fileURL.flatMap { try? Data(contentsOf: $0) }
            assertCheck(readBack == rawData, "Chunked upload reassembles exact HTML bytes regardless of chunk arrival order")
            assertCheck(item.fileSizeBytes == Int64(rawData.count) && item.resourceCount == 7, "SavedPageItem stores accurate size and resource count")

            let renamed = SavedPageStorage.rename(id: item.id, newTitle: "Renamed Archive", containerURL: tempDir)
            assertCheck(renamed.first?.title == "Renamed Archive" && renamed.first?.fileName == "Renamed Archive.html", "SavedPageStorage renames archive cleanly")

            let afterDelete = SavedPageStorage.delete(id: item.id, containerURL: tempDir)
            assertCheck(afterDelete.isEmpty && SavedPageStorage.fileURL(for: item, containerURL: tempDir) == nil, "SavedPageStorage deletes index entry and HTML file on disk")
        } catch {
            assertCheck(false, "Chunked upload test threw unexpected error: \(error)")
        }

        // 4. Security guards (path traversal, missing chunks, oversize, invalid base64)
        do {
            var rejectedTraversal = false
            do {
                try SavedPageStorage.beginUpload(
                    uploadID: "../escape",
                    title: "Bad",
                    sourceURL: "https://example.com/",
                    sourceHost: "example.com",
                    fileName: "bad.html",
                    totalChunks: 1,
                    expectedTotalBytes: 10,
                    resourceCount: 0,
                    selectionOnly: false,
                    containerURL: tempDir
                )
            } catch {
                rejectedTraversal = true
            }
            assertCheck(rejectedTraversal, "beginUpload rejects path traversal uploadID")

            var rejectedOversize = false
            do {
                try SavedPageStorage.beginUpload(
                    uploadID: "sf_oversize",
                    title: "Huge",
                    sourceURL: "https://example.com/",
                    sourceHost: "example.com",
                    fileName: "huge.html",
                    totalChunks: 1,
                    expectedTotalBytes: SavedPageStorage.maxArchiveBytes + 1,
                    resourceCount: 0,
                    selectionOnly: false,
                    containerURL: tempDir
                )
            } catch {
                rejectedOversize = true
            }
            assertCheck(rejectedOversize, "beginUpload rejects payload above maxArchiveBytes")

            try SavedPageStorage.beginUpload(
                uploadID: "sf_incomplete",
                title: "Partial",
                sourceURL: "https://example.com/",
                sourceHost: "example.com",
                fileName: "partial.html",
                totalChunks: 2,
                expectedTotalBytes: 100,
                resourceCount: 0,
                selectionOnly: false,
                containerURL: tempDir
            )
            try SavedPageStorage.appendChunk(uploadID: "sf_incomplete", chunkIndex: 0, base64Data: Data("abc".utf8).base64EncodedString(), containerURL: tempDir)
            var rejectedIncomplete = false
            do {
                _ = try SavedPageStorage.finishUpload(uploadID: "sf_incomplete", containerURL: tempDir)
            } catch {
                rejectedIncomplete = true
            }
            assertCheck(rejectedIncomplete, "finishUpload rejects incomplete chunk uploads")
        } catch {
            assertCheck(false, "Security guard setup threw unexpected error: \(error)")
        }

        // 5. SavedPageManager import + HTML title preference
        do {
            let importFile = tempDir.appendingPathComponent("random_export_name.html")
            let sampleHTML = """
            <!DOCTYPE html>
            <!--
             Page saved with wBlock SingleFile
             url: https://news.example.org/story/42
            -->
            <html><head><title>Imported Story Title</title></head><body>Body</body></html>
            """
            try Data(sampleHTML.utf8).write(to: importFile)
            let manager = await MainActor.run { SavedPageManager(containerURL: tempDir) }
            let imported = try await MainActor.run { try manager.importHTMLFile(from: importFile) }
            let totalBytes = await MainActor.run { manager.totalStorageBytes }
            assertCheck(imported.title == "Imported Story Title", "SavedPageManager import prefers HTML <title> over filename")
            assertCheck(imported.sourceURL == "https://news.example.org/story/42", "SavedPageManager import extracts SingleFile source URL")
            assertCheck(totalBytes == Int64(sampleHTML.utf8.count), "SavedPageManager tracks total archive storage bytes")
        } catch {
            assertCheck(false, "SavedPageManager import test threw unexpected error: \(error)")
        }

        // 6. WebExtensionRequestHandler end-to-end native messaging
        do {
            let handlerDir = tempDir.appendingPathComponent("handler", isDirectory: true)
            try? FileManager.default.createDirectory(at: handlerDir, withIntermediateDirectories: true)
            SavedPageStorage.setContainerURLOverride(handlerDir)
            defer { SavedPageStorage.setContainerURLOverride(nil) }

            let payloadHTML = "<!DOCTYPE html><html><head><title>Native Bridge Page</title></head><body><p>Saved via native messaging</p></body></html>"
            let payloadData = Data(payloadHTML.utf8)

            let beginReply = await respondAsync([
                "action": "beginSavedPageUpload",
                "uploadId": "sf_native_01",
                "title": "Native Bridge Page",
                "url": "https://example.net/native",
                "host": "example.net",
                "filename": "Native Bridge Page.html",
                "totalChunks": 1,
                "totalBytes": payloadData.count,
                "resourceCount": 4,
                "selectionOnly": true,
                "viewportWidth": 390,
            ])
            assertCheck((beginReply["ok"] as? Bool) == true, "WebExtensionRequestHandler beginSavedPageUpload succeeds")

            let chunkReply = await respondAsync([
                "action": "appendSavedPageChunk",
                "uploadId": "sf_native_01",
                "chunkIndex": 0,
                "data": payloadData.base64EncodedString(),
            ])
            assertCheck((chunkReply["ok"] as? Bool) == true, "WebExtensionRequestHandler appendSavedPageChunk succeeds")

            let finishReply = await respondAsync([
                "action": "finishSavedPageUpload",
                "uploadId": "sf_native_01",
                "exportFormat": "pdf",
            ])
            let appUrl = finishReply["appUrl"] as? String ?? ""
            let pageIDStr = finishReply["pageId"] as? String ?? ""
            assertCheck(
                (finishReply["ok"] as? Bool) == true
                    && UUID(uuidString: pageIDStr) != nil
                    && appUrl.hasPrefix("wblockapp://saved-pages?id=")
                    && appUrl.contains("export=pdf"),
                "WebExtensionRequestHandler finishSavedPageUpload persists archive and returns PDF export deep link"
            )

            let stored = SavedPageStorage.loadIndex(containerURL: handlerDir)
            assertCheck(
                stored.count == 1 && stored[0].selectionOnly == true && stored[0].viewportWidth == 390,
                "Native upload persists selectionOnly and viewportWidth in SavedPageStorage index"
            )
        }

        // 7. PageSnapshotRenderer: filename sanitization, HTML prep, scale bounds, vector PDF pagination, PNG/JPEG rasterization
        do {
            let pdfName = PageSnapshotRenderer.suggestedExportFileName(title: "Audit: Report / 2026", format: .pdf)
            let pngName = PageSnapshotRenderer.suggestedExportFileName(title: "", originalFileName: "My Page.html", format: .png)
            let jpgName = PageSnapshotRenderer.suggestedExportFileName(title: "Long Shot", format: .jpeg)
            assertCheck(pdfName == "Audit Report 2026.pdf", "suggestedExportFileName sanitizes unsafe characters for PDF")
            assertCheck(pngName == "My Page.png" && jpgName == "Long Shot.jpg", "suggestedExportFileName strips .html and applies image extensions")

            let prepared = PageSnapshotRenderer.prepareHTMLForExport("<html><head><title>T</title></head><body>Hi</body></html>", hideFixedElements: true)
            assertCheck(
                prepared.contains("-webkit-print-color-adjust: exact")
                    && prepared.contains("data-wblock-export-unfix=\"fixed-float\""),
                "prepareHTMLForExport injects print-color-adjust and floating-bar cleanup CSS"
            )

            let normalScale = PageSnapshotRenderer.effectiveRasterScale(pointSize: CGSize(width: 390, height: 3000), desiredScale: 2.0)
            let tallScale = PageSnapshotRenderer.effectiveRasterScale(pointSize: CGSize(width: 390, height: 30_000), desiredScale: 2.0)
            assertCheck(abs(normalScale - 2.0) < 0.001, "effectiveRasterScale preserves 2x Retina sharpness on normal pages")
            assertCheck(
                30_000 * tallScale <= CGFloat(PageSnapshotRenderer.defaultMaxImagePixelHeight) + 1
                    && (390 * tallScale) * (30_000 * tallScale) <= CGFloat(PageSnapshotRenderer.defaultMaxImageTotalPixels) + 1000,
                "effectiveRasterScale bounds height and total pixel budget on ultra-tall pages"
            )

            let syntheticPDF = makeSyntheticVectorPDF(width: 400, height: 2000)

            // Paginate 400x2000 continuous vector PDF into A4 (printable height 793.89pt -> 3 pages)
            let a4Size = PDFPageLayout.a4.pageSizePoints!
            let paginated = try PageSnapshotRenderer.paginateVectorPDF(continuousPDFData: syntheticPDF, pageSize: a4Size, margin: 24)
            let paginatedDoc = CGDataProvider(data: paginated.data as CFData).flatMap(CGPDFDocument.init)
            let firstPageBox = paginatedDoc?.page(at: 1)?.getBoxRect(.mediaBox) ?? .zero
            assertCheck(
                paginated.pageCount == 3
                    && paginatedDoc?.numberOfPages == 3
                    && abs(firstPageBox.width - a4Size.width) < 1
                    && abs(firstPageBox.height - a4Size.height) < 1,
                "paginateVectorPDF slices continuous vector PDF into exact A4 pages"
            )

            // Rasterize continuous vector PDF to PNG and verify header, size, and right-side-up orientation
            let pngOut = try PageSnapshotRenderer.rasterizePDFToImage(
                continuousPDFData: syntheticPDF,
                format: .png,
                desiredScale: 1.0
            )
            let pngMagic = [UInt8](pngOut.data.prefix(4))
            let topSample = sampleRGBA(imageData: pngOut.data, x: 200, y: 50)
            let bottomSample = sampleRGBA(imageData: pngOut.data, x: 200, y: 1950)
            assertCheck(
                pngMagic == [0x89, 0x50, 0x4E, 0x47]
                    && Int(pngOut.pixelSize.width) == 400
                    && Int(pngOut.pixelSize.height) == 2000,
                "rasterizePDFToImage produces valid PNG with exact dimensions"
            )
            assertCheck(
                (topSample?.r ?? 0) > 220 && (topSample?.b ?? 255) < 35
                    && (bottomSample?.b ?? 0) > 220 && (bottomSample?.r ?? 255) < 35,
                "rasterizePDFToImage preserves upright top-to-bottom PDF orientation (top=RED, bottom=BLUE)"
            )

            // Rasterize to JPEG and verify magic bytes & dimensions
            let jpgOut = try PageSnapshotRenderer.rasterizePDFToImage(
                continuousPDFData: syntheticPDF,
                format: .jpeg,
                desiredScale: 1.0,
                jpegQuality: 0.88
            )
            let jpgMagic = [UInt8](jpgOut.data.prefix(3))
            assertCheck(
                jpgMagic == [0xFF, 0xD8, 0xFF]
                    && Int(jpgOut.pixelSize.width) == 400
                    && Int(jpgOut.pixelSize.height) == 2000,
                "rasterizePDFToImage produces valid JPEG with exact dimensions"
            )
        } catch {
            assertCheck(false, "PageSnapshotRenderer test threw unexpected error: \(error)")
        }

        // 8. Free Sideload Mode (dynamic URL scheme, provisioning profile parser, pasteboard handoff)
        do {
            defer { WBlockAppConfiguration.setTestingOverrides(isFreeSideloadMode: nil, appURLScheme: nil) }
            WBlockAppConfiguration.setTestingOverrides(isFreeSideloadMode: true, appURLScheme: "wblockfree")

            let pageID = UUID()
            let freeURL = SavedPageLink.appURL(
                pageID: pageID,
                exportIntent: .pdf,
                pasteboardToken: "tok123456"
            )
            assertCheck(freeURL.scheme == "wblockfree", "SavedPageLink uses dynamic wblockfree scheme in free sideload mode")
            let parsedFree = SavedPageLink.parse(freeURL)
            assertCheck(
                parsedFree.matched
                    && parsedFree.pageID == pageID
                    && parsedFree.exportIntent == .pdf
                    && parsedFree.pasteboardToken == "tok123456",
                "SavedPageLink round-trips wblockfree scheme, UUID, export intent, and pasteboard token"
            )
            let parsedLegacy = SavedPageLink.parse(URL(string: "wblockapp://saved-pages?id=\(pageID.uuidString)")!)
            assertCheck(parsedLegacy.matched && parsedLegacy.pageID == pageID && parsedLegacy.pasteboardToken == nil, "SavedPageLink still accepts wblockapp scheme alongside custom scheme")

            let videoReq = VideoDownloadRequest(title: "Free Video", downloadURL: "https://cdn.example.com/free.mp4")
            let freeVideoURL = VideoDownloadLink.appURL(for: videoReq)
            assertCheck(freeVideoURL?.scheme == "wblockfree", "VideoDownloadLink uses dynamic wblockfree scheme in free sideload mode")
            assertCheck(freeVideoURL.flatMap(VideoDownloadLink.parse)?.downloadURL == "https://cdn.example.com/free.mp4", "VideoDownloadLink parses wblockfree deep links")

            // Provisioning profile XML plist extraction from CMS-wrapped binary blob
            let syntheticProfile = Data([0x30, 0x82, 0x01, 0x00]) + Data("""
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0">
            <dict>
              <key>Entitlements</key>
              <dict>
                <key>com.apple.security.application-groups</key>
                <array>
                  <string>group.skula.wBlock.personal.TEAM123</string>
                </array>
              </dict>
            </dict>
            </plist>
            """.utf8) + Data([0x00, 0xFF, 0xDE, 0xAD])
            let parsedEntitlements = WBlockAppConfiguration.parseProvisioningProfileEntitlements(from: syntheticProfile)
            let groups = parsedEntitlements?["com.apple.security.application-groups"] as? [String]
            assertCheck(
                groups == ["group.skula.wBlock.personal.TEAM123"]
                    && parsedEntitlements?["com.apple.developer.icloud-services"] == nil,
                "parseProvisioningProfileEntitlements extracts App Groups from CMS-wrapped mobileprovision without iCloud"
            )

            // Chunked upload -> SavedPagePasteboardHandoff (LZFSE + binary plist) -> idempotent SavedPageManager.saveHandoff
            let extTempDir = tempDir.appendingPathComponent("ext-sandbox", isDirectory: true)
            let appTempDir = tempDir.appendingPathComponent("app-sandbox", isDirectory: true)
            try FileManager.default.createDirectory(at: extTempDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: appTempDir, withIntermediateDirectories: true)

            let htmlText = "<!DOCTYPE html><html><head><title>Sideload Archive</title></head><body>" + String(repeating: "<p>Offline paragraph content for LZFSE compression.</p>", count: 200) + "</body></html>"
            let htmlData = Data(htmlText.utf8)
            try SavedPageStorage.beginUpload(
                uploadID: "sf_handoff_01",
                title: "Sideload Archive",
                sourceURL: "https://example.com/sideload",
                sourceHost: "example.com",
                fileName: "Sideload Archive.html",
                totalChunks: 1,
                expectedTotalBytes: Int64(htmlData.count),
                resourceCount: 4,
                selectionOnly: false,
                viewportWidth: 390,
                containerURL: extTempDir
            )
            try SavedPageStorage.appendChunk(
                uploadID: "sf_handoff_01",
                chunkIndex: 0,
                base64Data: htmlData.base64EncodedString(),
                containerURL: extTempDir
            )
            let (stagedItem, handoff) = try SavedPageStorage.assembleUploadForHandoff(
                uploadID: "sf_handoff_01",
                containerURL: extTempDir
            )
            assertCheck(
                handoff.isCompressed && handoff.payloadData.count < htmlData.count,
                "SavedPagePasteboardHandoff LZFSE-compresses HTML archives"
            )
            assertCheck(
                SavedPageStorage.loadIndex(containerURL: extTempDir).isEmpty,
                "assembleUploadForHandoff leaves no orphan archive in extension sandbox"
            )

            let encoded = try handoff.encodedEnvelope()
            let decoded = try SavedPagePasteboardHandoff.decodedEnvelope(from: encoded)
            let roundTrippedHTML = try decoded.decodedHTMLData()
            assertCheck(
                decoded == handoff && roundTrippedHTML == htmlData,
                "SavedPagePasteboardHandoff binary plist round-trips exact HTML bytes"
            )

            let appManager = await MainActor.run { SavedPageManager(containerURL: appTempDir) }
            let importedFirst = try await MainActor.run { try appManager.saveHandoff(decoded) }
            let importedSecond = try await MainActor.run { try appManager.saveHandoff(decoded) }
            let appPagesCount = await MainActor.run { appManager.pages.count }
            let savedBytes = SavedPageStorage.fileURL(for: importedFirst, containerURL: appTempDir).flatMap { try? Data(contentsOf: $0) }
            assertCheck(
                importedFirst.id == stagedItem.id
                    && importedSecond.id == stagedItem.id
                    && appPagesCount == 1
                    && importedFirst.viewportWidth == 390
                    && savedBytes == htmlData,
                "SavedPageManager.saveHandoff imports archive idempotently into main app sandbox"
            )
        } catch {
            assertCheck(false, "Free sideload handoff test threw unexpected error: \(error)")
        }

        print("All SingleFile Saved Pages & PDF/Image Export Swift checks passed")
    }
}
