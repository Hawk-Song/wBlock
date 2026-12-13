//
//  VideoPlayerSheet.swift
//  wBlock
//
//  Built-in native AVKit video player sheet with playback speed controls.
//  Uses AVPlayerView (macOS) and AVPlayerViewController (iOS) directly instead of
//  SwiftUI's _AVKit_SwiftUI VideoPlayer wrapper to avoid cross-SDK Swift generic
//  class metadata crashes on macOS.
//

import AVFoundation
import AVKit
import Combine
import SwiftUI
import wBlockCoreService
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

struct VideoPlayerSheet: View {
    let item: VideoDownloadItem
    let fileURL: URL

    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?
    @State private var playbackRate: Float = 1.0
    @State private var loadError: String?
    @State private var statusCancellable: AnyCancellable?

    private static let availableRates: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            Group {
                if let loadError {
                    errorPlaceholder(message: loadError)
                } else if let player {
                    NativeVideoPlayerView(player: player)
                } else {
                    ZStack {
                        Color.black
                        ProgressView()
                            .tint(.white)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        #if os(macOS)
        .frame(minWidth: 640, idealWidth: 820, minHeight: 440, idealHeight: 540)
        #endif
        .onAppear {
            startPlayback()
        }
        .onDisappear {
            stopPlayback()
        }
    }

    private func startPlayback() {
        loadError = nil
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            loadError = String(localized: "The downloaded video file could not be found.")
            return
        }

        #if os(iOS)
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        #endif

        let playerItem = AVPlayerItem(url: fileURL)
        statusCancellable = playerItem.publisher(for: \.status)
            .receive(on: DispatchQueue.main)
            .sink { status in
                if status == .failed {
                    loadError = playerItem.error?.localizedDescription
                        ?? String(localized: "This video format could not be played.")
                }
            }

        let avPlayer = AVPlayer(playerItem: playerItem)
        if #available(iOS 16.0, macOS 13.0, *) {
            avPlayer.defaultRate = playbackRate
        }
        player = avPlayer
        avPlayer.play()
    }

    private func stopPlayback() {
        statusCancellable?.cancel()
        statusCancellable = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
    }

    private func applyPlaybackRate(_ rate: Float) {
        playbackRate = rate
        guard let player else { return }
        if #available(iOS 16.0, macOS 13.0, *) {
            player.defaultRate = rate
            if player.timeControlStatus != .paused {
                player.rate = rate
            }
        } else {
            player.rate = rate
        }
    }

    private func errorPlaceholder(message: String) -> some View {
        ZStack {
            Color.black
            VStack(spacing: 14) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 32))
                    .foregroundStyle(.yellow)
                Text("Unable to Play Video")
                    .font(.headline)
                    .foregroundStyle(.white)
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.75))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
                #if os(macOS)
                if FileManager.default.fileExists(atPath: fileURL.path) {
                    HStack(spacing: 12) {
                        Button("Open in Default App") {
                            NSWorkspace.shared.open(fileURL)
                        }
                        .buttonStyle(.borderedProminent)
                        Button("Show in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([fileURL])
                        }
                        .buttonStyle(.bordered)
                    }
                    .padding(.top, 4)
                }
                #endif
            }
            .padding(24)
        }
    }

    private var headerBar: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(.headline)
                    .lineLimit(1)
                if let host = item.sourceHost, !host.isEmpty {
                    Text(host)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer()
            Menu {
                ForEach(Self.availableRates, id: \.self) { rate in
                    Button {
                        applyPlaybackRate(rate)
                    } label: {
                        HStack {
                            Text(formattedRate(rate))
                            if abs(playbackRate - rate) < 0.01 {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                Text(formattedRate(playbackRate))
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.groupFill, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Playback Speed")

            #if os(macOS)
            Button {
                NSWorkspace.shared.open(fileURL)
            } label: {
                Image(systemName: "arrow.up.forward.app")
            }
            .buttonStyle(.plain)
            .help("Open in Default App")
            .accessibilityLabel("Open in Default App")
            #endif

            SheetDoneButton {
                dismiss()
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func formattedRate(_ rate: Float) -> String {
        if rate == floor(rate) {
            return "\(Int(rate))×"
        }
        return String(format: "%.2g×", rate)
    }
}

// MARK: - Direct Native AVKit Player Views (Bypasses _AVKit_SwiftUI)

#if os(macOS)
private struct NativeVideoPlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .floating
        view.showsFullScreenToggleButton = true
        view.showsFrameSteppingButtons = true
        view.allowsPictureInPicturePlayback = true
        view.videoGravity = .resizeAspect
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        view.player = player
        return view
    }

    func updateNSView(_ nsView: AVPlayerView, context: Context) {
        if nsView.player !== player {
            nsView.player = player
        }
    }

    static func dismantleNSView(_ nsView: AVPlayerView, coordinator: ()) {
        nsView.player = nil
    }
}
#elseif os(iOS)
private struct NativeVideoPlayerView: UIViewControllerRepresentable {
    let player: AVPlayer

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.showsPlaybackControls = true
        controller.allowsPictureInPicturePlayback = true
        controller.videoGravity = .resizeAspect
        controller.player = player
        return controller
    }

    func updateUIViewController(_ uiViewController: AVPlayerViewController, context: Context) {
        if uiViewController.player !== player {
            uiViewController.player = player
        }
    }

    static func dismantleUIViewController(_ uiViewController: AVPlayerViewController, coordinator: ()) {
        uiViewController.player = nil
    }
}
#endif

