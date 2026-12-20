//
//  VideoDownloadsSheets.swift
//  wBlock
//
//  Auxiliary sheets, presentation modifiers, platform share pickers, and app-level
//  notification bridge for the Video Downloads tab.
//

import Combine
import SwiftUI
import UniformTypeIdentifiers
import wBlockCoreService
#if os(iOS)
import UIKit
#endif

internal struct FolderNameSheet: View {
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

internal struct VideoSheetsPresentationModifier<AddSheet: View, SettingsSheet: View, PlayerSheet: View>: ViewModifier {
    @ObservedObject var downloadManager: VideoDownloadManager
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
    @ViewBuilder let addSheetContent: () -> AddSheet
    @ViewBuilder let settingsSheetContent: () -> SettingsSheet
    @ViewBuilder let playerSheetContent: (VideoDownloadItem, URL, URL?) -> PlayerSheet

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $showingAddSheet) {
                addSheetContent()
            }
            .sheet(isPresented: $showingNewFolderSheet) {
                FolderNameSheet(
                    title: "New Folder", submitTitle: "Create", name: $newFolderName,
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
                    title: "Rename Folder", submitTitle: "Save", name: $renameFolderText,
                    onCancel: { renamingFolder = nil },
                    onSubmit: {
                        downloadManager.renameFolder(id: folder.id, newName: renameFolderText)
                        renamingFolder = nil
                    }
                )
            }
            .sheet(item: $renamingItem) { item in
                FolderNameSheet(
                    title: "Rename Video", submitTitle: "Save", name: $renameItemText,
                    onCancel: { renamingItem = nil },
                    onSubmit: {
                        downloadManager.renameItem(id: item.id, newTitle: renameItemText)
                        renamingItem = nil
                    }
                )
            }
            .sheet(item: $playingItem) { item in
                playerSheetContent(
                    item,
                    downloadManager.fileURL(for: item),
                    downloadManager.subtitleFileURL(for: item)
                )
            }
            .sheet(isPresented: $showingSettingsSheet) {
                settingsSheetContent()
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
                    if selectedFolderID == folder.id { selectedFolderID = nil }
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

internal struct SavedPageSheetsPresentationModifier: ViewModifier {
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
                        page: page, fileURL: fileURL,
                        onExport: { onExportPage(page) }, onShare: { onSharePage(page) }
                    )
                }
            }
            .sheet(item: $exportingPageRequest) { request in
                if let fileURL = savedPageManager.fileURL(for: request.page) {
                    SavedPageExportSheet(page: request.page, fileURL: fileURL, initialFormat: request.initialFormat)
                }
            }
            .sheet(item: $renamingPage) { page in
                FolderNameSheet(
                    title: "Rename Saved Page", submitTitle: "Save", name: $renamePageText,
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
            .sheet(item: $exportingFile) { exportURL in DocumentExportPicker(fileURL: exportURL.url) }
            .sheet(item: $sharingFile) { shareURL in ActivityShareSheet(activityItems: [shareURL.url]) }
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
internal struct IdentifiableExportURL: Identifiable {
    let id = UUID()
    let url: URL
}

internal struct DocumentExportPicker: UIViewControllerRepresentable {
    let fileURL: URL
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        UIDocumentPickerViewController(forExporting: [fileURL], asCopy: true)
    }
    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}
}

internal struct ActivityShareSheet: UIViewControllerRepresentable {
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
                if (note.object as? Bool) == true { downloadsOpenQueueToken += 1 }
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
                if activeVideoDownloadCount != newCount { activeVideoDownloadCount = newCount }
            }
    }
}
