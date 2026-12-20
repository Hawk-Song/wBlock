//
//  VideoDownloadsExportActions.swift
//  wBlock
//
//  Export, Finder/Photos saving, sharing, and HTML archive import actions for VideoDownloadsView.
//

import SwiftUI
import UniformTypeIdentifiers
import wBlockCoreService

#if os(macOS)
import AppKit
#elseif os(iOS)
import Photos
import UIKit
#endif

extension VideoDownloadsView {
    func copyText(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #elseif os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }

    func sanitizedExportFileName(for item: VideoDownloadItem) -> String {
        let base = item.title
            .replacingOccurrences(of: "[/:\\\\*?\"<>|]+", with: "_", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let ext = item.fileExtension.isEmpty ? "mp4" : item.fileExtension
        let stem = base.isEmpty ? "Video" : String(base.prefix(120))
        return stem.lowercased().hasSuffix(".\(ext.lowercased())") ? stem : "\(stem).\(ext)"
    }

    func exportToFiles(_ item: VideoDownloadItem) {
        let sourceURL = downloadManager.fileURL(for: item)
        guard FileManager.default.fileExists(atPath: sourceURL.path) else {
            feedbackTitle = String(localized: "Export Failed")
            feedbackMessage = String(localized: "The downloaded video file could not be found.")
            return
        }

        #if os(macOS)
        presentMacOSSavePanel(
            sourceURL: sourceURL,
            suggestedName: sanitizedExportFileName(for: item),
            allowedTypes: [.mpeg4Movie, .movie]
        )
        #elseif os(iOS)
        exportingFile = IdentifiableExportURL(url: sourceURL)
        #endif
    }

    func secondaryExportAction(_ item: VideoDownloadItem) {
        let sourceURL = downloadManager.fileURL(for: item)
        guard FileManager.default.fileExists(atPath: sourceURL.path) else {
            feedbackTitle = String(localized: "File Unavailable")
            feedbackMessage = String(localized: "The downloaded video file could not be found.")
            return
        }

        #if os(macOS)
        var urlsToReveal = [sourceURL]
        if let subURL = downloadManager.subtitleFileURL(for: item),
           FileManager.default.fileExists(atPath: subURL.path) {
            urlsToReveal.append(subURL)
        }
        NSWorkspace.shared.activateFileViewerSelecting(urlsToReveal)
        #elseif os(iOS)
        saveVideoToPhotos(fileURL: sourceURL)
        #endif
    }

    func shareItem(_ item: VideoDownloadItem) {
        let sourceURL = downloadManager.fileURL(for: item)
        guard FileManager.default.fileExists(atPath: sourceURL.path) else { return }
        presentShare(for: sourceURL)
    }

    func exportSavedPage(_ page: SavedPageItem) {
        guard let sourceURL = savedPageManager.fileURL(for: page) else {
            feedbackTitle = String(localized: "Export Failed")
            feedbackMessage = String(localized: "The saved HTML archive could not be found.")
            return
        }
        #if os(macOS)
        presentMacOSSavePanel(sourceURL: sourceURL, suggestedName: page.fileName, allowedTypes: [.html])
        #elseif os(iOS)
        exportingFile = IdentifiableExportURL(url: sourceURL)
        #endif
    }

    func shareSavedPage(_ page: SavedPageItem) {
        guard let sourceURL = savedPageManager.fileURL(for: page) else { return }
        presentShare(for: sourceURL)
    }

    func handleHTMLImportResult(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            do {
                let imported = try savedPageManager.importHTMLFile(from: url)
                selectedSegment = .pages
                viewingPage = imported
            } catch {
                feedbackTitle = String(localized: "Import Failed")
                feedbackMessage = error.localizedDescription
            }
        case .failure(let error):
            feedbackTitle = String(localized: "Import Failed")
            feedbackMessage = error.localizedDescription
        }
    }

    private func presentShare(for sourceURL: URL) {
        #if os(iOS)
        sharingFile = IdentifiableExportURL(url: sourceURL)
        #elseif os(macOS)
        if let contentView = NSApp.keyWindow?.contentView {
            let picker = NSSharingServicePicker(items: [sourceURL])
            let rect = NSRect(x: contentView.bounds.midX, y: contentView.bounds.midY, width: 1, height: 1)
            picker.show(relativeTo: rect, of: contentView, preferredEdge: .minY)
        }
        #endif
    }

    #if os(macOS)
    private func presentMacOSSavePanel(sourceURL: URL, suggestedName: String, allowedTypes: [UTType]) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = suggestedName
        panel.allowedContentTypes = allowedTypes
        panel.canCreateDirectories = true
        panel.begin { response in
            guard response == .OK, let destination = panel.url else { return }
            Task { @MainActor in
                do {
                    try await Task.detached(priority: .userInitiated) {
                        let fm = FileManager.default
                        if fm.fileExists(atPath: destination.path) {
                            try fm.removeItem(at: destination)
                        }
                        try fm.copyItem(at: sourceURL, to: destination)
                    }.value
                    feedbackTitle = String(localized: "Exported")
                    feedbackMessage = destination.lastPathComponent
                } catch {
                    feedbackTitle = String(localized: "Export Failed")
                    feedbackMessage = error.localizedDescription
                }
            }
        }
    }
    #endif

    #if os(iOS)
    private func saveVideoToPhotos(fileURL: URL) {
        Task { @MainActor in
            let result = await VideoPhotosLibraryExporter.saveVideo(at: fileURL)
            feedbackTitle = result.title
            feedbackMessage = result.message
        }
    }
    #endif
}

#if os(iOS)
private enum VideoPhotosLibraryExporter {
    static func saveVideo(at fileURL: URL) async -> (title: String, message: String) {
        let status = await withCheckedContinuation { continuation in
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { authStatus in
                continuation.resume(returning: authStatus)
            }
        }
        guard status == .authorized || status == .limited else {
            return (
                String(localized: "Photos Access Needed"),
                String(localized: "Allow wBlock to add videos to Photos in Settings.")
            )
        }

        let outcome: (Bool, String?) = await withCheckedContinuation { continuation in
            PHPhotoLibrary.shared().performChanges({
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: fileURL)
            }) { success, error in
                continuation.resume(returning: (success, error?.localizedDescription))
            }
        }

        if outcome.0 {
            return (
                String(localized: "Saved to Photos"),
                String(localized: "The video has been saved to your Photos library.")
            )
        }
        return (
            String(localized: "Save Failed"),
            outcome.1 ?? String(localized: "Could not save this video to Photos.")
        )
    }
}
#endif
