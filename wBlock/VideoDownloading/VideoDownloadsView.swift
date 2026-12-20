//
//  VideoDownloadsView.swift
//  wBlock
//
//  Native video download manager tab: Library (completed videos, built-in
//  playback, folders, export/share) and Queue (active/paused/failed downloads).
//

import SwiftUI
import wBlockCoreService

struct VideoDownloadsView<AddSheet: View, SettingsSheet: View, PlayerSheet: View>: View {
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
    @ViewBuilder var addSheetContent: () -> AddSheet
    @ViewBuilder var settingsSheetContent: () -> SettingsSheet
    @ViewBuilder var playerSheetContent: (VideoDownloadItem, URL, URL?) -> PlayerSheet

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openURL) private var openURL
    @State var selectedSegment: Segment = .library
    @State private var selectedFolderID: UUID? = nil
    @State private var searchText = ""
    @FocusState private var isSearchFocused: Bool

    @State private var showingAddSheet = false
    @State private var showingNewFolderSheet = false
    @State private var newFolderName = ""
    @State private var showingSettingsSheet = false
    @State private var showingImportHTMLPicker = false

    @State private var playingItem: VideoDownloadItem?
    @State var viewingPage: SavedPageItem?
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

    @State var feedbackTitle = ""
    @State var feedbackMessage: String?

    #if os(iOS)
    @State var exportingFile: IdentifiableExportURL?
    @State var sharingFile: IdentifiableExportURL?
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

    private var videoSheetsModifier: VideoSheetsPresentationModifier<AddSheet, SettingsSheet, PlayerSheet> {
        VideoSheetsPresentationModifier(
            downloadManager: downloadManager,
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
            feedbackMessage: $feedbackMessage,
            addSheetContent: addSheetContent,
            settingsSheetContent: settingsSheetContent,
            playerSheetContent: playerSheetContent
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
}
