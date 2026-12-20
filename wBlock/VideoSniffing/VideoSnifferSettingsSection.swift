//
//  VideoSnifferSettingsSection.swift
//  wBlock
//
//  Self-contained settings section for the VideoSniffing domain:
//  Safari detection toggles, optional macOS external yt-dlp extractor,
//  and optional custom Cobalt API endpoint. Zero downloading/playback coupling.
//

import SwiftUI
import wBlockCoreService

internal struct VideoSnifferSettingsSection: View {
    @State private var snifferEnabled: Bool
    @State private var mobileLongPressEnabled: Bool
    @State private var externalExtractorEnabled: Bool
    @State private var customExternalPath: String
    @State private var cobaltEnabled: Bool
    @State private var cobaltEndpoint: String
    #if os(macOS)
    @State private var detectedTools: [ExternalToolDetection] = []
    #endif

    init() {
        _snifferEnabled = State(initialValue: VideoSnifferPreferences.isSnifferEnabled())
        _mobileLongPressEnabled = State(initialValue: VideoSnifferPreferences.isMobileLongPressEnabled())
        _externalExtractorEnabled = State(initialValue: VideoSnifferPreferences.isExternalExtractorEnabled())
        _customExternalPath = State(initialValue: VideoSnifferPreferences.customExternalToolPath())
        _cobaltEnabled = State(initialValue: VideoSnifferPreferences.isCobaltEnabled())
        _cobaltEndpoint = State(initialValue: VideoSnifferPreferences.cobaltEndpointURL())
    }

    var body: some View {
        Group {
            Section {
                Toggle("Detect Videos in Safari", isOn: $snifferEnabled)
                    .onChange(of: snifferEnabled) { newVal in
                        VideoSnifferPreferences.setSnifferEnabled(newVal)
                    }
                #if os(iOS)
                Toggle("Long-Press Video Quick Download", isOn: $mobileLongPressEnabled)
                    .onChange(of: mobileLongPressEnabled) { newVal in
                        VideoSnifferPreferences.setMobileLongPressEnabled(newVal)
                    }
                #endif
            } header: {
                Text("Safari Video Sniffing")
            } footer: {
                #if os(iOS)
                Text("Shows detected MP4, HLS (.m3u8), and DASH (.mpd) videos in the wBlock Safari popup. Long-press enables an optional quick-download overlay on mobile web players.")
                #else
                Text("Detects MP4, HLS (.m3u8), and DASH (.mpd) videos on web pages so you can send them from the wBlock Safari popup.")
                #endif
            }

            #if os(macOS)
            Section {
                Toggle("Enable External Extractors (yt-dlp / ffmpeg)", isOn: $externalExtractorEnabled)
                    .onChange(of: externalExtractorEnabled) { newVal in
                        VideoSnifferPreferences.setExternalExtractorEnabled(newVal)
                    }

                if externalExtractorEnabled {
                    TextField("Custom binary or directory path (optional)", text: $customExternalPath)
                        .disableAutocorrection(true)
                        .onChange(of: customExternalPath) { newVal in
                            VideoSnifferPreferences.setCustomExternalToolPath(newVal)
                            refreshDetectedTools()
                        }

                    ForEach(detectedTools, id: \.tool) { entry in
                        HStack {
                            Text(entry.tool.displayName)
                            Spacer()
                            if let path = entry.executablePath {
                                Text(path)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.green)
                            } else {
                                Text("Not installed")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            } header: {
                Text("External Extractors (Optional)")
            } footer: {
                Text("Off by default. Uses locally installed yt-dlp/ffmpeg as a fallback for VP9/AV1 or complex sites without bundling third-party binaries.")
            }
            .onAppear { refreshDetectedTools() }
            #endif

            Section {
                Toggle("Enable Custom Cobalt API", isOn: $cobaltEnabled)
                    .onChange(of: cobaltEnabled) { newVal in
                        VideoSnifferPreferences.setCobaltEnabled(newVal)
                    }

                if cobaltEnabled {
                    TextField("https://your-cobalt-instance.example/", text: $cobaltEndpoint)
                        .disableAutocorrection(true)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        #endif
                        .onChange(of: cobaltEndpoint) { newVal in
                            VideoSnifferPreferences.setCobaltEndpointURL(newVal)
                        }
                    if !cobaltEndpoint.isEmpty && CobaltVideoProvider.validatedEndpointURL(from: cobaltEndpoint) == nil {
                        Label("Enter a valid https:// Cobalt API URL.", systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
            } header: {
                Text("Custom Extractor Endpoint (Optional)")
            } footer: {
                Text("Off by default. Makes no external requests unless you configure your own Cobalt instance.")
            }
        }
    }

    #if os(macOS)
    private func refreshDetectedTools() {
        detectedTools = ExternalVideoExtractor.detectInstalledTools(customPath: customExternalPath)
    }
    #endif
}
