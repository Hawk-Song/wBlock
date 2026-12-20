//
//  VideoSettingsSheet.swift
//  wBlock
//
//  Thin integration sheet composing `VideoSnifferSettingsSection` (VideoSniffing)
//  and `VideoDownloaderSettingsSection` (VideoDownloading) alongside storage stats.
//

import SwiftUI
import wBlockCoreService

internal struct VideoSettingsSheet: View {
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
                .navigationTitle("Video Settings")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        SheetDoneButton { dismiss() }
                    }
                }
        }
        #else
        SheetContainer {
            SheetHeader(title: "Video Settings") { dismiss() }
            settingsForm
        }
        .macSheetSize(width: 440, idealHeight: 460, minHeight: 340)
        #endif
    }

    private var settingsForm: some View {
        CompatibleGroupedForm {
            VideoSnifferSettingsSection()
            VideoDownloaderSettingsSection(downloadManager: downloadManager)

            Section {
                CompatibleLabeledContent("Downloaded Videos", value: "\(downloadManager.completedItems.count)")
                CompatibleLabeledContent(
                    "Storage Used",
                    value: ByteCountFormatter.string(fromByteCount: totalStorageBytes, countStyle: .file)
                )
                CompatibleLabeledContent("Saved Web Pages", value: "\(savedPageManager.pages.count)")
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
