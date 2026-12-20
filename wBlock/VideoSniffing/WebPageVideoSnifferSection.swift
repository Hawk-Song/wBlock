//
//  WebPageVideoSnifferSection.swift
//  wBlock
//
//  Self-contained webpage video sniffing controller and SwiftUI result section.
//  Zero dependency on video downloading or video playback modules.
//

import SwiftUI
import wBlockCoreService

@MainActor
internal final class WebPageVideoSnifferSession: ObservableObject {
    @Published private(set) var isParsing = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var detectedVideos: [SniffedWebVideo] = []
    @Published var selectedQualityByVideoID: [String: String] = [:]

    private var activeParser: WebPageVideoParser?
    private var parseTask: Task<Void, Never>?

    func resetResults() {
        if !detectedVideos.isEmpty || errorMessage != nil {
            detectedVideos = []
            errorMessage = nil
        }
    }

    func selectedQuality(for video: SniffedWebVideo) -> SniffedVideoQuality? {
        guard !video.qualityList.isEmpty else { return nil }
        if let selectedID = selectedQualityByVideoID[video.id],
           let found = video.qualityList.first(where: { $0.id == selectedID }) {
            return found
        }
        return video.qualityList.first
    }

    func qualityBinding(for video: SniffedWebVideo) -> Binding<String> {
        Binding(
            get: { [weak self] in
                self?.selectedQualityByVideoID[video.id] ?? video.qualityList.first?.id ?? ""
            },
            set: { [weak self] newValue in
                self?.selectedQualityByVideoID[video.id] = newValue
            }
        )
    }

    func startParsing(urlString: String, onFirstTitle: ((String) -> Void)? = nil) {
        guard VideoURLValidator.validatedHTTPURL(from: urlString) != nil else { return }
        cancel()
        errorMessage = nil
        detectedVideos = []
        isParsing = true

        let parser = WebPageVideoParser()
        activeParser = parser
        parseTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let results = try await parser.parse(urlString: urlString, timeoutSeconds: 16) { [weak self] partial in
                    self?.applyDetectedVideos(partial)
                }
                self.applyDetectedVideos(results)
                if let firstTitle = results.first?.title {
                    onFirstTitle?(firstTitle)
                }
            } catch WebPageVideoParserError.cancelled {
                // User cancelled parsing.
            } catch {
                await self.runFallbackExtractorsIfNeeded(urlString: urlString, onFirstTitle: onFirstTitle)
            }
            self.isParsing = false
            self.activeParser = nil
            self.parseTask = nil
        }
    }

    func cancel() {
        parseTask?.cancel()
        parseTask = nil
        activeParser?.cancel()
        activeParser = nil
        isParsing = false
    }

    private func runFallbackExtractorsIfNeeded(
        urlString: String,
        onFirstTitle: ((String) -> Void)?
    ) async {
        guard detectedVideos.isEmpty else { return }
        do {
            let fallback = try await VideoExtractorRegistry.shared.extract(
                urlString: urlString,
                timeoutSeconds: 18,
                bypassCache: false,
                skipExtractorIDs: ["webpage-native"]
            )
            applyDetectedVideos(fallback)
            if let firstTitle = fallback.first?.title {
                onFirstTitle?(firstTitle)
            }
        } catch {
            if detectedVideos.isEmpty {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func applyDetectedVideos(_ videos: [SniffedWebVideo]) {
        detectedVideos = videos
        for video in videos where selectedQualityByVideoID[video.id] == nil {
            if let firstQuality = video.qualityList.first {
                selectedQualityByVideoID[video.id] = firstQuality.id
            }
        }
    }
}

internal struct WebPageVideoSnifferResultsSection: View {
    @ObservedObject var session: WebPageVideoSnifferSession
    let actionLabel: LocalizedStringKey
    let onSelectVideo: (SniffedWebVideo, SniffedVideoQuality?) -> Void

    var body: some View {
        Group {
            if let errorMessage = session.errorMessage {
                Section {
                    Label(errorMessage, systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
            }

            if !session.detectedVideos.isEmpty {
                Section {
                    ForEach(session.detectedVideos) { video in
                        detectedVideoRow(video)
                    }
                } header: {
                    Text("Detected Videos (\(session.detectedVideos.count))")
                }
            }
        }
    }

    @ViewBuilder
    private func detectedVideoRow(_ video: SniffedWebVideo) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(video.title)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(2)
                    HStack(spacing: 6) {
                        Text(session.selectedQuality(for: video)?.format ?? video.format)
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.15), in: Capsule())
                            .foregroundStyle(Color.accentColor)
                        if let host = video.host, !host.isEmpty {
                            Text(host)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                Spacer(minLength: 8)
                Button(actionLabel) {
                    onSelectVideo(video, session.selectedQuality(for: video))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }

            if video.qualityList.count > 1 {
                Picker("Quality", selection: session.qualityBinding(for: video)) {
                    ForEach(video.qualityList) { quality in
                        Text("\(quality.label) · \(quality.format)").tag(quality.id)
                    }
                }
                .pickerStyle(.menu)
                .controlSize(.small)
            }
        }
        .padding(.vertical, 2)
    }
}
