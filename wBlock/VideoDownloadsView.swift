//
//  VideoDownloadsView.swift
//  wBlock
//
//  Native video download manager tab: Library (completed videos, built-in
//  playback, folders, export/share) and Queue (active/paused/failed downloads).
//

import AVFoundation
import Combine
import CoreGraphics
import CoreMedia
import SwiftUI
import UniformTypeIdentifiers
import wBlockCoreService

#if os(macOS)
import AppKit
#elseif os(iOS)
import Photos
import UIKit
#endif

struct VideoDownloadsView: View {
    enum Segment: String, CaseIterable, Identifiable {
        case library
        case queue
        case pages

        var id: String { rawValue }
    }

    @ObservedObject var downloadManager: VideoDownloadManager
    @ObservedObject var savedPageManager: SavedPageManager = .shared
    var openQueueToken: Int = 0
    var openPagesToken: Int = 0
    @Binding var pendingSavedPageNavigation: SavedPageNavigationRequest?
    var searchRequest: Int = 0

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openURL) private var openURL
    @State private var selectedSegment: Segment = .library
    @State private var selectedFolderID: UUID? = nil
    @State private var searchText = ""
    @FocusState private var isSearchFocused: Bool

    @State private var showingAddSheet = false
    @State private var showingNewFolderSheet = false
    @State private var newFolderName = ""
    @State private var showingSettingsSheet = false
    @State private var showingImportHTMLPicker = false

    @State private var playingItem: VideoDownloadItem?
    @State private var viewingPage: SavedPageItem?
    @State private var exportingPageRequest: PageExportSheetRequest?
    @State private var renamingItem: VideoDownloadItem?
    @State private var renameItemText = ""
    @State private var renamingPage: SavedPageItem?
    @State private var renamePageText = ""
    @State private var renamingFolder: VideoFolder?
    @State private var renameFolderText = ""
    @State private var pendingDeleteItem: VideoDownloadItem?
    @State private var pendingDeletePage: SavedPageItem?
    @State private var pendingDeleteFolder: VideoFolder?

    @State private var feedbackTitle = ""
    @State private var feedbackMessage: String?

    #if os(iOS)
    @State private var exportingFile: IdentifiableExportURL?
    @State private var sharingFile: IdentifiableExportURL?
    #endif

    private var baseItemsForSegment: [VideoDownloadItem] {
        switch selectedSegment {
        case .library:
            return downloadManager.completedItems
        case .queue:
            return downloadManager.queueItems
        case .pages:
            return []
        }
    }

    private var filteredItems: [VideoDownloadItem] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return baseItemsForSegment.filter { item in
            if let selectedFolderID, item.folderID != selectedFolderID {
                return false
            }
            guard !query.isEmpty else { return true }
            if item.title.lowercased().contains(query) { return true }
            if let host = item.sourceHost?.lowercased(), host.contains(query) { return true }
            if let quality = item.qualityLabel?.lowercased(), quality.contains(query) { return true }
            return false
        }
    }

    private var filteredPages: [SavedPageItem] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return savedPageManager.pages }
        return savedPageManager.pages.filter { page in
            page.title.lowercased().contains(query)
                || page.displayHost.lowercased().contains(query)
                || page.sourceURL.lowercased().contains(query)
        }
    }

    private var completedCount: Int {
        downloadManager.completedItems.count
    }

    private var queueCount: Int {
        downloadManager.queueItems.count
    }

    private var savedPagesCount: Int {
        savedPageManager.pages.count
    }

    var body: some View {
        mainScrollContent
            .readableIPadContentWidth()
            #if os(iOS)
            .topScrollEdgeEffectCompat()
            .navigationTitle("Downloads")
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { downloadsToolbar }
            .onAppear { handleAppear() }
            .onChangeCompat(of: openQueueToken) { _, newValue in
                guard newValue > 0 else { return }
                selectedSegment = .queue
            }
            .onChangeCompat(of: openPagesToken) { _, newValue in
                guard newValue > 0 else { return }
                savedPageManager.reloadFromDisk()
                selectedSegment = .pages
                openPendingSavedPageIfNeeded()
            }
            .onChangeCompat(of: pendingSavedPageNavigation) { _, newRequest in
                guard newRequest != nil else { return }
                savedPageManager.reloadFromDisk()
                selectedSegment = .pages
                openPendingSavedPageIfNeeded()
            }
            .onChangeCompat(of: searchRequest) { _, newValue in
                guard newValue > 0 else { return }
                isSearchFocused = true
            }
            .modifier(videoSheetsModifier)
            .modifier(savedPageSheetsModifier)
    }

    private var mainScrollContent: some View {
        ScrollView {
            LazyVStack(spacing: 14) {
                headerControls
                if selectedSegment == .pages {
                    pagesListContent
                } else {
                    folderStrip
                    videosListContent
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 24)
        }
    }

    @ViewBuilder
    private var videosListContent: some View {
        if filteredItems.isEmpty {
            emptyStateCard
        } else {
            LazyVStack(spacing: 10) {
                ForEach(filteredItems) { item in
                    if selectedSegment == .library {
                        VideoLibraryRowCard(
                            item: item,
                            fileURL: downloadManager.fileURL(for: item),
                            folderName: downloadManager.folderName(for: item.folderID),
                            showFolderBadge: selectedFolderID == nil,
                            folders: downloadManager.folders,
                            onPlay: { playingItem = item },
                            onExportToFiles: { exportToFiles(item) },
                            onRevealOrSavePhotos: { secondaryExportAction(item) },
                            onShare: { shareItem(item) },
                            onMoveToFolder: { folderID in
                                downloadManager.moveItem(id: item.id, toFolderID: folderID)
                            },
                            onRename: {
                                renameItemText = item.title
                                renamingItem = item
                            },
                            onCopySourceURL: { copyText(item.downloadURL) },
                            onDelete: { pendingDeleteItem = item }
                        )
                    } else {
                        VideoQueueRowCard(
                            item: item,
                            folderName: downloadManager.folderName(for: item.folderID),
                            folders: downloadManager.folders,
                            onPause: { downloadManager.pause(id: item.id) },
                            onResume: { downloadManager.resume(id: item.id) },
                            onRetry: { downloadManager.retry(id: item.id) },
                            onMoveToFolder: { folderID in
                                downloadManager.moveItem(id: item.id, toFolderID: folderID)
                            },
                            onRename: {
                                renameItemText = item.title
                                renamingItem = item
                            },
                            onCopySourceURL: { copyText(item.downloadURL) },
                            onDelete: { pendingDeleteItem = item }
                        )
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var pagesListContent: some View {
        if filteredPages.isEmpty {
            SavedPagesEmptyStateCard(
                hasSearchQuery: !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                onImportHTML: { showingImportHTMLPicker = true }
            )
        } else {
            LazyVStack(spacing: 10) {
                ForEach(filteredPages) { page in
                    SavedPageRowCard(
                        page: page,
                        onOpen: { viewingPage = page },
                        onExportPDF: {
                            exportingPageRequest = PageExportSheetRequest(page: page, initialFormat: .pdf)
                        },
                        onExportImage: {
                            exportingPageRequest = PageExportSheetRequest(page: page, initialFormat: .png)
                        },
                        onExport: { exportSavedPage(page) },
                        onShare: { shareSavedPage(page) },
                        onOpenOriginalURL: {
                            if let url = VideoDownloadURLValidator.validatedHTTPURL(from: page.sourceURL) {
                                openURL(url)
                            }
                        },
                        onCopyOriginalURL: { copyText(page.sourceURL) },
                        onRename: {
                            renamePageText = page.title
                            renamingPage = page
                        },
                        onDelete: { pendingDeletePage = page }
                    )
                }
            }
        }
    }

    @ToolbarContentBuilder
    private var downloadsToolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            if selectedSegment == .pages {
                Button {
                    showingImportHTMLPicker = true
                } label: {
                    Label("Import HTML Archive", systemImage: "square.and.arrow.down")
                }
                .help("Import HTML Archive")
            } else {
                Button {
                    showingAddSheet = true
                } label: {
                    Label("New Video Download", systemImage: "plus")
                }
                .help("New Video Download")

                Button {
                    newFolderName = ""
                    showingNewFolderSheet = true
                } label: {
                    Label("New Folder", systemImage: "folder.badge.plus")
                }
                .help("New Folder")
            }

            Button {
                showingSettingsSheet = true
            } label: {
                Label("Downloader Settings", systemImage: "slider.horizontal.3")
            }
            .help("Downloader Settings")
        }
    }

    private func handleAppear() {
        let consumed = downloadManager.consumePendingExtensionDownloads()
        savedPageManager.reloadFromDisk()
        if pendingSavedPageNavigation != nil {
            selectedSegment = .pages
            openPendingSavedPageIfNeeded()
        } else if !consumed.isEmpty || (completedCount == 0 && queueCount > 0 && selectedSegment != .pages) {
            selectedSegment = .queue
        }
    }

    private func openPendingSavedPageIfNeeded() {
        guard let request = pendingSavedPageNavigation else { return }
        pendingSavedPageNavigation = nil
        guard let targetID = request.pageID,
              let found = savedPageManager.page(withID: targetID) else { return }
        if let exportIntent = request.exportIntent {
            viewingPage = nil
            exportingPageRequest = PageExportSheetRequest(
                page: found,
                initialFormat: exportIntent == .image ? .png : .pdf
            )
        } else {
            exportingPageRequest = nil
            viewingPage = found
        }
    }

    private var videoSheetsModifier: VideoSheetsPresentationModifier {
        VideoSheetsPresentationModifier(
            downloadManager: downloadManager,
            savedPageManager: savedPageManager,
            selectedFolderID: $selectedFolderID,
            showingAddSheet: $showingAddSheet,
            showingNewFolderSheet: $showingNewFolderSheet,
            newFolderName: $newFolderName,
            showingSettingsSheet: $showingSettingsSheet,
            playingItem: $playingItem,
            renamingItem: $renamingItem,
            renameItemText: $renameItemText,
            renamingFolder: $renamingFolder,
            renameFolderText: $renameFolderText,
            pendingDeleteItem: $pendingDeleteItem,
            pendingDeleteFolder: $pendingDeleteFolder,
            feedbackTitle: feedbackTitle,
            feedbackMessage: $feedbackMessage
        )
    }

    private var savedPageSheetsModifier: SavedPageSheetsPresentationModifier {
        #if os(iOS)
        SavedPageSheetsPresentationModifier(
            savedPageManager: savedPageManager,
            viewingPage: $viewingPage,
            exportingPageRequest: $exportingPageRequest,
            renamingPage: $renamingPage,
            renamePageText: $renamePageText,
            pendingDeletePage: $pendingDeletePage,
            showingImportHTMLPicker: $showingImportHTMLPicker,
            onExportPage: { exportSavedPage($0) },
            onSharePage: { shareSavedPage($0) },
            onImportResult: { handleHTMLImportResult($0) },
            exportingFile: $exportingFile,
            sharingFile: $sharingFile
        )
        #else
        SavedPageSheetsPresentationModifier(
            savedPageManager: savedPageManager,
            viewingPage: $viewingPage,
            exportingPageRequest: $exportingPageRequest,
            renamingPage: $renamingPage,
            renamePageText: $renamePageText,
            pendingDeletePage: $pendingDeletePage,
            showingImportHTMLPicker: $showingImportHTMLPicker,
            onExportPage: { exportSavedPage($0) },
            onSharePage: { shareSavedPage($0) },
            onImportResult: { handleHTMLImportResult($0) }
        )
        #endif
    }

    // MARK: - Header Controls

    private var headerControls: some View {
        VStack(spacing: 10) {
            Picker("Section", selection: $selectedSegment) {
                Text(libraryTabTitle).tag(Segment.library)
                Text(queueTabTitle).tag(Segment.queue)
                Text(pagesTabTitle).tag(Segment.pages)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)

                TextField(selectedSegment == .pages ? "Search saved pages" : "Search downloads", text: $searchText)
                    .textFieldStyle(.plain)
                    .focused($isSearchFocused)
                    .disableAutocorrection(true)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif

                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(
                Color.groupFill,
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
        }
    }

    private var libraryTabTitle: String {
        let base = String(localized: "Library")
        return completedCount > 0 ? "\(base) (\(completedCount))" : base
    }

    private var queueTabTitle: String {
        let base = String(localized: "Queue")
        return queueCount > 0 ? "\(base) (\(queueCount))" : base
    }

    private var pagesTabTitle: String {
        let base = String(localized: "Pages")
        return savedPagesCount > 0 ? "\(base) (\(savedPagesCount))" : base
    }

    // MARK: - Folder Strip

    private var folderStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                FolderChip(
                    title: String(localized: "All"),
                    count: baseItemsForSegment.count,
                    isSelected: selectedFolderID == nil
                ) {
                    withMotion(.micro, reduceMotion: reduceMotion) {
                        selectedFolderID = nil
                    }
                }

                ForEach(downloadManager.folders) { folder in
                    let count = baseItemsForSegment.filter { $0.folderID == folder.id }.count
                    FolderChip(
                        title: folder.isDefault ? String(localized: "Downloads") : folder.name,
                        count: count,
                        isSelected: selectedFolderID == folder.id
                    ) {
                        withMotion(.micro, reduceMotion: reduceMotion) {
                            selectedFolderID = folder.id
                        }
                    }
                    .contextMenu {
                        if !folder.isDefault {
                            Button {
                                renameFolderText = folder.name
                                renamingFolder = folder
                            } label: {
                                Label("Rename Folder", systemImage: "pencil")
                            }
                            Button(role: .destructive) {
                                pendingDeleteFolder = folder
                            } label: {
                                Label("Delete Folder", systemImage: "trash")
                            }
                        }
                    }
                }

                Button {
                    newFolderName = ""
                    showingNewFolderSheet = true
                } label: {
                    Image(systemName: "plus")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.groupFill, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("New Folder")
            }
            .padding(.vertical, 2)
        }
    }

    // MARK: - Empty State

    private var emptyStateCard: some View {
        VStack(spacing: 12) {
            Image(systemName: selectedSegment == .library ? "film.stack" : "arrow.down.circle")
                .font(.system(size: 36, weight: .light))
                .foregroundStyle(.secondary)
                .padding(.top, 8)

            Text(emptyStateTitle)
                .font(.headline)

            Text(emptyStateSubtitle)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)

            Button {
                showingAddSheet = true
            } label: {
                Label("Add Video URL", systemImage: "plus")
            }
            .primaryActionButtonStyle()
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
        .padding(.horizontal, 20)
        .background(
            Color.groupFill,
            in: RoundedRectangle(cornerRadius: DesignRadius.card, style: .continuous)
        )
    }

    private var emptyStateTitle: LocalizedStringKey {
        if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "No Matching Videos"
        }
        return selectedSegment == .library ? "No Downloaded Videos" : "Download Queue is Empty"
    }

    private var emptyStateSubtitle: LocalizedStringKey {
        if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Try a different search term or folder."
        }
        return selectedSegment == .library
            ? "Videos detected by the wBlock Safari extension or added manually will appear here."
            : "Start a download from the Safari popup or tap + to paste an MP4 or HLS (.m3u8) link."
    }

    // MARK: - Actions & Export

    private func copyText(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #elseif os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }

    private func sanitizedExportFileName(for item: VideoDownloadItem) -> String {
        let base = item.title
            .replacingOccurrences(of: "[/:\\\\*?\"<>|]+", with: "_", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let ext = item.fileExtension.isEmpty ? "mp4" : item.fileExtension
        let stem = base.isEmpty ? "Video" : String(base.prefix(120))
        return stem.lowercased().hasSuffix(".\(ext.lowercased())") ? stem : "\(stem).\(ext)"
    }

    private func exportToFiles(_ item: VideoDownloadItem) {
        let sourceURL = downloadManager.fileURL(for: item)
        guard FileManager.default.fileExists(atPath: sourceURL.path) else {
            feedbackTitle = String(localized: "Export Failed")
            feedbackMessage = String(localized: "The downloaded video file could not be found.")
            return
        }

        #if os(macOS)
        let panel = NSSavePanel()
        panel.nameFieldStringValue = sanitizedExportFileName(for: item)
        panel.allowedContentTypes = [.mpeg4Movie, .movie]
        panel.canCreateDirectories = true
        panel.begin { response in
            guard response == .OK, let destination = panel.url else { return }
            Task { @MainActor in
                do {
                    try await Task.detached(priority: .userInitiated) {
                        try Self.copyExportedFile(from: sourceURL, to: destination)
                    }.value
                    feedbackTitle = String(localized: "Exported")
                    feedbackMessage = destination.lastPathComponent
                } catch {
                    feedbackTitle = String(localized: "Export Failed")
                    feedbackMessage = error.localizedDescription
                }
            }
        }
        #elseif os(iOS)
        exportingFile = IdentifiableExportURL(url: sourceURL)
        #endif
    }

    #if os(macOS)
    private nonisolated static func copyExportedFile(from sourceURL: URL, to destination: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) {
            try fm.removeItem(at: destination)
        }
        try fm.copyItem(at: sourceURL, to: destination)
    }
    #endif

    private func secondaryExportAction(_ item: VideoDownloadItem) {
        let sourceURL = downloadManager.fileURL(for: item)
        guard FileManager.default.fileExists(atPath: sourceURL.path) else {
            feedbackTitle = String(localized: "File Unavailable")
            feedbackMessage = String(localized: "The downloaded video file could not be found.")
            return
        }

        #if os(macOS)
        NSWorkspace.shared.activateFileViewerSelecting([sourceURL])
        #elseif os(iOS)
        saveVideoToPhotos(fileURL: sourceURL)
        #endif
    }

    private func shareItem(_ item: VideoDownloadItem) {
        let sourceURL = downloadManager.fileURL(for: item)
        guard FileManager.default.fileExists(atPath: sourceURL.path) else { return }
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

    private func exportSavedPage(_ page: SavedPageItem) {
        guard let sourceURL = savedPageManager.fileURL(for: page) else {
            feedbackTitle = String(localized: "Export Failed")
            feedbackMessage = String(localized: "The saved HTML archive could not be found.")
            return
        }
        #if os(macOS)
        let panel = NSSavePanel()
        panel.nameFieldStringValue = page.fileName
        panel.allowedContentTypes = [.html]
        panel.canCreateDirectories = true
        panel.begin { response in
            guard response == .OK, let destination = panel.url else { return }
            Task { @MainActor in
                do {
                    try await Task.detached(priority: .userInitiated) {
                        try Self.copyExportedFile(from: sourceURL, to: destination)
                    }.value
                    feedbackTitle = String(localized: "Exported")
                    feedbackMessage = destination.lastPathComponent
                } catch {
                    feedbackTitle = String(localized: "Export Failed")
                    feedbackMessage = error.localizedDescription
                }
            }
        }
        #elseif os(iOS)
        exportingFile = IdentifiableExportURL(url: sourceURL)
        #endif
    }

    private func shareSavedPage(_ page: SavedPageItem) {
        guard let sourceURL = savedPageManager.fileURL(for: page) else { return }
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

    private func handleHTMLImportResult(_ result: Result<[URL], Error>) {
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

    #if os(iOS)
    private func saveVideoToPhotos(fileURL: URL) {
        Task { @MainActor in
            let result = await Self.performSaveVideoToPhotos(fileURL: fileURL)
            feedbackTitle = result.title
            feedbackMessage = result.message
        }
    }

    private nonisolated static func performSaveVideoToPhotos(fileURL: URL) async -> (title: String, message: String) {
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
    #endif
}

// MARK: - Folder Chip

private struct FolderChip: View {
    let title: String
    let count: Int
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Text(title)
                    .font(.subheadline.weight(isSelected ? .semibold : .regular))
                if count > 0 {
                    Text("\(count)")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(
                            isSelected ? Color.white.opacity(0.22) : Color.primary.opacity(0.08),
                            in: Capsule()
                        )
                }
            }
            .foregroundStyle(isSelected ? Color.white : Color.primary)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(
                isSelected ? Color.accentColor : Color.groupFill,
                in: Capsule()
            )
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Queue Row

private struct VideoQueueRowCard: View {
    let item: VideoDownloadItem
    let folderName: String
    let folders: [VideoFolder]
    let onPause: () -> Void
    let onResume: () -> Void
    let onRetry: () -> Void
    let onMoveToFolder: (UUID) -> Void
    let onRename: () -> Void
    let onCopySourceURL: () -> Void
    let onDelete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                VideoThumbnailView(
                    posterURL: item.posterURL,
                    localVideoURL: nil,
                    badgeText: item.isHLS ? "HLS" : item.fileExtension.uppercased(),
                    width: 72,
                    height: 48
                )

                VStack(alignment: .leading, spacing: 4) {
                    Text(item.title)
                        .font(.headline)
                        .lineLimit(2)

                    HStack(spacing: 6) {
                        if let host = item.sourceHost, !host.isEmpty {
                            Text(host)
                                .lineLimit(1)
                        }
                        if let quality = item.qualityLabel, !quality.isEmpty {
                            Text("·")
                            Text(quality)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                Spacer(minLength: 4)

                HStack(spacing: 6) {
                    primaryStateButton
                    Button(role: .destructive, action: onDelete) {
                        Image(systemName: "trash")
                            .font(.subheadline)
                            .frame(width: 28, height: 28)
                            .background(Color.primary.opacity(0.06), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Delete")
                }
            }

            ProgressView(value: min(max(item.progress, 0), 1))
                .tint(item.status == .failed ? .red : .accentColor)

            HStack(spacing: 8) {
                if item.status == .processing {
                    ProgressView()
                        .controlSize(.mini)
                }
                Text(statusSummary)
                    .font(.caption)
                    .foregroundStyle(item.status == .failed ? .red : .secondary)
                    .lineLimit(2)

                Spacer()

                if item.status == .downloading || item.status == .paused {
                    Text("\(Int((min(max(item.progress, 0), 1) * 100).rounded()))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(14)
        .background(
            Color.groupFill,
            in: RoundedRectangle(cornerRadius: DesignRadius.card, style: .continuous)
        )
        .contextMenu {
            queueContextMenuItems
        }
    }

    @ViewBuilder
    private var primaryStateButton: some View {
        switch item.status {
        case .downloading, .pending:
            Button(action: onPause) {
                Image(systemName: "pause.fill")
                    .font(.subheadline)
                    .frame(width: 28, height: 28)
                    .background(Color.accentColor.opacity(0.15), in: Circle())
                    .foregroundStyle(Color.accentColor)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Pause")
        case .paused:
            Button(action: onResume) {
                Image(systemName: "play.fill")
                    .font(.subheadline)
                    .frame(width: 28, height: 28)
                    .background(Color.accentColor.opacity(0.15), in: Circle())
                    .foregroundStyle(Color.accentColor)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Resume")
        case .failed:
            Button(action: onRetry) {
                Image(systemName: "arrow.clockwise")
                    .font(.subheadline)
                    .frame(width: 28, height: 28)
                    .background(Color.orange.opacity(0.18), in: Circle())
                    .foregroundStyle(.orange)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Retry")
        case .processing, .completed:
            EmptyView()
        @unknown default:
            EmptyView()
        }
    }

    private var statusSummary: String {
        switch item.status {
        case .pending:
            return String(localized: "Waiting…")
        case .downloading:
            var parts: [String] = []
            if !item.speedText.isEmpty {
                parts.append(item.speedText)
            }
            if item.downloadedBytes > 0 {
                let down = ByteCountFormatter.string(fromByteCount: item.downloadedBytes, countStyle: .file)
                if let total = item.totalBytes, total > 0 {
                    let tot = ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
                    parts.append("\(down) / \(tot)")
                } else {
                    parts.append(down)
                }
            }
            return parts.isEmpty ? String(localized: "Downloading…") : parts.joined(separator: " · ")
        case .paused:
            return String(localized: "Paused")
        case .processing:
            return String(localized: "Packaging MP4…")
        case .failed:
            return item.errorMessage ?? String(localized: "Download failed")
        case .completed:
            return String(localized: "Completed")
        @unknown default:
            return ""
        }
    }

    @ViewBuilder
    private var queueContextMenuItems: some View {
        switch item.status {
        case .downloading, .pending:
            Button(action: onPause) {
                Label("Pause", systemImage: "pause.fill")
            }
        case .paused:
            Button(action: onResume) {
                Label("Resume", systemImage: "play.fill")
            }
        case .failed:
            Button(action: onRetry) {
                Label("Retry", systemImage: "arrow.clockwise")
            }
        case .processing, .completed:
            EmptyView()
        @unknown default:
            EmptyView()
        }

        Menu("Move to Folder") {
            ForEach(folders) { folder in
                Button {
                    onMoveToFolder(folder.id)
                } label: {
                    HStack {
                        Text(folder.isDefault ? String(localized: "Downloads") : folder.name)
                        if folder.id == item.folderID {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        }

        Button(action: onRename) {
            Label("Rename", systemImage: "pencil")
        }

        Button(action: onCopySourceURL) {
            Label("Copy Source URL", systemImage: "doc.on.doc")
        }

        Divider()

        Button(role: .destructive, action: onDelete) {
            Label("Delete", systemImage: "trash")
        }
    }
}

// MARK: - Library Row

private struct VideoLibraryRowCard: View {
    let item: VideoDownloadItem
    let fileURL: URL
    let folderName: String
    let showFolderBadge: Bool
    let folders: [VideoFolder]
    let onPlay: () -> Void
    let onExportToFiles: () -> Void
    let onRevealOrSavePhotos: () -> Void
    let onShare: () -> Void
    let onMoveToFolder: (UUID) -> Void
    let onRename: () -> Void
    let onCopySourceURL: () -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onPlay) {
                HStack(spacing: 12) {
                    VideoThumbnailView(
                        posterURL: item.posterURL,
                        localVideoURL: fileURL,
                        badgeText: formattedDuration(item.durationSeconds),
                        showPlayOverlay: true,
                        width: 108,
                        height: 62
                    )

                    VStack(alignment: .leading, spacing: 5) {
                        Text(item.title)
                            .font(.headline)
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)

                        HStack(spacing: 6) {
                            if let host = item.sourceHost, !host.isEmpty {
                                Text(host)
                                    .lineLimit(1)
                            }
                            if item.fileSizeBytes > 0 {
                                if let host = item.sourceHost, !host.isEmpty {
                                    Text("·")
                                }
                                Text(ByteCountFormatter.string(fromByteCount: item.fileSizeBytes, countStyle: .file))
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)

                        HStack(spacing: 6) {
                            if let quality = item.qualityLabel, !quality.isEmpty {
                                MetadataPill(text: quality)
                            }
                            MetadataPill(text: item.isHLS ? "HLS → MP4" : item.fileExtension.uppercased())
                            if showFolderBadge {
                                MetadataPill(text: folderName == "Downloads" ? String(localized: "Downloads") : folderName)
                            }
                        }
                    }

                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Menu {
                libraryMenuItems
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .frame(width: 32, height: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("More Actions")
        }
        .padding(12)
        .background(
            Color.groupFill,
            in: RoundedRectangle(cornerRadius: DesignRadius.card, style: .continuous)
        )
        .contextMenu {
            libraryMenuItems
        }
    }

    @ViewBuilder
    private var libraryMenuItems: some View {
        Button(action: onPlay) {
            Label("Play", systemImage: "play.fill")
        }

        Divider()

        Button(action: onExportToFiles) {
            Label("Save to Files", systemImage: "folder")
        }

        #if os(macOS)
        Button(action: onRevealOrSavePhotos) {
            Label("Reveal in Finder", systemImage: "arrow.up.forward.square")
        }
        if #available(macOS 13.0, *) {
            ShareLink(item: fileURL) {
                Label("Share", systemImage: "square.and.arrow.up")
            }
        } else {
            Button(action: onShare) {
                Label("Share", systemImage: "square.and.arrow.up")
            }
        }
        #elseif os(iOS)
        Button(action: onRevealOrSavePhotos) {
            Label("Save to Photos", systemImage: "photo.on.rectangle.angled")
        }
        Button(action: onShare) {
            Label("Share", systemImage: "square.and.arrow.up")
        }
        #endif

        Divider()

        Menu("Move to Folder") {
            ForEach(folders) { folder in
                Button {
                    onMoveToFolder(folder.id)
                } label: {
                    HStack {
                        Text(folder.isDefault ? String(localized: "Downloads") : folder.name)
                        if folder.id == item.folderID {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        }

        Button(action: onRename) {
            Label("Rename", systemImage: "pencil")
        }

        Button(action: onCopySourceURL) {
            Label("Copy Source URL", systemImage: "doc.on.doc")
        }

        Divider()

        Button(role: .destructive, action: onDelete) {
            Label("Delete", systemImage: "trash")
        }
    }

    private func formattedDuration(_ seconds: Double) -> String? {
        guard seconds.isFinite && seconds >= 1 else { return nil }
        let total = Int(seconds.rounded())
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }
}

// MARK: - Thumbnail & Metadata Pill

private struct MetadataPill: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.primary.opacity(0.07), in: Capsule())
    }
}

private struct VideoThumbnailView: View {
    let posterURL: String?
    let localVideoURL: URL?
    let badgeText: String?
    var showPlayOverlay: Bool = false
    let width: CGFloat
    let height: CGFloat

    @State private var localThumbnail: CGImage?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(0.09))

            if let localThumbnail {
                Image(decorative: localThumbnail, scale: 1.0)
                    .resizable()
                    .scaledToFill()
            } else if let posterURL, let url = URL(string: posterURL) {
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image):
                        image
                            .resizable()
                            .scaledToFill()
                    default:
                        placeholderIcon
                    }
                }
            } else {
                placeholderIcon
            }

            if showPlayOverlay {
                Image(systemName: "play.circle.fill")
                    .font(.title2)
                    .foregroundStyle(.white.opacity(0.9))
                    .shadow(color: .black.opacity(0.45), radius: 3, y: 1)
            }

            if let badgeText, !badgeText.isEmpty {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        Text(badgeText)
                            .font(.system(size: 10, weight: .semibold, design: .rounded))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Color.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                            .padding(4)
                    }
                }
            }
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .task(id: localVideoURL) {
            guard localThumbnail == nil, let localVideoURL else { return }
            localThumbnail = await Self.generateThumbnail(for: localVideoURL)
        }
    }

    private var placeholderIcon: some View {
        Image(systemName: "film")
            .font(.title3)
            .foregroundStyle(.secondary)
    }

    private static func generateThumbnail(for fileURL: URL) async -> CGImage? {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        return await Task.detached(priority: .utility) {
            let asset = AVURLAsset(url: fileURL)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 320, height: 180)
            let preferredTime = CMTime(seconds: 1, preferredTimescale: 600)

            if #available(iOS 16.0, macOS 13.0, *) {
                if let image = try? await generator.image(at: preferredTime).image {
                    return image
                }
                return try? await generator.image(at: .zero).image
            } else {
                if let image = try? generator.copyCGImage(at: preferredTime, actualTime: nil) {
                    return image
                }
                return try? generator.copyCGImage(at: .zero, actualTime: nil)
            }
        }.value
    }
}

// MARK: - Auxiliary Sheets

private struct FolderNameSheet: View {
    let title: LocalizedStringKey
    let submitTitle: LocalizedStringKey
    @Binding var name: String
    let onCancel: () -> Void
    let onSubmit: () -> Void

    var body: some View {
        FormActionSheet(
            title: title,
            submitTitle: submitTitle,
            isSubmitDisabled: name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            onCancel: onCancel,
            onSubmit: onSubmit
        ) {
            CompatibleGroupedForm {
                Section {
                    TextField("Name", text: $name)
                }
            }
        }
        #if os(macOS)
        .macSheetSize(width: 380, idealHeight: 190, minHeight: 170)
        #endif
    }
}

private struct VideoDownloaderSettingsSheet: View {
    @ObservedObject var downloadManager: VideoDownloadManager
    @ObservedObject var savedPageManager: SavedPageManager
    @Environment(\.dismiss) private var dismiss

    private var totalStorageBytes: Int64 {
        downloadManager.completedItems.reduce(0) { $0 + max(0, $1.fileSizeBytes) }
    }

    var body: some View {
        #if os(iOS)
        CompatibleNavigationStack {
            settingsForm
                .navigationTitle("Downloader Settings")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        SheetDoneButton { dismiss() }
                    }
                }
        }
        #else
        SheetContainer {
            SheetHeader(title: "Downloader Settings") { dismiss() }
            settingsForm
        }
        .macSheetSize(width: 440, idealHeight: 420, minHeight: 320)
        #endif
    }

    private var settingsForm: some View {
        CompatibleGroupedForm {
            Section {
                Toggle("Detect Videos in Safari", isOn: $downloadManager.isSnifferEnabled)
                #if os(iOS)
                Toggle("Long-Press Video Quick Download", isOn: $downloadManager.isMobileLongPressEnabled)
                #endif
            } header: {
                Text("Safari Extension")
            } footer: {
                #if os(iOS)
                Text("Shows detected MP4 and HLS videos in the wBlock Safari popup. Long-press enables an optional quick-download overlay on mobile web players.")
                #else
                Text("Detects MP4 and HLS (.m3u8) videos on web pages so you can download them from the wBlock Safari popup.")
                #endif
            }

            Section {
                Stepper(
                    value: $downloadManager.concurrency,
                    in: VideoDownloadPreferences.minConcurrency...VideoDownloadPreferences.maxConcurrency
                ) {
                    CompatibleLabeledContent("Concurrent Segments", value: "\(downloadManager.concurrency)")
                }
            } header: {
                Text("Download Engine")
            } footer: {
                Text("Controls how many HLS segments or HTTP range chunks download in parallel.")
            }

            Section {
                CompatibleLabeledContent(
                    "Downloaded Videos",
                    value: "\(downloadManager.completedItems.count)"
                )
                CompatibleLabeledContent(
                    "Storage Used",
                    value: ByteCountFormatter.string(fromByteCount: totalStorageBytes, countStyle: .file)
                )
                CompatibleLabeledContent(
                    "Saved Web Pages",
                    value: "\(savedPageManager.pages.count)"
                )
                CompatibleLabeledContent(
                    "Web Archive Storage",
                    value: ByteCountFormatter.string(fromByteCount: savedPageManager.totalStorageBytes, countStyle: .file)
                )
            } header: {
                Text("Storage")
            }
        }
    }
}

private struct VideoSheetsPresentationModifier: ViewModifier {
    @ObservedObject var downloadManager: VideoDownloadManager
    @ObservedObject var savedPageManager: SavedPageManager
    @Binding var selectedFolderID: UUID?
    @Binding var showingAddSheet: Bool
    @Binding var showingNewFolderSheet: Bool
    @Binding var newFolderName: String
    @Binding var showingSettingsSheet: Bool
    @Binding var playingItem: VideoDownloadItem?
    @Binding var renamingItem: VideoDownloadItem?
    @Binding var renameItemText: String
    @Binding var renamingFolder: VideoFolder?
    @Binding var renameFolderText: String
    @Binding var pendingDeleteItem: VideoDownloadItem?
    @Binding var pendingDeleteFolder: VideoFolder?
    let feedbackTitle: String
    @Binding var feedbackMessage: String?

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $showingAddSheet) {
                AddVideoDownloadSheet(downloadManager: downloadManager)
            }
            .sheet(isPresented: $showingNewFolderSheet) {
                FolderNameSheet(
                    title: "New Folder",
                    submitTitle: "Create",
                    name: $newFolderName,
                    onCancel: { showingNewFolderSheet = false },
                    onSubmit: {
                        if let created = downloadManager.createFolder(name: newFolderName) {
                            selectedFolderID = created.id
                        }
                        showingNewFolderSheet = false
                    }
                )
            }
            .sheet(item: $renamingFolder) { folder in
                FolderNameSheet(
                    title: "Rename Folder",
                    submitTitle: "Save",
                    name: $renameFolderText,
                    onCancel: { renamingFolder = nil },
                    onSubmit: {
                        downloadManager.renameFolder(id: folder.id, newName: renameFolderText)
                        renamingFolder = nil
                    }
                )
            }
            .sheet(item: $renamingItem) { item in
                FolderNameSheet(
                    title: "Rename Video",
                    submitTitle: "Save",
                    name: $renameItemText,
                    onCancel: { renamingItem = nil },
                    onSubmit: {
                        downloadManager.renameItem(id: item.id, newTitle: renameItemText)
                        renamingItem = nil
                    }
                )
            }
            .sheet(item: $playingItem) { item in
                VideoPlayerSheet(item: item, fileURL: downloadManager.fileURL(for: item))
            }
            .sheet(isPresented: $showingSettingsSheet) {
                VideoDownloaderSettingsSheet(
                    downloadManager: downloadManager,
                    savedPageManager: savedPageManager
                )
            }
            .alert("Delete Video?", isPresented: Binding(
                get: { pendingDeleteItem != nil },
                set: { if !$0 { pendingDeleteItem = nil } }
            ), presenting: pendingDeleteItem) { item in
                Button("Cancel", role: .cancel) { pendingDeleteItem = nil }
                Button("Delete", role: .destructive) {
                    downloadManager.delete(id: item.id)
                    pendingDeleteItem = nil
                }
            } message: { item in
                Text(item.title)
            }
            .alert("Delete Folder?", isPresented: Binding(
                get: { pendingDeleteFolder != nil },
                set: { if !$0 { pendingDeleteFolder = nil } }
            ), presenting: pendingDeleteFolder) { folder in
                Button("Cancel", role: .cancel) { pendingDeleteFolder = nil }
                Button("Delete", role: .destructive) {
                    if selectedFolderID == folder.id {
                        selectedFolderID = nil
                    }
                    downloadManager.deleteFolder(id: folder.id)
                    pendingDeleteFolder = nil
                }
            } message: { _ in
                Text("Videos inside this folder will be moved to Downloads.")
            }
            .alert(feedbackTitle, isPresented: Binding(
                get: { feedbackMessage != nil },
                set: { if !$0 { feedbackMessage = nil } }
            )) {
                Button("OK", role: .cancel) { feedbackMessage = nil }
            } message: {
                Text(feedbackMessage ?? "")
            }
    }
}

private struct SavedPageSheetsPresentationModifier: ViewModifier {
    @ObservedObject var savedPageManager: SavedPageManager
    @Binding var viewingPage: SavedPageItem?
    @Binding var exportingPageRequest: PageExportSheetRequest?
    @Binding var renamingPage: SavedPageItem?
    @Binding var renamePageText: String
    @Binding var pendingDeletePage: SavedPageItem?
    @Binding var showingImportHTMLPicker: Bool
    let onExportPage: (SavedPageItem) -> Void
    let onSharePage: (SavedPageItem) -> Void
    let onImportResult: (Result<[URL], Error>) -> Void
    #if os(iOS)
    @Binding var exportingFile: IdentifiableExportURL?
    @Binding var sharingFile: IdentifiableExportURL?
    #endif

    func body(content: Content) -> some View {
        content
            .sheet(item: $viewingPage) { page in
                if let fileURL = savedPageManager.fileURL(for: page) {
                    SavedPageViewerSheet(
                        page: page,
                        fileURL: fileURL,
                        onExport: { onExportPage(page) },
                        onShare: { onSharePage(page) }
                    )
                }
            }
            .sheet(item: $exportingPageRequest) { request in
                if let fileURL = savedPageManager.fileURL(for: request.page) {
                    SavedPageExportSheet(
                        page: request.page,
                        fileURL: fileURL,
                        initialFormat: request.initialFormat
                    )
                }
            }
            .sheet(item: $renamingPage) { page in
                FolderNameSheet(
                    title: "Rename Saved Page",
                    submitTitle: "Save",
                    name: $renamePageText,
                    onCancel: { renamingPage = nil },
                    onSubmit: {
                        savedPageManager.rename(id: page.id, newTitle: renamePageText)
                        renamingPage = nil
                    }
                )
            }
            .fileImporter(
                isPresented: $showingImportHTMLPicker,
                allowedContentTypes: [.html],
                allowsMultipleSelection: false,
                onCompletion: onImportResult
            )
            #if os(iOS)
            .sheet(item: $exportingFile) { exportURL in
                DocumentExportPicker(fileURL: exportURL.url)
            }
            .sheet(item: $sharingFile) { shareURL in
                ActivityShareSheet(activityItems: [shareURL.url])
            }
            #endif
            .alert("Delete Saved Page?", isPresented: Binding(
                get: { pendingDeletePage != nil },
                set: { if !$0 { pendingDeletePage = nil } }
            ), presenting: pendingDeletePage) { page in
                Button("Cancel", role: .cancel) { pendingDeletePage = nil }
                Button("Delete", role: .destructive) {
                    savedPageManager.delete(id: page.id)
                    pendingDeletePage = nil
                }
            } message: { page in
                Text(page.title)
            }
    }
}

#if os(iOS)
private struct IdentifiableExportURL: Identifiable {
    let id = UUID()
    let url: URL
}

private struct DocumentExportPicker: UIViewControllerRepresentable {
    let fileURL: URL

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        UIDocumentPickerViewController(forExporting: [fileURL], asCopy: true)
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}
}

private struct ActivityShareSheet: UIViewControllerRepresentable {
    let activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
#endif

struct VideoDownloadsEventBridge: ViewModifier {
    let tabSelection: AppTabSelection
    @Binding var downloadsOpenQueueToken: Int
    @Binding var downloadsOpenPagesToken: Int
    @Binding var pendingSavedPageNavigation: SavedPageNavigationRequest?
    @Binding var activeVideoDownloadCount: Int

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: .wBlockOpenDownloadsRequest)) { note in
                tabSelection.value = 3
                if (note.object as? Bool) == true {
                    downloadsOpenQueueToken += 1
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .wBlockOpenSavedPagesRequest)) { note in
                tabSelection.value = 3
                SavedPageManager.shared.reloadFromDisk()
                if let request = note.object as? SavedPageNavigationRequest {
                    pendingSavedPageNavigation = request
                } else if let pageID = note.object as? UUID {
                    pendingSavedPageNavigation = SavedPageNavigationRequest(pageID: pageID)
                } else {
                    pendingSavedPageNavigation = nil
                }
                downloadsOpenPagesToken += 1
            }
            .onReceive(NotificationCenter.default.publisher(for: .wBlockDownloadVideoRequest)) { note in
                if let request = note.object as? VideoDownloadRequest {
                    VideoDownloadManager.shared.enqueue(request)
                }
                tabSelection.value = 3
                downloadsOpenQueueToken += 1
            }
            .onReceive(
                VideoDownloadManager.shared.$items
                    .map { $0.filter { $0.status != .completed }.count }
                    .removeDuplicates()
            ) { newCount in
                if activeVideoDownloadCount != newCount {
                    activeVideoDownloadCount = newCount
                }
            }
    }
}

