//
//  VideoDownloaderSettingsSection.swift
//  wBlock
//
//  Self-contained settings section for the VideoDownloading domain:
//  segment concurrency, preferred audio/subtitle language, 403 auto-refresh,
//  and background download strategy. Zero sniffing or playback coupling.
//

import SwiftUI
import wBlockCoreService

internal struct VideoDownloaderSettingsSection: View {
    @ObservedObject var downloadManager: VideoDownloadManager
    @State private var preferredLanguage: String
    @State private var autoRefreshExpired: Bool
    @State private var backgroundEnabled: Bool

    private static let languageChoices: [(code: String, label: String)] = [
        ("", "Auto (Default)"),
        ("en", "English"),
        ("zh", "中文"),
        ("ja", "日本語"),
        ("ko", "한국어"),
        ("es", "Español"),
        ("fr", "Français"),
        ("de", "Deutsch"),
    ]

    init(downloadManager: VideoDownloadManager) {
        self.downloadManager = downloadManager
        _preferredLanguage = State(initialValue: VideoDownloadPreferences.preferredAudioLanguage() ?? "")
        _autoRefreshExpired = State(initialValue: VideoDownloadPreferences.isAutoRefreshExpiredLinksEnabled())
        _backgroundEnabled = State(initialValue: VideoDownloadPreferences.isBackgroundDownloadEnabled())
    }

    var body: some View {
        Group {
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
                Text("Controls how many HLS/DASH segments or HTTP range chunks download in parallel, with adaptive per-host rate-limit backoff.")
            }

            Section {
                Picker("Preferred Audio & Subtitles", selection: $preferredLanguage) {
                    ForEach(Self.languageChoices, id: \.code) { choice in
                        Text(choice.label).tag(choice.code)
                    }
                }
                .onChange(of: preferredLanguage) { newVal in
                    VideoDownloadPreferences.setPreferredAudioLanguage(newVal.isEmpty ? nil : newVal)
                }

                Toggle("Auto-Refresh Expired Links (403)", isOn: $autoRefreshExpired)
                    .onChange(of: autoRefreshExpired) { newVal in
                        VideoDownloadPreferences.setAutoRefreshExpiredLinksEnabled(newVal)
                    }

                Toggle("System Background Downloads", isOn: $backgroundEnabled)
                    .onChange(of: backgroundEnabled) { newVal in
                        VideoDownloadPreferences.setBackgroundDownloadEnabled(newVal)
                    }
            } header: {
                Text("Tracks & Resilience")
            } footer: {
                Text("Selects matching HLS/DASH audio and WebVTT subtitles when available, and re-fetches expired signed links from the source page automatically.")
            }
        }
    }
}
