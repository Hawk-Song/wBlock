//
//  AddVideoDownloadSheet.swift
//  wBlock
//
//  Manual video download sheet for pasting direct MP4 or HLS (.m3u8) URLs.
//

#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif
import SwiftUI
import wBlockCoreService

struct AddVideoDownloadSheet: View {
    @ObservedObject var downloadManager: VideoDownloadManager
    var initialRequest: VideoDownloadRequest? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var urlText: String
    @State private var titleText: String
    @State private var audioURLText: String
    @State private var selectedFolderID: UUID
    @State private var showAdvancedFields: Bool

    init(downloadManager: VideoDownloadManager, initialRequest: VideoDownloadRequest? = nil) {
        self.downloadManager = downloadManager
        self.initialRequest = initialRequest
        _urlText = State(initialValue: initialRequest?.downloadURL ?? "")
        _titleText = State(initialValue: initialRequest?.title ?? "")
        _audioURLText = State(initialValue: initialRequest?.audioURL ?? "")
        let preferredFolder = initialRequest?.folderID ?? VideoDownloadPreferences.lastFolderID()
        let resolvedFolder = downloadManager.folders.contains(where: { $0.id == preferredFolder })
            ? preferredFolder
            : VideoFolder.defaultFolderUUID
        _selectedFolderID = State(initialValue: resolvedFolder)
        _showAdvancedFields = State(initialValue: !(initialRequest?.audioURL ?? "").isEmpty)
    }

    private var validatedURL: URL? {
        VideoDownloadURLValidator.validatedHTTPURL(from: urlText)
    }

    var body: some View {
        FormActionSheet(
            title: "New Video Download",
            submitTitle: "Download",
            isSubmitDisabled: validatedURL == nil,
            onCancel: { dismiss() },
            onSubmit: submitDownload
        ) {
            CompatibleGroupedForm {
                Section {
                    HStack(spacing: 8) {
                        TextField("https://example.com/video.mp4 or .m3u8", text: $urlText)
                            .disableAutocorrection(true)
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            .keyboardType(.URL)
                            #endif
                        Button("Paste") {
                            pasteFromClipboard()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    TextField("Title (optional)", text: $titleText)
                } header: {
                    Text("Video URL")
                } footer: {
                    Text("Supports direct MP4/MOV links and HLS (.m3u8) playlists, including AES-128 streams.")
                }

                Section {
                    Picker("Save to Folder", selection: $selectedFolderID) {
                        ForEach(downloadManager.folders) { folder in
                            Text(folder.isDefault ? String(localized: "Downloads") : folder.name)
                                .tag(folder.id)
                        }
                    }
                }

                Section {
                    DisclosureGroup("Separate Audio Stream (Optional)", isExpanded: $showAdvancedFields) {
                        TextField("https://example.com/audio.m4a", text: $audioURLText)
                            .disableAutocorrection(true)
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            .keyboardType(.URL)
                            #endif
                    }
                }
            }
        }
        #if os(macOS)
        .macSheetSize(width: 480, idealHeight: 380, minHeight: 320)
        #endif
    }

    private func pasteFromClipboard() {
        #if os(iOS)
        if let pasted = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines), !pasted.isEmpty {
            urlText = pasted
        }
        #elseif os(macOS)
        if let pasted = NSPasteboard.general.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines), !pasted.isEmpty {
            urlText = pasted
        }
        #endif
    }

    private func submitDownload() {
        guard validatedURL != nil else { return }
        let trimmedAudio = audioURLText.trimmingCharacters(in: .whitespacesAndNewlines)
        let request = VideoDownloadRequest(
            title: titleText,
            downloadURL: urlText,
            audioURL: trimmedAudio.isEmpty ? nil : trimmedAudio,
            posterURL: initialRequest?.posterURL,
            sourcePageURL: initialRequest?.sourcePageURL,
            sourceHost: initialRequest?.sourceHost,
            qualityLabel: initialRequest?.qualityLabel,
            referer: initialRequest?.referer,
            userAgent: initialRequest?.userAgent,
            folderID: selectedFolderID
        )
        downloadManager.enqueue(request, startImmediately: true)
        dismiss()
    }
}
