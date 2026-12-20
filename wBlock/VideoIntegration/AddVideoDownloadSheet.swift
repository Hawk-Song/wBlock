//
//  AddVideoDownloadSheet.swift
//  wBlock
//
//  Thin integration sheet composing `WebPageVideoSnifferSection` (VideoSniffing)
//  with direct download form & enqueueing (VideoDownloading).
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
    @StateObject private var snifferSession = WebPageVideoSnifferSession()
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
        VideoURLValidator.validatedHTTPURL(from: urlText)
    }

    private var looksLikeDirectMedia: Bool {
        VideoURLValidator.looksLikeDirectMediaURL(urlText)
    }

    private var primarySubmitTitle: LocalizedStringKey {
        if !snifferSession.detectedVideos.isEmpty {
            return "Download"
        }
        if validatedURL != nil && !looksLikeDirectMedia {
            return "Parse Page"
        }
        return "Download"
    }

    var body: some View {
        FormActionSheet(
            title: "New Video Download",
            submitTitle: primarySubmitTitle,
            isSubmitDisabled: validatedURL == nil || snifferSession.isParsing,
            onCancel: {
                snifferSession.cancel()
                dismiss()
            },
            onSubmit: handlePrimarySubmit
        ) {
            CompatibleGroupedForm {
                Section {
                    HStack(spacing: 8) {
                        TextField("Video or webpage URL (MP4, .m3u8, .mpd, YouTube…)", text: $urlText)
                            .disableAutocorrection(true)
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            .keyboardType(.URL)
                            #endif
                            .onChange(of: urlText) { _ in
                                snifferSession.resetResults()
                            }
                        Button("Paste") {
                            pasteFromClipboard()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    if validatedURL != nil {
                        HStack(spacing: 8) {
                            if snifferSession.isParsing {
                                ProgressView()
                                    .controlSize(.small)
                                Text("Scanning webpage for videos…")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button("Stop") {
                                    snifferSession.cancel()
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            } else {
                                Button {
                                    startWebPageSniffing()
                                } label: {
                                    Label("Parse Webpage", systemImage: "wand.and.stars")
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)

                                if !looksLikeDirectMedia {
                                    Button("Download URL Directly") {
                                        submitDirectDownload()
                                    }
                                    .buttonStyle(.borderless)
                                    .controlSize(.small)
                                    .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }

                    TextField("Title (optional)", text: $titleText)
                } header: {
                    Text("Video or Webpage URL")
                } footer: {
                    Text("Supports direct MP4/MOV/HLS (.m3u8)/DASH (.mpd) links (including AES-128 & subtitles) or pasting a webpage URL to extract videos automatically.")
                }

                WebPageVideoSnifferResultsSection(
                    session: snifferSession,
                    actionLabel: "Download",
                    onSelectVideo: { video, quality in
                        enqueueSniffedVideo(video, selectedQuality: quality)
                    }
                )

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
        .macSheetSize(width: 520, idealHeight: 460, minHeight: 360)
        #endif
        .onDisappear {
            snifferSession.cancel()
        }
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

    private func handlePrimarySubmit() {
        guard validatedURL != nil else { return }
        if let first = snifferSession.detectedVideos.first {
            enqueueSniffedVideo(first, selectedQuality: snifferSession.selectedQuality(for: first))
            return
        }
        if !looksLikeDirectMedia {
            startWebPageSniffing()
            return
        }
        submitDirectDownload()
    }

    private func startWebPageSniffing() {
        snifferSession.startParsing(urlString: urlText) { detectedTitle in
            if titleText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                titleText = detectedTitle
            }
        }
    }

    private func enqueueSniffedVideo(_ video: SniffedWebVideo, selectedQuality: SniffedVideoQuality?) {
        snifferSession.cancel()
        let request = video.toDownloadRequest(
            selectedQuality: selectedQuality,
            titleOverride: titleText,
            folderID: selectedFolderID
        )
        downloadManager.enqueue(request, startImmediately: true)
        dismiss()
    }

    private func submitDirectDownload() {
        guard validatedURL != nil else { return }
        snifferSession.cancel()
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
            cookieHeader: initialRequest?.cookieHeader,
            folderID: selectedFolderID
        )
        downloadManager.enqueue(request, startImmediately: true)
        dismiss()
    }
}
