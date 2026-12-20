//
//  VideoFeatureTabView.swift
//  wBlock
//
//  App-level UI composition root assembling the three decoupled domains:
//  VideoDownloading (list/queue), VideoSniffing (webpage capture/settings),
//  and VideoPlayback (standalone native AVKit player).
//

import SwiftUI
import wBlockCoreService

struct VideoFeatureTabView: View {
    @ObservedObject var downloadManager: VideoDownloadManager
    @ObservedObject var savedPageManager: SavedPageManager = .shared
    var openQueueToken: Int = 0
    var openPagesToken: Int = 0
    @Binding var pendingSavedPageNavigation: SavedPageNavigationRequest?
    var searchRequest: Int = 0

    var body: some View {
        VideoDownloadsView(
            downloadManager: downloadManager,
            savedPageManager: savedPageManager,
            openQueueToken: openQueueToken,
            openPagesToken: openPagesToken,
            pendingSavedPageNavigation: $pendingSavedPageNavigation,
            searchRequest: searchRequest,
            addSheetContent: {
                AddVideoDownloadSheet(downloadManager: downloadManager)
            },
            settingsSheetContent: {
                VideoSettingsSheet(
                    downloadManager: downloadManager,
                    savedPageManager: savedPageManager
                )
            },
            playerSheetContent: { item, fileURL, subtitleURL in
                VideoPlayerSheet(
                    media: item.makePlaybackMedia(fileURL: fileURL, subtitleURL: subtitleURL)
                )
            }
        )
    }
}
