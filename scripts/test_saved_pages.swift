// Automated tests for SingleFile SavedPageModels, SavedPageStorage,
// SavedPageManager, and WebExtensionRequestHandler chunked archive uploads.
// Run via scripts/run-ci-tests.sh.

import Foundation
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

        // 1. SavedPageLink encode/decode
        do {
            let id = UUID()
            let listURL = SavedPageLink.appURL()
            let detailURL = SavedPageLink.appURL(pageID: id)
            let parsedList = SavedPageLink.parse(listURL)
            let parsedDetail = SavedPageLink.parse(detailURL)
            let parsedOther = SavedPageLink.parse(URL(string: "wblockapp://downloads")!)
            let parsedHttp = SavedPageLink.parse(URL(string: "https://example.com/saved-pages")!)

            assertCheck(parsedList.matched && parsedList.pageID == nil, "SavedPageLink parses wblockapp://saved-pages")
            assertCheck(parsedDetail.matched && parsedDetail.pageID == id, "SavedPageLink round-trips page UUID")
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
            ])
            let appUrl = finishReply["appUrl"] as? String ?? ""
            let pageIDStr = finishReply["pageId"] as? String ?? ""
            assertCheck(
                (finishReply["ok"] as? Bool) == true
                    && UUID(uuidString: pageIDStr) != nil
                    && appUrl.hasPrefix("wblockapp://saved-pages?id="),
                "WebExtensionRequestHandler finishSavedPageUpload persists archive and returns saved-pages deep link"
            )

            let stored = SavedPageStorage.loadIndex(containerURL: handlerDir)
            assertCheck(stored.count == 1 && stored[0].selectionOnly == true, "Native upload appears in SavedPageStorage index")
        }

        print("All SingleFile Saved Pages Swift checks passed")
    }
}
